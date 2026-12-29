import CryptoKit
import Network
import Photos

extension Sequence where Element == UInt8 { var hex: String { map { String(format: "%02x", $0) }.joined() } }
func digest(_ text: String) -> String { String(SHA256.hash(data: Data(text.utf8)).hex.prefix(40)) }

/// Reading the photo library. Nothing here ever changes or deletes a photo.
enum Library {
    struct Found: Sendable { var rows: [Row]; var token: Data? }
    static let maxPhoto = 200_000_000, maxVideo = 10_000_000_000 // Google Photos' own limits

    /// What changed since the last look, or everything from the start date if iOS no longer remembers.
    static func scan(since token: Data?, from start: Date, known: Set<String>) -> Found {
        let library = PHPhotoLibrary.shared()
        let now = try? NSKeyedArchiver.archivedData(withRootObject: library.currentChangeToken, requiringSecureCoding: true)
        var assets: [PHAsset] = []
        if let token, let old = try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: token), let changes = try? library.fetchPersistentChanges(since: old) {
            var added = Set<String>(), updated = Set<String>()
            for change in changes {
                guard let details = try? change.changeDetails(for: .asset) else { continue }
                added.formUnion(details.insertedLocalIdentifiers); updated.formUnion(details.updatedLocalIdentifiers)
            }
            // Anything added counts as new whatever its date: imported GoPro clips keep their old capture date.
            PHAsset.fetchAssets(withLocalIdentifiers: Array(added.union(updated)), options: options()).enumerateObjects { asset, _, _ in
                if added.contains(asset.localIdentifier) || known.contains(asset.localIdentifier) || (asset.creationDate ?? .distantPast) >= start { assets.append(asset) }
            }
        } else {
            let o = options()
            o.predicate = NSPredicate(format: "creationDate >= %@", start as NSDate)
            PHAsset.fetchAssets(with: o).enumerateObjects { asset, _, _ in assets.append(asset) }
        }
        return Found(rows: assets.flatMap(rows), token: now)
    }

    /// Older photos taken before `cursor`, newest first: about 300 at a time, never splitting one moment between two calls. Nil when there are none left.
    static func older(than cursor: Date) -> (rows: [Row], cursor: Date)? {
        let o = options()
        o.predicate = NSPredicate(format: "creationDate < %@", cursor as NSDate)
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var assets: [PHAsset] = []
        PHAsset.fetchAssets(with: o).enumerateObjects { asset, _, stop in
            if assets.count >= 300, asset.creationDate != assets.last?.creationDate { stop.pointee = true } else { assets.append(asset) }
        }
        guard let last = assets.last?.creationDate else { return nil }
        return (assets.flatMap(rows).map(asBacklog), last)
    }
    static func countOlder(than cursor: Date) -> Int {
        let o = options()
        o.predicate = NSPredicate(format: "creationDate < %@", cursor as NSDate)
        return PHAsset.fetchAssets(with: o).count
    }

    /// 50 older items: 25 from after `split`, with one video over 1 GB if there is one, and 25 from before it.
    static func trial(before start: Date, split: Date) -> [Row] {
        func newest(_ from: Date, _ to: Date, _ n: Int) -> [PHAsset] {
            let o = options()
            o.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", from as NSDate, to as NSDate)
            o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            o.fetchLimit = n
            var found: [PHAsset] = []
            PHAsset.fetchAssets(with: o).enumerateObjects { asset, _, _ in found.append(asset) }
            return found
        }
        let o = options()
        o.predicate = NSPredicate(format: "mediaType == %d AND creationDate < %@", PHAssetMediaType.video.rawValue, start as NSDate)
        o.sortDescriptors = [NSSortDescriptor(key: "duration", ascending: false)]
        o.fetchLimit = 60
        var large: [(asset: PHAsset, size: Int)] = []
        PHAsset.fetchAssets(with: o).enumerateObjects { asset, _, _ in
            let size = PHAssetResource.assetResources(for: asset).first { $0.type == .video }.map(Self.size) ?? 0
            if size >= 1_000_000_000 { large.append((asset, size)) }
        }
        let one = large.min { $0.size < $1.size }.map { [$0.asset] } ?? []
        let after = newest(split, start, 25).filter { $0 != one.first }.prefix(25 - one.count)
        return (one + after + newest(.distantPast, split, 25)).flatMap(rows).map(asBacklog)
    }
    private static func asBacklog(_ row: Row) -> Row { var r = row; r.backlog = true; return r }

    private static func options() -> PHFetchOptions {
        let o = PHFetchOptions()
        o.includeAssetSourceTypes = [.typeUserLibrary]
        o.includeAllBurstAssets = true
        return o // hidden photos stay out, which is the default
    }

    /// The files that make up one photo or video.
    private static func parts(_ asset: PHAsset) -> [(role: String, resource: PHAssetResource)] {
        PHAssetResource.assetResources(for: asset).compactMap { r in
            switch r.type {
            case .photo: ("photo", r)
            case .video: ("video", r)
            case .pairedVideo: ("live", r)
            case .alternatePhoto: ("alternate", r)
            case .fullSizePhoto: ("edited", r)
            case .fullSizeVideo: ("edited-video", r)
            case .fullSizePairedVideo: ("edited-live", r)
            default: nil
            }
        }
    }

    private static func rows(_ asset: PHAsset) -> [Row] {
        let parts = parts(asset), id = asset.localIdentifier
        let main = parts.first { $0.role == "photo" || $0.role == "video" }?.resource.originalFilename ?? "IMG"
        let base = String((main as NSString).deletingPathExtension.map { "/\\:*?\"<>|".contains($0) || $0.isNewline ? "_" : $0 }.drop { $0 == "." }.prefix(120))
        return parts.map { role, r in
            let ext = (r.originalFilename as NSString).pathExtension, edit = role.hasPrefix("edited")
            return Row(key: "\(id)|\(role)", asset: id, role: role, group: digest(edit ? "\(id)|edit" : id), name: (base.isEmpty ? "IMG" : base) + (edit ? "_edited" : "") + (ext.isEmpty ? "" : ".\(ext)"),
                       created: asset.creationDate ?? asset.modificationDate ?? .now, modified: asset.modificationDate ?? .now, size: size(r))
        }
    }

    /// PhotoKit has no public size; this long-standing key gives it. Zero means unknown and is checked while copying.
    private static func size(_ r: PHAssetResource) -> Int {
        r.responds(to: NSSelectorFromString("fileSize")) ? (r.value(forKey: "fileSize") as? NSNumber)?.intValue ?? 0 : 0
    }

    enum Problem: LocalizedError {
        case gone, tooBig, empty, noWifi
        var errorDescription: String? {
            switch self {
            case .gone: "It is no longer in the photo library."
            case .tooBig: "It is larger than Google Photos accepts (200 MB for a photo, 10 GB for a video)."
            case .empty: "iOS returned an empty file."
            case .noWifi: "The Wi-Fi went away."
            }
        }
    }

    /// Copies the untouched original straight into upload chunks, taking checksums on the way.
    static func export(_ row: Row, to folder: URL, chunkSize: Int, secret: Data) async throws -> (size: Int, sha: String, chunks: [String]) {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [row.asset], options: options()).firstObject,
              let resource = parts(asset).first(where: { $0.role == row.role })?.resource else { throw Problem.gone }
        let isVideo = row.role == "video" || row.role == "live" || row.role.hasSuffix("-video") || row.role.hasSuffix("-live")
        let writer = ChunkWriter(folder: folder, chunkSize: chunkSize, secret: secret, limit: isVideo ? maxVideo : maxPhoto)
        let o = PHAssetResourceRequestOptions()
        o.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            let request = PHAssetResourceManager.default().requestData(for: resource, options: o, dataReceivedHandler: { writer.add($0) },
                                                         completionHandler: { error in if let error { done.resume(throwing: Wifi.shared.lost ? Problem.noWifi : error) } else { done.resume() } })
            Wifi.shared.reading = request
        }
        Wifi.shared.reading = nil
        return try writer.finish()
    }
}

/// With "Optimise iPhone Storage" the original comes from iCloud first, and only iOS decides over which network. So on the phones of
/// the family nothing is read without Wi-Fi, and a download in progress ends when the Wi-Fi does.
final class Wifi: @unchecked Sendable {
    static let shared = Wifi()
    private let monitor = NWPathMonitor(), lock = NSLock()
    private var on = false, guarding = false, request: PHAssetResourceDataRequestID?
    var here: Bool { lock.withLock { on } }
    var lost: Bool { lock.withLock { guarding && !on } }
    var reading: PHAssetResourceDataRequestID? { get { lock.withLock { request } } set { lock.withLock { request = newValue }; if newValue != nil, lost { stop() } } }

    func start() {
        monitor.pathUpdateHandler = { [self] path in
            let good = path.status == .satisfied && !path.isExpensive && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            lock.withLock { on = good }
            if lost { stop() }
        }
        monitor.start(queue: DispatchQueue(label: "wifi"))
    }
    func guardDownloads(_ yes: Bool) { lock.withLock { guarding = yes } }
    private func stop() { if let id = lock.withLock({ request }) { PHAssetResourceManager.default().cancelDataRequest(id) } }
}

/// Splits a stream into sealed chunk files 0, 1, 2... Checksums are of the original content. PhotoKit calls it from one queue at a time.
final class ChunkWriter: @unchecked Sendable {
    private let folder: URL, chunkSize: Int, secret: Data, limit: Int
    private var whole = SHA256(), part = SHA256(), file: FileHandle?, filled = 0, total = 0, chunks: [String] = [], pending = Data(), failure: Error?

    init(folder: URL, chunkSize: Int, secret: Data, limit: Int) { self.folder = folder; self.chunkSize = chunkSize; self.secret = secret; self.limit = limit }

    func add(_ data: Data) {
        guard failure == nil else { return }
        do {
            total += data.count
            guard total <= limit else { throw Library.Problem.tooBig }
            var rest = data[...]
            while !rest.isEmpty {
                if file == nil {
                    let url = folder.appending(path: "\(chunks.count)")
                    try Data().write(to: url, options: .completeFileProtectionUntilFirstUserAuthentication)
                    file = try FileHandle(forWritingTo: url)
                }
                let piece = rest.prefix(min(chunkSize - filled, Seal.segment - pending.count))
                pending.append(piece)
                whole.update(data: piece); part.update(data: piece)
                filled += piece.count; rest = rest.dropFirst(piece.count)
                if pending.count == Seal.segment { try flush() }
                if filled == chunkSize { try closeChunk() }
            }
        } catch { failure = error }
    }
    private func flush() throws {
        guard !pending.isEmpty else { return }
        try autoreleasepool { try file!.write(contentsOf: Seal.close(pending, secret)) }
        pending.removeAll(keepingCapacity: true)
    }
    private func closeChunk() throws {
        try flush()
        try file?.close()
        chunks.append(part.finalize().hex)
        file = nil; part = SHA256(); filled = 0
    }
    func finish() throws -> (size: Int, sha: String, chunks: [String]) {
        if let failure { throw failure }
        if filled > 0 { try closeChunk() }
        guard total > 0 else { throw Library.Problem.empty }
        return (total, whole.finalize().hex, chunks)
    }
}

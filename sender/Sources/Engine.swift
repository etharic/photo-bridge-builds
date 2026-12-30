import BackgroundTasks
import CryptoKit
import Photos
import SwiftUI
import UserNotifications

/// A staged file: a folder named after `id` with item.json and one file per chunk the Pixel has not confirmed.
struct Staged: Codable {
    var id: String, key: String, name: String, group: String, size: Int, created: Int, chunkSize: Int, sha256: String, chunkHashes: [String], backlog: Bool?
}

/// Finds, stages and queues. All sending is done by iOS itself through one background URLSession.
@MainActor final class Engine: NSObject, ObservableObject {
    static let shared = Engine()
    static let task = "com.etharic.photobridge.process"
    /// The Pixel has it, or had it until Google Photos freed the space.
    private static let arrived: Set<String> = ["received", "cleared", "missing"]
    private static let chunkSize = 64 * 1_048_576, maxRetries = 5

    @Published private(set) var waiting = 0
    @Published private(set) var older = 0
    @Published private(set) var failed: [Row] = []
    @Published private(set) var lastReceived: Date?
    @Published private(set) var status: PixelStatus?
    @Published private(set) var reachable: Bool?
    @Published private(set) var problem: String?
    @Published private(set) var working = false
    @Published private(set) var joining = false
    @Published private(set) var photosAllowed = false
    /// The charger automation has run at least once.
    @Published private(set) var automated = UserDefaults.standard.bool(forKey: "automated")
    private var family: Bool { pairing?.family == true }
    @Published private(set) var pairing: Pairing?
    var backgroundCompletion: [String: () -> Void] = [:]

    private let defaults = UserDefaults.standard
    private let home = URL.applicationSupportDirectory
    private var folder: URL { home.appending(path: "staging") }
    private var logFile: URL { home.appending(path: "sender.log") }
    private var ledger: Ledger!
    private var staging = false, runAgain = false, requeueSoon = false
    private var bodies: [ObjectIdentifier: Data] = [:]

    var startDate: Date {
        get { defaults.object(forKey: "startDate") as? Date ?? Calendar.current.startOfDay(for: .now) }
        set { defaults.set(newValue, forKey: "startDate"); ledger[meta: "token"] = nil; objectWillChange.send() }
    }
    var stagingGB: Int { get { defaults.object(forKey: "stagingGB") as? Int ?? 4 } set { defaults.set(newValue, forKey: "stagingGB"); objectWillChange.send() } }
    var keepFreeGB: Int { get { defaults.object(forKey: "keepFreeGB") as? Int ?? 5 } set { defaults.set(newValue, forKey: "keepFreeGB"); objectWillChange.send() } }

    private lazy var session = transfers("com.etharic.photobridge.transfer", patience: 180) // the answer to a last chunk waits while the Pixel checks the whole file
    /// Older photos wait in line at the relay until the Pixel wants them, for hours if need be. iOS keeps an upload in progress
    /// going without the app; one that was refused would need the app to start it again. Their own session, so that a full line never holds up today's photos.
    private lazy var olderSession = transfers("com.etharic.photobridge.older", patience: 6 * 3600)
    private func allTasks() async -> [URLSessionTask] { await session.allTasks + olderSession.allTasks }
    private func transfers(_ name: String, patience: TimeInterval) -> URLSession {
        let c = URLSessionConfiguration.background(withIdentifier: name)
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        c.allowsCellularAccess = false
        c.allowsExpensiveNetworkAccess = false // not over a phone's hotspot either
        c.timeoutIntervalForRequest = patience
        c.timeoutIntervalForResource = 7 * 24 * 3600
        c.httpMaximumConnectionsPerHost = 3
        c.urlCache = nil
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }
    /// Short questions while the app is awake.
    private lazy var direct: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.allowsCellularAccess = false
        c.allowsExpensiveNetworkAccess = false // not over a phone's hotspot either
        c.timeoutIntervalForRequest = 40 // the relay waits up to 20 seconds for the Pixel
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()

    func start() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do { ledger = try Ledger(home.appending(path: "ledger.db")) } catch { fatalError("ledger: \(error)") }
        UIDevice.current.isBatteryMonitoringEnabled = true
        for left in contents(folder) where left.lastPathComponent.hasPrefix("making-") { try? FileManager.default.removeItem(at: left) }
        pairing = defaults.data(forKey: "pairing").flatMap { try? JSONDecoder().decode(Pairing.self, from: $0) }
        if defaults.object(forKey: "startDate") == nil { defaults.set(startDate, forKey: "startDate") }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.task, using: .main) { task in
            MainActor.assumeIsolated {
                let work = Task { await self.run("background task"); task.setTaskCompleted(success: true) }
                task.expirationHandler = { work.cancel(); task.setTaskCompleted(success: false) }
            }
        }
        Wifi.shared.start(); Wifi.shared.guardDownloads(pairing?.family == true)
        _ = (session, olderSession) // reconnects to transfers iOS finished while the app was closed
        #if targetEnvironment(simulator)
        let test = ProcessInfo.processInfo.environment // automated test on the build server
        if let link = test["PB_PAIR"].flatMap(URL.init(string:)) { startDate = (test["PB_BACKLOG"] ?? "").isEmpty ? .distantPast : .now; pair(link) }
        #endif
        refresh()
    }

    func pair(_ url: URL) {
        if url.host() == "join" { Task { await join(url) }; return }
        guard let new = Pairing(url) else { problem = "That was not a Photo Bridge code."; return }
        if new == pairing { Task { await run("paired again") }; return }
        use(new)
    }
    private func use(_ new: Pairing) {
        save(new)
        Wifi.shared.guardDownloads(new.family)
        log("paired")
        Task {
            #if !targetEnvironment(simulator)
            // The owner hears about trouble on a phone of the family, not the person who uses it.
            if !new.family { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
            #endif
            // Staged files are sealed with the old key.
            await cancelAll()
            for row in ledger.rows(.staged, .sending) { await prepareAgain(row) }
            await run("pairing")
        }
    }
    /// Uses a one-time invitation. The new key is kept before it is sent, so if the answer gets lost the same invitation can be opened again.
    private func join(_ url: URL) async {
        guard let guest = Pairing(url, host: "join") else { problem = "That was not a Photo Bridge invitation."; return }
        if let pairing, !pairing.family { problem = "This iPhone is already paired, so the invitation was not used."; return } // the owner opened a link meant for someone else
        let key = defaults.data(forKey: "nextKey") ?? SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        defaults.set(key, forKey: "nextKey")
        joining = true; defer { joining = false }
        guard let a = try? await call("POST", "/v1/join", try! JSONSerialization.data(withJSONObject: ["key": key.hex]), as: guest), a.code != 0 else {
            problem = "The Pixel did not answer. Check the Wi-Fi and open the invitation again."; return
        }
        guard a.code == 200, let o = try? JSONSerialization.jsonObject(with: a.body) as? [String: Any], let name = o["name"] as? String else {
            if !family { problem = "This invitation has run out or was used already. Ask for a new one." } // connected already: opening it twice is no trouble
            return
        }
        var new = guest; new.secret = key; new.name = name
        defaults.removeObject(forKey: "nextKey"); problem = nil
        use(new)
    }
    private func save(_ new: Pairing) { pairing = new; defaults.set(try? JSONEncoder().encode(new), forKey: "pairing") }

    // MARK: The one function behind every trigger

    func run(_ why: String) async {
        guard !working else { runAgain = true; return }
        working = true
        let awake = UIApplication.shared.beginBackgroundTask()
        defer { working = false; schedule(); refresh(); UIApplication.shared.endBackgroundTask(awake) }
        repeat {
            runAgain = false
            log("looking for new items (\(why))")
            problem = nil
            if why == "Shortcuts", !automated { automated = true; defaults.set(true, forKey: "automated") }
            guard pairing != nil else { problem = "Not paired with the Pixel yet."; return }
            guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else {
                problem = "Photo Bridge needs Full Access to your photos. Change it in Settings > Apps > Photo Bridge > Photos."; photosAllowed = false; await tell(); return
            }
            photosAllowed = true
            await scan()
            if await checkPixel() { await reconcile() }
            await requeue()
            await listOlder()
            await stage()
            await sendLog()
            await tell()
        } while runAgain && !Task.isCancelled
    }

    private func scan() async {
        let token = ledger[meta: "token"], start = startDate
        let known = Set(ledger.rows(.found, .staged, .sending, .received, .cleared, .failed).map(\.asset))
        let found = await Task.detached { Library.scan(since: token, from: start, known: known) }.value
        do {
            let added = try ledger.add(found.rows)
            if startDate == start { ledger[meta: "token"] = found.token } // only after the rows are safely stored
            if added > 0 { log("\(added) new files") }
        } catch { problem = "The list of photos could not be saved: \(error.localizedDescription)"; log(problem!) }
        refresh()
    }

    // MARK: Older photos

    /// Keeps the next few hundred older photos listed, once the Pixel says they may come.
    private func listOlder() async {
        let mode = defaults.string(forKey: "backlog") ?? "off", start = startDate
        if mode == "trial", ledger[meta: "trial"] == nil {
            let split = Date(timeIntervalSince1970: defaults.double(forKey: "split") / 1000)
            let rows = await Task.detached { Library.trial(before: start, split: split) }.value
            if (try? ledger.add(rows)) != nil { ledger[meta: "trial"] = Data([1]); log("trial: \(Set(rows.map(\.asset)).count) older items, \(rows.count) files") }
        }
        while mode == "on", !Task.isCancelled, ledger.count(.found, backlog: true) < 100, let cursor = olderCursor {
            let next = await Task.detached { Library.older(than: cursor) }.value
            guard let next else { olderCursor = nil; log("every older photo is listed"); break }
            guard (try? ledger.add(next.rows)) != nil else { break }
            olderCursor = next.cursor
        }
        await countOlder()
    }
    private func countOlder() async {
        let listed = ledger.count(.found, .staged, .sending, backlog: true)
        guard defaults.string(forKey: "backlog") == "on", let cursor = olderCursor else { older = listed; return }
        older = listed + (await Task.detached { Library.countOlder(than: cursor) }.value)
    }
    /// Everything taken before this is not listed yet. Nil when all is.
    private var olderCursor: Date? {
        get { guard let d = ledger[meta: "older"] else { return startDate }; return (try? JSONDecoder().decode([Date].self, from: d))?.first }
        set { ledger[meta: "older"] = newValue.flatMap { try? JSONEncoder().encode([$0]) } ?? Data([0]) } // an empty value would read back as "never set"
    }
    /// Older photos are never urgent: not on a low battery, and not in Low Power Mode.
    private var mayPrepareOlder: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        let device = UIDevice.current
        return !ProcessInfo.processInfo.isLowPowerModeEnabled && (device.batteryState == .charging || device.batteryState == .full || device.batteryLevel >= 0.6)
        #endif
    }

    // MARK: Staging

    private func stage() async {
        guard !staging, let secret = pairing?.secret else { return }
        staging = true
        defer { staging = false }
        if ledger.count(.found, backlog: true) < 50, defaults.string(forKey: "backlog") == "on" { await listOlder() }
        while !Task.isCancelled {
            if family, !Wifi.shared.here { return } // the original may have to come from iCloud first
            let used = stagedFiles().reduce(0) { total, item in total + chunksLeft(item).reduce(0) { $0 + min(item.chunkSize, item.size - $1 * item.chunkSize) } }
            let room = freeSpace() - keepFreeGB * 1_000_000_000
            let candidates = ledger.next(backlog: false)
            // Older photos leave a quarter of the space for new ones, so a waiting batch never holds up today's photos.
            func fits(_ row: Row, _ limit: Int) -> Bool { (row.size + used <= limit || used == 0) && row.size <= room }
            let limit = stagingGB * 1_000_000_000
            guard let row = candidates.first(where: { fits($0, limit) }) ?? (mayPrepareOlder ? ledger.next(backlog: true).first { fits($0, limit / 4 * 3) } : nil) else {
                if used == 0, !candidates.isEmpty { problem = "Your iPhone needs more free space to prepare the next item." }
                return
            }
            await stage(row, secret)
            refresh()
        }
    }

    private func stage(_ row: Row, _ secret: Data) async {
        let work = folder.appending(path: "making-\(digest(row.key))"), chunkSize = Self.chunkSize
        defer { try? FileManager.default.removeItem(at: work) }
        do {
            try? FileManager.default.removeItem(at: work)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let made = try await Task.detached { try await Library.export(row, to: work, chunkSize: chunkSize, secret: secret) }.value
            // An edit is a new item only if its content is new; changing a favourite must not send it again.
            if row.isEdit, made.sha == row.sha { try ledger.received(row.key); return }
            let id = digest(row.isEdit ? "\(row.key)|\(made.sha)" : row.key)
            let item = Staged(id: id, key: row.key, name: row.name, group: row.group, size: made.size, created: Int(row.created.timeIntervalSince1970 * 1000),
                              chunkSize: chunkSize, sha256: made.sha, chunkHashes: made.chunks, backlog: row.backlog)
            try JSONEncoder().encode(item).write(to: work.appending(path: "item.json"), options: .completeFileProtectionUntilFirstUserAuthentication)
            let target = folder.appending(path: id)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: work, to: target)
            try ledger.staged(row.key, sha: made.sha, wire: id, size: made.size)
            // A new iPhone of the same person has photos that came from the old one: ask first. No answer means sending as always.
            if family, let a = try? await call("POST", "/v1/items", try! JSONSerialization.data(withJSONObject: self.about(item))), a.code == 200,
               let o = try? JSONSerialization.jsonObject(with: a.body) as? [String: Any], Self.arrived.contains(o["state"] as? String ?? "") {
                try ledger.received(row.key); try? FileManager.default.removeItem(at: target); log("\(row.name) was already on the Pixel"); return
            }
            for n in made.chunks.indices { submit(item, n) }
        } catch Library.Problem.gone {
            log("\(row.name) was deleted from the iPhone before it was sent"); try? ledger.forget(row.key)
        } catch Library.Problem.noWifi {
            log("\(row.name) waits for Wi-Fi")
        } catch Library.Problem.tooBig {
            fail(row.key, row.name, Library.Problem.tooBig.localizedDescription)
        } catch {
            log("\(row.name) could not be prepared: \(error.localizedDescription)")
            if (try? ledger.failure(row.key, reason: error.localizedDescription)) ?? Self.maxRetries >= Self.maxRetries { fail(row.key, row.name, "It could not be read from the photo library. \(error.localizedDescription)") }
        }
    }

    private func fail(_ key: String, _ name: String, _ reason: String) {
        log("\(name) FAILED: \(reason)")
        try? ledger.set(key, .failed, reason: reason)
        notify("failed", "An item could not be backed up", "\(name): \(reason)")
        refresh()
    }

    func retry(_ row: Row) { try? ledger.retry(row.key); refresh(); Task { await run("retry") } }

    // MARK: Queue

    /// Hands iOS every staged chunk it is not already sending. Safe to call at any time.
    private func requeue() async {
        var running = Set<String>()
        let older = Set(stagedFiles().filter { $0.backlog == true }.map(\.id)), old = await session.allTasks
        for t in await allTasks() where t.state != .completed && t.state != .canceling {
            // Queued by a version before 0.4.6, so it would be refused instead of waiting in line.
            if old.contains(t), let id = t.taskDescription?.split(separator: "/").first, older.contains(String(id)) { t.cancel(); continue }
            // The Pixel is back: do not sit out the rest of a retry delay.
            if status?.accepting == true, let begin = t.earliestBeginDate, begin > .now { t.cancel() } else if let key = t.taskDescription { running.insert(key) }
        }
        var added = 0
        for item in stagedFiles() { for n in chunksLeft(item) where !running.contains("\(item.id)/\(n)") {
            submit(item, n, delay: reachable == true ? 0 : 120) // a Pixel that refuses or is absent must not cause a tight loop
            added += 1
        } }
        if added > 0 { log("queued \(added) chunks again") }
    }

    private func about(_ item: Staged) -> [String: Any] {
        var about: [String: Any] = ["id": item.id, "name": item.name, "group": item.group, "size": item.size, "created": item.created, "chunkSize": item.chunkSize, "sha256": item.sha256]
        if item.backlog == true { about["backlog"] = true }
        return about
    }

    private func submit(_ item: Staged, _ n: Int, delay: TimeInterval = 0) {
        guard let pairing else { return }
        let about = self.about(item)
        var r = pairing.request("PUT", "/v1/items/\(item.id)/chunks/\(n)", headers: ["item": String(decoding: try! JSONSerialization.data(withJSONObject: about), as: UTF8.self), "sha256": item.chunkHashes[n]],
                                length: min(item.chunkSize, item.size - n * item.chunkSize))
        if item.backlog == true { r.setValue(digest("\(item.id)/\(n)"), forHTTPHeaderField: "X-Wait") }
        let task = (item.backlog == true ? olderSession : session).uploadTask(with: r, fromFile: folder.appending(path: "\(item.id)/\(n)"))
        task.taskDescription = "\(item.id)/\(n)"
        task.priority = item.backlog == true ? URLSessionTask.lowPriority : URLSessionTask.highPriority // today's photos overtake a long queue
        if delay > 0 { task.earliestBeginDate = Date(timeIntervalSinceNow: delay) }
        task.resume()
    }

    private func finished(_ key: String, _ got: Answer, error: Error?) {
        let parts = key.split(separator: "/")
        guard parts.count == 2, let n = Int(parts[1]), let item = staged(String(parts[0])) else { return }
        let code = got.code, answer = try? JSONSerialization.jsonObject(with: got.body) as? [String: Any]
        switch code {
        case 200:
            reachable = true; defaults.set(Date.now, forKey: "lastContact")
            try? FileManager.default.removeItem(at: folder.appending(path: key))
            if Self.arrived.contains(answer?["state"] as? String ?? "") { received(item) }
            else if chunksLeft(item).isEmpty { log("\(item.name) sent, the Pixel is still checking it"); Task { try? await Task.sleep(for: .seconds(20)); await run("checking results") } }
            else { try? ledger.set(item.key, .sending) }
        case 503: // paused: full or hot. Not a failure.
            submit(item, n, delay: 900)
        case 401:
            problem = Self.refused(family)
            submit(item, n, delay: 900)
        case 0:
            if (error as? URLError)?.code == .cancelled { requeueLater(); return } // also what happens after the app is swiped away
            log("\(item.name) part \(n + 1): \(error?.localizedDescription ?? "the Pixel did not answer (\(got.http))")")
            reachable = false
            submit(item, n, delay: 120)
        default:
            let reason = answer?["error"] as? String ?? "answer \(code)"
            log("\(item.name) part \(n + 1) was refused: \(reason)")
            let count = (try? ledger.failure(item.key, reason: reason)) ?? Self.maxRetries
            if count >= Self.maxRetries {
                try? FileManager.default.removeItem(at: folder.appending(path: item.id))
                fail(item.key, item.name, "The Pixel refused it \(count) times: \(reason).")
                Task { await cancel(item.id) }
            } else { submit(item, n, delay: 30) }
        }
        refresh()
    }

    private func received(_ item: Staged) {
        try? ledger.received(item.key)
        try? FileManager.default.removeItem(at: folder.appending(path: item.id))
        log("\(item.name) received by the Pixel")
        Task { // room for the next ones
            let awake = UIApplication.shared.beginBackgroundTask()
            await stage(); refresh()
            UIApplication.shared.endBackgroundTask(awake)
        }
    }

    private func requeueLater() {
        guard !requeueSoon else { return }
        requeueSoon = true
        Task { try? await Task.sleep(for: .seconds(2)); requeueSoon = false; await requeue() }
    }
    private func cancel(_ id: String) async { for t in await allTasks() where t.taskDescription?.hasPrefix(id + "/") == true { t.cancel() } }
    private func cancelAll() async { for t in await allTasks() { t.cancel() } }

    // MARK: Pixel

    private static func refused(_ family: Bool) -> String { "The Pixel no longer accepts this iPhone. " + (family ? "Ask for a new invitation." : "Scan its code again.") }
    private func call(_ method: String, _ path: String, _ plain: Data = Data(), as guest: Pairing? = nil) async throws -> Answer {
        guard let p = guest ?? pairing else { throw URLError(.badURL) }
        var sealed = Data()
        for start in stride(from: 0, to: plain.count, by: Seal.segment) { sealed.append(Seal.close(plain.subdata(in: start..<min(start + Seal.segment, plain.count)), p.secret)) }
        let (data, response) = try await direct.upload(for: p.request(method, path, length: plain.count), from: sealed)
        return p.answer(response, data)
    }
    private func ask<T: Decodable>(_ path: String) async throws -> T {
        let a = try await call("GET", path)
        guard a.code == 200 else { throw URLError(a.code == 401 ? .userAuthenticationRequired : .badServerResponse) }
        return try JSONDecoder().decode(T.self, from: a.body)
    }

    @discardableResult func checkPixel() async -> Bool {
        do {
            status = try await ask("/v1/status")
            if let mode = status?.backlog { if mode != defaults.string(forKey: "backlog") { log("older photos: \(mode)") }; defaults.set(mode, forKey: "backlog"); defaults.set(status?.split ?? 0, forKey: "split") }
            if let warning = status?.warning { log("the Pixel warns: \(warning)"); notify(warning, "Check the Pixel", warning) }
            return contact()
        }
        catch URLError.userAuthenticationRequired {
            problem = Self.refused(family); log("the Pixel refused this pairing"); reachable = false; status = nil; return false
        } catch { log("the Pixel did not answer: \(error.localizedDescription)") }
        reachable = false; status = nil
        let last = defaults.object(forKey: "lastContact") as? Date ?? .now
        if waiting > 0, last < .now.addingTimeInterval(-24 * 3600) { notify("unreachable", "The Pixel cannot be reached", "\(waiting) items are waiting. Check that it is on, on Wi-Fi, and that Photo Bridge is running.") }
        return false
    }
    private func contact() -> Bool { reachable = true; defaults.set(Date.now, forKey: "lastContact"); return true }

    private struct Remote: Decodable { var id: String, state: String }
    private struct Detail: Decodable { var state: String, missing: [Int] }

    /// Compares the ledger with the Pixel. This also rebuilds a lost ledger: nothing the Pixel had is sent again.
    private func reconcile() async {
        guard let list: [Remote] = try? await ask("/v1/items") else { return }
        let states = Dictionary(list.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
        for row in ledger.rows(.found) where !row.isEdit && Self.arrived.contains(states[digest(row.key)] ?? "") { try? ledger.received(row.key) }
        for row in ledger.rows(.staged, .sending) {
            let item = staged(row.wire), here = item.map { Set(chunksLeft($0)) } ?? []
            switch states[row.wire] {
            case "received", "cleared", "missing":
                try? ledger.received(row.key)
                try? FileManager.default.removeItem(at: folder.appending(path: row.wire))
                await cancel(row.wire)
            case "publishing": break
            case "receiving":
                guard let detail: Detail = try? await ask("/v1/items/\(row.wire)"), detail.state == "receiving" else { break }
                for n in here where !detail.missing.contains(n) { try? FileManager.default.removeItem(at: folder.appending(path: "\(row.wire)/\(n)")) }
                if !detail.missing.isEmpty, !Set(detail.missing).isSubset(of: here) { await prepareAgain(row) }
            default: if item == nil || here.count < item!.chunkHashes.count { await prepareAgain(row) }
            }
        }
        for row in ledger.rows(.received) where states[row.wire.isEmpty ? digest(row.key) : row.wire] == "cleared" { try? ledger.set(row.key, .cleared) }
        refresh()
    }
    private func prepareAgain(_ row: Row) async {
        log("\(row.name) will be prepared again")
        try? FileManager.default.removeItem(at: folder.appending(path: row.wire))
        await cancel(row.wire)
        try? ledger.set(row.key, .found)
    }

    /// How this phone is doing, for the owner's overview.
    private func tell() async {
        guard family, reachable != false else { return }
        let o: [String: Any] = ["waiting": waiting + older, "failed": failed.count, "problem": problem ?? ""]
        _ = try? await call("POST", "/v1/health", try! JSONSerialization.data(withJSONObject: o))
    }

    // MARK: The family, on the owner's iPhone

    struct Relative: Decodable, Identifiable { var id: String, name: String, person: String, joined: Bool, seen: Double, waiting: Int, failed: Int, problem: String, arrived: Int }
    private struct Relatives: Decodable { var devices: [Relative], people: [String]? }
    /// Whose photos there are. Only the Pixel knows the names: this code is also built in public.
    @Published private(set) var people: [String] = []
    private struct Invitation: Decodable { var invite: String, page: String? }

    func relatives() async -> [Relative]? {
        guard let a = try? await call("POST", "/v1/devices", Data("{}".utf8)), a.code == 200 else { return nil }
        guard let r = try? JSONDecoder().decode(Relatives.self, from: a.body) else { return nil }
        people = r.people ?? []
        return r.devices
    }
    /// A link that works once and runs out after a day. What it holds stands after the #, which a browser never sends anywhere.
    func invite(_ name: String, _ person: String) async -> URL? {
        guard let pairing, let body = try? JSONSerialization.data(withJSONObject: ["name": name, "person": person, "minutes": 1440] as [String: Any]),
              let a = try? await call("POST", "/v1/invite", body), a.code == 200, let i = try? JSONDecoder().decode(Invitation.self, from: a.body), let page = i.page else { return nil }
        var q = URLComponents(); q.queryItems = [.init(name: "u", value: pairing.relay.absoluteString), .init(name: "r", value: pairing.relayKey), .init(name: "k", value: i.invite)]
        return URL(string: page + "#" + (q.percentEncodedQuery ?? ""))
    }
    func removeRelative(_ id: String) async { _ = try? await call("POST", "/v1/remove", try! JSONSerialization.data(withJSONObject: ["id": id])) }

    private func sendLog() async {
        guard reachable == true, let text = try? Data(contentsOf: logFile) else { return }
        _ = try? await call("POST", "/v1/log", Data(text.suffix(200_000)))
    }

    // MARK: Files

    private func contents(_ url: URL) -> [URL] { (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [] }
    private func staged(_ id: String) -> Staged? { id.isEmpty ? nil : try? JSONDecoder().decode(Staged.self, from: Data(contentsOf: folder.appending(path: "\(id)/item.json"))) }
    private func stagedFiles() -> [Staged] { contents(folder).filter { !$0.lastPathComponent.hasPrefix("making-") }.compactMap { staged($0.lastPathComponent) } }
    private func chunksLeft(_ item: Staged) -> [Int] { item.chunkHashes.indices.filter { FileManager.default.fileExists(atPath: folder.appending(path: "\(item.id)/\($0)").path) } }
    private func freeSpace() -> Int { Int((try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0) }

    // MARK: Telling the user

    private func refresh() {
        waiting = ledger.count(.found, .staged, .sending, backlog: false)
        let olderListed = ledger.count(.found, .staged, .sending, backlog: true)
        if older < olderListed { older = olderListed }
        failed = ledger.rows(.failed)
        lastReceived = ledger.lastReceived
        // Set ahead of time, so it appears even if iOS never runs the app again.
        let center = UNUserNotificationCenter.current()
        if waiting + olderListed == 0 || family { center.removePendingNotificationRequests(withIdentifiers: ["stalled"]); defaults.removeObject(forKey: "waitingSince") }
        else {
            let due = max(lastReceived ?? .distantPast, waitingSince).addingTimeInterval(3 * 24 * 3600)
            guard due > .now else { return } // already shown
            let content = UNMutableNotificationContent()
            content.title = "Nothing has been backed up for 3 days"
            content.body = "Items are waiting. Open Photo Bridge to see why."
            center.add(UNNotificationRequest(identifier: "stalled", content: content, trigger: UNTimeIntervalNotificationTrigger(timeInterval: due.timeIntervalSinceNow, repeats: false)))
        }
    }
    /// When the current wait began, so a quiet week without new photos does not count.
    private var waitingSince: Date {
        if let since = defaults.object(forKey: "waitingSince") as? Date { return since }
        defaults.set(Date.now, forKey: "waitingSince"); return .now
    }

    /// At most one alert of each kind a day.
    private func notify(_ kind: String, _ title: String, _ body: String) {
        if family { return } // the owner sees it in the overview
        if let last = defaults.object(forKey: "alert-\(kind)") as? Date, last > .now.addingTimeInterval(-24 * 3600) { return }
        defaults.set(Date.now, forKey: "alert-\(kind)")
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: kind, content: content, trigger: nil))
    }

    func schedule() {
        let r = BGProcessingTaskRequest(identifier: Self.task)
        r.requiresExternalPower = true; r.requiresNetworkConnectivity = true
        r.earliestBeginDate = .now.addingTimeInterval(3600)
        try? BGTaskScheduler.shared.submit(r)
    }

    func log(_ text: String) {
        let app = UIApplication.shared
        let state = app.applicationState == .background ? (app.isProtectedDataAvailable ? "background" : "locked") : "open"
        let line = Data("\(Date.now.formatted(.iso8601)) [\(state)] \(text)\n".utf8)
        if let size = try? logFile.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 1_000_000, let old = try? Data(contentsOf: logFile) { try? Data(old.suffix(300_000)).write(to: logFile) }
        if let handle = try? FileHandle(forWritingTo: logFile) { _ = try? handle.seekToEnd(); try? handle.write(contentsOf: line); try? handle.close() }
        else { try? line.write(to: logFile, options: .completeFileProtectionUntilFirstUserAuthentication) }
    }
    func readLog() -> String { ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "").split(separator: "\n").suffix(300).reversed().joined(separator: "\n") }
}

// The delegate queue of both sessions is the main queue.
extension Engine: URLSessionDataDelegate {
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated { bodies[ObjectIdentifier(dataTask), default: Data()].append(data) }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let key = task.taskDescription else { return }
        let response = task.response, id = ObjectIdentifier(task)
        MainActor.assumeIsolated {
            let body = bodies.removeValue(forKey: id)
            finished(key, error == nil ? pairing?.answer(response, body) ?? Answer(code: 0, body: Data()) : Answer(code: 0, body: Data()), error: error)
        }
    }
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let name = session.configuration.identifier ?? ""
        MainActor.assumeIsolated { backgroundCompletion.removeValue(forKey: name)?() }
    }
}

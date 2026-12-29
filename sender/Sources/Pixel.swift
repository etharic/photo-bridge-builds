import CryptoKit
import Foundation

struct Answer { var code: Int, body: Data, http = 0 }
struct PixelStatus: Decodable { var accepting: Bool, reason: String?, free: Int, battery: Int, celsius: Double, warning: String?
    /// Older photos: off, trial or on; `split` (ms) is when the owner's earlier backups ended.
    var backlog: String?, split: Double?, batchHold: String?, missing: Int?
}

/// What the pairing code holds: where the relay is, and the key that only the two phones have.
struct Pairing: Codable, Equatable {
    var relay: URL, relayKey: String, secret: Data
    /// Set on the phones of the family: the name the owner gave this one. The owner's own iPhone has none.
    var name: String?
    var family: Bool { name != nil }

    /// `host` is "pair" for the owner's code on the Pixel and "join" for a one-time invitation, whose key can do nothing but join.
    init?(_ url: URL, host: String = "pair") {
        let q = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        guard url.scheme == "photobridge", url.host() == host, let u = q["u"], let relay = URL(string: u), relay.host() != nil, let r = q["r"], !r.isEmpty, let k = q["k"], k.count == 64 else { return nil }
        let bytes = stride(from: 0, to: 64, by: 2).compactMap { UInt8(k.dropFirst($0).prefix(2), radix: 16) }
        guard bytes.count == 32 else { return nil }
        self.relay = relay; relayKey = r; secret = Data(bytes)
    }

    /// One call to the Pixel. The relay sees only its size; `length` is the size of the body before sealing.
    func request(_ method: String, _ path: String, headers: [String: String] = [:], length: Int = 0) -> URLRequest {
        var r = URLRequest(url: relay.appending(path: "send"))
        r.httpMethod = "POST"
        r.setValue("Bearer \(relayKey)", forHTTPHeaderField: "Authorization")
        let call = try! JSONSerialization.data(withJSONObject: ["m": method, "p": path, "h": headers, "n": length] as [String: Any])
        r.setValue(Seal.close(call, secret).base64EncodedString(), forHTTPHeaderField: "X-Call")
        return r
    }

    /// Code 0: the Pixel did not answer. 401: this pairing is no longer valid.
    func answer(_ response: URLResponse?, _ body: Data?) -> Answer {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || (code == 200 && body == Data("refused".utf8)) { return Answer(code: 401, body: Data()) }
        guard code == 200, let body, let sealed = Data(base64Encoded: body), let plain = Seal.open(sealed, secret),
              let a = try? JSONSerialization.jsonObject(with: plain) as? [String: Any], let inner = a["code"] as? Int, let text = a["body"] as? String else { return Answer(code: 0, body: Data(), http: code) }
        return Answer(code: inner, body: Data(text.utf8))
    }
}

/// AES-256-GCM: nonce (12) + content + tag (16). Bodies are sealed in 1 MiB segments so a chunk never has to fit in memory.
enum Seal {
    static let segment = 1 << 20
    static func close(_ plain: Data, _ key: Data) -> Data { try! AES.GCM.seal(plain, using: SymmetricKey(data: key)).combined! }
    static func open(_ sealed: Data, _ key: Data) -> Data? { try? AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: SymmetricKey(data: key)) }
}

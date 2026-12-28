import Foundation
import SQLite3

/// One file to send. `key` is asset|role; an edited photo has rows for the original and for the edit.
struct Row {
    enum State: String { case found, staged, sending, received, cleared, failed }
    var key: String, asset: String, role: String, group: String, name: String
    var created: Date, modified: Date, size: Int
    var backlog = false
    var state = State.found, sha = "", wire = "", reason = "", retries = 0
    var isEdit: Bool { role.hasPrefix("edited") }
}

/// The Sender's permanent list of everything it has seen, in SQLite.
@MainActor final class Ledger {
    private var db: OpaquePointer?
    private static let columns = "key, asset, role, grp, name, created, modified, size, state, sha, wire, reason, retries, backlog"

    init(_ file: URL) throws {
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION, nil) == SQLITE_OK else { throw problem() }
        try run("PRAGMA journal_mode=WAL")
        try run("""
            CREATE TABLE IF NOT EXISTS items(key TEXT PRIMARY KEY, asset TEXT NOT NULL, role TEXT NOT NULL, grp TEXT NOT NULL, name TEXT NOT NULL,
            created REAL NOT NULL, modified REAL NOT NULL, size INTEGER NOT NULL, state TEXT NOT NULL, sha TEXT NOT NULL, wire TEXT NOT NULL,
            reason TEXT NOT NULL, retries INTEGER NOT NULL, stale INTEGER NOT NULL DEFAULT 0, received REAL)
            """)
        try? run("ALTER TABLE items ADD COLUMN backlog INTEGER NOT NULL DEFAULT 0") // fails harmlessly once it is there
        try run("CREATE INDEX IF NOT EXISTS by_state ON items(state, created)")
        try run("CREATE INDEX IF NOT EXISTS by_asset ON items(asset)")
        try run("CREATE TABLE IF NOT EXISTS meta(name TEXT PRIMARY KEY, value BLOB)")
    }
    deinit { sqlite3_close_v2(db) }

    /// Adds what is new. A changed edit is looked at again; everything else already listed is left alone.
    func add(_ rows: [Row]) throws -> Int {
        var added = 0
        try transaction {
            for r in rows {
                try run("INSERT OR IGNORE INTO items(\(Self.columns)) VALUES(?,?,?,?,?,?,?,?,'found','','','',0,?)",
                        r.key, r.asset, r.role, r.group, r.name, r.created.timeIntervalSince1970, r.modified.timeIntervalSince1970, r.size, r.backlog ? 1 : 0)
                if sqlite3_changes(db) > 0 { added += 1; continue }
                guard r.isEdit else { continue }
                let time = r.modified.timeIntervalSince1970
                try run("UPDATE items SET state='found', modified=?, size=?, retries=0, reason='' WHERE key=? AND modified<? AND state IN ('found','received','cleared','failed')", time, r.size, r.key, time)
                try run("UPDATE items SET stale=1, modified=?, size=? WHERE key=? AND modified<? AND state IN ('staged','sending')", time, r.size, r.key, time)
            }
        }
        return added
    }

    func rows(_ states: Row.State..., limit: Int = -1) -> [Row] {
        let marks = states.map { _ in "?" }.joined(separator: ",")
        return (try? select("SELECT \(Self.columns) FROM items WHERE state IN (\(marks)) ORDER BY created, key LIMIT \(limit)", states.map(\.rawValue))) ?? []
    }
    /// What to prepare next. New photos oldest first; older ones newest first, as those are the likeliest to have no copy.
    func next(backlog: Bool) -> [Row] {
        (try? select("SELECT \(Self.columns) FROM items WHERE state='found' AND backlog=? ORDER BY created \(backlog ? "DESC" : "ASC"), key LIMIT 300", [backlog ? 1 : 0])) ?? []
    }
    func row(wire: String) -> Row? { (try? select("SELECT \(Self.columns) FROM items WHERE wire=? AND wire<>''", [wire]))?.first }
    func knows(asset: String) -> Bool { ((try? select("SELECT \(Self.columns) FROM items WHERE asset=? LIMIT 1", [asset])) ?? []).isEmpty == false }
    func count(_ states: Row.State..., backlog: Bool) -> Int { states.reduce(0) { $0 + Int(number("SELECT count(*) FROM items WHERE state='\($1.rawValue)' AND backlog=\(backlog ? 1 : 0)") ?? 0) } }
    var lastReceived: Date? { number("SELECT max(received) FROM items").map { Date(timeIntervalSince1970: $0) } }

    func set(_ key: String, _ state: Row.State, reason: String = "") throws { try run("UPDATE items SET state=?, reason=? WHERE key=?", state.rawValue, reason, key) }
    func staged(_ key: String, sha: String, wire: String, size: Int) throws { try run("UPDATE items SET state='staged', sha=?, wire=?, size=?, reason='' WHERE key=?", sha, wire, size, key) }
    func received(_ key: String) throws {
        try run("UPDATE items SET state=CASE stale WHEN 1 THEN 'found' ELSE 'received' END, stale=0, reason='', retries=0, received=? WHERE key=?", Date.now.timeIntervalSince1970, key)
    }
    /// Counts one real failure and returns how many there have been.
    func failure(_ key: String, reason: String) throws -> Int {
        try run("UPDATE items SET retries=retries+1, reason=? WHERE key=?", reason, key)
        return try select("SELECT \(Self.columns) FROM items WHERE key=?", [key]).first?.retries ?? 0
    }
    func retry(_ key: String) throws { try run("UPDATE items SET state='found', retries=0, reason='' WHERE key=? AND state='failed'", key) }
    func forget(_ key: String) throws { try run("DELETE FROM items WHERE key=?", key) }

    subscript(meta name: String) -> Data? {
        get {
            var s: OpaquePointer?
            defer { sqlite3_finalize(s) }
            guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE name=?", -1, &s, nil) == SQLITE_OK else { return nil }
            bind(s, [name])
            guard sqlite3_step(s) == SQLITE_ROW, let bytes = sqlite3_column_blob(s, 0) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(s, 0)))
        }
        set { if let newValue { try? run("INSERT OR REPLACE INTO meta VALUES(?,?)", name, newValue) } else { try? run("DELETE FROM meta WHERE name=?", name) } }
    }

    func transaction(_ work: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do { try work(); try run("COMMIT") } catch { try? run("ROLLBACK"); throw error }
    }

    // MARK: SQLite

    private func problem() -> NSError { NSError(domain: "Ledger", code: Int(sqlite3_errcode(db)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))]) }
    private func run(_ sql: String, _ values: Any...) throws {
        var s: OpaquePointer?
        defer { sqlite3_finalize(s) }
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else { throw problem() }
        bind(s, values)
        let result = sqlite3_step(s)
        guard result == SQLITE_DONE || result == SQLITE_ROW else { throw problem() }
    }
    private func number(_ sql: String) -> Double? {
        var s: OpaquePointer?
        defer { sqlite3_finalize(s) }
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, sqlite3_step(s) == SQLITE_ROW, sqlite3_column_type(s, 0) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(s, 0)
    }
    private func select(_ sql: String, _ values: [Any]) throws -> [Row] {
        var s: OpaquePointer?
        defer { sqlite3_finalize(s) }
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else { throw problem() }
        bind(s, values)
        func text(_ i: Int32) -> String { sqlite3_column_text(s, i).map { String(cString: $0) } ?? "" }
        func date(_ i: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(s, i)) }
        var rows: [Row] = []
        while sqlite3_step(s) == SQLITE_ROW {
            rows.append(Row(key: text(0), asset: text(1), role: text(2), group: text(3), name: text(4), created: date(5), modified: date(6), size: Int(sqlite3_column_int64(s, 7)), backlog: sqlite3_column_int64(s, 13) == 1,
                            state: .init(rawValue: text(8)) ?? .failed, sha: text(9), wire: text(10), reason: text(11), retries: Int(sqlite3_column_int64(s, 12))))
        }
        return rows
    }
    private func bind(_ s: OpaquePointer?, _ values: [Any]) {
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, value) in values.enumerated() {
            let n = Int32(i + 1)
            switch value {
            case let v as String: sqlite3_bind_text(s, n, v, -1, copy)
            case let v as Int: sqlite3_bind_int64(s, n, Int64(v))
            case let v as Double: sqlite3_bind_double(s, n, v)
            case let v as Data: _ = v.withUnsafeBytes { sqlite3_bind_blob(s, n, $0.baseAddress, Int32($0.count), copy) }
            default: preconditionFailure("unsupported value")
            }
        }
    }
}

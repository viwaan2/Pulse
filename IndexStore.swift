import Foundation
import SQLite3

struct Listing: Codable, Equatable {
    struct Child: Codable, Equatable {
        let name: String
        let kind: Kind
    }
    let stamp: String
    let children: [Child]
}

// Owned exclusively by the index queue. A row describes the direct children
// of one directory. The cache can be discarded without losing user data.
final class IndexStore {
    static let location = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Pulse", isDirectory: true).appendingPathComponent("index-v1.sqlite")
    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private struct Failure: Error { let code: Int32 }

    init(at file: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        do { try connect(file) }
        catch let error as Failure where [SQLITE_CORRUPT, SQLITE_NOTADB].contains(error.code) {
            sqlite3_close(db)
            db = nil
            // Recover only our own damaged cache, never a busy or locked DB.
            try fm.removeItem(at: file)
            try connect(file)
        }
    }

    private func connect(_ file: URL) throws {
        // macOS aliases /var to /private/var. Resolve the parent only, keeping
        // SQLite's no-follow protection for the database file itself.
        guard let parent = realpath(file.deletingLastPathComponent().path, nil) else { throw Failure(code: SQLITE_CANTOPEN) }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + file.lastPathComponent
        try check(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil))
        sqlite3_busy_timeout(db, 1000)
        try exec("CREATE TABLE IF NOT EXISTS directories(path TEXT PRIMARY KEY, listing BLOB NOT NULL)")
        try statement("PRAGMA quick_check(1)") { stmt in
            try check(sqlite3_step(stmt), expecting: SQLITE_ROW)
            guard String(cString: sqlite3_column_text(stmt, 0)) == "ok" else { throw Failure(code: SQLITE_CORRUPT) }
        }
    }

    deinit { sqlite3_close(db) }

    private func check(_ rc: Int32, expecting: Int32 = SQLITE_OK) throws {
        if rc != expecting { throw Failure(code: rc) }
    }

    private func exec(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func statement(_ sql: String, run: (OpaquePointer) throws -> Void) throws {
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &stmt, nil))
        guard let stmt else { throw Failure(code: SQLITE_ERROR) }
        defer { sqlite3_finalize(stmt) }
        try run(stmt)
    }

    func load() throws -> [String: Listing] {
        var result = [String: Listing]()
        let decoder = JSONDecoder()
        try statement("SELECT path, listing FROM directories") { stmt in
            while true {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { break }
                try check(status, expecting: SQLITE_ROW)
                guard let path = sqlite3_column_text(stmt, 0), let bytes = sqlite3_column_blob(stmt, 1) else { continue }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 1)))
                if let listing = try? decoder.decode(Listing.self, from: data),
                   listing.children.allSatisfy({ !$0.name.isEmpty && !$0.name.hasPrefix(".") &&
                       !$0.name.contains("/") && !$0.name.utf8.contains(0) }) {
                    result[String(cString: path)] = listing
                }
            }
        }
        return result
    }

    func save(changed: [String: Listing], removed: Set<String>) throws {
        guard !changed.isEmpty || !removed.isEmpty else { return }
        try exec("BEGIN IMMEDIATE")
        do {
            try statement("DELETE FROM directories WHERE path = ?") { stmt in
                for path in removed {
                    sqlite3_reset(stmt)
                    try check(sqlite3_bind_text(stmt, 1, path, -1, transient))
                    try check(sqlite3_step(stmt), expecting: SQLITE_DONE)
                }
            }
            let encoder = JSONEncoder()
            try statement("INSERT OR REPLACE INTO directories VALUES (?,?)") { stmt in
                for (path, listing) in changed {
                    sqlite3_reset(stmt)
                    try check(sqlite3_bind_text(stmt, 1, path, -1, transient))
                    let data = try encoder.encode(listing)
                    try data.withUnsafeBytes { try check(sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32(data.count), transient)) }
                    try check(sqlite3_step(stmt), expecting: SQLITE_DONE)
                }
            }
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}

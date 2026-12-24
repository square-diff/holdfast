import Foundation
import SQLite3

/// A folder or drive Holdfast keeps track of.
public struct Place: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var name: String
    public var path: String
    public var bookmark: Data
    var drive: Drive { Drive(volume: volume, key: driveKey, provable: driveProvable) }
    var volume: String
    var driveKey: String
    var driveProvable: Bool
    public var keepsRecoveryData: Bool
    public var lastScanned: Date?
    public var lastVerified: Date?
}

struct FileRow: Sendable {
    var id: Int64
    var place: Int64
    var path: String
    var size: Int64
    var modified: Int64
    var changed: Int64
    var inode: UInt64
    var hash: Data
    var verifiedAt: Date
    var damaged: Bool
    var managed: Bool

    /// Nothing wrote to the file as far as the file system knows, so different contents mean damage.
    /// Installers give new files fixed old dates; those are new files, with a new inode and change time.
    /// FAT disks tell neither, so there a different size counts as an edit.
    func isUnedited(_ stamp: FileStamp, onFAT: Bool) -> Bool {
        modified == stamp.modified && (onFAT ? size == stamp.size : inode == stamp.inode || changed == stamp.changed)
    }
}

enum Value {
    case int(Int64), text(String), blob(Data), real(Double), null
    static func date(_ d: Date?) -> Value { d.map { .real($0.timeIntervalSince1970) } ?? .null }
    static func bool(_ b: Bool) -> Value { .int(b ? 1 : 0) }
}

struct Row {
    let statement: OpaquePointer
    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(statement, i) }
    func bool(_ i: Int32) -> Bool { int(i) != 0 }
    func text(_ i: Int32) -> String { sqlite3_column_text(statement, i).map { String(cString: $0) } ?? "" }
    func blob(_ i: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, i) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, i)))
    }
    func date(_ i: Int32) -> Date? {
        sqlite3_column_type(statement, i) == SQLITE_NULL ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(statement, i))
    }
}

/// The SQLite store. Every call takes the lock, so any thread may use it.
final class Catalog: @unchecked Sendable {
    private var db: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private let lock = NSRecursiveLock()
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let version: Int64 = 1

    init(at url: URL) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK else { throw failure() }
        sqlite3_busy_timeout(db, 5000)
        chmod(url.path, 0o600)
        try script("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
        let found = try query("PRAGMA user_version") { $0.int(0) }[0]
        guard found <= Self.version else {
            throw HoldfastError.catalog("This catalog was made by a newer version of Holdfast.")
        }
        try script("""
            BEGIN;
            CREATE TABLE IF NOT EXISTS places(
              id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, path TEXT NOT NULL, bookmark BLOB NOT NULL,
              volume TEXT NOT NULL, drive TEXT NOT NULL, provable INTEGER NOT NULL,
              recovery INTEGER NOT NULL DEFAULT 0, scanned REAL, verified REAL);
            CREATE TABLE IF NOT EXISTS files(
              id INTEGER PRIMARY KEY, place INTEGER NOT NULL REFERENCES places(id) ON DELETE CASCADE,
              path TEXT NOT NULL, size INTEGER NOT NULL, modified INTEGER NOT NULL, changed INTEGER NOT NULL,
              inode INTEGER NOT NULL, hash BLOB NOT NULL, verified REAL NOT NULL,
              damaged INTEGER NOT NULL DEFAULT 0, managed INTEGER NOT NULL DEFAULT 0, seen INTEGER NOT NULL DEFAULT 0,
              UNIQUE(place, path));
            CREATE INDEX IF NOT EXISTS files_hash ON files(hash);
            CREATE INDEX IF NOT EXISTS files_inode ON files(place, inode);
            CREATE TABLE IF NOT EXISTS problems(
              place INTEGER NOT NULL REFERENCES places(id) ON DELETE CASCADE, path TEXT NOT NULL, reason TEXT NOT NULL);
            PRAGMA user_version=\(Self.version);
            COMMIT;
            """)
    }

    deinit {
        statements.values.forEach { sqlite3_finalize($0) }
        sqlite3_close_v2(db)
    }

    private func failure() -> HoldfastError {
        .catalog(db.map { String(cString: sqlite3_errmsg($0)) } ?? "The catalog could not be opened.")
    }

    func script(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    @discardableResult
    func query<T>(_ sql: String, _ values: [Value] = [], _ read: (Row) throws -> T) throws -> [T] {
        lock.lock(); defer { lock.unlock() }
        // Taken out of the cache while running, so a nested query with the same text cannot reset it.
        var cached = statements.removeValue(forKey: sql)
        if cached == nil, sqlite3_prepare_v2(db, sql, -1, &cached, nil) != SQLITE_OK { throw failure() }
        guard let statement = cached else { throw failure() }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            if let other = statements.updateValue(statement, forKey: sql) { sqlite3_finalize(other) }
        }
        for (i, value) in zip(Int32(1)..., values) {
            let code = switch value {
            case .int(let v): sqlite3_bind_int64(statement, i, v)
            case .real(let v): sqlite3_bind_double(statement, i, v)
            case .text(let v): sqlite3_bind_text(statement, i, v, -1, Self.transient)
            case .blob(let v): v.withUnsafeBytes { sqlite3_bind_blob(statement, i, $0.baseAddress, Int32($0.count), Self.transient) }
            case .null: sqlite3_bind_null(statement, i)
            }
            guard code == SQLITE_OK else { throw failure() }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(try read(Row(statement: statement)))
            case SQLITE_DONE: return rows
            default: throw failure()
            }
        }
    }

    func run(_ sql: String, _ values: [Value] = []) throws { try query(sql, values) { _ in } }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        try script("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try script("COMMIT")
            return result
        } catch {
            try? script("ROLLBACK")
            throw error
        }
    }

    // MARK: Places

    func places() throws -> [Place] {
        try query("""
            SELECT id,name,path,bookmark,volume,drive,provable,recovery,scanned,verified FROM places
            ORDER BY name COLLATE NOCASE, id
            """) {
            Place(id: $0.int(0), name: $0.text(1), path: $0.text(2), bookmark: $0.blob(3), volume: $0.text(4),
                  driveKey: $0.text(5), driveProvable: $0.bool(6), keepsRecoveryData: $0.bool(7),
                  lastScanned: $0.date(8), lastVerified: $0.date(9))
        }
    }

    // MARK: Files

    static let fileColumns = "f.id,f.place,f.path,f.size,f.modified,f.changed,f.inode,f.hash,f.verified,f.damaged,f.managed"

    static func file(_ r: Row) -> FileRow {
        FileRow(id: r.int(0), place: r.int(1), path: r.text(2), size: r.int(3), modified: r.int(4), changed: r.int(5),
                inode: UInt64(bitPattern: r.int(6)), hash: r.blob(7), verifiedAt: r.date(8) ?? .distantPast,
                damaged: r.bool(9), managed: r.bool(10))
    }

    func file(place: Int64, path: String) throws -> FileRow? {
        try query("SELECT \(Self.fileColumns) FROM files f WHERE place=? AND path=?", [.int(place), .text(path)], Self.file).first
    }

    func files(withHash hash: Data) throws -> [FileRow] {
        try query("SELECT \(Self.fileColumns) FROM files f WHERE hash=? AND damaged=0", [.blob(hash)], Self.file)
    }

    /// Records a file whose contents were just read.
    func record(place: Int64, path: String, stamp: FileStamp, hash: Data, managed: Bool, seen: Int64) throws {
        try run("""
            INSERT INTO files(place,path,size,modified,changed,inode,hash,verified,damaged,managed,seen)
            VALUES(?,?,?,?,?,?,?,?,0,?,?)
            ON CONFLICT(place,path) DO UPDATE SET size=excluded.size, modified=excluded.modified,
              changed=excluded.changed, inode=excluded.inode, hash=excluded.hash, verified=excluded.verified,
              damaged=0, managed=excluded.managed, seen=excluded.seen
            """, [.int(place), .text(path), .int(stamp.size), .int(stamp.modified), .int(stamp.changed),
                  .int(Int64(bitPattern: stamp.inode)), .blob(hash), .date(Date()), .bool(managed), .int(seen)])
    }
}

import Foundation
import SQLCipher

public enum SQLCipherError: LocalizedError, Sendable {
    case openFailed(String)
    case queryFailed(String)
    case keyRejected(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg):
            return "无法打开数据库：\(msg)"
        case .queryFailed(let msg):
            return "数据库查询失败：\(msg)"
        case .keyRejected(let path):
            return "数据库密钥校验失败：\(path)"
        }
    }
}

public enum SQLValue: Sendable, Hashable {
    case null
    case integer(Int64)
    case double(Double)
    case text(String)
    case blob(Data)

    public var int64Value: Int64? {
        switch self {
        case .integer(let v): return v
        case .double(let v): return Int64(v)
        case .text(let s): return Int64(s)
        default: return nil
        }
    }

    public var stringValue: String? {
        switch self {
        case .text(let s): return s
        case .integer(let v): return String(v)
        case .blob(let d): return String(data: d, encoding: .utf8)
        default: return nil
        }
    }

    public var dataValue: Data? {
        switch self {
        case .blob(let d): return d
        case .text(let s): return s.data(using: .utf8)
        default: return nil
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Thin, safe SQLCipher 4 wrapper using ONLY `import SQLCipher` (never system `SQLite3`).
public final class SQLCipherConnection: @unchecked Sendable {
    private var db: OpaquePointer?
    public let url: URL

    public init(url: URL, rawKeyPragma: String, readOnly: Bool = true) throws {
        self.url = url
        var handle: OpaquePointer?
        // Open READWRITE on isolated snapshot copy so WAL journals are cleanly visible,
        // then immediately lock writes with `PRAGMA query_only = ON`.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite rc \(rc)"
            if let handle { sqlite3_close(handle) }
            throw SQLCipherError.openFailed(msg)
        }
        self.db = handle

        do {
            try execute("PRAGMA key = \"\(rawKeyPragma)\";")
            try execute("PRAGMA cipher_page_size = 4096;")
            try execute("PRAGMA kdf_iter = 256000;")
            try execute("PRAGMA cipher_hmac_algorithm = HMAC_SHA512;")
            try execute("PRAGMA cipher_kdf_algorithm = PBKDF2_HMAC_SHA512;")
            // Authoritative ground-truth check that the key actually decrypts the DB
            _ = try query("SELECT count(*) FROM sqlite_master;")
            if readOnly {
                try execute("PRAGMA query_only = ON;")
            }
        } catch {
            sqlite3_close(handle)
            self.db = nil
            throw error
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    public func close() {
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
    }

    public static func verifyKey(rawKeyPragma: String, at url: URL) -> Bool {
        guard let conn = try? SQLCipherConnection(url: url, rawKeyPragma: rawKeyPragma, readOnly: true) else {
            return false
        }
        conn.close()
        return true
    }

    public func cipherVersion() throws -> String {
        let rows = try query("PRAGMA cipher_version;")
        return rows.first?.first?.stringValue ?? ""
    }

    public func execute(_ sql: String) throws {
        guard let db else { throw SQLCipherError.queryFailed("连接已关闭") }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errMsg)
            throw SQLCipherError.queryFailed("\(message) [SQL: \(sql)]")
        }
    }

    public func query(_ sql: String, bindings: [SQLValue] = []) throws -> [[SQLValue]] {
        guard let db else { throw SQLCipherError.queryFailed("连接已关闭") }
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw SQLCipherError.queryFailed("\(msg) [SQL: \(sql)]")
        }
        defer { sqlite3_finalize(stmt) }

        for (index, value) in bindings.enumerated() {
            let paramIndex = Int32(index + 1)
            switch value {
            case .null:
                sqlite3_bind_null(stmt, paramIndex)
            case .integer(let v):
                sqlite3_bind_int64(stmt, paramIndex, v)
            case .double(let v):
                sqlite3_bind_double(stmt, paramIndex, v)
            case .text(let s):
                sqlite3_bind_text(stmt, paramIndex, s, -1, sqliteTransient)
            case .blob(let d):
                d.withUnsafeBytes { raw in
                    _ = sqlite3_bind_blob(stmt, paramIndex, raw.baseAddress, Int32(d.count), sqliteTransient)
                }
            }
        }

        let colCount = Int(sqlite3_column_count(stmt))
        var rows: [[SQLValue]] = []
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                var row: [SQLValue] = []
                row.reserveCapacity(colCount)
                for c in 0..<Int32(colCount) {
                    let colType = sqlite3_column_type(stmt, c)
                    switch colType {
                    case SQLITE_INTEGER:
                        row.append(.integer(sqlite3_column_int64(stmt, c)))
                    case SQLITE_FLOAT:
                        row.append(.double(sqlite3_column_double(stmt, c)))
                    case SQLITE_TEXT:
                        if let ptr = sqlite3_column_text(stmt, c) {
                            let len = Int(sqlite3_column_bytes(stmt, c))
                            let data = Data(bytes: ptr, count: len)
                            row.append(.text(String(decoding: data, as: UTF8.self)))
                        } else {
                            row.append(.text(""))
                        }
                    case SQLITE_BLOB:
                        if let ptr = sqlite3_column_blob(stmt, c) {
                            let len = Int(sqlite3_column_bytes(stmt, c))
                            row.append(.blob(Data(bytes: ptr, count: len)))
                        } else {
                            row.append(.blob(Data()))
                        }
                    default:
                        row.append(.null)
                    }
                }
                rows.append(row)
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw SQLCipherError.queryFailed("\(msg) [SQL: \(sql)]")
            }
        }
        return rows
    }

    public func queryDicts(_ sql: String, bindings: [SQLValue] = []) throws -> [[String: SQLValue]] {
        guard let db else { throw SQLCipherError.queryFailed("连接已关闭") }
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw SQLCipherError.queryFailed("\(msg) [SQL: \(sql)]")
        }
        defer { sqlite3_finalize(stmt) }

        for (index, value) in bindings.enumerated() {
            let paramIndex = Int32(index + 1)
            switch value {
            case .null:
                sqlite3_bind_null(stmt, paramIndex)
            case .integer(let v):
                sqlite3_bind_int64(stmt, paramIndex, v)
            case .double(let v):
                sqlite3_bind_double(stmt, paramIndex, v)
            case .text(let s):
                sqlite3_bind_text(stmt, paramIndex, s, -1, sqliteTransient)
            case .blob(let d):
                d.withUnsafeBytes { raw in
                    _ = sqlite3_bind_blob(stmt, paramIndex, raw.baseAddress, Int32(d.count), sqliteTransient)
                }
            }
        }

        let colCount = Int(sqlite3_column_count(stmt))
        let colNames: [String] = (0..<Int32(colCount)).map {
            String(cString: sqlite3_column_name(stmt, $0))
        }
        var rows: [[String: SQLValue]] = []
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                var dict: [String: SQLValue] = [:]
                dict.reserveCapacity(colCount)
                for c in 0..<colCount {
                    let ci = Int32(c)
                    let colType = sqlite3_column_type(stmt, ci)
                    let value: SQLValue
                    switch colType {
                    case SQLITE_INTEGER:
                        value = .integer(sqlite3_column_int64(stmt, ci))
                    case SQLITE_FLOAT:
                        value = .double(sqlite3_column_double(stmt, ci))
                    case SQLITE_TEXT:
                        if let ptr = sqlite3_column_text(stmt, ci) {
                            let len = Int(sqlite3_column_bytes(stmt, ci))
                            value = .text(String(decoding: Data(bytes: ptr, count: len), as: UTF8.self))
                        } else {
                            value = .text("")
                        }
                    case SQLITE_BLOB:
                        if let ptr = sqlite3_column_blob(stmt, ci) {
                            let len = Int(sqlite3_column_bytes(stmt, ci))
                            value = .blob(Data(bytes: ptr, count: len))
                        } else {
                            value = .blob(Data())
                        }
                    default:
                        value = .null
                    }
                    dict[colNames[c]] = value
                }
                rows.append(dict)
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw SQLCipherError.queryFailed("\(msg) [SQL: \(sql)]")
            }
        }
        return rows
    }

    public func tableNames() throws -> [String] {
        let rows = try query("SELECT name FROM sqlite_master WHERE type='table';")
        return rows.compactMap { $0.first?.stringValue }
    }

    public func columnNames(of table: String) throws -> Set<String> {
        let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
        let rows = try query("PRAGMA table_info(\"\(escaped)\");")
        return Set(rows.compactMap { row in
            row.count >= 2 ? row[1].stringValue : nil
        })
    }
}

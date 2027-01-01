import Foundation
import Darwin
import CPlatform

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class ReaderLease {
    let db: OpaquePointer
    var depth = 1
    init(_ db: OpaquePointer) { self.db = db }
}

public final class Database: @unchecked Sendable {
    private var writer: OpaquePointer?
    private var readers: [OpaquePointer] = []
    private var readerBusy: [Bool] = []
    private let writeLock = NSRecursiveLock()
    private let readerPoolLock = NSLock()
    private let readerSemaphore = DispatchSemaphore(value: 2)
    public let url: URL

    private var writerThreadKey: String {
        "wenmi.db.writer.\(UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque()))"
    }
    private var readerThreadKey: String {
        "wenmi.db.reader.\(UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque()))"
    }

    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            var writerConn: OpaquePointer?
            guard sqlite3_open_v2(url.path, &writerConn, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let w = writerConn else {
                if let writerConn { sqlite3_close(writerConn) }
                throw WMError.message("无法打开索引数据库")
            }
            self.writer = w
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            sqlite3_busy_timeout(w, 30000)
            try registerSearchOrdering(on: w)
            try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA cache_size=-16384; PRAGMA wal_autocheckpoint=1000;", on: w)
            try exec("""
            CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS roots(id INTEGER PRIMARY KEY, path TEXT UNIQUE NOT NULL, status TEXT NOT NULL DEFAULT 'online', message TEXT NOT NULL DEFAULT '', event_id TEXT DEFAULT '0', dirty INTEGER DEFAULT 1);
            CREATE TABLE IF NOT EXISTS files(id INTEGER PRIMARY KEY, root_id INTEGER NOT NULL REFERENCES roots(id) ON DELETE CASCADE, path TEXT UNIQUE NOT NULL, ext TEXT NOT NULL, stamp TEXT NOT NULL, indexed_stamp TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'queued', warning TEXT NOT NULL DEFAULT '', size INTEGER NOT NULL, modified REAL NOT NULL, indexed_at REAL NOT NULL DEFAULT 0, parser TEXT NOT NULL DEFAULT '', attempts INTEGER DEFAULT 0);
            CREATE INDEX IF NOT EXISTS files_queue ON files(status, id);
            CREATE TABLE IF NOT EXISTS chunks(id INTEGER PRIMARY KEY, file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE, ordinal INTEGER NOT NULL, payload BLOB NOT NULL);
            CREATE INDEX IF NOT EXISTS chunks_file ON chunks(file_id,ordinal);
            CREATE INDEX IF NOT EXISTS chunks_id_file ON chunks(id,file_id);
            CREATE TABLE IF NOT EXISTS chunk_vectors(file_id INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE, indexed_at REAL NOT NULL, model_ver INTEGER NOT NULL DEFAULT 1, scale REAL NOT NULL, vec_bin BLOB NOT NULL, vec_int8 BLOB NOT NULL);
            CREATE VIRTUAL TABLE IF NOT EXISTS search USING fts5(tokens, content='', tokenize='unicode61', detail=full);
            """, on: w)
            try transaction(on: w) {
                let columns = Set(try run("PRAGMA table_info(files)", on: w).compactMap { $0["name"] as? String })
                if !columns.contains("excluded") { try exec("ALTER TABLE files ADD COLUMN excluded INTEGER NOT NULL DEFAULT 0", on: w) }
                if !columns.contains("body_state") { try exec("ALTER TABLE files ADD COLUMN body_state TEXT NOT NULL DEFAULT 'unknown'", on: w) }
                if !columns.contains("body_bytes") { try exec("ALTER TABLE files ADD COLUMN body_bytes INTEGER NOT NULL DEFAULT 0", on: w) }
                if !columns.contains("timings") { try exec("ALTER TABLE files ADD COLUMN timings TEXT NOT NULL DEFAULT '{}'", on: w) }
                if !columns.contains("reparse_requested") { try exec("ALTER TABLE files ADD COLUMN reparse_requested INTEGER NOT NULL DEFAULT 0", on: w) }
            }
            try exec("CREATE INDEX IF NOT EXISTS files_root_queue ON files(excluded,status,root_id,size,id)", on: w)
            try exec("CREATE INDEX IF NOT EXISTS files_coverage ON files(root_id,excluded,status,body_state,indexed_stamp)", on: w)
            try upgradeStatusesIfNeeded()
            try repairLegacyDeviceQueue(on: w)

            for _ in 0..<2 {
                var readerConn: OpaquePointer?
                guard sqlite3_open_v2(url.path, &readerConn, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let rc = readerConn else {
                    if let readerConn { sqlite3_close(readerConn) }
                    throw WMError.message("无法打开只读索引连接")
                }
                readers.append(rc)
                readerBusy.append(false)
                sqlite3_busy_timeout(rc, 10000)
                try registerSearchOrdering(on: rc)
                try exec("PRAGMA query_only=ON; PRAGMA cache_size=-32768; PRAGMA mmap_size=268435456;", on: rc)
            }
        } catch {
            closeConnections()
            throw error
        }
    }

    deinit { closeConnections() }

    private func closeConnections() {
        for r in readers { sqlite3_close(r) }
        readers.removeAll()
        readerBusy.removeAll()
        if let w = writer {
            sqlite3_close(w)
            writer = nil
        }
    }

    private func upgradeStatusesIfNeeded() throws {
        try writeSynchronized {
            guard let w = writer else { return }
            try transaction(on: w) {
                guard self.setting("statusUpgrade", on: w) != "1.2.4" else { return }
                try self.run("""
                UPDATE files
                SET status = 'ready'
                WHERE status = 'partial'
                  AND body_state = 'body'
                  AND body_bytes > 0
                  AND (parser LIKE 'Calamine%' OR parser LIKE '系统 Word%' OR parser LIKE 'LibreOffice%')
                  AND warning NOT LIKE '%个公式缺少缓存结果%'
                  AND warning NOT LIKE '%没有可提取文字%'
                  AND warning NOT LIKE '%扫描页%'
                  AND warning NOT LIKE '%未提取到正文%'
                  AND warning NOT LIKE '%达到%预算%'
                  AND warning NOT LIKE '%解析失败%'
                  AND warning NOT LIKE '%文件尚未下载%'
                  AND warning NOT LIKE '%文件未下载%'
                """, on: w)
                try self.setSetting("statusUpgrade", "1.2.4", on: w)
            }
        }
    }

    // An already paused 1.2.3/1.2.4 library should regain its cached results on
    // first open. Read file metadata only, without listing folders or running a parser.
    private func repairLegacyDeviceQueue(on db: OpaquePointer) throws {
        let settingKey = "legacyDeviceQueueRepair"
        guard setting(settingKey, on: db) != "1" else { return }
        try transaction(on: db) {
            guard setting(settingKey, on: db) != "1" else { return }
            let candidates = try run("""
                SELECT files.* FROM files JOIN roots ON roots.id=files.root_id
                WHERE roots.status='online' AND files.excluded=0 AND files.status='queued'
                  AND files.reparse_requested=0 AND files.warning='' AND files.indexed_stamp!=''
                  AND files.stamp GLOB '[0-9]*' AND files.stamp!=files.indexed_stamp
                  AND substr(files.stamp,instr(files.stamp,':'))=substr(files.indexed_stamp,instr(files.indexed_stamp,':'))
                """, on: db)
            if !candidates.isEmpty {
                let roots = try run("SELECT id,path FROM roots WHERE status='online'", on: db)
                let localRoots = Set(roots.compactMap { root -> Int64? in
                    guard let path = root["path"] as? String, !path.hasPrefix("/Volumes/"),
                          let stamp = try? FileStamp.read(path), stamp.directory,
                          stamp.onStartupDataVolume, !stamp.dataless else { return nil }
                    return root["id"] as? Int64
                })
                for row in candidates {
                    let old = file(row)
                    guard localRoots.contains(old.rootID), let stamp = try? FileStamp.read(old.path) else { continue }
                    _ = try adoptLegacyStamp(old, stamp: stamp, on: db)
                }
            }
            try setSetting(settingKey, "1", on: db)
        }
    }

    // Called under a write transaction. A legacy queue with equal observed/indexed
    // stamps can be an explicit rebuild and must still run. A changed inode, size or
    // either timestamp also keeps the ordinary parsing path.
    private func adoptLegacyStamp(_ old: FileRecord, stamp: FileStamp, on db: OpaquePointer) throws -> Bool {
        guard stamp.onStartupDataVolume, !old.path.hasPrefix("/Volumes/"),
              !stamp.dataless, !stamp.directory, old.status != "cloud", old.status != "parsing",
              stamp.matchesLegacy(old.stamp) else { return false }
        let matchesIndex = stamp.matchesLegacy(old.indexedStamp)
        let newIndex = matchesIndex ? stamp.key : old.indexedStamp
        if matchesIndex, old.stamp != old.indexedStamp, old.status == "queued",
           !old.excluded, old.warning.isEmpty, old.bodyState == "body" || old.bodyState == "empty" {
            let hasBody = old.bodyState == "body"
            // Old discovery erased the extraction outcome and warning. Do not silently
            // promote a possibly partial or truncated cached document to "ready".
            let status = hasBody ? "cached" : "partial"
            let warning = hasBody ? "沿用上次提取的正文。旧版未保留完整性提示，可按需重新解析此文件。" : "上次索引未提取到正文，仅可按文件名检索。"
            try run("""
                UPDATE files SET stamp=?,indexed_stamp=?,status=?,warning=?
                WHERE id=? AND reparse_requested=0
                  AND EXISTS (SELECT 1 FROM chunks WHERE file_id=files.id AND ordinal=?)
                """, [stamp.key, newIndex, status, warning, old.id, hasBody ? 1 : 0], on: db)
            if sqlite3_changes(db) > 0 { return true }
        }
        try run("UPDATE files SET stamp=?,indexed_stamp=? WHERE id=?", [stamp.key, newIndex, old.id], on: db)
        return true
    }

    private func registerSearchOrdering(on db: OpaquePointer) throws {
        let flags = SQLITE_UTF8 | SQLITE_DETERMINISTIC
        guard sqlite3_create_function_v2(db,"wenmi_name",1,flags,nil,{context,_,args in
            guard let value=args?[0],let bytes=sqlite3_value_text(value) else {sqlite3_result_null(context);return}
            let text=(String(cString:bytes) as NSString).lastPathComponent
            sqlite3_result_text(context,text,-1,transient)
        },nil,nil,nil) == SQLITE_OK,
        sqlite3_create_function_v2(db,"wenmi_directory",1,flags,nil,{context,_,args in
            guard let value=args?[0],let bytes=sqlite3_value_text(value) else {sqlite3_result_null(context);return}
            let text=(String(cString:bytes) as NSString).deletingLastPathComponent
            sqlite3_result_text(context,text,-1,transient)
        },nil,nil,nil) == SQLITE_OK,
        sqlite3_create_function_v2(db,"wenmi_normalized",1,flags,nil,{context,_,args in
            guard let value=args?[0],let bytes=sqlite3_value_text(value) else {sqlite3_result_null(context);return}
            sqlite3_result_text(context,MatchEngine.normalized(String(cString:bytes)).0,-1,transient)
        },nil,nil,nil) == SQLITE_OK,
        sqlite3_create_collation_v2(db,"WENMI_NATURAL",SQLITE_UTF8,nil,{_,leftCount,left,rightCount,right in
            guard let left,let right else {return 0}
            let a=String(decoding:UnsafeBufferPointer(start:left.assumingMemoryBound(to:UInt8.self),count:Int(leftCount)),as:UTF8.self)
            let b=String(decoding:UnsafeBufferPointer(start:right.assumingMemoryBound(to:UInt8.self),count:Int(rightCount)),as:UTF8.self)
            return Int32(a.localizedStandardCompare(b).rawValue)
        },nil) == SQLITE_OK else {throw error(on: db)}
    }

    @discardableResult private func writeSynchronized<T>(_ work: () throws -> T) rethrows -> T {
        writeLock.lock()
        let dict = Thread.current.threadDictionary
        let key = writerThreadKey
        let depth = (dict[key] as? Int) ?? 0
        dict[key] = depth + 1
        defer {
            if depth == 0 { dict.removeObject(forKey: key) } else { dict[key] = depth }
            writeLock.unlock()
        }
        return try work()
    }

    @discardableResult private func readSynchronized<T>(_ work: (OpaquePointer) throws -> T) rethrows -> T {
        let dict = Thread.current.threadDictionary
        if (dict[writerThreadKey] as? Int ?? 0) > 0, let w = writer {
            return try work(w)
        }
        if let lease = dict[readerThreadKey] as? ReaderLease {
            lease.depth += 1
            defer { lease.depth -= 1 }
            return try work(lease.db)
        }
        readerSemaphore.wait()
        var index = -1
        readerPoolLock.lock()
        for i in 0..<readers.count where !readerBusy[i] {
            readerBusy[i] = true
            index = i
            break
        }
        readerPoolLock.unlock()
        precondition(index >= 0, "Reader pool exhausted despite semaphore")
        let conn = readers[index]
        let rKey = readerThreadKey
        dict[rKey] = ReaderLease(conn)
        defer {
            dict.removeObject(forKey: rKey)
            readerPoolLock.lock()
            readerBusy[index] = false
            readerPoolLock.unlock()
            readerSemaphore.signal()
        }
        return try work(conn)
    }

    private func error(on connection: OpaquePointer) -> WMError { .message(String(cString: sqlite3_errmsg(connection))) }
    private func exec(_ sql: String, on connection: OpaquePointer) throws { if sqlite3_exec(connection, sql, nil, nil, nil) != SQLITE_OK { throw error(on: connection) } }
    @discardableResult private func run(_ sql: String, _ args: [Any] = [], on connection: OpaquePointer) throws -> [[String:Any]] {
        var stmt: OpaquePointer?; guard sqlite3_prepare_v2(connection, sql, -1, &stmt, nil) == SQLITE_OK else { throw error(on: connection) }; defer { sqlite3_finalize(stmt) }
        for (i,a) in args.enumerated() {
            let p = Int32(i+1)
            switch a {
            case let s as String: sqlite3_bind_text(stmt,p,s,-1,transient)
            case let d as Data:
                if d.isEmpty { sqlite3_bind_blob(stmt,p,nil,0,transient) }
                else { _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt,p,$0.baseAddress,Int32(d.count),transient) } }
            case let n as Int64: sqlite3_bind_int64(stmt,p,n)
            case let n as Int: sqlite3_bind_int64(stmt,p,Int64(n))
            case let n as Double: sqlite3_bind_double(stmt,p,n)
            default: sqlite3_bind_null(stmt,p)
            }
        }
        var rows: [[String:Any]] = []
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw error(on: connection) }
            var row:[String:Any] = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt,i))
                switch sqlite3_column_type(stmt,i) {
                case SQLITE_INTEGER: row[name] = sqlite3_column_int64(stmt,i)
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(stmt,i)
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(stmt,i))
                    if count > 0, let ptr = sqlite3_column_blob(stmt,i) { row[name] = Data(bytes: ptr, count: count) }
                    else { row[name] = Data() }
                case SQLITE_TEXT: row[name] = String(cString:sqlite3_column_text(stmt,i))
                default: break
                }
            }
            rows.append(row)
        }
        return rows
    }
    private func transaction<T>(on connection: OpaquePointer, _ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE", on: connection)
        do { let value = try body(); try exec("COMMIT", on: connection); return value }
        catch { try? exec("ROLLBACK", on: connection); throw error }
    }
    private func readTransaction<T>(on connection: OpaquePointer, _ body: () throws -> T) throws -> T {
        let needsTx = sqlite3_get_autocommit(connection) != 0
        if needsTx { try exec("BEGIN", on: connection) }
        do { let value = try body(); if needsTx { try exec("COMMIT", on: connection) }; return value }
        catch { if needsTx { try? exec("ROLLBACK", on: connection) }; throw error }
    }
    private func setting(_ key: String, on connection: OpaquePointer) -> String? {
        (try? run("SELECT value FROM settings WHERE key=?", [key], on: connection).first?["value"]) as? String
    }
    private func setSetting(_ key: String, _ value: String, on connection: OpaquePointer) throws {
        try run("INSERT INTO settings VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [key, value], on: connection)
    }
    public func setting(_ key:String) -> String? { readSynchronized { conn in setting(key, on: conn) } }
    public func setSetting(_ key:String,_ value:String) throws { try writeSynchronized { try setSetting(key, value, on: writer!) } }
    public func addRoot(_ path:String) throws { try writeSynchronized { try run("INSERT OR IGNORE INTO roots(path) VALUES(?)",[Paths.canonical(path)], on: writer!) } }
    public func roots() throws -> [RootFolder] { try readSynchronized { conn in try run("SELECT * FROM roots ORDER BY path", on: conn).map { RootFolder(id:$0["id"] as! Int64,path:$0["path"] as! String,status:$0["status"] as! String,message:$0["message"] as! String) } } }
    public func rootStatus(_ id:Int64,_ status:String,_ message:String = "") throws { try writeSynchronized { try run("UPDATE roots SET status=?,message=? WHERE id=?",[status,message,id], on: writer!) } }
    public func markDirty(_ eventID:UInt64) throws { try writeSynchronized { try run("UPDATE roots SET dirty=1,event_id=?",[String(eventID)], on: writer!) } }
    public func checkpoint() {
        writeSynchronized {
            guard let w = writer else { return }
            _ = try? run("PRAGMA wal_checkpoint(PASSIVE)", on: w)
            sqlite3_db_release_memory(w)
        }
        wm_release_memory()
    }
    public func coverage(rootID:Int64?=nil) -> Coverage { readSynchronized { conn in
        var value=Coverage(),args:[Any]=[];var scope=""
        if let rootID {scope=" WHERE root_id=?";args=[rootID]}
        for row in (try? run("SELECT status,excluded,body_state,(indexed_stamp!='') cached,COUNT(*) n FROM files"+scope+" GROUP BY status,excluded,body_state,cached",args, on: conn)) ?? [] {
            let n=Int(row["n"] as! Int64)
            if row["excluded"] as? Int64 == 1 {value.excluded+=n;continue}
            value.states[row["status"] as! String,default:0]+=n
            switch row["body_state"] as? String {case "body":value.body+=n;case "empty":value.empty+=n;default:if row["cached"] as? Int64 == 1 {value.unknown+=n}}
        };return value
    }}
    public func allCoverages() throws -> (global: Coverage, byRoot: [Int64: Coverage]) {
        try readSynchronized { conn in
            try readTransaction(on: conn) {
                var global = Coverage()
                var byRoot: [Int64: Coverage] = [:]
                for row in try run("SELECT id FROM roots", on: conn) {
                    if let id = row["id"] as? Int64 {
                        byRoot[id] = Coverage()
                    }
                }
                for row in try run("SELECT root_id,status,excluded,body_state,(indexed_stamp!='') cached,COUNT(*) n FROM files GROUP BY root_id,status,excluded,body_state,cached", on: conn) {
                    guard let rootID = row["root_id"] as? Int64 else { continue }
                    let n = Int(row["n"] as! Int64)
                    var rootCov = byRoot[rootID] ?? Coverage()
                    if row["excluded"] as? Int64 == 1 {
                        global.excluded += n
                        rootCov.excluded += n
                        byRoot[rootID] = rootCov
                        continue
                    }
                    let status = row["status"] as! String
                    global.states[status, default: 0] += n
                    rootCov.states[status, default: 0] += n
                    switch row["body_state"] as? String {
                    case "body":
                        global.body += n
                        rootCov.body += n
                    case "empty":
                        global.empty += n
                        rootCov.empty += n
                    default:
                        if row["cached"] as? Int64 == 1 {
                            global.unknown += n
                            rootCov.unknown += n
                        }
                    }
                    byRoot[rootID] = rootCov
                }
                return (global, byRoot)
            }
        }
    }
    public func setExcluded(_ id:Int64,_ value:Bool) throws {try writeSynchronized {try run("UPDATE files SET excluded=? WHERE id=?",[value ? 1 : 0,id], on: writer!)}}
    public func backfillCoverage(limit:Int=20) throws -> Int {try writeSynchronized {
        let w = writer!
        let ids=try run("SELECT id FROM files WHERE body_state='unknown' AND indexed_stamp!='' LIMIT ?",[limit], on: w).compactMap {$0["id"] as? Int64}
        for id in ids {try autoreleasepool {
            var bytes=0,first=true
            try eachStoredChunk(id, on: w) {_,parts in for part in parts {if first {first=false;continue};bytes+=part.text.trimmingCharacters(in:.whitespacesAndNewlines).utf8.count}}
            try run("UPDATE files SET body_state=?,body_bytes=? WHERE id=?",[bytes>0 ? "body" : "empty",bytes,id], on: w)
        }};return ids.count
    }}
    public func stats() -> [String:Int] { readSynchronized { conn in Dictionary(uniqueKeysWithValues: ((try? run("SELECT status,COUNT(*) n FROM files GROUP BY status", on: conn)) ?? []).map { ($0["status"] as! String,Int($0["n"] as! Int64)) }) } }
    private func file(_ r:[String:Any]) -> FileRecord {
        FileRecord(id:r["id"] as! Int64,rootID:r["root_id"] as! Int64,path:r["path"] as! String,ext:r["ext"] as! String,stamp:r["stamp"] as! String,indexedStamp:r["indexed_stamp"] as! String,status:r["status"] as! String,warning:r["warning"] as! String,excluded:r["excluded"] as? Int64 == 1,bodyState:r["body_state"] as? String ?? "unknown",size:r["size"] as! Int64,modified:(r["modified"] as? Double) ?? Double(r["modified"] as? Int64 ?? 0),indexedAt:(r["indexed_at"] as? Double) ?? 0)
    }
    public func files(rootID:Int64) throws -> [FileRecord] { try readSynchronized { conn in try run("SELECT * FROM files WHERE root_id=?",[rootID], on: conn).map(file) } }
    public func files(rootID: Int64, under directory: String, directChildrenOnly: Bool) throws -> [FileRecord] {
        let canonical = Paths.canonical(directory)
        let prefix = canonical == "/" ? "/" : canonical + "/"
        let upper = canonical == "/" ? "0" : canonical + "0"
        return try readSynchronized { conn in
            if directChildrenOnly {
                return try run("SELECT * FROM files WHERE root_id=? AND path>=? AND path<? AND instr(substr(path, length(?)+1), '/')=0", [rootID, prefix, upper, prefix], on: conn).map(file)
            } else {
                return try run("SELECT * FROM files WHERE root_id=? AND path>=? AND path<?", [rootID, prefix, upper], on: conn).map(file)
            }
        }
    }
    private func record(_ id: Int64, on connection: OpaquePointer) throws -> FileRecord? {
        try run("SELECT * FROM files WHERE id=?", [id], on: connection).first.map(file)
    }
    public func record(_ id:Int64) throws -> FileRecord? { try readSynchronized { conn in try record(id, on: conn) } }
    @discardableResult public func discover(rootID:Int64,path:String,stamp:FileStamp) throws -> Bool {
        let path=Paths.canonical(path)
        return try writeSynchronized {
            let w = writer!
            func unchanged(_ row: [String:Any]?) -> Bool {
                row?["stamp"] as? String == stamp.key && (row?["status"] as? String == "cloud") == stamp.dataless
            }
            if unchanged(try run("SELECT stamp,status FROM files WHERE path=?", [path], on: w).first) { return false }
            let status = stamp.dataless ? "cloud" : "queued"
            return try transaction(on: w) {
                let old = try run("SELECT * FROM files WHERE path=?", [path], on: w).first
                if unchanged(old) { return false }
                if let old, FileStamp.legacyDevice(old["stamp"] as? String ?? "") != nil,
                   try adoptLegacyStamp(file(old), stamp: stamp, on: w) { return false }
                try run("INSERT INTO files(root_id,path,ext,stamp,status,warning,size,modified) VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(path) DO UPDATE SET stamp=excluded.stamp,size=excluded.size,modified=excluded.modified,status=excluded.status,warning=excluded.warning,attempts=0",[rootID,path,URL(fileURLWithPath:path).pathExtension.lowercased(),stamp.key,status,stamp.dataless ? "文件未下载，仅检索文件名" : "",stamp.size,Double(stamp.modified)/1e9], on: w)
                if old == nil, let id = try run("SELECT id FROM files WHERE path=?",[path], on: w).first?["id"] as? Int64 {
                    try insertChunks(id,[Segment("文件名",URL(fileURLWithPath:path).lastPathComponent)], on: w)
                }
                return true
            }
        }
    }
    public func queued(afterRoot:Int64=0) throws -> FileRecord? {try readSynchronized { conn in
        try run("SELECT files.* FROM files JOIN roots ON roots.id=files.root_id WHERE files.status='queued' AND files.excluded=0 AND roots.status='online' ORDER BY CASE WHEN roots.id>? THEN 0 ELSE 1 END,roots.id,files.size,files.id LIMIT 1",[afterRoot], on: conn).first.map(file)
    }}
    public func claimQueued(_ id: Int64, warning: String, expectedStamp: String? = nil) throws -> Bool {
        try writeSynchronized {
            let w = writer!
            return try transaction(on: w) {
                var args: [Any] = [warning, id]
                if let expectedStamp { args.append(expectedStamp) }
                let condition = expectedStamp == nil ? "" : " AND stamp=?"
                try self.run("UPDATE files SET status='parsing', warning=? WHERE id=? AND status='queued' AND excluded=0" + condition, args, on: w)
                return sqlite3_changes(w) > 0
            }
        }
    }
    public func hasActivePendingWork() throws -> Bool {
        try readSynchronized { conn in
            try !run("SELECT 1 FROM files JOIN roots ON roots.id=files.root_id WHERE files.excluded=0 AND (files.status='parsing' OR (files.status='queued' AND roots.status='online')) LIMIT 1", on: conn).isEmpty
        }
    }
    public func setStatus(_ id:Int64,_ status:String,_ warning:String = "") throws { try writeSynchronized { try run("UPDATE files SET status=?,warning=? WHERE id=?",[status,warning,id], on: writer!) } }
    public func markCloud(_ id: Int64, stamp: FileStamp? = nil) throws {
        try writeSynchronized {
            let w = writer!
            if let stamp {
                try run("UPDATE files SET status='cloud', warning='文件未下载，仅检索文件名', attempts=0, stamp=?, size=?, modified=? WHERE id=?", [stamp.key, stamp.size, Double(stamp.modified) / 1e9, id], on: w)
            } else {
                try run("UPDATE files SET status='cloud', warning='文件未下载，仅检索文件名', attempts=0 WHERE id=?", [id], on: w)
            }
        }
    }
    @discardableResult public func retryFile(_ id: Int64) throws -> FileRecord? {
        try writeSynchronized {
            let w = writer!
            return try transaction(on: w) {
                guard let current = try self.record(id, on: w), !current.excluded else { return nil }
                try self.run("UPDATE files SET status='queued', warning=CASE WHEN status='cloud' THEN '' ELSE warning END, attempts=0,reparse_requested=1 WHERE id=?", [id], on: w)
                return try self.record(id, on: w)
            }
        }
    }
    public func retryFailures(rootID:Int64?=nil) throws {try writeSynchronized {
        try run("UPDATE files SET status='queued',attempts=0,reparse_requested=1 WHERE excluded=0 AND status IN ('error','limited','partial')"+(rootID == nil ? "" : " AND root_id=?"),rootID.map {[$0]} ?? [], on: writer!)
    }}
    public func rebuild(rootID:Int64?=nil) throws {try writeSynchronized {
        try run("UPDATE files SET status='queued',attempts=0,reparse_requested=1 WHERE excluded=0 AND status!='cloud'"+(rootID == nil ? "" : " AND root_id=?"),rootID.map {[$0]} ?? [], on: writer!)
    }}
    public func record(path:String) throws -> FileRecord? {try readSynchronized { conn in try run("SELECT * FROM files WHERE path=?",[Paths.canonical(path)], on: conn).first.map(file) }}
    public func queueParserUpgrade() throws {try writeSynchronized {
        let w = writer!
        try transaction(on: w) {
            guard setting("parserUpgrade", on: w) != "1.1.0" else {return}
            try run("UPDATE files SET status='queued',reparse_requested=1 WHERE excluded=0 AND ((ext IN ('xlsx','xlsm','xltx','xltm') AND status='limited') OR (ext IN ('pptx','pptm','ppsx','ppsm','potx','potm') AND status='error' AND warning='幻灯片关系缺失'))", on: w)
            try setSetting("parserUpgrade","1.1.0", on: w)
        }
    }}
    public func recoverInterruptedWork() throws {try writeSynchronized {try run("UPDATE files SET status='queued' WHERE status='parsing'", on: writer!)}}
    private func decode(_ data:Data) throws -> [Segment] {
        let raw = try (data as NSData).decompressed(using:.lzfse) as Data
        return try JSONDecoder().decode([Segment].self,from:raw)
    }
    private func eachStoredChunk(_ id: Int64, on connection: OpaquePointer, _ body: (Int64, [Segment], inout Bool) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(connection, "SELECT id, payload FROM chunks WHERE file_id=? ORDER BY ordinal, id", -1, &stmt, nil) == SQLITE_OK else {
            throw error(on: connection)
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        var stop = false
        while !stop {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw error(on: connection) }
            let rowID = sqlite3_column_int64(stmt, 0)
            let blobBytes = Int(sqlite3_column_bytes(stmt, 1))
            let data: Data
            if blobBytes > 0, let ptr = sqlite3_column_blob(stmt, 1) {
                data = Data(bytes: ptr, count: blobBytes)
            } else {
                data = Data()
            }
            try autoreleasepool {
                try body(rowID, try decode(data), &stop)
            }
        }
    }
    private func eachStoredChunk(_ id: Int64, on connection: OpaquePointer, _ body: (Int64, [Segment]) throws -> Void) throws {
        try eachStoredChunk(id, on: connection) { rowID, segments, _ in
            try body(rowID, segments)
        }
    }
    private func removeChunks(_ id:Int64,cancel:Cancellation?=nil, on connection: OpaquePointer) throws {
        try eachStoredChunk(id, on: connection) {row,segments in
            try Budget.cancelled(cancel)
            try run("INSERT INTO search(search,rowid,tokens) VALUES('delete',?,?)",[row,try MatchEngine.indexedText(segments,cancel:cancel)], on: connection)
        }
        try run("DELETE FROM chunks WHERE file_id=?",[id], on: connection)
    }
    private func insertChunk(_ id:Int64,_ segments:[Segment],ordinal:Int,cancel:Cancellation?=nil, on connection: OpaquePointer) throws {
        let payload=try (JSONEncoder().encode(segments) as NSData).compressed(using:.lzfse) as Data
        try run("INSERT INTO chunks(file_id,ordinal,payload) VALUES(?,?,?)",[id,ordinal,payload], on: connection)
        try run("INSERT INTO search(rowid,tokens) VALUES(?,?)",[sqlite3_last_insert_rowid(connection),try MatchEngine.indexedText(segments,cancel:cancel)], on: connection)
    }
    private func insertChunks(_ id:Int64,_ segments:[Segment], on connection: OpaquePointer) throws {
        var ordinal=0
        try ParsedDocument(segments:segments,parser:"").forEachChunk {try insertChunk(id,$0,ordinal:ordinal, on: connection);ordinal+=1}
    }
    public func commit(_ record:FileRecord, document:ParsedDocument,cancel:Cancellation?=nil) throws {
        try writeSynchronized {
            let w = writer!
            try transaction(on: w) {
                let started=Date();try Budget.cancelled(cancel)
                guard let fresh=try self.record(record.id, on: w),fresh.stamp==record.stamp,!fresh.excluded else {throw WMError.message("文件版本或排除设置已变化，等待重新核对")}
                try removeChunks(record.id,cancel:cancel, on: w)
                try insertChunk(record.id,[Segment("文件名",record.name)],ordinal:0, on: w)
                var ordinal=1,bytes=0
                try document.forEachChunk {parts in
                    try Budget.cancelled(cancel)
                    bytes+=parts.reduce(0){$0+$1.text.trimmingCharacters(in:.whitespacesAndNewlines).utf8.count}
                    try insertChunk(record.id,parts,ordinal:ordinal,cancel:cancel, on: w);ordinal+=1
                }
                try Budget.cancelled(cancel)
                var timing=document.timings ?? [:];timing["commit_seconds"]=Date().timeIntervalSince(started)
                let json=String(data:try JSONEncoder().encode(timing),encoding:.utf8) ?? "{}"
                let status=document.limitReason != nil ? "limited" : document.partial || bytes==0 ? "partial" : "ready"
                var warnings=document.warnings
                if bytes==0 && !warnings.contains(where:{$0.contains("未提取到正文")}) {warnings.append("未提取到正文；仅可按文件名检索")}
                try run("UPDATE files SET indexed_stamp=?,status=?,warning=?,indexed_at=?,parser=?,attempts=0,reparse_requested=0,body_state=?,body_bytes=?,timings=? WHERE id=?",[record.stamp,status,warnings.joined(separator:"；"),Date().timeIntervalSince1970,document.parser,bytes>0 ? "body" : "empty",bytes,json,record.id], on: w)
            }
        }
    }
    public func removeFile(_ id:Int64) throws { try writeSynchronized { let w = writer!; try transaction(on: w) { try removeChunks(id, on: w); try run("DELETE FROM files WHERE id=?",[id], on: w) } } }
    public func removeRoot(_ id:Int64) throws { try writeSynchronized { let w = writer!; try transaction(on: w) { for f in try run("SELECT * FROM files WHERE root_id=?", [id], on: w).map(file) { try removeChunks(f.id, on: w) }; try run("DELETE FROM roots WHERE id=?",[id], on: w) } } }
    public func segments(_ id:Int64) throws -> [Segment] {
        try readSynchronized { conn in
            try readTransaction(on: conn) {
                var result: [Segment] = []
                try eachStoredChunk(id, on: conn) { _, parts in result.append(contentsOf: parts) }
                return result
            }
        }
    }

    private func candidateQuery(_ options: SearchOptions, terms: [String]) throws -> (sql: String, args: [Any]) {
        guard terms.count <= 16, terms.allSatisfy({ $0.unicodeScalars.count <= 256 }) else {
            throw WMError.message("请使用不超过 16 个关键词，每个不超过 256 个字符")
        }
        var conditions = ["roots.status != 'denied'", options.onlyExcluded ? "files.excluded=1" : "files.excluded=0"], args: [Any] = []
        if let root = options.rootID { conditions.append("files.root_id=?"); args.append(root) }
        if options.onlyIssues {
            switch options.issueKind {
            case "error": conditions.append("files.status='error'")
            case "limited": conditions.append("files.status='limited'")
            case "partial": conditions.append("files.status='partial'")
            case "cloud": conditions.append("files.status='cloud'")
            default: conditions.append("files.status IN ('error','limited','partial','cloud')")
            }
        }
        if options.category != "全部类型" {
            let extensions = Formats.all.filter { Formats.matches($0, category: options.category) }.sorted()
            conditions.append("files.ext IN (" + extensions.map { _ in "?" }.joined(separator: ",") + ")")
            args.append(contentsOf: extensions)
        }
        if !options.filename.isEmpty {
            conditions.append("instr(wenmi_normalized(wenmi_name(files.path)),?)>0")
            args.append(MatchEngine.normalized(options.filename).0)
        }
        if !terms.isEmpty {
            var checks: [String] = []
            for term in terms {
                checks.append("files.id IN (SELECT chunks.file_id FROM search JOIN chunks ON chunks.id=search.rowid WHERE search MATCH ?)")
                args.append("\"" + MatchEngine.tokens(term) + "\"")
            }
            conditions.append("(" + checks.joined(separator: options.allTerms ? " AND " : " OR ") + ")")
        }
        let order = options.sort.sqlOrder
        let sql = "SELECT files.* FROM files JOIN roots ON roots.id=files.root_id WHERE " + conditions.joined(separator: " AND ") + " ORDER BY " + order + " LIMIT 2001 OFFSET ?"
        args.append(options.offset)
        return (sql, args)
    }

    public func upsertVector(fileID: Int64, indexedAt: Double, vector: QuantizedVector) throws {
        try writeSynchronized {
            try run(
                "INSERT INTO chunk_vectors(file_id,indexed_at,model_ver,scale,vec_bin,vec_int8) VALUES(?,?,?,?,?,?) ON CONFLICT(file_id) DO UPDATE SET indexed_at=excluded.indexed_at,model_ver=excluded.model_ver,scale=excluded.scale,vec_bin=excluded.vec_bin,vec_int8=excluded.vec_int8",
                [fileID, indexedAt, QuantizedVector.modelVersion, Double(vector.scale), vector.binaryData, vector.int8Data],
                on: writer!
            )
        }
    }

    public func vectorCoverage() -> (vectorized: Int, eligible: Int) {
        readSynchronized { conn in
            let eligible = (try? run("SELECT COUNT(*) n FROM files WHERE excluded=0 AND indexed_stamp!=''", on: conn).first?["n"] as? Int64) ?? 0
            let vectorized = (try? run("SELECT COUNT(*) n FROM chunk_vectors cv JOIN files f ON f.id=cv.file_id WHERE f.excluded=0 AND f.indexed_stamp!='' AND cv.model_ver=? AND abs(cv.indexed_at-f.indexed_at)<0.001", [QuantizedVector.modelVersion], on: conn).first?["n"] as? Int64) ?? 0
            return (Int(vectorized), Int(eligible))
        }
    }

    public func backfillVectors(limit: Int = 4, embedder: SemanticEmbedder = .shared, cancel: Cancellation? = nil) throws -> Int {
        guard embedder.isAvailable else { return 0 }
        let rows = try readSynchronized { conn in
            try run("""
                SELECT f.id, f.path, f.indexed_at
                FROM files f
                LEFT JOIN chunk_vectors cv ON cv.file_id=f.id AND cv.model_ver=? AND abs(cv.indexed_at-f.indexed_at)<0.001
                WHERE f.excluded=0 AND f.indexed_stamp!='' AND cv.file_id IS NULL
                ORDER BY f.modified DESC, f.id DESC
                LIMIT ?
                """, [QuantizedVector.modelVersion, limit], on: conn)
        }
        var updated = 0
        for row in rows {
            if cancel?.isCancelled == true { break }
            guard let id = row["id"] as? Int64,
                  let path = row["path"] as? String else { continue }
            let indexedAt = (row["indexed_at"] as? Double) ?? 0
            let segs: [Segment] = try readSynchronized { conn in
                var collected: [Segment] = []
                var chars = 0
                try eachStoredChunk(id, on: conn) { _, parts, stop in
                    for p in parts {
                        collected.append(p)
                        chars += p.text.count
                        if chars >= 600 { stop = true; break }
                    }
                }
                return collected
            }
            if cancel?.isCancelled == true { break }
            let title = URL(fileURLWithPath: path).lastPathComponent
            if let qvec = embedder.embedDocument(title: title, segments: segs) {
                try upsertVector(fileID: id, indexedAt: indexedAt, vector: qvec)
                updated += 1
            }
        }
        return updated
    }

    private func baseFilterConditions(_ options: SearchOptions) -> (conditions: [String], args: [Any]) {
        var conditions = ["roots.status != 'denied'", options.onlyExcluded ? "files.excluded=1" : "files.excluded=0"], args: [Any] = []
        if let root = options.rootID { conditions.append("files.root_id=?"); args.append(root) }
        if options.onlyIssues {
            switch options.issueKind {
            case "error": conditions.append("files.status='error'")
            case "limited": conditions.append("files.status='limited'")
            case "partial": conditions.append("files.status='partial'")
            case "cloud": conditions.append("files.status='cloud'")
            default: conditions.append("files.status IN ('error','limited','partial','cloud')")
            }
        }
        if options.category != "全部类型" {
            let extensions = Formats.all.filter { Formats.matches($0, category: options.category) }.sorted()
            conditions.append("files.ext IN (" + extensions.map { _ in "?" }.joined(separator: ",") + ")")
            args.append(contentsOf: extensions)
        }
        if !options.filename.isEmpty {
            conditions.append("instr(wenmi_normalized(wenmi_name(files.path)),?)>0")
            args.append(MatchEngine.normalized(options.filename).0)
        }
        return (conditions, args)
    }

    public func searchSemanticHybrid(_ options: SearchOptions, embedder: SemanticEmbedder = .shared, cancel: Cancellation = Cancellation()) throws -> SearchPage {
        let trimmed = options.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            var plain = options; plain.semanticHybrid = false
            return try searchSummaries(plain, cancel: cancel)
        }
        let keywords = LexicalQueryExpander.extractKeywords(trimmed, maxTerms: 14)
        let exactTerms = MatchEngine.terms(trimmed)
        let highlightTerms = exactTerms.count > 1 ? exactTerms : (keywords.isEmpty ? exactTerms : keywords)
        let filter = baseFilterConditions(options)

        // Track 1: Lexical FTS5 / CJK keyword-expansion recall + BM25-style ranking
        var lexRanked: [Int64] = []
        var lexHits: [Int64: Int] = [:]
        var fileMap: [Int64: FileRecord] = [:]

        if !keywords.isEmpty && !cancel.isCancelled {
            var checks: [String] = []
            var lexArgs = filter.args
            for kw in keywords {
                checks.append("files.id IN (SELECT chunks.file_id FROM search JOIN chunks ON chunks.id=search.rowid WHERE search MATCH ?)")
                lexArgs.append("\"" + MatchEngine.tokens(kw) + "\"")
            }
            var lexConds = filter.conditions
            lexConds.append("(" + checks.joined(separator: " OR ") + ")")
            let sql = "SELECT files.* FROM files JOIN roots ON roots.id=files.root_id WHERE " + lexConds.joined(separator: " AND ") + " LIMIT 400"
            let lexCandidates = try readSynchronized { conn in try run(sql, lexArgs, on: conn).map(file) }
            var scoredLex: [(score: Double, id: Int64)] = []
            for f in lexCandidates {
                if cancel.isCancelled { break }
                if access(f.path, R_OK) != 0 && (errno == EACCES || errno == EPERM) { continue }
                fileMap[f.id] = f
                let (score, hits): (Double, Int) = try autoreleasepool {
                    try readSynchronized { conn in
                        try readTransaction(on: conn) {
                            var matchedTerms = Set<Int>()
                            var totalHits = 0
                            var titleHits = 0
                            let normName = MatchEngine.normalized(f.name).0
                            for (ti, kw) in keywords.enumerated() where normName.contains(kw) {
                                matchedTerms.insert(ti); titleHits += 1
                            }
                            try self.eachStoredChunk(f.id, on: conn) { _, parts, stop in
                                if cancel.isCancelled { stop = true; return }
                                if let ch = MatchEngine.match(parts, terms: keywords, all: false, cancel: cancel) {
                                    totalHits = min(MatchEngine.displayHitLimit, totalHits + ch.count)
                                    for h in ch { matchedTerms.insert(h.termIndex) }
                                    if totalHits >= 100 && matchedTerms.count == keywords.count { stop = true }
                                }
                            }
                            let coverage = Double(matchedTerms.count) / Double(max(1, keywords.count))
                            let tfSat = Double(totalHits) / (Double(totalHits) + 2.5)
                            let s = coverage * 4.0 + tfSat * 1.5 + Double(titleHits) * 0.8
                            return (s, totalHits)
                        }
                    }
                }
                if score > 0 {
                    scoredLex.append((score, f.id))
                    lexHits[f.id] = hits
                }
            }
            scoredLex.sort { $0.score > $1.score }
            lexRanked = scoredLex.prefix(80).map(\.id)
        }

        // Track 2: Apple CoreML BGE-small-zh 1-bit Hamming coarse scan + INT8 Accelerate cosine rescore
        var denseRanked: [Int64] = []
        if !cancel.isCancelled, let queryVec = embedder.embedQuery(trimmed) {
            let queryBin = QuantizedVector.packBinary(queryVec)
            let vecSQL = """
                SELECT files.*, cv.scale, cv.vec_bin, cv.vec_int8
                FROM chunk_vectors cv
                JOIN files ON files.id=cv.file_id
                JOIN roots ON roots.id=files.root_id
                WHERE cv.model_ver=? AND \(filter.conditions.joined(separator: " AND "))
                """
            var vecArgs: [Any] = [QuantizedVector.modelVersion]
            vecArgs.append(contentsOf: filter.args)

            let rows = try readSynchronized { conn in try run(vecSQL, vecArgs, on: conn) }
            var coarse: [(hamming: Int, rowIndex: Int)] = []
            coarse.reserveCapacity(rows.count)
            for (idx, row) in rows.enumerated() {
                if cancel.isCancelled { break }
                guard let bin = row["vec_bin"] as? Data else { continue }
                let h = QuantizedVector.hammingSimilarity(queryWords: queryBin, docBinaryData: bin)
                coarse.append((h, idx))
            }
            coarse.sort { $0.hamming > $1.hamming }
            var fine: [(cos: Float, id: Int64)] = []
            for item in coarse.prefix(120) {
                if cancel.isCancelled { break }
                let row = rows[item.rowIndex]
                guard let qdata = row["vec_int8"] as? Data,
                      let scale = row["scale"] as? Double else { continue }
                let f = file(row)
                if access(f.path, R_OK) != 0 && (errno == EACCES || errno == EPERM) { continue }
                let cos = QuantizedVector.cosineInt8(query: queryVec, docInt8Data: qdata, scale: Float(scale))
                if cos >= 0.36 {
                    fileMap[f.id] = f
                    fine.append((cos, f.id))
                }
            }
            fine.sort { $0.cos > $1.cos }
            denseRanked = fine.prefix(80).map(\.id)
        }

        // RRF Fusion (k=60, w_lex=0.35, w_dense=0.65 — validated on wenmi-zh-office-bench-v1!)
        let k = 60.0
        var rrfScores: [Int64: Double] = [:]
        for (idx, id) in lexRanked.enumerated() {
            rrfScores[id, default: 0] += 0.35 / (k + Double(idx + 1))
        }
        for (idx, id) in denseRanked.enumerated() {
            rrfScores[id, default: 0] += 0.65 / (k + Double(idx + 1))
        }
        let orderedIDs = rrfScores.sorted { a, b in
            if abs(a.value - b.value) > 1e-9 { return a.value > b.value }
            return a.key < b.key
        }.map(\.key)

        let slice = orderedIDs.dropFirst(options.offset).prefix(options.limit)
        let results: [SearchResult] = slice.compactMap { id in
            guard let f = fileMap[id] else { return nil }
            return SearchResult(summaryFile: f, hitCount: lexHits[id] ?? 0, terms: highlightTerms)
        }
        let nextOffset = options.offset + results.count
        return SearchPage(results: results, hasMore: nextOffset < orderedIDs.count, checked: orderedIDs.count, cancelled: cancel.isCancelled, nextOffset: nextOffset)
    }

    public func searchSummaries(_ options: SearchOptions, cancel: Cancellation = Cancellation()) throws -> SearchPage {
        if options.semanticHybrid && !options.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try searchSemanticHybrid(options, cancel: cancel)
        }
        let terms = MatchEngine.terms(options.query)
        let query = try candidateQuery(options, terms: terms)
        if cancel.isCancelled {
            return SearchPage(results: [], hasMore: false, checked: 0, cancelled: true, nextOffset: options.offset)
        }
        let candidates = try readSynchronized { conn in try run(query.sql, query.args, on: conn).map(file) }
        var results: [SearchResult] = [], scanned = 0
        for f in candidates.prefix(2000) {
            if cancel.isCancelled { break }
            if results.count >= options.limit { break }
            scanned += 1
            if access(f.path, R_OK) != 0 && (errno == EACCES || errno == EPERM) { continue }
            if terms.isEmpty {
                results.append(SearchResult(summaryFile: f, hitCount: 0, terms: []))
                continue
            }
            let summary: SearchResult? = try autoreleasepool {
                try readSynchronized { conn in
                    try readTransaction(on: conn) {
                        guard !cancel.isCancelled, let live = try self.record(f.id, on: conn) else { return nil }
                        var hitCount = 0
                        var foundTerms = Set<Int>()
                        try self.eachStoredChunk(f.id, on: conn) { _, parts, stop in
                            if cancel.isCancelled { stop = true; return }
                            guard let chunkHits = MatchEngine.match(parts, terms: terms, all: false, cancel: cancel) else { return }
                            hitCount = min(MatchEngine.displayHitLimit, hitCount + chunkHits.count)
                            for h in chunkHits { foundTerms.insert(h.termIndex) }
                            if chunkHits.count >= MatchEngine.displayHitLimit && options.allTerms && foundTerms.count < terms.count {
                                for ti in 0..<terms.count where !foundTerms.contains(ti) {
                                    if cancel.isCancelled { stop = true; return }
                                    if MatchEngine.match(parts, terms: [terms[ti]], all: true, cancel: cancel) != nil {
                                        foundTerms.insert(ti)
                                    }
                                }
                            }
                            if hitCount >= MatchEngine.displayHitLimit && (!options.allTerms || foundTerms.count == terms.count) {
                                stop = true
                            }
                        }
                        if cancel.isCancelled { return nil }
                        let matched = options.allTerms ? (foundTerms.count == terms.count) : (hitCount > 0)
                        guard matched else { return nil }
                        return SearchResult(summaryFile: live, hitCount: hitCount, terms: terms)
                    }
                }
            }
            if cancel.isCancelled { break }
            if let summary { results.append(summary) }
        }
        return SearchPage(results: results, hasMore: scanned < candidates.count, checked: scanned, cancelled: cancel.isCancelled, nextOffset: options.offset + scanned)
    }

    public func loadPreview(fileID: Int64, query: String, allTerms: Bool, semanticHybrid: Bool = false, cancel: Cancellation = Cancellation()) throws -> SearchResult? {
        if cancel.isCancelled { return nil }
        let rawTerms = MatchEngine.terms(query)
        let terms: [String]
        let effectiveAll: Bool
        if semanticHybrid {
            let expanded = LexicalQueryExpander.extractKeywords(query, maxTerms: 14)
            terms = expanded.isEmpty ? rawTerms : expanded
            effectiveAll = false
        } else {
            terms = rawTerms
            effectiveAll = allTerms
        }
        guard terms.count <= 16, terms.allSatisfy({ $0.unicodeScalars.count <= 256 }) else {
            throw WMError.message("请使用不超过 16 个关键词，每个不超过 256 个字符")
        }
        let snapshot: (FileRecord, [Segment])? = try readSynchronized { conn in
            try readTransaction(on: conn) {
                guard !cancel.isCancelled, let live = try self.record(fileID, on: conn) else { return nil }
                var parts: [Segment] = []
                try self.eachStoredChunk(fileID, on: conn) { _, chunk, stop in
                    if cancel.isCancelled { stop = true; return }
                    parts.append(contentsOf: chunk)
                }
                if cancel.isCancelled { return nil }
                return (live, parts)
            }
        }
        guard !cancel.isCancelled, let (live, parts) = snapshot else { return nil }
        let hits = terms.isEmpty ? [] : (MatchEngine.match(parts, terms: terms, all: effectiveAll, cancel: cancel) ?? [])
        if cancel.isCancelled { return nil }
        return SearchResult(file: live, segments: parts, hits: hits, terms: terms)
    }

    public func search(_ options:SearchOptions,cancel:Cancellation = Cancellation()) throws -> SearchPage {
        let terms = MatchEngine.terms(options.query)
        let query = try candidateQuery(options, terms: terms)
        if cancel.isCancelled {
            return SearchPage(results: [], hasMore: false, checked: 0, cancelled: true, nextOffset: options.offset)
        }
        let candidates = try readSynchronized { conn in try run(query.sql, query.args, on: conn).map(file) }
        var results:[SearchResult] = [], scanned = 0, bytes = 0
        for f in candidates.prefix(2000) {
            if cancel.isCancelled { break }
            if results.count >= options.limit || bytes >= 24*1024*1024 { break }
            scanned += 1
            if access(f.path,R_OK) != 0 && (errno == EACCES || errno == EPERM) { continue }
            if terms.isEmpty {
                results.append(SearchResult(file:f,segments:[],hits:[],terms:[]))
                continue
            }
            let snapshot: (FileRecord,[Segment])? = try autoreleasepool {
                try readSynchronized { conn in
                    try readTransaction(on: conn) {
                        guard !cancel.isCancelled, let live = try self.record(f.id, on: conn) else { return nil }
                        var parts: [Segment] = []
                        try self.eachStoredChunk(f.id, on: conn) { _, chunk, stop in
                            if cancel.isCancelled { stop = true; return }
                            parts.append(contentsOf: chunk)
                        }
                        if cancel.isCancelled { return nil }
                        return (live, parts)
                    }
                }
            }
            if cancel.isCancelled { break }
            guard let (live,parts) = snapshot, let hits = MatchEngine.match(parts,terms:terms,all:options.allTerms,cancel:cancel) else { continue }
            bytes += parts.reduce(0) { $0 + 96 + $1.location.utf8.count + $1.text.utf8.count }
            results.append(SearchResult(file:live,segments:parts,hits:hits,terms:terms))
        }
        return SearchPage(results:results,hasMore:scanned < candidates.count,checked:scanned,cancelled:cancel.isCancelled,nextOffset:options.offset+scanned)
    }
    public func integrity() throws -> String { try readSynchronized { conn in (try run("PRAGMA integrity_check", on: conn).first?.values.first as? String) ?? "unknown" } }
    #if DEBUG
    func constrainCapacityForTest() throws {try writeSynchronized {let w = writer!; let pages=try run("PRAGMA page_count", on: w).first?.values.first as? Int64 ?? 30;try exec("PRAGMA max_page_count=\(pages+2)", on: w)}}
    func holdWriteTransactionForTest(entered: DispatchSemaphore, release: DispatchSemaphore) throws {
        try writeSynchronized {
            let w = writer!
            try exec("BEGIN IMMEDIATE", on: w)
            entered.signal()
            release.wait()
            try exec("COMMIT", on: w)
        }
    }
    func overwriteChunkPayloadForTest(fileID: Int64, payload: Data) throws {
        try writeSynchronized {
            try run("UPDATE chunks SET payload=? WHERE file_id=?", [payload, fileID], on: writer!)
        }
    }
    #endif
}

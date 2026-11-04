import Foundation
import Darwin
import CPlatform

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
public final class Database: @unchecked Sendable {
    private var db: OpaquePointer!
    private let lock = NSRecursiveLock()
    public let url: URL
    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,attributes:[.posixPermissions:0o700])
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { throw WMError.message("无法打开索引数据库") }
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
        sqlite3_busy_timeout(db, 5000)
        try registerSearchOrdering()
        try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON; PRAGMA cache_size=-8192; PRAGMA wal_autocheckpoint=512;")
        try exec("""
        CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS roots(id INTEGER PRIMARY KEY, path TEXT UNIQUE NOT NULL, status TEXT NOT NULL DEFAULT 'online', message TEXT NOT NULL DEFAULT '', event_id TEXT DEFAULT '0', dirty INTEGER DEFAULT 1);
        CREATE TABLE IF NOT EXISTS files(id INTEGER PRIMARY KEY, root_id INTEGER NOT NULL REFERENCES roots(id) ON DELETE CASCADE, path TEXT UNIQUE NOT NULL, ext TEXT NOT NULL, stamp TEXT NOT NULL, indexed_stamp TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'queued', warning TEXT NOT NULL DEFAULT '', size INTEGER NOT NULL, modified REAL NOT NULL, indexed_at REAL NOT NULL DEFAULT 0, parser TEXT NOT NULL DEFAULT '', attempts INTEGER DEFAULT 0);
        CREATE INDEX IF NOT EXISTS files_queue ON files(status, id);
        CREATE TABLE IF NOT EXISTS chunks(id INTEGER PRIMARY KEY, file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE, ordinal INTEGER NOT NULL, payload BLOB NOT NULL);
        CREATE INDEX IF NOT EXISTS chunks_file ON chunks(file_id,ordinal);
        CREATE VIRTUAL TABLE IF NOT EXISTS search USING fts5(tokens, content='', tokenize='unicode61', detail=full);
        """)
        let columns=Set(try run("PRAGMA table_info(files)").compactMap {$0["name"] as? String})
        if !columns.contains("excluded") {try exec("ALTER TABLE files ADD COLUMN excluded INTEGER NOT NULL DEFAULT 0")}
        if !columns.contains("body_state") {try exec("ALTER TABLE files ADD COLUMN body_state TEXT NOT NULL DEFAULT 'unknown'")}
        if !columns.contains("body_bytes") {try exec("ALTER TABLE files ADD COLUMN body_bytes INTEGER NOT NULL DEFAULT 0")}
        if !columns.contains("timings") {try exec("ALTER TABLE files ADD COLUMN timings TEXT NOT NULL DEFAULT '{}'")}
        try exec("CREATE INDEX IF NOT EXISTS files_root_queue ON files(excluded,status,root_id,size,id)")
    }
    deinit { sqlite3_close(db) }
    private func registerSearchOrdering() throws {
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
        },nil) == SQLITE_OK else {throw error()}
    }
    @discardableResult private func synchronized<T>(_ work: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try work() }
    private func error() -> WMError { .message(String(cString: sqlite3_errmsg(db))) }
    private func exec(_ sql: String) throws { if sqlite3_exec(db,sql,nil,nil,nil) != SQLITE_OK { throw error() } }
    @discardableResult private func run(_ sql: String, _ args: [Any] = []) throws -> [[String:Any]] {
        var stmt: OpaquePointer?; guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK else { throw error() }; defer { sqlite3_finalize(stmt) }
        for (i,a) in args.enumerated() {
            let p = Int32(i+1)
            switch a {
            case let s as String: sqlite3_bind_text(stmt,p,s,-1,transient)
            case let d as Data: _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt,p,$0.baseAddress,Int32(d.count),transient) }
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
            guard code == SQLITE_ROW else { throw error() }
            var row:[String:Any] = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt,i))
                switch sqlite3_column_type(stmt,i) {
                case SQLITE_INTEGER: row[name] = sqlite3_column_int64(stmt,i)
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(stmt,i)
                case SQLITE_BLOB: row[name] = Data(bytes:sqlite3_column_blob(stmt,i),count:Int(sqlite3_column_bytes(stmt,i)))
                case SQLITE_TEXT: row[name] = String(cString:sqlite3_column_text(stmt,i))
                default: break
                }
            }
            rows.append(row)
        }
        return rows
    }
    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do { let value = try body(); try exec("COMMIT"); return value }
        catch { try? exec("ROLLBACK"); throw error }
    }
    public func setting(_ key:String) -> String? { synchronized { (try? run("SELECT value FROM settings WHERE key=?",[key]).first?["value"]) as? String } }
    public func setSetting(_ key:String,_ value:String) throws { try synchronized { try run("INSERT INTO settings VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",[key,value]) } }
    public func addRoot(_ path:String) throws { try synchronized { try run("INSERT OR IGNORE INTO roots(path) VALUES(?)",[Paths.canonical(path)]) } }
    public func roots() throws -> [RootFolder] { try synchronized { try run("SELECT * FROM roots ORDER BY path").map { RootFolder(id:$0["id"] as! Int64,path:$0["path"] as! String,status:$0["status"] as! String,message:$0["message"] as! String) } } }
    public func rootStatus(_ id:Int64,_ status:String,_ message:String = "") throws { try synchronized { try run("UPDATE roots SET status=?,message=? WHERE id=?",[status,message,id]) } }
    public func markDirty(_ eventID:UInt64) throws { try synchronized { try run("UPDATE roots SET dirty=1,event_id=?",[String(eventID)]) } }
    public func checkpoint() { synchronized { _ = try? run("PRAGMA wal_checkpoint(PASSIVE)");sqlite3_db_release_memory(db) };wm_release_memory() }
    public func coverage(rootID:Int64?=nil) -> Coverage {synchronized {
        var value=Coverage(),args:[Any]=[];var scope=""
        if let rootID {scope=" WHERE root_id=?";args=[rootID]}
        for row in (try? run("SELECT status,excluded,body_state,(indexed_stamp!='') cached,COUNT(*) n FROM files"+scope+" GROUP BY status,excluded,body_state,cached",args)) ?? [] {
            let n=Int(row["n"] as! Int64)
            if row["excluded"] as? Int64 == 1 {value.excluded+=n;continue}
            value.states[row["status"] as! String,default:0]+=n
            switch row["body_state"] as? String {case "body":value.body+=n;case "empty":value.empty+=n;default:if row["cached"] as? Int64 == 1 {value.unknown+=n}}
        };return value
    }}
    public func setExcluded(_ id:Int64,_ value:Bool) throws {try synchronized {try run("UPDATE files SET excluded=? WHERE id=?",[value ? 1 : 0,id])}}
    public func backfillCoverage(limit:Int=20) throws -> Int {try synchronized {
        let ids=try run("SELECT id FROM files WHERE body_state='unknown' AND indexed_stamp!='' LIMIT ?",[limit]).compactMap {$0["id"] as? Int64}
        for id in ids {try autoreleasepool {
            var bytes=0,first=true
            try eachStoredChunk(id) {_,parts in for part in parts {if first {first=false;continue};bytes+=part.text.trimmingCharacters(in:.whitespacesAndNewlines).utf8.count}}
            try run("UPDATE files SET body_state=?,body_bytes=? WHERE id=?",[bytes>0 ? "body" : "empty",bytes,id])
        }};return ids.count
    }}
    public func stats() -> [String:Int] { synchronized { Dictionary(uniqueKeysWithValues: ((try? run("SELECT status,COUNT(*) n FROM files GROUP BY status")) ?? []).map { ($0["status"] as! String,Int($0["n"] as! Int64)) }) } }
    private func file(_ r:[String:Any]) -> FileRecord {
        FileRecord(id:r["id"] as! Int64,rootID:r["root_id"] as! Int64,path:r["path"] as! String,ext:r["ext"] as! String,stamp:r["stamp"] as! String,indexedStamp:r["indexed_stamp"] as! String,status:r["status"] as! String,warning:r["warning"] as! String,excluded:r["excluded"] as? Int64 == 1,bodyState:r["body_state"] as? String ?? "unknown",size:r["size"] as! Int64,modified:(r["modified"] as? Double) ?? Double(r["modified"] as? Int64 ?? 0),indexedAt:(r["indexed_at"] as? Double) ?? 0)
    }
    public func files(rootID:Int64) throws -> [FileRecord] { try synchronized { try run("SELECT * FROM files WHERE root_id=?",[rootID]).map(file) } }
    public func record(_ id:Int64) throws -> FileRecord? { try synchronized { try run("SELECT * FROM files WHERE id=?",[id]).first.map(file) } }
    @discardableResult public func discover(rootID:Int64,path:String,stamp:FileStamp) throws -> Bool {
        let path=Paths.canonical(path)
        return try synchronized {
            let old = try run("SELECT * FROM files WHERE path=?",[path]).first
            if let old, old["stamp"] as? String == stamp.key { return false }
            let status = stamp.dataless ? "cloud" : "queued"
            try transaction {
                try run("INSERT INTO files(root_id,path,ext,stamp,status,warning,size,modified) VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(path) DO UPDATE SET stamp=excluded.stamp,size=excluded.size,modified=excluded.modified,status=excluded.status,warning=excluded.warning,attempts=0",[rootID,path,URL(fileURLWithPath:path).pathExtension.lowercased(),stamp.key,status,stamp.dataless ? "文件未下载，仅检索文件名" : "",stamp.size,Double(stamp.modified)/1e9])
                if old == nil, let id = try run("SELECT id FROM files WHERE path=?",[path]).first?["id"] as? Int64 {
                    try insertChunks(id,[Segment("文件名",URL(fileURLWithPath:path).lastPathComponent)])
                }
            }
            return true
        }
    }
    public func queued(afterRoot:Int64=0) throws -> FileRecord? {try synchronized {
        try run("SELECT files.* FROM files JOIN roots ON roots.id=files.root_id WHERE files.status='queued' AND files.excluded=0 AND roots.status='online' ORDER BY CASE WHEN roots.id>? THEN 0 ELSE 1 END,roots.id,files.size,files.id LIMIT 1",[afterRoot]).first.map(file)
    }}
    public func setStatus(_ id:Int64,_ status:String,_ warning:String = "") throws { try synchronized { try run("UPDATE files SET status=?,warning=? WHERE id=?",[status,warning,id]) } }
    public func retryFailures(rootID:Int64?=nil) throws {try synchronized {
        try run("UPDATE files SET status='queued',attempts=0 WHERE excluded=0 AND status IN ('error','limited','partial')"+(rootID == nil ? "" : " AND root_id=?"),rootID.map {[$0]} ?? [])
    }}
    public func rebuild(rootID:Int64?=nil) throws {try synchronized {
        try run("UPDATE files SET status='queued',attempts=0 WHERE excluded=0 AND status!='cloud'"+(rootID == nil ? "" : " AND root_id=?"),rootID.map {[$0]} ?? [])
    }}
    public func record(path:String) throws -> FileRecord? {try synchronized {try run("SELECT * FROM files WHERE path=?",[Paths.canonical(path)]).first.map(file)}}
    public func queueParserUpgrade() throws {try synchronized {try transaction {
        guard setting("parserUpgrade") != "1.1.0" else {return}
        try run("UPDATE files SET status='queued' WHERE excluded=0 AND ((ext IN ('xlsx','xlsm','xltx','xltm') AND status='limited') OR (ext IN ('pptx','pptm','ppsx','ppsm','potx','potm') AND status='error' AND warning='幻灯片关系缺失'))")
        try setSetting("parserUpgrade","1.1.0")
    }}}
    public func recoverInterruptedWork() throws {try synchronized {try run("UPDATE files SET status='queued' WHERE status='parsing'")}}
    private func decode(_ data:Data) throws -> [Segment] {
        let raw = try (data as NSData).decompressed(using:.lzfse) as Data
        return try JSONDecoder().decode([Segment].self,from:raw)
    }
    private func eachStoredChunk(_ id:Int64,_ body:(Int64,[Segment]) throws -> Void) throws {
        var last:Int64=0
        while let row=try run("SELECT id,payload FROM chunks WHERE file_id=? AND id>? ORDER BY id LIMIT 1",[id,last]).first {
            last=row["id"] as! Int64
            try autoreleasepool {try body(last,decode(row["payload"] as! Data))}
        }
    }
    private func removeChunks(_ id:Int64,cancel:Cancellation?=nil) throws {
        try eachStoredChunk(id) {row,segments in
            try Budget.cancelled(cancel)
            try run("INSERT INTO search(search,rowid,tokens) VALUES('delete',?,?)",[row,try MatchEngine.indexedText(segments,cancel:cancel)])
        }
        try run("DELETE FROM chunks WHERE file_id=?",[id])
    }
    private func insertChunk(_ id:Int64,_ segments:[Segment],ordinal:Int,cancel:Cancellation?=nil) throws {
        let payload=try (JSONEncoder().encode(segments) as NSData).compressed(using:.lzfse) as Data
        try run("INSERT INTO chunks(file_id,ordinal,payload) VALUES(?,?,?)",[id,ordinal,payload])
        try run("INSERT INTO search(rowid,tokens) VALUES(?,?)",[sqlite3_last_insert_rowid(db),try MatchEngine.indexedText(segments,cancel:cancel)])
    }
    private func insertChunks(_ id:Int64,_ segments:[Segment]) throws {
        var ordinal=0
        try ParsedDocument(segments:segments,parser:"").forEachChunk {try insertChunk(id,$0,ordinal:ordinal);ordinal+=1}
    }
    public func commit(_ record:FileRecord, document:ParsedDocument,cancel:Cancellation?=nil) throws {
        try synchronized {try transaction {
            let started=Date();try Budget.cancelled(cancel)
            guard let fresh=try self.record(record.id),fresh.stamp==record.stamp,!fresh.excluded else {throw WMError.message("文件版本或排除设置已变化，等待重新核对")}
            try removeChunks(record.id,cancel:cancel)
            try insertChunk(record.id,[Segment("文件名",record.name)],ordinal:0)
            var ordinal=1,bytes=0
            try document.forEachChunk {parts in
                try Budget.cancelled(cancel)
                bytes+=parts.reduce(0){$0+$1.text.trimmingCharacters(in:.whitespacesAndNewlines).utf8.count}
                try insertChunk(record.id,parts,ordinal:ordinal,cancel:cancel);ordinal+=1
            }
            try Budget.cancelled(cancel)
            var timing=document.timings ?? [:];timing["commit_seconds"]=Date().timeIntervalSince(started)
            let json=String(data:try JSONEncoder().encode(timing),encoding:.utf8) ?? "{}"
            let status=document.limitReason != nil ? "limited" : document.partial || bytes==0 ? "partial" : "ready"
            var warnings=document.warnings
            if bytes==0 && !warnings.contains(where:{$0.contains("未提取到正文")}) {warnings.append("未提取到正文；仅可按文件名检索")}
            try run("UPDATE files SET indexed_stamp=?,status=?,warning=?,indexed_at=?,parser=?,attempts=0,body_state=?,body_bytes=?,timings=? WHERE id=?",[record.stamp,status,warnings.joined(separator:"；"),Date().timeIntervalSince1970,document.parser,bytes>0 ? "body" : "empty",bytes,json,record.id])
        }}
    }
    public func removeFile(_ id:Int64) throws { try synchronized { try transaction { try removeChunks(id); try run("DELETE FROM files WHERE id=?",[id]) } } }
    public func removeRoot(_ id:Int64) throws { try synchronized { try transaction { for f in try files(rootID:id) { try removeChunks(f.id) }; try run("DELETE FROM roots WHERE id=?",[id]) } } }
    public func segments(_ id:Int64) throws -> [Segment] {try synchronized {var result:[Segment]=[];try eachStoredChunk(id) {_,parts in result.append(contentsOf:parts)};return result}}
    public func search(_ options:SearchOptions,cancel:Cancellation = Cancellation()) throws -> SearchPage {
        let terms = MatchEngine.terms(options.query)
        guard terms.count <= 16, terms.allSatisfy({$0.unicodeScalars.count <= 256}) else { throw WMError.message("请使用不超过 16 个关键词，每个不超过 256 个字符") }
        var conditions = ["roots.status != 'denied'",options.onlyExcluded ? "files.excluded=1" : "files.excluded=0"], args:[Any] = []
        if let root = options.rootID { conditions.append("files.root_id=?"); args.append(root) }
        if options.onlyIssues { conditions.append("files.status IN ('error','limited','partial','cloud')") }
        if options.category != "全部类型" {
            let extensions = Formats.all.filter {Formats.matches($0,category:options.category)}.sorted()
            conditions.append("files.ext IN (" + extensions.map {_ in "?"}.joined(separator:",") + ")")
            args.append(contentsOf:extensions)
        }
        if !options.filename.isEmpty {
            conditions.append("instr(wenmi_normalized(wenmi_name(files.path)),?)>0")
            args.append(MatchEngine.normalized(options.filename).0)
        }
        if !terms.isEmpty {
            var checks:[String] = []
            for term in terms {
                checks.append("files.id IN (SELECT chunks.file_id FROM search JOIN chunks ON chunks.id=search.rowid WHERE search MATCH ?)")
                args.append("\"" + MatchEngine.tokens(term) + "\"")
            }
            conditions.append("("+checks.joined(separator:options.allTerms ? " AND " : " OR ")+")")
        }
        let order = options.sort.sqlOrder
        let sql = "SELECT files.* FROM files JOIN roots ON roots.id=files.root_id WHERE " + conditions.joined(separator:" AND ") + " ORDER BY " + order + " LIMIT 2001 OFFSET ?"
        args.append(options.offset)
        let candidates = try synchronized { try run(sql,args).map(file) }
        var results:[SearchResult] = [], scanned = 0, bytes = 0
        for f in candidates.prefix(2000) {
            if cancel.isCancelled { break }
            if results.count >= options.limit || bytes >= 24*1024*1024 { break }
            scanned += 1
            if access(f.path,R_OK) != 0 && (errno == EACCES || errno == EPERM) { continue }
            let snapshot: (FileRecord,[Segment])? = try autoreleasepool {try synchronized {
                guard let live = try record(f.id) else { return nil }
                return (live,try segments(f.id))
            }}
            guard let (live,parts) = snapshot, let hits = MatchEngine.match(parts,terms:terms,all:options.allTerms,cancel:cancel) else { continue }
            bytes += parts.reduce(0) { $0 + 96 + $1.location.utf8.count + $1.text.utf8.count }
            results.append(SearchResult(file:live,segments:parts,hits:hits))
        }
        return SearchPage(results:results,hasMore:scanned < candidates.count,checked:scanned,cancelled:cancel.isCancelled,nextOffset:options.offset+scanned)
    }
    public func integrity() throws -> String { try synchronized { (try run("PRAGMA integrity_check").first?.values.first as? String) ?? "unknown" } }
    #if DEBUG
    func constrainCapacityForTest() throws {try synchronized {let pages=try run("PRAGMA page_count").first?.values.first as? Int64 ?? 30;try exec("PRAGMA max_page_count=\(pages+2)")}}
    #endif
}

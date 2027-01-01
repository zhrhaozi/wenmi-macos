import Foundation
import CoreServices
import Darwin
import CPlatform

public struct IndexProgress:Sendable,Equatable {
    public var phase="等待添加文件夹";public var current="";public var paused=false;public var pausing=false;public var scanning=false;public var processed=0;public var error="";public var generation=0
    public var refreshMessage="";public var currentRoot:Int64?;public var changes=0
    // Snapshot-only scheduling state. File coverage does not include directory
    // reconciliation or maintenance that has not yet created file tasks.
    public var scanPending=false;public var maintenancePending=false;public var working=false
    public init() {}
}
public enum RetryOutcome: Sendable, Equatable {
    case queued
    case queuedWhilePaused
    case datalessNeedsDownload(path: String)
    case notFound
}

private final class ScanExclusionChecker {
    private let policy: ExclusionPolicy
    private var packageCache: [String: Bool] = [:]

    init(_ policy: ExclusionPolicy) {
        self.policy = policy
    }

    func excludes(_ path: String, root: String) -> Bool {
        let canonicalPath = Paths.canonical(path)
        let canonicalRoot = Paths.canonical(root)
        guard canonicalPath == canonicalRoot || canonicalPath.hasPrefix(canonicalRoot + "/") else { return true }
        let relative = String(canonicalPath.dropFirst(canonicalRoot.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let components = relative.components(separatedBy: "/")
        if components.contains(where: { $0.hasPrefix("~$") || $0.hasPrefix(".~") }) { return true }
        for rule in policy.rules {
            let expanded = (rule as NSString).expandingTildeInPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if rule.hasPrefix("/") || rule.hasPrefix("~/") {
                let absolute = Paths.canonical((rule as NSString).expandingTildeInPath)
                if canonicalPath == absolute || canonicalPath.hasPrefix(absolute + "/") { return true }
            } else if rule.contains("/") {
                if relative == expanded || relative.hasPrefix(expanded + "/") { return true }
            } else if components.contains(rule) { return true }
        }
        var parent = URL(fileURLWithPath: canonicalPath).deletingLastPathComponent()
        while parent.path != canonicalRoot && parent.path.hasPrefix(canonicalRoot + "/") {
            let key = parent.path
            let isPackage: Bool
            if let cached = packageCache[key] {
                isPackage = cached
            } else {
                isPackage = (try? parent.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
                packageCache[key] = isPackage
            }
            if isPackage { return true }
            parent.deleteLastPathComponent()
        }
        return false
    }
}

public final class Indexer:@unchecked Sendable {
    public let database:Database
    private let worker:URL
    private let stampReader: @Sendable (String) throws -> FileStamp
    private let queue=DispatchQueue(label:"com.local.wenmi.index",qos:.utility)
    private let lock=NSLock();private var progress=IndexProgress();private var running=false;private var requested=false;private var workPending=false;private var pendingPaths=Set<String>();private var fullScan=false;private var scanRoots=Set<Int64>();private var stopped=false;private var mode="安静";private var active:Cancellation?
    private var operations:[(String,Int64?)]=[];private var lastRoot:Int64=0
    private var watcher:FolderWatcher?;private var timer:DispatchSourceTimer?
    public convenience init(database:Database,worker:URL) {
        self.init(database:database,worker:worker,stampReader:{ try FileStamp.read($0) })
    }
    internal init(database:Database,worker:URL,stampReader:@escaping @Sendable (String) throws -> FileStamp) {
        self.database=database;self.worker=worker;self.stampReader=stampReader
        progress.paused=database.setting("paused")=="1";mode=database.setting("mode") ?? "安静"
        do {try database.recoverInterruptedWork()} catch {progress.error=error.localizedDescription;progress.paused=true}
        if progress.paused {progress.phase="索引已暂停 · 可继续上次任务"}
        if database.setting("parserUpgrade") != "1.1.0" {operations.append(("upgrade",nil))}
        if wm_no_materialize() != 0 {progress.error="系统未能启用禁止云文件隐式下载策略，索引已暂停";progress.paused=true}
    }
    private func protected<T>(_ work:()->T)->T {lock.lock();defer{lock.unlock()};return work()}
    public func snapshot()->IndexProgress {protected{
        var result=progress
        result.scanPending=requested;result.maintenancePending = !operations.isEmpty;result.working=running
        return result
    }}
    public func start(watching:Bool=true) {if watching {refreshWatcher()};requestScan();updateMaintenanceInterval()}
    public func updateMaintenanceInterval() {
        timer?.cancel();timer=nil
        let seconds=Double(database.setting("reconcileSeconds") ?? "86400") ?? 86400
        guard seconds>=60 else {return}
        let timer=DispatchSource.makeTimerSource(queue:.global(qos:.utility));timer.schedule(deadline:.now()+seconds,repeating:seconds);timer.setEventHandler{[weak self] in self?.requestScan()};timer.resume();self.timer=timer
    }
    public func shutdown() {protected{stopped=true;active?.cancel()};timer?.cancel();watcher?.stop();queue.sync {};database.checkpoint()}
    public func setMode(_ value:String) {protected{mode=value};try? database.setSetting("mode",value)}
    public func pause(_ value:Bool) {
        protected {
            progress.paused=value;progress.pausing=value && running
            if value {active?.cancel()}
            progress.phase=value ? (running ? "正在暂停 · 安全收回当前任务" : "索引已暂停") : "准备续建"
        }
        do {try database.setSetting("paused",value ? "1" : "0")} catch {protected{progress.error=error.localizedDescription}}
        if !value {schedule()}
    }
    public func requestScan(paths:[String]?=nil,eventID:UInt64=0,rootID:Int64?=nil) {
        var paths=paths?.map {Paths.canonical($0)}
        if let incoming=paths,!incoming.isEmpty {
            let roots=(try? database.roots()) ?? [],checker=ScanExclusionChecker(ExclusionPolicy(database.setting("exclusions") ?? ExclusionPolicy.defaults))
            paths=incoming.filter {path in
                roots.contains {root in
                    guard path==root.path || path.hasPrefix(root.path+"/") else {return false}
                    guard !checker.excludes(path,root:root.path) else {return false}
                    let ext=URL(fileURLWithPath:path).pathExtension.lowercased(),info=wm_file_info(path)
                    return info.error != 0 || info.mode & 0o170000 == 0o040000 || ext.isEmpty || Formats.all.contains(ext)
                }
            }
            if paths?.isEmpty == true {return}
        }
        do {try database.markDirty(eventID)} catch {protected{progress.error=error.localizedDescription}}
        protected {
            requested=true
            if let paths,!paths.isEmpty {pendingPaths.formUnion(paths)}
            else if let rootID {scanRoots.insert(rootID)} else {fullScan=true}
            if eventID==0 {progress.refreshMessage=rootID == nil ? "已安排刷新全部文件夹" : "已安排刷新所选文件夹"}
        };schedule()
    }
    public func retry(rootID:Int64?=nil) {protected{operations.append(("retry",rootID));active?.cancel()};schedule()}
    public func retryFile(_ id: Int64) throws -> RetryOutcome {
        guard let record = try database.record(id), !record.excluded else { return .notFound }
        do {
            let stamp = try stampReader(record.path)
            if stamp.dataless {
                try database.markCloud(id, stamp: stamp)
                protected { progress.generation += 1 }
                return .datalessNeedsDownload(path: record.path)
            }
        } catch {
            if record.status == "cloud" {
                try database.markCloud(id)
                protected { progress.generation += 1 }
                return .datalessNeedsDownload(path: record.path)
            }
            throw error
        }
        guard try database.retryFile(id) != nil else { return .notFound }
        let isPaused = protected { () -> Bool in
            progress.generation += 1
            if progress.paused { return true }
            workPending = true
            return false
        }
        if isPaused { return .queuedWhilePaused }
        schedule()
        return .queued
    }
    public func rebuild(rootID:Int64?=nil) {protected{operations.append(("rebuild",rootID));active?.cancel()};requestScan(rootID:rootID)}
    public func refreshWatcher() {
        watcher?.stop();let paths=((try? database.roots()) ?? []).map(\.path)
        watcher=FolderWatcher(paths:paths){[weak self] paths,id in self?.requestScan(paths:paths,eventID:id)}
    }
    private func schedule() {
        let begin=protected{()->Bool in if running || stopped || progress.paused {return false};running=true;return true}
        if begin {queue.async{[weak self] in self?.loop()}}
    }
    private func loop() {
        defer {
            protected {
                running=false;active=nil;progress.current="";progress.currentRoot=nil;progress.scanning=false;progress.pausing=false;progress.generation+=1
                if progress.paused {progress.phase="索引已暂停 · 未完成任务已保留"}
                else if progress.error.isEmpty {progress.phase="索引已就绪"}
            }
            if !snapshot().paused && database.coverage().pending>0 {protected{progress.phase="等待目录恢复 · 未完成任务已保留"}}
            database.checkpoint()
            if protected({(requested || !operations.isEmpty || workPending) && !stopped && !progress.paused}) {schedule()}
        }
        var externalPendingSince: Date? = nil
        while !protected({stopped || progress.paused}) {
            if ProcessInfo.processInfo.thermalState == .critical {protected{progress.phase="设备温度较高，等待降温"};Thread.sleep(forTimeInterval:0.5);continue}
            let scan=protected{()->(Bool,Bool,[String],Set<Int64>,[(String,Int64?)]) in
                let r=(requested,fullScan,Array(pendingPaths),scanRoots,operations)
                requested=false;fullScan=false;workPending=false;pendingPaths.removeAll();scanRoots.removeAll();operations.removeAll();return r
            }
            do {
                for operation in scan.4 {if operation.0=="upgrade" {try database.queueParserUpgrade()} else if operation.0=="retry" {try database.retryFailures(rootID:operation.1)} else {try database.rebuild(rootID:operation.1)}}
                if scan.0 {try autoreleasepool{try scanFolders(full:scan.1,paths:scan.2,selected:scan.3)}}
                if protected({stopped || progress.paused}) {break}
                let worked=try autoreleasepool{try processNext()}
                if worked {
                    externalPendingSince = nil
                } else {
                    if protected({requested || !operations.isEmpty || workPending}) {externalPendingSince = nil; continue}
                    // Migrate legacy coverage incrementally without loading the old corpus into memory.
                    let count=try autoreleasepool{try database.backfillCoverage(limit:20)}
                    if count>0 {externalPendingSince = nil; protected{progress.phase="核验旧索引正文覆盖";progress.generation+=1};continue}
                    if SemanticEmbedder.shared.isAvailable {
                        let vecCancel=Cancellation()
                        protected{active=vecCancel;if progress.paused || stopped {vecCancel.cancel()}}
                        let vecCount=try autoreleasepool{try database.backfillVectors(limit:4, cancel:vecCancel)}
                        protected{active=nil}
                        if vecCount>0 {externalPendingSince = nil; protected{progress.phase="构建本地语义向量";progress.generation+=1};continue}
                    }
                    if !protected({stopped || progress.paused}), try database.hasActivePendingWork() {
                        let now = Date()
                        if externalPendingSince == nil { externalPendingSince = now }
                        if now.timeIntervalSince(externalPendingSince!) < 135 {
                            Thread.sleep(forTimeInterval: 0.15)
                            continue
                        }
                    }
                    externalPendingSince = nil
                    break
                }
            } catch {protected{progress.error=error.localizedDescription;progress.phase="索引需要关注"};break}
        }
    }
    private func processNext() throws -> Bool {
        guard let file=try database.queued(afterRoot:lastRoot) else {return false}
        lastRoot=file.rootID
        // A resumed queue may run before a folder scan. Reconcile old identities
        // while the row is still queued, before claiming it for extraction.
        if FileStamp.legacyDevice(file.stamp) != nil, let stamp = try? stampReader(file.path) {
            try database.discover(rootID: file.rootID, path: file.path, stamp: stamp)
            return true
        }
        let age=Date().timeIntervalSince1970-file.modified
        if age<3 {Thread.sleep(forTimeInterval:min(3-age,0.2));return true}
        let cancel=Cancellation()
        protected{active=cancel;progress.phase="正在提取正文";progress.current=file.name;progress.currentRoot=file.rootID;progress.error="";if progress.paused || stopped {cancel.cancel()}}
        defer{protected{active=nil}}
        let resources=try database.url.deletingLastPathComponent().resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey])
        if let available=resources.volumeAvailableCapacityForImportantUsage,available<1024*1024*1024 {
            protected{progress.error="可用磁盘不足 1 GiB，已暂停新索引；已有内容仍可搜索"};pause(true);return false
        }
        try Budget.cancelled(cancel)
        guard try database.claimQueued(file.id, warning: file.warning, expectedStamp: file.stamp) else { return true }
        let started=Date()
        do {
            let before=try stampReader(file.path)
            if before.dataless {
                try database.markCloud(file.id, stamp: before)
                protected { progress.generation += 1 }
                return true
            }
            guard before.key==file.stamp else {try database.discover(rootID:file.rootID,path:file.path,stamp:before);return true}
            func consume(_ document:ParsedDocument) throws {
                try Budget.cancelled(cancel)
                let after=try stampReader(file.path)
                if after.dataless {
                    try database.markCloud(file.id, stamp: after)
                    return
                }
                guard before.key==after.key else {try database.discover(rootID:file.rootID,path:file.path,stamp:after);return}
                try database.commit(file,document:document,cancel:cancel)
            }
            if before.size<=512*1024 && (Formats.text.contains(file.ext) || ["csv","tsv"].contains(file.ext)) {
                let document=try DocumentParser.parse(URL(fileURLWithPath:file.path),formulas:false,compatibility:false);try consume(document)
            } else {try WorkerRunner.withDocument(URL(fileURLWithPath:file.path),worker:worker,formulas:database.setting("formulas")=="1",cancel:cancel,consume:consume)}
            protected{progress.processed+=1}
        } catch {
            if cancel.isCancelled {try database.setStatus(file.id,"queued",file.warning)}
            else {try database.setStatus(file.id,error.localizedDescription.contains("预算") ? "limited" : "error",error.localizedDescription)}
        }
        protected{progress.generation+=1}
        let elapsed=Date().timeIntervalSince(started)
        let delay=ProcessInfo.processInfo.isLowPowerModeEnabled ? min(1,max(0.05,elapsed*4)) : protected{mode=="安静" ? min(0.5,max(0.004,elapsed*2)) : mode=="均衡" ? min(0.15,elapsed*0.4) : 0.0}
        if delay>0 {let until=Date().addingTimeInterval(delay);while Date()<until && !cancel.isCancelled {Thread.sleep(forTimeInterval:0.02)}}
        return true
    }
    private func scanFolders(full:Bool,paths:[String],selected:Set<Int64>) throws {
        protected{progress.phase="正在刷新索引";progress.scanning=true;progress.changes=0;progress.error=""}
        defer{protected{progress.scanning=false;progress.generation+=1}}
        let fm=FileManager.default,checker=ScanExclusionChecker(ExclusionPolicy(database.setting("exclusions") ?? ExclusionPolicy.defaults))
        let roots=try database.roots()
        let label=full ? "全部文件夹" : selected.count==1 ? (roots.first(where:{selected.contains($0.id)}).map{URL(fileURLWithPath:$0.path).lastPathComponent} ?? "所选文件夹") : "变化目录"
        var changes=0,failed=false
        func removeOld(_ file:FileRecord) throws {
            // A newly discovered path may reuse a deleted maximum rowid in this same scan.
            guard let current=try database.record(file.id),current.path==file.path else {return}
            try database.removeFile(file.id);changes+=1
        }
        for root in roots {
            if protected({stopped || progress.paused}) {protected{requested=true;fullScan=true};return}
            let info=wm_file_info(root.path)
            if info.error != 0 || info.mode & 0o170000 != 0o040000 {
                try database.rootStatus(root.id,info.error==EACCES || info.error==EPERM ? "denied" : "offline",info.error==EACCES || info.error==EPERM ? "目录访问权限已撤销，缓存结果隐藏" : "目录离线或已移动，保留已有缓存");failed=true;continue
            }
            if info.flags & 0x40000000 != 0 {try database.rootStatus(root.id,"cloud","云端目录尚未下载，未展开");failed=true;continue}
            try database.rootStatus(root.id,"online")
            let isRootWideScan = full || selected.contains(root.id)
            var scopes=isRootWideScan ? [root.path] : paths.filter{$0==root.path || $0.hasPrefix(root.path+"/")}
            scopes.sort{$0.count<$1.count};var minimal:[String]=[]
            for p in scopes where !minimal.contains(where:{p==$0 || p.hasPrefix($0+"/")}) {minimal.append(p)}
            if minimal.isEmpty {continue}
            var allInRoot: [FileRecord]? = nil
            if isRootWideScan {
                let previous=try database.files(rootID:root.id)
                for f in previous {let excluded=checker.excludes(f.path,root:root.path);if f.excluded != excluded {try database.setExcluded(f.id,excluded);changes+=1}}
                allInRoot = previous
            }
            var checkedScopes=Set<String>()
            for rawScope in minimal where !checker.excludes(rawScope,root:root.path) {
                let info=wm_file_info(rawScope),recursive=info.mode & 0o170000 == 0o040000
                if info.error==ENOENT {
                    let underScope = try allInRoot?.filter { $0.path.hasPrefix(rawScope+"/") } ?? database.files(rootID: root.id, under: rawScope, directChildrenOnly: false)
                    for f in underScope where !f.excluded {try removeOld(f)}
                } else if info.error != 0 {failed=true;continue}
                // FSEvents may coalesce a rename into only its destination. Reconcile the parent
                // shallowly so old names disappear, without recursively walking unrelated subfolders.
                let scope=recursive ? rawScope : (rawScope as NSString).deletingLastPathComponent
                guard scope==root.path || scope.hasPrefix(root.path+"/"),checkedScopes.insert(scope+(recursive ? "/recursive" : "/shallow")).inserted else {continue}
                var seen=Set<String>(),complete=true
                let enumerator=fm.enumerator(at:URL(fileURLWithPath:scope),includingPropertiesForKeys:nil,options:recursive ? [.skipsPackageDescendants] : [.skipsPackageDescendants,.skipsSubdirectoryDescendants],errorHandler:{_,_ in complete=false;return true})
                guard let enumerator else {failed=true;continue}
                for case let url as URL in enumerator {
                    if protected({stopped || progress.paused}) {complete=false;protected{requested=true;scanRoots.insert(root.id)};break}
                    try autoreleasepool {
                        let path=Paths.canonical(url.path)
                        if checker.excludes(path,root:root.path) {enumerator.skipDescendants();return}
                        let info=wm_file_info(path)
                        if info.error != 0 {complete=false;enumerator.skipDescendants();return}
                        if info.mode & 0o170000 == 0o120000 {enumerator.skipDescendants();return}
                        if info.mode & 0o170000 == 0o040000 {if info.flags & 0x40000000 != 0 {enumerator.skipDescendants();complete=false};return}
                        guard Formats.all.contains(url.pathExtension.lowercased()) else {return}
                        seen.insert(path)
                        if try database.discover(rootID:root.id,path:path,stamp:try stampReader(path)) {changes+=1}
                    }
                }
                if complete {
                    let scopeCandidates = try allInRoot?.filter { recursive ? $0.path.hasPrefix(scope+"/") : ($0.path as NSString).deletingLastPathComponent==scope } ?? database.files(rootID: root.id, under: scope, directChildrenOnly: !recursive)
                    for f in scopeCandidates where !seen.contains(f.path) && !checker.excludes(f.path,root:root.path) {try removeOld(f)}
                }
                else {failed=true;try database.rootStatus(root.id,"online","部分目录不可读 / 未下载或扫描中断；保留旧索引")}
            }
        }
        protected{progress.changes=changes;progress.refreshMessage="刷新"+label+"：核对"+(failed ? "部分完成" : "完成")+" · 发现 \(changes) 项变化";if failed {progress.refreshMessage+=" · 请查看目录状态"}}
    }
}
final class FolderWatcher {
    private var stream:FSEventStreamRef?;private let queue=DispatchQueue(label:"com.local.wenmi.events",qos:.utility)
    private let callback:([String],UInt64)->Void
    init(paths:[String],callback:@escaping([String],UInt64)->Void) {
        self.callback=callback;guard !paths.isEmpty else {return}
        var context=FSEventStreamContext(version:0,info:Unmanaged.passUnretained(self).toOpaque(),retain:nil,release:nil,copyDescription:nil)
        stream=FSEventStreamCreate(nil,{_,info,count,raw,flags,ids in
            guard let info else {return};let owner=Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths=unsafeBitCast(raw,to:NSArray.self) as? [String] ?? []
            let lost=(0..<count).contains { (flags[$0] & UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped)) != 0 }
            owner.callback(lost ? [] : paths,count>0 ? ids[count-1] : 0)
        },&context,paths as CFArray,FSEventStreamEventId(kFSEventStreamEventIdSinceNow),3,UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot))
        if let stream {FSEventStreamSetDispatchQueue(stream,queue);FSEventStreamStart(stream)}
    }
    func stop() {if let stream {queue.sync {FSEventStreamStop(stream);FSEventStreamInvalidate(stream)};FSEventStreamRelease(stream);self.stream=nil}}
    deinit {stop()}
}

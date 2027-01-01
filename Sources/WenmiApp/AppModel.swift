import SwiftUI
import AppKit
import WenmiCore

@MainActor final class AppModel:ObservableObject {
    @Published var query="";@Published var filename="";@Published var category="全部类型";@Published var allTerms=true;@Published var semanticHybrid=false;@Published var rootID:Int64?;@Published var onlyIssues=false;@Published var issueKind="all";@Published var sort=SearchSort()
    @Published var vectorStatus:(vectorized:Int,eligible:Int)=(0,0)
    @Published var roots:[RootFolder]=[];@Published var results:[SearchResult]=[];@Published var selected:Int64?;@Published var stats:[String:Int]=[:];@Published var progress=IndexProgress()
    @Published var searching=false;@Published var hasMore=false;@Published var status="";@Published var message="";@Published var showSettings=false;@Published var mode="安静";@Published var exclusions="";@Published var formulas=false
    @Published var previewPage=0
    @Published var previewNavigation=PreviewNavigation()
    @Published private(set) var loadedPreview:PreviewSnapshot?
    @Published private(set) var loadingPreview=false
    private struct PreviewContext:Equatable {var fileID:Int64;var query:String;var allTerms:Bool;var semanticHybrid:Bool}
    private struct PreviewCacheKey:Hashable {var fileID:Int64;var indexedStamp:String;var indexedAt:Double;var query:String;var allTerms:Bool;var semanticHybrid:Bool}
    private struct PreviewCacheEntry {let key:PreviewCacheKey;let snapshot:PreviewSnapshot}
    private static let previewCacheCapacity=5
    private var previewContext:PreviewContext?
    private var resultQuery="";private var resultAllTerms=true;private var resultSemanticHybrid=false
    private var directPreviewCache:PreviewSnapshot?
    private var summaryPreviewCache:[PreviewCacheEntry]=[]
    private var previewTask:Task<Void,Never>?
    private var previewCancel=Cancellation()
    private var previewRequestToken:UInt64=0
    private var inFlightPreviewKey:PreviewCacheKey?
    private var pendingPreviewNavigation=false
    @Published var hitIndex=0;@Published var renderedMarkdown=false;@Published var history:[String]=[]
    @Published var reconcileSeconds="86400"
    @Published var coverage=Coverage();@Published var rootCoverages:[Int64:Coverage]=[:];@Published var onlyExcluded=false
    let database:Database;let indexer:Indexer;let dataURL:URL
    private var timer:DispatchSourceTimer?;private var searchTask:Task<Void,Never>?;private var cancel=Cancellation();private var generation = -1;private var nextOffset=0;private var lastSearch=Date.distantPast
    private var refreshTask:Task<Void,Never>?;private var refreshAgain=false;private var lastRefreshedProgress:IndexProgress?;private var lastCacheGeneration:Int?

    static func resolveDataURL(
        suppliedDataURL:URL?=nil,
        environment:[String:String]=ProcessInfo.processInfo.environment,
        isolatedTestBuild:Bool=DataDirGuardrail.isIsolatedTestBuild()
    ) throws -> URL {
        let candidate=suppliedDataURL ?? DataDirGuardrail.resolveUserPath(environment["WENMI_DATA_DIR"])
        return try DataDirGuardrail.validateDataDirectory(candidate,isolatedTestBuild:isolatedTestBuild)
    }

    static func makeValidated(
        dataURL suppliedDataURL:URL?=nil,
        environment:[String:String]=ProcessInfo.processInfo.environment,
        isolatedTestBuild:Bool=DataDirGuardrail.isIsolatedTestBuild(),
        startIndexing:Bool=true
    ) throws -> AppModel {
        let validated=try resolveDataURL(
            suppliedDataURL:suppliedDataURL,
            environment:environment,
            isolatedTestBuild:isolatedTestBuild
        )
        return try AppModel(validatedDataURL:validated,startIndexing:startIndexing)
    }

    init(validatedDataURL:URL,startIndexing:Bool=true) throws {
        dataURL=validatedDataURL
        database=try Database(url:dataURL.appendingPathComponent("index.sqlite"))
        let worker=Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("WenmiWorker")
        indexer=Indexer(database:database,worker:worker)
        mode=database.setting("mode") ?? "安静";exclusions=database.setting("exclusions") ?? ExclusionPolicy.defaults;formulas=database.setting("formulas")=="1"
        if database.setting("searchMode") == "semantic" { semanticHybrid = true }
        history=(database.setting("history") ?? "").components(separatedBy:"\n").filter {!$0.isEmpty}
        reconcileSeconds=database.setting("reconcileSeconds") ?? "86400"
        guard startIndexing else {return}
        refresh(force:true);indexer.start()
        let updates=DispatchSource.makeTimerSource(queue:.main);updates.schedule(deadline:.now(),repeating:0.8);updates.setEventHandler {[weak self] in Task {@MainActor in self?.refresh()}};updates.resume();timer=updates
    }

    convenience init(dataURL suppliedDataURL:URL?=nil,startIndexing:Bool=true) {
        do {
            let validated=try Self.resolveDataURL(suppliedDataURL:suppliedDataURL)
            try self.init(validatedDataURL:validated,startIndexing:startIndexing)
        } catch {
            fatalError("索引数据库无法打开：\(error.localizedDescription)")
        }
    }

    var selectedResult:SearchResult? {results.first {$0.id==selected}}
    var selectedPreview:PreviewSnapshot? {
        guard let result=selectedResult else {return nil}
        if !result.isSummaryOnly {
            if directPreviewCache?.result.revision != result.revision {directPreviewCache=PreviewSnapshot(result)}
            return directPreviewCache
        }
        guard let loadedPreview,loadedPreview.result.id==result.id else {return nil}
        return loadedPreview
    }
    var previewPages:[PreviewWindow] {selectedPreview?.pages ?? []}
    var total:Int {coverage.total}
    var ready:Int {coverage.body}
    var indexStatus:IndexStatusPresentation {IndexStatusPresentation(progress:progress,coverage:coverage,rootCount:roots.count,rootsNeedAttention:roots.contains{$0.status != "online" || !$0.message.isEmpty})}
    var issues:Int {["error","limited","partial","cloud"].reduce(0) {$0+(stats[$1] ?? 0)}}

    func refresh(force:Bool=false) {
        let fresh=indexer.snapshot()
        if progress != fresh {progress=fresh}
        if lastCacheGeneration != nil && lastCacheGeneration != fresh.generation {
            summaryPreviewCache.removeAll()
        }
        lastCacheGeneration=fresh.generation

        let needsDBRefresh=force || lastRefreshedProgress != fresh || roots.isEmpty
        if needsDBRefresh {
            lastRefreshedProgress=fresh
            if refreshTask != nil {
                refreshAgain=true
            } else {
                let db=database
                refreshTask=Task { [weak self] in
                    let payload=await Task.detached(priority:.utility) {
                        let coverages=try? db.allCoverages()
                        let folders=(try? db.roots()) ?? []
                        let vecCov=db.vectorCoverage()
                        return (coverages,folders,vecCov)
                    }.value
                    guard let self,!Task.isCancelled else {return}
                    if let (global,byRoot)=payload.0 {
                        if self.coverage != global {self.coverage=global}
                        if self.rootCoverages != byRoot {self.rootCoverages=byRoot}
                        if self.stats != global.states {self.stats=global.states}
                    }
                    if self.roots != payload.1 {self.roots=payload.1}
                    if self.vectorStatus != payload.2 {self.vectorStatus=payload.2}
                    self.refreshTask=nil
                    if self.refreshAgain {
                        self.refreshAgain=false
                        self.refresh(force:true)
                    }
                }
            }
        }
        if generation != progress.generation && !searching && Date().timeIntervalSince(lastSearch)>5 {generation=progress.generation;search()}
    }
    func addFolder() {
        let panel=NSOpenPanel();panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.allowsMultipleSelection=true;panel.prompt="添加到索引";panel.message="只读取所选目录；索引保存在本机，不会主动下载云端文件。"
        guard panel.runModal() == .OK else {return}
        do {
            for url in panel.urls {
                let path=url.standardizedFileURL.path
                if roots.contains(where:{path==$0.path || path.hasPrefix($0.path+"/") || $0.path.hasPrefix(path+"/")}) {message="已包含此目录或它的父 / 子目录：\(url.lastPathComponent)";continue}
                guard !dataURL.path.hasPrefix(path+"/") && path != "/" else {message="请选择具体文档目录，避免索引应用自己的数据";continue}
                try database.addRoot(path)
            }
            indexer.refreshWatcher();indexer.requestScan();refresh(force:true)
        } catch {message=error.localizedDescription}
    }
    func removeFolder(_ root:RootFolder) {
        let alert=NSAlert();alert.messageText="移除“\(URL(fileURLWithPath:root.path).lastPathComponent)”的索引？";alert.informativeText="仅移除此应用保存的索引和正文缓存。原文件不会改变。";alert.addButton(withTitle:"移除索引");alert.addButton(withTitle:"取消")
        if alert.runModal() == .alertFirstButtonReturn {do {try database.removeRoot(root.id);if rootID==root.id {rootID=nil};indexer.refreshWatcher();refresh(force:true);search()} catch {message=error.localizedDescription}}
    }
    func search(loadMore:Bool=false) {
        searchTask?.cancel();cancel.cancel();cancel=Cancellation();let token=cancel
        if !loadMore {nextOffset=0}
        var options=SearchOptions();options.query=query;options.filename=filename;options.category=category;options.allTerms=allTerms;options.semanticHybrid=semanticHybrid;options.rootID=rootID;options.onlyIssues=onlyIssues;options.issueKind=issueKind;options.onlyExcluded=onlyExcluded;options.sort=sort;options.offset=nextOffset;options.limit=100
        let db=database;searching=true;lastSearch=Date()
        searchTask=Task {
            do {
                if !loadMore {try await Task.sleep(nanoseconds:250_000_000)}
                let page=try await Task.detached(priority:.userInitiated) {try autoreleasepool {try db.searchSummaries(options,cancel:token)}}.value
                guard !Task.isCancelled,!token.isCancelled else {return}
                resultQuery=options.query;resultAllTerms=options.allTerms;resultSemanticHybrid=options.semanticHybrid
                if loadMore {let ids=Set(results.map(\.id));results.append(contentsOf:page.results.filter {!ids.contains($0.id)})} else {results=page.results}
                let liveVersions=Dictionary(uniqueKeysWithValues:results.map {($0.id,($0.file.indexedStamp,$0.file.indexedAt))})
                summaryPreviewCache.removeAll {entry in
                    guard let live=liveVersions[entry.key.fileID] else {return false}
                    return live.0 != entry.key.indexedStamp || live.1 != entry.key.indexedAt
                }
                hasMore=page.hasMore;nextOffset=page.nextOffset;searching=false
                status=page.hasMore ? "已显示 \(results.count) 个文件 · 可继续加载" : "\(results.count) 个文件"
                if let selected,!results.contains(where:{$0.id==selected}) {self.selected=nil}
                if self.selected==nil {self.selected=results.first?.id}
                updatePreview()
            } catch is CancellationError {} catch {if !token.isCancelled {searching=false;message=error.localizedDescription}}
        }
    }
    func submitted() {if !query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {history.removeAll {$0==query};history.insert(query,at:0);history=Array(history.prefix(12));try? database.setSetting("history",history.joined(separator:"\n"))};search()}
    func moveHit(_ delta:Int) {guard let r=selectedPreview?.result,!r.hits.isEmpty else {return};renderedMarkdown=false;hitIndex=(hitIndex+delta+r.hits.count)%r.hits.count;selectPreviewHit()}
    func updatePreview() {
        guard let selected=selectedResult else {
            cancelPreviewLoad()
            directPreviewCache=nil
            loadedPreview=nil
            previewContext=nil
            previewPage=0
            hitIndex=0
            pendingPreviewNavigation=false
            return
        }
        let context=PreviewContext(fileID:selected.id,query:resultQuery,allTerms:resultAllTerms,semanticHybrid:resultSemanticHybrid)
        let contextChanged=previewContext != context
        if contextChanged {
            if previewContext?.fileID != selected.id {renderedMarkdown=false}
            previewContext=context
            previewPage=0
            hitIndex=0
            pendingPreviewNavigation=true
        }

        if !selected.isSummaryOnly {
            cancelPreviewLoad()
            loadedPreview=nil
            if directPreviewCache?.result.revision != selected.revision {
                directPreviewCache=PreviewSnapshot(selected)
            }
            let navigate=pendingPreviewNavigation
            pendingPreviewNavigation=false
            if let snapshot=directPreviewCache {
                applyPreviewState(for:snapshot,navigate:navigate)
            }
            return
        }

        summaryPreviewCache.removeAll {
            $0.key.fileID==selected.id && ($0.key.indexedStamp != selected.file.indexedStamp || $0.key.indexedAt != selected.file.indexedAt)
        }
        let key=PreviewCacheKey(
            fileID:selected.id,
            indexedStamp:selected.file.indexedStamp,
            indexedAt:selected.file.indexedAt,
            query:resultQuery,
            allTerms:resultAllTerms,
            semanticHybrid:resultSemanticHybrid
        )
        if contextChanged || loadedPreview?.result.id != selected.id {
            loadedPreview=nil
        }
        if let cached=cachedSummaryPreview(for:key) {
            cancelPreviewLoad()
            loadedPreview=cached
            let navigate=pendingPreviewNavigation
            pendingPreviewNavigation=false
            applyPreviewState(for:cached,navigate:navigate)
            return
        }
        if loadingPreview && inFlightPreviewKey==key {return}

        cancelPreviewLoad()
        previewCancel=Cancellation()
        let cancelToken=previewCancel
        previewRequestToken &+= 1
        let token=previewRequestToken
        inFlightPreviewKey=key
        loadingPreview=true
        let db=database
        previewTask=Task { [weak self] in
            do {
                let loadedResult=try await Task.detached(priority:.userInitiated) {
                    try autoreleasepool {
                        try db.loadPreview(fileID:key.fileID,query:key.query,allTerms:key.allTerms,semanticHybrid:key.semanticHybrid,cancel:cancelToken)
                    }
                }.value
                guard let self,!Task.isCancelled,!cancelToken.isCancelled,self.previewRequestToken==token else {return}
                guard let current=self.selectedResult,current.isSummaryOnly,current.id==key.fileID,self.resultQuery==key.query,self.resultAllTerms==key.allTerms,self.resultSemanticHybrid==key.semanticHybrid else {return}
                self.inFlightPreviewKey=nil
                self.loadingPreview=false
                if let loadedResult {
                    let snapshot=PreviewSnapshot(loadedResult)
                    let actualKey=PreviewCacheKey(
                        fileID:loadedResult.id,
                        indexedStamp:loadedResult.file.indexedStamp,
                        indexedAt:loadedResult.file.indexedAt,
                        query:key.query,
                        allTerms:key.allTerms,
                        semanticHybrid:key.semanticHybrid
                    )
                    self.storeSummaryPreview(snapshot,for:actualKey)
                    self.loadedPreview=snapshot
                    let navigate=self.pendingPreviewNavigation
                    self.pendingPreviewNavigation=false
                    self.applyPreviewState(for:snapshot,navigate:navigate)
                } else {
                    self.loadedPreview=nil
                    self.pendingPreviewNavigation=false
                }
            } catch is CancellationError {} catch {
                guard let self,!Task.isCancelled,!cancelToken.isCancelled,self.previewRequestToken==token else {return}
                self.inFlightPreviewKey=nil
                self.loadingPreview=false
                self.message=error.localizedDescription
            }
        }
    }
    private func applyPreviewState(for snapshot:PreviewSnapshot,navigate:Bool) {
        let result=snapshot.result
        if !result.hits.indices.contains(hitIndex) {hitIndex=0}
        previewPage=min(max(0,previewPage),max(0,snapshot.pages.count-1))
        // A new search response is not a request to leave the user's reading
        // position. Only a different document/query or explicit navigation is.
        if navigate {selectPreviewHit()}
    }
    private func cancelPreviewLoad() {
        previewTask?.cancel()
        previewTask=nil
        previewCancel.cancel()
        previewRequestToken &+= 1
        inFlightPreviewKey=nil
        loadingPreview=false
    }
    private func cachedSummaryPreview(for key:PreviewCacheKey)->PreviewSnapshot? {
        guard let index=summaryPreviewCache.firstIndex(where:{$0.key==key}) else {return nil}
        let entry=summaryPreviewCache.remove(at:index)
        summaryPreviewCache.append(entry)
        return entry.snapshot
    }
    private func storeSummaryPreview(_ snapshot:PreviewSnapshot,for key:PreviewCacheKey) {
        summaryPreviewCache.removeAll {
            $0.key==key || ($0.key.fileID==key.fileID && ($0.key.indexedStamp != key.indexedStamp || $0.key.indexedAt != key.indexedAt))
        }
        summaryPreviewCache.append(PreviewCacheEntry(key:key,snapshot:snapshot))
        if summaryPreviewCache.count>Self.previewCacheCapacity {
            summaryPreviewCache.removeFirst(summaryPreviewCache.count-Self.previewCacheCapacity)
        }
    }
    func invalidatePreviewCache(fileID:Int64?=nil) {
        if let fileID {
            summaryPreviewCache.removeAll {$0.key.fileID==fileID}
        } else {
            summaryPreviewCache.removeAll()
        }
    }
    func showPreviewPage(_ page:Int) {
        pendingPreviewNavigation=false
        previewPage=min(max(0,page),max(0,previewPages.count-1))
        previewNavigation=PreviewNavigation(target:.beginning)
    }
    func selectHit(_ index:Int) {
        guard let result=selectedPreview?.result,result.hits.indices.contains(index) else {return}
        pendingPreviewNavigation=false
        hitIndex=index;renderedMarkdown=false;selectPreviewHit()
    }
    func selectPreviewHit() {
        previewNavigation=PreviewNavigation()
        guard let result=selectedPreview?.result,hitIndex>=0,hitIndex<result.hits.count else {return}
        if let page=previewPages.firstIndex(where:{$0.contains(result.hits[hitIndex])}) {previewPage=page}
    }
    func reveal(_ path:String) {NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:path)])}
    func open(_ path:String) {NSWorkspace.shared.open(URL(fileURLWithPath:path))}
    func copy(_ string:String) {NSPasteboard.general.clearContents();NSPasteboard.general.setString(string,forType:.string)}
    @discardableResult
    func retryFile(_ id:Int64)->RetryOutcome? {
        do {
            let outcome=try indexer.retryFile(id)
            switch outcome {
            case .queued:
                invalidatePreviewCache(fileID:id)
                refresh(force:true)
            case .queuedWhilePaused:
                invalidatePreviewCache(fileID:id)
                refresh(force:true)
                message="索引已暂停，已将该文件加入重试队列；恢复索引后将自动重新解析，不会自动解除暂停。"
            case .datalessNeedsDownload(let path):
                refresh(force:true)
                let name=URL(fileURLWithPath:path).lastPathComponent
                message="“\(name)”仍在云端（尚未下载到本地）。为避免触发隐式下载，已取消本次重试；请先在 Finder 中下载该文件后再重试。"
            case .notFound:
                refresh(force:true)
                message="未找到该文件记录，或该文件已被排除。"
            }
            return outcome
        } catch {
            message=error.localizedDescription
            return nil
        }
    }
    private static func normalizedExclusionRules(_ value:String)->[String] {
        value.components(separatedBy:.newlines).map {$0.trimmingCharacters(in:.whitespacesAndNewlines)}.filter {!$0.isEmpty}
    }
    func saveSettings() {
        do {
            let previousExclusions=database.setting("exclusions") ?? ExclusionPolicy.defaults
            let exclusionsChanged=Self.normalizedExclusionRules(exclusions) != Self.normalizedExclusionRules(previousExclusions)
            try database.setSetting("exclusions",exclusions)
            try database.setSetting("formulas",formulas ? "1" : "0")
            try database.setSetting("reconcileSeconds",reconcileSeconds)
            indexer.updateMaintenanceInterval()
            indexer.setMode(mode)
            if exclusionsChanged {indexer.requestScan()}
            showSettings=false
        } catch {message=error.localizedDescription}
    }
    func refreshIndex(all:Bool=false) {indexer.requestScan(rootID:all ? nil : rootID);refresh(force:true)}
    func rebuildIndex() {
        let alert=NSAlert();alert.messageText="重新提取"+(rootID == nil ? "全部文件夹" : "所选文件夹")+"的正文？"
        alert.informativeText="现有缓存会保留到新内容成功写入。此操作会重新解析全部未排除文件；只核对变化请用刷新索引。"
        alert.addButton(withTitle:"全量重建");alert.addButton(withTitle:"取消")
        if alert.runModal() == .alertFirstButtonReturn {invalidatePreviewCache();indexer.rebuild(rootID:rootID);showSettings=false}
    }
    func addExclusion() {
        let panel=NSOpenPanel();panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.allowsMultipleSelection=true;panel.prompt="排除此文件夹"
        if panel.runModal() == .OK {for url in panel.urls {let path=url.standardizedFileURL.path;if !exclusions.components(separatedBy:.newlines).contains(path) {exclusions+="\n"+path}}}
    }
    func stop() {timer?.cancel();refreshTask?.cancel();cancelPreviewLoad();searchTask?.cancel();cancel.cancel();indexer.shutdown()}
}

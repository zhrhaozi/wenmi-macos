import SwiftUI
import AppKit
import WenmiCore

@MainActor final class AppModel:ObservableObject {
    @Published var query="";@Published var filename="";@Published var category="全部类型";@Published var allTerms=true;@Published var rootID:Int64?;@Published var onlyIssues=false;@Published var sort=SearchSort()
    @Published var roots:[RootFolder]=[];@Published var results:[SearchResult]=[];@Published var selected:Int64?;@Published var stats:[String:Int]=[:];@Published var progress=IndexProgress()
    @Published var searching=false;@Published var hasMore=false;@Published var status="";@Published var message="";@Published var showSettings=false;@Published var mode="安静";@Published var exclusions="";@Published var formulas=false
    @Published var previewPage=0
    @Published var previewNavigation=PreviewNavigation()
    private struct PreviewContext:Equatable {var fileID:Int64;var query:String;var allTerms:Bool}
    private var previewContext:PreviewContext?
    private var resultQuery="";private var resultAllTerms=true
    private var previewCache:PreviewSnapshot?
    @Published var hitIndex=0;@Published var renderedMarkdown=false;@Published var history:[String]=[]
    @Published var reconcileSeconds="86400"
    @Published var coverage=Coverage();@Published var rootCoverages:[Int64:Coverage]=[:];@Published var onlyExcluded=false
    let database:Database;let indexer:Indexer;let dataURL:URL
    private var timer:DispatchSourceTimer?;private var searchTask:Task<Void,Never>?;private var cancel=Cancellation();private var generation = -1;private var nextOffset=0;private var lastSearch=Date.distantPast
    init(dataURL suppliedDataURL:URL?=nil,startIndexing:Bool=true) {
        let override=ProcessInfo.processInfo.environment["WENMI_DATA_DIR"]
        dataURL=suppliedDataURL ?? override.map {URL(fileURLWithPath:$0,isDirectory:true)} ?? FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Wenmi",isDirectory:true)
        do {database=try Database(url:dataURL.appendingPathComponent("index.sqlite"))} catch {fatalError("索引数据库无法打开：\(error.localizedDescription)")}
        let worker=Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("WenmiWorker")
        indexer=Indexer(database:database,worker:worker)
        mode=database.setting("mode") ?? "安静";exclusions=database.setting("exclusions") ?? ExclusionPolicy.defaults;formulas=database.setting("formulas")=="1"
        history=(database.setting("history") ?? "").components(separatedBy:"\n").filter {!$0.isEmpty}
        reconcileSeconds=database.setting("reconcileSeconds") ?? "86400"
        guard startIndexing else {return}
        refresh();indexer.start()
        let updates=DispatchSource.makeTimerSource(queue:.main);updates.schedule(deadline:.now(),repeating:0.8);updates.setEventHandler {[weak self] in Task {@MainActor in self?.refresh()}};updates.resume();timer=updates
    }
    var selectedResult:SearchResult? {results.first {$0.id==selected}}
    var selectedPreview:PreviewSnapshot? {
        guard let result=selectedResult else {previewCache=nil;return nil}
        if previewCache?.result.revision != result.revision {previewCache=PreviewSnapshot(result)}
        return previewCache
    }
    var previewPages:[PreviewWindow] {selectedPreview?.pages ?? []}
    var total:Int {coverage.total}
    var ready:Int {coverage.body}
    var indexStatus:IndexStatusPresentation {IndexStatusPresentation(progress:progress,coverage:coverage,rootCount:roots.count,rootsNeedAttention:roots.contains{$0.status != "online" || !$0.message.isEmpty})}
    var issues:Int {["error","limited","partial","cloud"].reduce(0) {$0+(stats[$1] ?? 0)}}
    func refresh() {
        let fresh=indexer.snapshot()
        if progress != fresh || roots.isEmpty {
            if progress != fresh {progress=fresh}
            let counts=database.coverage().states,folders=(try? database.roots()) ?? []
            coverage=database.coverage();rootCoverages=Dictionary(uniqueKeysWithValues:folders.map{($0.id,database.coverage(rootID:$0.id))})
            if stats != counts {stats=counts};if roots != folders {roots=folders}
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
            indexer.refreshWatcher();indexer.requestScan();refresh()
        } catch {message=error.localizedDescription}
    }
    func removeFolder(_ root:RootFolder) {
        let alert=NSAlert();alert.messageText="移除“\(URL(fileURLWithPath:root.path).lastPathComponent)”的索引？";alert.informativeText="仅移除此应用保存的索引和正文缓存。原文件不会改变。";alert.addButton(withTitle:"移除索引");alert.addButton(withTitle:"取消")
        if alert.runModal() == .alertFirstButtonReturn {do {try database.removeRoot(root.id);if rootID==root.id {rootID=nil};indexer.refreshWatcher();refresh();search()} catch {message=error.localizedDescription}}
    }
    func search(loadMore:Bool=false) {
        searchTask?.cancel();cancel.cancel();cancel=Cancellation();let token=cancel
        if !loadMore {nextOffset=0}
        var options=SearchOptions();options.query=query;options.filename=filename;options.category=category;options.allTerms=allTerms;options.rootID=rootID;options.onlyIssues=onlyIssues;options.onlyExcluded=onlyExcluded;options.sort=sort;options.offset=nextOffset;options.limit=100
        let db=database;searching=true;lastSearch=Date()
        searchTask=Task {
            do {
                if !loadMore {try await Task.sleep(nanoseconds:250_000_000)}
                let page=try await Task.detached(priority:.userInitiated) {try autoreleasepool {try db.search(options,cancel:token)}}.value
                guard !Task.isCancelled,!token.isCancelled else {return}
                resultQuery=options.query;resultAllTerms=options.allTerms
                if loadMore {let ids=Set(results.map(\.id));results.append(contentsOf:page.results.filter {!ids.contains($0.id)})} else {results=page.results}
                let retainedBytes=results.reduce(0){$0+$1.estimatedMemoryBytes}
                hasMore=page.hasMore && results.count<300 && retainedBytes<32*1024*1024;nextOffset=page.nextOffset;searching=false
                status=page.hasMore && !hasMore ? "已达本页内存预算，请缩小筛选范围" : page.hasMore ? "已显示 \(results.count) 个文件 · 可继续加载" : "\(results.count) 个文件"
                if let selected,!results.contains(where:{$0.id==selected}) {self.selected=nil}
                if self.selected==nil {self.selected=results.first?.id}
                updatePreview()
            } catch is CancellationError {} catch {if !token.isCancelled {searching=false;message=error.localizedDescription}}
        }
    }
    func submitted() {if !query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {history.removeAll {$0==query};history.insert(query,at:0);history=Array(history.prefix(12));try? database.setSetting("history",history.joined(separator:"\n"))};search()}
    func moveHit(_ delta:Int) {guard let r=selectedResult,!r.hits.isEmpty else {return};renderedMarkdown=false;hitIndex=(hitIndex+delta+r.hits.count)%r.hits.count;selectPreviewHit()}
    func updatePreview() {
        guard let preview=selectedPreview else {previewContext=nil;previewPage=0;return}
        let result=preview.result,context=PreviewContext(fileID:result.id,query:resultQuery,allTerms:resultAllTerms)
        let changed=previewContext != context
        if changed {
            if previewContext?.fileID != result.id {renderedMarkdown=false}
            previewContext=context;previewPage=0;hitIndex=0
        }
        if !result.hits.indices.contains(hitIndex) {hitIndex=0}
        previewPage=min(max(0,previewPage),max(0,preview.pages.count-1))
        // A new search response is not a request to leave the user's reading
        // position. Only a different document/query or explicit navigation is.
        if changed {selectPreviewHit()}
    }
    func showPreviewPage(_ page:Int) {
        previewPage=min(max(0,page),max(0,previewPages.count-1))
        previewNavigation=PreviewNavigation(target:.beginning)
    }
    func selectHit(_ index:Int) {
        guard let result=selectedResult,result.hits.indices.contains(index) else {return}
        hitIndex=index;renderedMarkdown=false;selectPreviewHit()
    }
    func selectPreviewHit() {
        previewNavigation=PreviewNavigation()
        guard let result=selectedResult,hitIndex>=0,hitIndex<result.hits.count else {return}
        if let page=previewPages.firstIndex(where:{$0.contains(result.hits[hitIndex])}) {previewPage=page}
    }
    func reveal(_ path:String) {NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:path)])}
    func open(_ path:String) {NSWorkspace.shared.open(URL(fileURLWithPath:path))}
    func copy(_ string:String) {NSPasteboard.general.clearContents();NSPasteboard.general.setString(string,forType:.string)}
    func saveSettings() {do {try database.setSetting("exclusions",exclusions);try database.setSetting("formulas",formulas ? "1" : "0");try database.setSetting("reconcileSeconds",reconcileSeconds);indexer.updateMaintenanceInterval();indexer.setMode(mode);indexer.requestScan();showSettings=false} catch {message=error.localizedDescription}}
    func refreshIndex(all:Bool=false) {indexer.requestScan(rootID:all ? nil : rootID);refresh()}
    func rebuildIndex() {
        let alert=NSAlert();alert.messageText="重新提取"+(rootID == nil ? "全部文件夹" : "所选文件夹")+"的正文？"
        alert.informativeText="现有缓存会保留到新内容成功写入。此操作会重新解析全部未排除文件；只核对变化请用刷新索引。"
        alert.addButton(withTitle:"全量重建");alert.addButton(withTitle:"取消")
        if alert.runModal() == .alertFirstButtonReturn {indexer.rebuild(rootID:rootID);showSettings=false}
    }
    func addExclusion() {
        let panel=NSOpenPanel();panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.allowsMultipleSelection=true;panel.prompt="排除此文件夹"
        if panel.runModal() == .OK {for url in panel.urls {let path=url.standardizedFileURL.path;if !exclusions.components(separatedBy:.newlines).contains(path) {exclusions+="\n"+path}}}
    }
    func stop() {timer?.cancel();cancel.cancel();indexer.shutdown()}
}

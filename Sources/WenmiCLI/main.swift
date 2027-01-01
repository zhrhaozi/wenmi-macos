import Foundation
import Darwin
import CPlatform
import WenmiCore

_ = wm_no_materialize()
let args=Array(CommandLine.arguments.dropFirst())
func argument(_ key:String) -> String? {guard let i=args.firstIndex(of:key),i+1<args.count else {return nil};return args[i+1]}
func emit(_ object:Any) throws {let data=try JSONSerialization.data(withJSONObject:object,options:[.prettyPrinted,.sortedKeys]);guard let s=String(data:data,encoding:.utf8) else {throw WMError.message("无法编码查询结果")};print(s)}
do {
    guard let command=args.first else {throw WMError.message("用法：wenmi-cli index <目录> --data <数据目录> | search <关键词> --data <数据目录> | inspect --data <数据目录> | parse <文件>")}
    if command=="parse" {
        guard args.count>1 else {throw WMError.message("缺少文件")}
        let worker=URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("WenmiWorker")
        let document=try WorkerRunner.parse(URL(fileURLWithPath:args[1]),worker:worker,formulas:args.contains("--formulas"))
        print(String(data:try JSONEncoder().encode(document),encoding:.utf8)!);exit(0)
    }
    let isolated=DataDirGuardrail.isIsolatedTestBuild()
    guard let rawDirectory=argument("--data"),let suppliedURL=DataDirGuardrail.resolveUserPath(rawDirectory) else {
        throw WMError.message(isolated ? "隔离测试包禁止使用默认数据目录，CLI 必须显式指定独立 --data 目录" : "CLI 要求明确指定 --data，避免操作正在运行的应用索引")
    }
    let dataURL=try DataDirGuardrail.validateDataDirectory(suppliedURL,isolatedTestBuild:isolated)
    let database=try Database(url:dataURL.appendingPathComponent("index.sqlite"))
    switch command {
    case "index":
        guard args.count>1 else {throw WMError.message("缺少目录")}
        let root=URL(fileURLWithPath:args[1]).standardizedFileURL.path
        try database.addRoot(root);try database.setSetting("paused","0")
        if args.contains("--fast") {try database.setSetting("mode","快速")}
        let worker=URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("WenmiWorker")
        let indexer=Indexer(database:database,worker:worker);indexer.start(watching:false);let start=Date()
        while Date().timeIntervalSince(start)<600 {
            Thread.sleep(forTimeInterval:0.25)
            let p=indexer.snapshot()
            if p.phase=="索引已就绪" {break}
            if p.paused || (!p.error.isEmpty && !p.working) {throw WMError.message(p.error)}
            if !p.working && !p.scanPending && !p.maintenancePending {
                let cov=database.coverage()
                if cov.pending==0 {break}
                let hasOfflineRoot=((try? database.roots()) ?? []).contains { $0.status != "online" }
                if hasOfflineRoot && (cov.states["parsing"] ?? 0)==0 && !((try? database.hasActivePendingWork()) ?? false) {break}
                if (cov.states["queued"] ?? 0)>0 && !hasOfflineRoot {indexer.requestScan()}
            }
        }
        indexer.shutdown();if let idle=Double(argument("--idle-seconds") ?? ""),idle>0,idle<=60 {database.checkpoint();Thread.sleep(forTimeInterval:idle)};try emit(["stats":database.stats(),"seconds":Date().timeIntervalSince(start),"integrity":try database.integrity(),"error":indexer.snapshot().error])
    case "search":
        var options=SearchOptions();options.query=args.count>1 && args[1] != "--data" ? args[1] : "";options.allTerms = !args.contains("--any");options.semanticHybrid = args.contains("--semantic");options.onlyIssues=args.contains("--issues")
        let page=try database.searchSummaries(options)
        let queryTerms=MatchEngine.terms(options.query)
        let items:[[String:Any]]=try page.results.map {r in
            if r.isSummaryOnly && r.hitCount == 0 && queryTerms.isEmpty {
                return ["path":r.file.path,"status":r.file.status,"warning":r.file.warning,"hits":0,"snippet":r.snippet,"locations":[String]()]
            }
            return try autoreleasepool {
                if let preview=try database.loadPreview(fileID:r.id,query:options.query,allTerms:options.allTerms,semanticHybrid:options.semanticHybrid) {
                    return ["path":preview.file.path,"status":preview.file.status,"warning":preview.file.warning,"hits":preview.hits.count,"snippet":preview.snippet,"locations":preview.hits.prefix(20).map {h in preview.segments[h.segment].location}]
                }
                return ["path":r.file.path,"status":r.file.status,"warning":r.file.warning,"hits":r.hitCount,"snippet":r.snippet,"locations":[String]()]
            }
        }
        try emit(["results":items,"hasMore":page.hasMore,"checked":page.checked,"semanticHybrid":options.semanticHybrid])
    case "inspect":
        let vec=database.vectorCoverage()
        try emit(["stats":database.stats(),"vectors":["vectorized":vec.vectorized,"eligible":vec.eligible],"integrity":try database.integrity(),"roots":try database.roots().map {["path":$0.path,"status":$0.status,"message":$0.message]}])
    default:throw WMError.message("未知命令")
    }
} catch {fputs(error.localizedDescription+"\n",stderr);exit(1)}

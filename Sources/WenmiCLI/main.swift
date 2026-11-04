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
    if command=="parse",args.count>1 {
        let worker=URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("WenmiWorker")
        let document=try WorkerRunner.parse(URL(fileURLWithPath:args[1]),worker:worker,formulas:args.contains("--formulas"))
        print(String(data:try JSONEncoder().encode(document),encoding:.utf8)!);exit(0)
    }
    guard let directory=argument("--data") else {throw WMError.message("CLI 要求明确指定 --data，避免操作正在运行的应用索引")}
    let database=try Database(url:URL(fileURLWithPath:directory).appendingPathComponent("index.sqlite"))
    switch command {
    case "index":
        guard args.count>1 else {throw WMError.message("缺少目录")}
        let root=URL(fileURLWithPath:args[1]).standardizedFileURL.path
        try database.addRoot(root);try database.setSetting("paused","0")
        if args.contains("--fast") {try database.setSetting("mode","快速")}
        let worker=URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("WenmiWorker")
        let indexer=Indexer(database:database,worker:worker);indexer.start();let start=Date()
        while Date().timeIntervalSince(start)<600 {
            Thread.sleep(forTimeInterval:0.25)
            let p=indexer.snapshot()
            if p.phase=="索引已就绪" {break}
            if p.paused {throw WMError.message(p.error)}
        }
        indexer.shutdown();if let idle=Double(argument("--idle-seconds") ?? ""),idle>0,idle<=60 {database.checkpoint();Thread.sleep(forTimeInterval:idle)};try emit(["stats":database.stats(),"seconds":Date().timeIntervalSince(start),"integrity":try database.integrity(),"error":indexer.snapshot().error])
    case "search":
        var options=SearchOptions();options.query=args.count>1 && args[1] != "--data" ? args[1] : "";options.allTerms = !args.contains("--any");options.onlyIssues=args.contains("--issues")
        let page=try database.search(options)
        try emit(["results":page.results.map {r in ["path":r.file.path,"status":r.file.status,"warning":r.file.warning,"hits":r.hits.count,"snippet":r.snippet,"locations":r.hits.prefix(20).map {h in r.segments[h.segment].location}] as [String:Any]},"hasMore":page.hasMore,"checked":page.checked])
    case "inspect":try emit(["stats":database.stats(),"integrity":try database.integrity(),"roots":try database.roots().map {["path":$0.path,"status":$0.status,"message":$0.message]}])
    default:throw WMError.message("未知命令")
    }
} catch {fputs(error.localizedDescription+"\n",stderr);exit(1)}

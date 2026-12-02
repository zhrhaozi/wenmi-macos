import Foundation
import Darwin
import CPlatform

public enum WorkerRunner {
    public static func parse(_ url:URL,worker:URL,formulas:Bool=false,cancel:Cancellation=Cancellation()) throws -> ParsedDocument {
        var result:ParsedDocument?
        try withDocument(url,worker:worker,formulas:formulas,cancel:cancel) {result=try $0.materialized()}
        return result!
    }
    public static func withDocument(_ url:URL,worker:URL,formulas:Bool=false,cancel:Cancellation=Cancellation(),consume:(ParsedDocument) throws -> Void) throws {
        try Budget.cancelled(cancel)
        let temp=FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-job-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:true);defer {try? FileManager.default.removeItem(at:temp)}
        let output=temp.appendingPathComponent("response.json"),log=temp.appendingPathComponent("worker.log")
        FileManager.default.createFile(atPath:log.path,contents:nil)
        let handle=try FileHandle(forWritingTo:log);defer {try? handle.close()}
        let p=Process();p.executableURL=worker;p.arguments=[url.path,output.path]+(formulas ? ["--formulas"] : []);p.standardOutput=handle;p.standardError=handle;p.qualityOfService = .background
        var environment=ProcessInfo.processInfo.environment;environment["TMPDIR"]=temp.path+"/";p.environment=environment
        let ended=DispatchSemaphore(value:0);p.terminationHandler={_ in ended.signal()}
        try p.run();let start=Date()
        while p.isRunning {
            let timeout=Date().timeIntervalSince(start)>120,overMemory=wm_resident_memory(p.processIdentifier)>768*1024*1024
            if cancel.isCancelled || timeout || overMemory {
                // The worker creates its own process group. Kill only this owned job and descendants.
                kill(-p.processIdentifier,SIGTERM);if p.isRunning {p.terminate()};Thread.sleep(forTimeInterval:0.15)
                kill(-p.processIdentifier,SIGKILL);if p.isRunning {kill(p.processIdentifier,SIGKILL)}
                p.waitUntilExit()
                throw WMError.message(cancel.isCancelled ? "解析已取消，等待续建" : (timeout ? "解析时间预算（120 秒）" : "解析进程树内存预算（768 MiB）"))
            }
            if ended.wait(timeout:.now()+0.05) == .success {break}
        }
        guard p.terminationStatus==0 else {throw WMError.message("独立解析器异常退出（\(p.terminationStatus)），文件已隔离")}
        guard let fileSize=(try? output.resourceValues(forKeys:[.fileSizeKey]))?.fileSize else {throw WMError.message("独立解析器未输出有效结果，文件已隔离")}
        guard fileSize<=96*1024*1024 else {throw WMError.message("独立解析器输出超过协议预算（96 MiB），文件已隔离")}
        let data=try Data(contentsOf:output)
        let response=try JSONDecoder().decode(WorkerResponse.self,from:data)
        try Budget.cancelled(cancel)
        if var document=response.document {
            if let path=document.segmentFile {
                let candidate=URL(fileURLWithPath:path).standardizedFileURL.resolvingSymlinksInPath()
                guard candidate.deletingLastPathComponent()==temp.standardizedFileURL.resolvingSymlinksInPath() else {throw WMError.message("解析器返回了无效分块路径")}
            }
            var timings=document.timings ?? [:];timings["worker_seconds"]=Date().timeIntervalSince(start);document.timings=timings
            try consume(document);return
        }
        throw WMError.message(response.error ?? "解析失败")
    }
}

import Foundation
import Darwin

enum Compatibility {
    static func parse(_ url:URL,formulas:Bool) throws -> ParsedDocument {
        let totalStart=Date()
        let ext=url.pathExtension.lowercased()
        if Formats.sheet.contains(ext) {
            let sibling=URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("WenmiSheets")
            if FileManager.default.isExecutableFile(atPath:sibling.path) {
                let temp=FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-sheets-"+UUID().uuidString,isDirectory:true)
                try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:true);defer {try? FileManager.default.removeItem(at:temp)}
                let output=temp.appendingPathComponent("result.json"),log=temp.appendingPathComponent("stderr")
                FileManager.default.createFile(atPath:output.path,contents:nil);FileManager.default.createFile(atPath:log.path,contents:nil)
                let out=try FileHandle(forWritingTo:output),err=try FileHandle(forWritingTo:log);defer {try? out.close();try? err.close()}
                let p=Process();p.executableURL=sibling;p.arguments=[url.path,formulas ? "formulas" : "values"];p.standardOutput=out;p.standardError=err
                try p.run();p.waitUntilExit()
                if p.terminationStatus==0 {return try JSONDecoder().decode(ParsedDocument.self,from:Data(contentsOf:output))}
                throw WMError.message("表格格式未识别 / 加密或损坏："+(String(data:(try? Data(contentsOf:log)) ?? Data(),encoding:.utf8) ?? "解析失败").prefix(350))
            }
            throw WMError.message("缺少表格兼容解析器；未通过转换软件重算公式")
        }
        guard Formats.word.contains(ext) || Formats.slide.contains(ext) else {throw WMError.message("未找到匹配的兼容解析器")}
        let engine="/Applications/LibreOffice.app/Contents/MacOS/soffice"
        let temp=FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-compat-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:true);defer {try? FileManager.default.removeItem(at:temp)}
        let input=temp.appendingPathComponent("input."+ext),outdir=temp.appendingPathComponent("out",isDirectory:true),profile=temp.appendingPathComponent("profile",isDirectory:true)
        try FileManager.default.copyItem(at:url,to:input)
        try FileManager.default.createDirectory(at:outdir,withIntermediateDirectories:true)
        try FileManager.default.createDirectory(at:profile.appendingPathComponent("user"),withIntermediateDirectories:true)
        let config="""
        <?xml version="1.0" encoding="UTF-8"?><oor:items xmlns:oor="http://openoffice.org/2001/registry"><item oor:path="/org.openoffice.Office.Common/Security/Scripting"><prop oor:name="DisableMacrosExecution" oor:op="fuse"><value>true</value></prop><prop oor:name="MacroSecurityLevel" oor:op="fuse"><value>3</value></prop></item><item oor:path="/org.openoffice.Office.Writer/Content/Update"><prop oor:name="Link" oor:op="fuse"><value>0</value></prop></item></oor:items>
        """
        try config.write(to:profile.appendingPathComponent("user/registrymodifications.xcu"),atomically:true,encoding:.utf8)
        let prepared=Date()
        // The system converter avoids starting an office suite for ordinary legacy Word files.
        // It reads only a temporary copy, cannot access the network, and is killed with the owned worker.
        if ["doc","dot"].contains(ext),let expected=LegacyWordGate.mainStoryLength(input),let text=try? systemWord(input,temp:temp),text.utf16.count>=expected-1,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            var result=ParsedDocument(segments:[Segment("旧版 Word 正文",text)],parser:"系统 Word 轻量提取",warnings:["只读临时副本；仅对结构核验无附属正文的旧 Word 启用轻量提取；复杂排版仍请核对原文"],partial:true)
            result.timings=["prepare_seconds":prepared.timeIntervalSince(totalStart),"system_word_seconds":Date().timeIntervalSince(prepared)]
            return result
        }
        guard FileManager.default.isExecutableFile(atPath:engine) else {throw WMError.message("此旧版格式需要本机 LibreOffice；常见新格式无需此依赖")}
        let conversionStart=Date()
        let target=Formats.slide.contains(ext) ? "pptx:Impress MS PowerPoint 2007 XML" : "docx:Office Open XML Text"
        let log=temp.appendingPathComponent("conversion.log");FileManager.default.createFile(atPath:log.path,contents:nil)
        let handle=try FileHandle(forWritingTo:log);defer {try? handle.close()}
        let sandbox="""
        (version 1)
        (allow default)
        (deny network* (remote ip))
        (deny file-read-data (subpath "/Users") (subpath "/Volumes"))
        (deny file-write* (subpath "/Users") (subpath "/Volumes"))
        """
        let p=Process();p.executableURL=URL(fileURLWithPath:"/usr/bin/sandbox-exec");p.currentDirectoryURL=temp
        p.arguments=["-p",sandbox,engine,"-env:UserInstallation="+profile.absoluteString,"--headless","--nologo","--nodefault","--norestore","--nofirststartwizard","--convert-to",target,"--outdir",outdir.path,input.path]
        var environment=ProcessInfo.processInfo.environment;environment["HOME"]=temp.path;environment["TMPDIR"]=temp.path+"/";environment["SAL_USE_VCLPLUGIN"]="svp";p.environment=environment;p.standardOutput=handle;p.standardError=handle
        try p.run();p.waitUntilExit()
        let output=outdir.appendingPathComponent("input."+(Formats.slide.contains(ext) ? "pptx" : "docx"))
        guard p.terminationStatus==0,FileManager.default.fileExists(atPath:output.path) else {
            throw WMError.message("兼容解析未成功（退出状态 \(p.terminationStatus)）；可能为加密、损坏或不支持的 WPS 二进制格式。"+(String(data:(try? Data(contentsOf:log)) ?? Data(),encoding:.utf8) ?? "").suffix(300))
        }
        let conversionEnd=Date()
        var result=try DocumentParser.parse(output,formulas:formulas,compatibility:false)
        result.parser="LibreOffice 独立兼容进程 → "+result.parser
        result.warnings.append("由只读临时副本转换；复杂对象 / 旧格式结构可能缺失，请核对原文")
        result.timings=["prepare_seconds":prepared.timeIntervalSince(totalStart),"conversion_seconds":conversionEnd.timeIntervalSince(conversionStart),"converted_parse_seconds":Date().timeIntervalSince(conversionEnd)]
        result.partial=true // A successful conversion is not proof of faithful full coverage.
        return result
    }
    static func systemWord(_ input:URL,temp:URL) throws -> String {
        let output=temp.appendingPathComponent("system-word.txt"),log=temp.appendingPathComponent("system-word.log")
        FileManager.default.createFile(atPath:log.path,contents:nil)
        let handle=try FileHandle(forWritingTo:log);defer{try? handle.close()}
        let sandbox="(version 1)(allow default)(deny network* (remote ip))(deny file-read-data (subpath \"/Users\") (subpath \"/Volumes\"))(deny file-write* (subpath \"/Users\") (subpath \"/Volumes\"))"
        let p=Process();p.executableURL=URL(fileURLWithPath:"/usr/bin/sandbox-exec")
        p.arguments=["-p",sandbox,"/usr/bin/textutil","-convert","txt","-encoding","UTF-8","-output",output.path,input.path];p.standardOutput=handle;p.standardError=handle
        try p.run();let start=Date()
        while p.isRunning && Date().timeIntervalSince(start)<8 {Thread.sleep(forTimeInterval:0.03)}
        if p.isRunning {p.terminate();Thread.sleep(forTimeInterval:0.1);if p.isRunning {kill(p.processIdentifier,SIGKILL)};p.waitUntilExit();throw WMError.message("系统旧 Word 解析超时，回退兼容引擎")}
        guard p.terminationStatus==0,let size=(try? output.resourceValues(forKeys:[.fileSizeKey]))?.fileSize,size<=Budget.textBytes else {throw WMError.message("系统旧 Word 提取未成功，回退兼容引擎")}
        return try String(contentsOf:output,encoding:.utf8)
    }
}

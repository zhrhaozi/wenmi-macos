import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import CPlatform

final class ZipContainer {
    struct Entry { var method:UInt16; var flags:UInt16; var compressed:Int; var size:Int; var offset:Int;var crc:UInt32 }
    let data:Data; private var expanded=0; var entries:[String:Entry] = [:]
    init(_ url:URL) throws {
        data = try Data(contentsOf:url,options:.mappedIfSafe)
        guard data.count >= 22 else {throw WMError.message("ZIP 容器被截断或文件头损坏")}
        guard data.count <= 512*1024*1024 else { throw WMError.message("容器大小超出首版解析预算（512 MB）") }
        var end:Int?
        for p in stride(from:data.count-22,through:max(0,data.count-65557),by:-1) { if u32(p) == 0x06054b50 { end=p; break } }
        guard let e=end else { throw WMError.message("ZIP 容器损坏或不是受支持的文档") }
        let count=Int(u16(e+10)), start=Int(u32(e+16))
        guard count < 20000, count != 65535, start < data.count else { throw WMError.message("容器条目过多或使用 ZIP64，暂不能完整解析") }
        var p=start
        for _ in 0..<count {
            guard p+46 <= data.count, u32(p) == 0x02014b50 else { throw WMError.message("容器目录损坏") }
            let compressed=Int(u32(p+20)), size=Int(u32(p+24)), nameLen=Int(u16(p+28)), extra=Int(u16(p+30)), comment=Int(u16(p+32))
            guard p+46+nameLen+extra+comment <= data.count else { throw WMError.message("容器中央目录被截断") }
            guard let name=String(data:data.subdata(in:p+46..<p+46+nameLen),encoding:.utf8), entries[name] == nil else { throw WMError.message("容器路径编码或重复条目异常") }
            entries[name]=Entry(method:u16(p+10),flags:u16(p+8),compressed:compressed,size:size,offset:Int(u32(p+42)),crc:u32(p+16))
            p += 46+nameLen+extra+comment
        }
    }
    func u16(_ p:Int) -> UInt16 { guard p>=0,p+2<=data.count else {return 0}; return UInt16(data[p]) | UInt16(data[p+1])<<8 }
    func u32(_ p:Int) -> UInt32 { UInt32(u16(p)) | UInt32(u16(p+2))<<16 }
    func read(_ name:String) throws -> Data {
        guard let e=entries[name] else { throw WMError.message("文档缺少 \(name)") }
        try reserve(e,streaming:false)
        guard e.flags & 1 == 0 else { throw WMError.message("文件已加密，需要解密副本后索引") }
        let p=e.offset
        guard p+30<=data.count,u32(p)==0x04034b50 else {throw WMError.message("容器条目头损坏")}
        let start=p+30+Int(u16(p+26))+Int(u16(p+28))
        guard start>=0,start+e.compressed<=data.count else {throw WMError.message("容器数据被截断")}
        let src=data.subdata(in:start..<start+e.compressed)
        func validated(_ result:Data) throws -> Data {let crc=result.withUnsafeBytes {wm_crc32($0.bindMemory(to:UInt8.self).baseAddress,$0.count)};guard crc==e.crc else {throw WMError.message("容器 CRC 校验失败，内容可能损坏")};return result}
        if e.method==0 { guard src.count==e.size else {throw WMError.message("容器长度不一致")}; return try validated(src) }
        guard e.method==8 else {throw WMError.message("不支持的容器压缩方式 \(e.method)")}
        if e.size==0 {return try validated(Data())}
        var output=Data(count:e.size)
        let result=output.withUnsafeMutableBytes { dst in src.withUnsafeBytes { s in wm_inflate(s.bindMemory(to:UInt8.self).baseAddress,s.count,dst.bindMemory(to:UInt8.self).baseAddress,dst.count) } }
        guard result==0 else {throw WMError.message("文档解压失败或内容被截断")}
        return try validated(output)
    }
    private func reserve(_ entry:Entry,streaming:Bool) throws {
        let cap=streaming ? 384*1024*1024 : 96*1024*1024
        guard entry.size<=cap else {throw WMError.message("ZIP 单条目展开字节预算（\(cap/1024/1024) MiB）")}
        guard entry.compressed==0 ? entry.size==0 : entry.size/max(1,entry.compressed)<=2000 else {throw WMError.message("ZIP 条目压缩比预算（2000 倍）")}
        expanded+=entry.size
        guard expanded<=512*1024*1024 else {throw WMError.message("实际读取条目的累计展开字节预算（512 MiB）")}
    }
    func withXMLStream<T>(_ name:String,_ body:(InputStream) throws -> T) throws -> T {
        guard let e=entries[name] else {throw WMError.message("文档缺少 \(name)")}
        try reserve(e,streaming:true)
        guard e.flags & 1 == 0 else {throw WMError.message("文件已加密，需要解密副本后索引")}
        let p=e.offset
        guard p>=0,p+30<=data.count,u32(p)==0x04034b50 else {throw WMError.message("容器条目头损坏")}
        let start=p+30+Int(u16(p+26))+Int(u16(p+28))
        guard start>=0,start+e.compressed<=data.count else {throw WMError.message("容器数据被截断")}
        guard e.method==0 || e.method==8 else {throw WMError.message("不支持的容器压缩方式")}
        let temp=FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-xml-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:temp)}
        let code=data.withUnsafeBytes {raw in wm_extract_zip(raw.bindMemory(to:UInt8.self).baseAddress!.advanced(by:start),e.compressed,temp.path,e.size,e.crc,Int32(e.method))}
        guard code==0 else {throw WMError.message(code == -1 ? "临时解析空间写入失败" : "容器解压长度或 CRC 校验失败，内容可能损坏")}
        // Inspect bounded byte windows before the SAX parser; also catches UTF-16/32 declarations.
        let check=try FileHandle(forReadingFrom:temp);defer{try? check.close()}
        var tail=Data()
        while let data=try check.read(upToCount:65536),!data.isEmpty {
            var window=tail;window.append(contentsOf:data.filter{$0 != 0})
            guard window.range(of:Data("<!DOCTYPE".utf8))==nil,window.range(of:Data("<!ENTITY".utf8))==nil else {throw WMError.message("文档含不允许的 XML 实体或 DTD 声明")}
            tail=Data(window.suffix(64))
        }
        guard let stream=InputStream(url:temp) else {throw WMError.message("无法打开临时 XML 数据流")}
        return try body(stream)
    }
    func xml(_ name:String) throws -> XMLNode {try XMLTree.parse(read(name))}
}

final class XMLNode {
    let name:String; let attributes:[String:String]; let namespace:String; let namespaces:[String:String]; var children:[XMLNode]=[]; var ownText=""
    // Ordered content preserves text around child elements.
    var content:[Any]=[]
    init(_ name:String,_ attributes:[String:String],namespaces:[String:String]=[:]) {
        var ns=namespaces
        for (key,value) in attributes where key=="xmlns" || key.hasPrefix("xmlns:") {ns[key=="xmlns" ? "" : String(key.dropFirst(6))]=value}
        self.namespaces=ns
        let pieces=name.split(separator:":");self.name=pieces.last.map(String.init) ?? name
        self.namespace=ns[pieces.count>1 ? String(pieces[0]) : ""] ?? ""
        self.attributes=attributes
    }
    func relationshipID() -> String? {
        attributes.first {key,_ in
            let parts=key.split(separator:":")
            guard parts.count==2,parts[1]=="id",let uri=namespaces[String(parts[0])] else {return false}
            return uri=="http://schemas.openxmlformats.org/officeDocument/2006/relationships" || uri=="http://purl.oclc.org/ooxml/officeDocument/relationships"
        }?.value
    }
    func attr(_ key:String) -> String? {attributes[key] ?? attributes.first(where:{$0.key.split(separator:":").last.map(String.init)==key})?.value}
    var text:String {
        if name=="s" {return String(repeating:" ",count:min(Int(attr("c") ?? "1") ?? 1,1000))}
        if name=="tab" {return "\t"}; if name=="line-break" || name=="br" {return "\n"}
        return content.map { ($0 as? String) ?? ($0 as? XMLNode)?.text ?? "" }.joined()
    }
    func all(_ name:String) -> [XMLNode] { children.flatMap { ($0.name==name ? [$0] : []) + $0.all(name) } }
    func child(_ name:String) -> XMLNode? {children.first {$0.name==name}}
}
final class XMLTree:NSObject,XMLParserDelegate {
    var stack:[XMLNode]=[]; var root:XMLNode?; var nodes=0; var failure:Error?
    static func parse(_ data:Data) throws -> XMLNode {
        // Reject DTD/entity declarations; never resolve external entities.
        let prefix=String(data:data,encoding:.utf8) ?? ""
        guard !prefix.contains("<!DOCTYPE"),!prefix.contains("<!ENTITY") else {throw WMError.message("文档含不允许的 XML 实体声明")}
        let delegate=XMLTree(), parser=XMLParser(data:data); parser.delegate=delegate; parser.shouldResolveExternalEntities=false
        guard parser.parse(),let root=delegate.root,delegate.failure==nil else {throw delegate.failure ?? WMError.message("XML 文档损坏：\(parser.parserError?.localizedDescription ?? "结构无效")")}
        return root
    }
    func parser(_ parser:XMLParser,didStartElement elementName:String,namespaceURI:String?,qualifiedName qName:String?,attributes attributeDict:[String:String]) {
        nodes += 1
        if nodes>500000 || stack.count>128 {failure=WMError.message("XML 节点 / 深度预算（500000 节点 / 128 层）");parser.abortParsing();return}
        let node=XMLNode(elementName,attributeDict,namespaces:stack.last?.namespaces ?? [:])
        if let parent=stack.last {parent.children.append(node);parent.content.append(node)} else {root=node}
        stack.append(node)
    }
    func parser(_ parser:XMLParser,foundCharacters string:String) {stack.last?.content.append(string)}
    func parser(_ parser:XMLParser,foundCDATA CDATABlock:Data) {if let s=String(data:CDATABlock,encoding:.utf8) {stack.last?.content.append(s)}}
    func parser(_ parser:XMLParser,didEndElement elementName:String,namespaceURI:String?,qualifiedName qName:String?) {if !stack.isEmpty {stack.removeLast()}}
}

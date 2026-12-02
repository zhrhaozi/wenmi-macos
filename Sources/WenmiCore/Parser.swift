import Foundation
import AppKit
import PDFKit
import CoreFoundation

public enum DocumentParser {
    public static let version="native-1.1.0"
    public static func parse(_ url:URL,formulas:Bool=false,compatibility:Bool=true,spoolDirectory:URL?=nil) throws -> ParsedDocument {
        let stamp=try FileStamp.read(url.path)
        guard !stamp.dataless else {throw WMError.message("文件尚未下载；没有读取云端正文")}
        guard stamp.size <= 512*1024*1024 else {throw WMError.message("文件超过首版单文件预算（512 MB）")}
        let ext=url.pathExtension.lowercased()
        guard Formats.all.contains(ext) else {throw WMError.message("不支持的文件扩展名")}
        let handle=try FileHandle(forReadingFrom:url); let head=try handle.read(upToCount:16) ?? Data(); try handle.close()
        if head.starts(with:[0xd0,0xcf,0x11,0xe0]) {
            let h=try FileHandle(forReadingFrom:url);let sample=try h.read(upToCount:1024*1024) ?? Data();try h.close()
            if let marker="EncryptedPackage".data(using:.utf16LittleEndian),sample.range(of:marker) != nil {throw WMError.message("Office 文件已加密，需要提供解密副本")}
        }
        var result:ParsedDocument
        if head.starts(with:[0x50,0x4b,0x03,0x04]) {
            let zip=try ZipContainer(url)
            if zip.entries["word/document.xml"] != nil {result=try word(zip)}
            else if zip.entries["xl/workbook.xml"] != nil {result=try streamingWorkbook(zip,formulas:formulas,directory:spoolDirectory)}
            else if zip.entries["ppt/presentation.xml"] != nil {result=try presentation(zip)}
            else if zip.entries["content.json"] != nil {result=try xmindJSON(zip)}
            else if zip.entries["content.xml"] != nil {
                let content=try zip.xml("content.xml")
                if content.name=="xmap-content" {result=try xmindXML(content)} else {result=try openDocument(content)}
            } else if zip.entries["xl/workbook.bin"] != nil,compatibility {result=try Compatibility.parse(url,formulas:formulas)}
            else {throw WMError.message("容器内的文档类型未识别（不是可解析的 Office / XMind）")}
        } else if ext=="pdf" {
            guard head.starts(with:Array("%PDF".utf8)),let pdf=PDFDocument(url:url) else {throw WMError.message("PDF 文件无效")}
            guard !pdf.isLocked else {throw WMError.message("PDF 已加密，需要解密后索引")}
            var segments:[Segment]=[],empty=0
            for i in 0..<pdf.pageCount {let s=pdf.page(at:i)?.string ?? ""; if s.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {empty += 1}; segments.append(Segment("第 \(i+1) 页",s))}
            result=ParsedDocument(segments:segments,parser:"PDFKit",warnings:empty>0 ? ["\(empty) 页没有可提取文字，可能是扫描页；未执行 OCR"] : [],partial:empty>0)
        } else if ext=="rtf" || head.starts(with:Array("{\\rtf".utf8)) {
            let s=try NSAttributedString(url:url,options:[.documentType:NSAttributedString.DocumentType.rtf],documentAttributes:nil).string
            result=ParsedDocument(segments:[Segment("正文",s)],parser:"系统 RTF",warnings:["采用纯文字预览，分页和对象排版未保留"])
        } else if Formats.text.contains(ext) || ext=="csv" || ext=="tsv" {
            let data=try Data(contentsOf:url); guard data.count<=24*1024*1024 else {throw WMError.message("纯文本超过首版 24 MB 解析预算")}
            let text=try decodeText(data)
            if ext=="csv" || ext=="tsv" {result=try delimited(text,separator:ext=="tsv" ? "\t" : ",")}
            else {result=ParsedDocument(segments:[Segment(ext=="txt" ? "正文" : "Markdown 原文",text)],parser:"原生文本")}
        } else if compatibility {result=try Compatibility.parse(url,formulas:formulas)}
        else {throw WMError.message("此文档需要兼容解析引擎")}
        guard result.segments.reduce(0,{$0+$1.text.utf8.count})<=Budget.textBytes else {throw WMError.message("正文文字字节预算（24 MiB）")}
        guard result.segments.count<=Budget.segments else {throw WMError.message("非空正文段数预算（200000 段）")}
        if result.segmentFile == nil && result.segments.allSatisfy({$0.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}) {result.partial=true;result.warnings.append("未提取到正文；文件可能为空或只含图像 / 嵌入对象")}
        if let spoolDirectory, result.segmentFile == nil, !result.segments.isEmpty {try result.spool(to:spoolDirectory)}
        return result
    }
    static func decodeText(_ data:Data) throws -> String {
        if data.starts(with:[0xff,0xfe]) || data.starts(with:[0xfe,0xff]),let s=String(data:data,encoding:.utf16) {return s}
        if let s=String(data:data,encoding:.utf8) {return s.replacingOccurrences(of:"\u{feff}",with:"")}
        let gb=String.Encoding(rawValue:CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s=String(data:data,encoding:gb) {return s}
        throw WMError.message("文本编码未识别；支持 UTF-8、带 BOM 的 UTF-16、GB18030")
    }
    static func word(_ zip:ZipContainer) throws -> ParsedDocument {
        let names=["word/document.xml"]+zip.entries.keys.filter { $0.hasPrefix("word/") && ($0.contains("header") || $0.contains("footer") || ["word/footnotes.xml","word/endnotes.xml","word/comments.xml"].contains($0)) && $0.hasSuffix(".xml") }.sorted()
        var segments:[Segment]=[]
        for name in names {
            let root=try zip.xml(name), prefix=name=="word/document.xml" ? "正文" : URL(fileURLWithPath:name).deletingPathExtension().lastPathComponent
            for (i,p) in root.all("p").enumerated() {
                func paragraph(_ n:XMLNode) -> String {
                    if n.name=="t" {return n.text}; if n.name=="tab" {return "\t"}; if n.name=="br" {return "\n"}
                    return n.children.filter {$0.name != "p"}.map(paragraph).joined()
                }
                let text=paragraph(p)
                if !text.isEmpty {segments.append(Segment("\(prefix) · 段落 \(i+1)",text))}
            }
        }
        return ParsedDocument(segments:segments,parser:"OOXML Word",warnings:["正文 / 表格文字及可读页眉页脚、批注；嵌入对象和图像内文字不检索"])
    }
    static func relationship(_ zip:ZipContainer,_ path:String) throws -> [String:String] {
        guard zip.entries[path] != nil else {return [:]}
        return Dictionary(try zip.xml(path).all("Relationship").compactMap { r in guard let id=r.attr("Id"),let target=r.attr("Target"),r.attr("TargetMode") != "External" else {return nil};return (id,target) },uniquingKeysWith:{first,_ in first})
    }
    static func resolve(_ target:String,from base:String) -> String { if target.hasPrefix("/") {return String(target.dropFirst())}; return (base as NSString).appendingPathComponent(target).components(separatedBy:"/").reduce(into:[String]()) { result,p in if p==".." {if !result.isEmpty {result.removeLast()}} else if p != "." && !p.isEmpty {result.append(p)} }.joined(separator:"/") }
    static func displayNumber(_ n:Double,raw:String,formatID:Int,format:String?,epoch1904:Bool) -> String {
        let f=(format ?? "").lowercased()
        if [9,10].contains(formatID) || f.contains("%") {return String(format:formatID==9 || f=="0%" ? "%.0f%%" : "%.2f%%",n*100)}
        if (14...22).contains(formatID) || ((f.contains("yy") || f.contains("dd")) && !f.contains("[")) {
            guard abs(n)<1e7 else {return raw}
            let epoch=epoch1904 ? -2082844800.0 : -2209161600.0
            let pattern=[18,19,20,21].contains(formatID) ? "HH:mm:ss" : (formatID==22 || f.contains("h") ? "yyyy-MM-dd HH:mm:ss" : "yyyy-MM-dd")
            let key="wenmi.date."+pattern
            let formatter=(Thread.current.threadDictionary[key] as? DateFormatter) ?? DateFormatter()
            if Thread.current.threadDictionary[key]==nil {formatter.locale=Locale(identifier:"en_US_POSIX");formatter.timeZone=TimeZone(secondsFromGMT:0);formatter.dateFormat=pattern;Thread.current.threadDictionary[key]=formatter}
            return formatter.string(from:Date(timeIntervalSince1970:epoch+n*86400))
        }
        return raw
    }
    static func presentation(_ zip:ZipContainer) throws -> ParsedDocument {
        let presentation=try zip.xml("ppt/presentation.xml"),rels=try relationship(zip,"ppt/_rels/presentation.xml.rels")
        var parts:[Segment]=[]
        for (i,slide) in (presentation.children.first(where:{$0.name=="sldIdLst" && $0.namespace==presentation.namespace})?.children.filter({$0.name=="sldId" && $0.namespace==presentation.namespace}) ?? []).enumerated() {
            guard let id=slide.relationshipID(),let target=rels[id] else {throw WMError.message("幻灯片关系缺失")}
            let path=resolve(target,from:"ppt"),root=try zip.xml(path)
            for (j,p) in root.all("p").enumerated() {let text=p.all("t").map(\.text).joined();if !text.isEmpty {parts.append(Segment("第 \(i+1) 页 · 段落 \(j+1)",text))}}
            let file=URL(fileURLWithPath:path).lastPathComponent,base=(path as NSString).deletingLastPathComponent
            let r=try relationship(zip,"\(base)/_rels/\(file).rels")
            for note in r.values where note.contains("notesSlides/") && note.hasSuffix(".xml") {
                let n=try zip.xml(resolve(note,from:base))
                for p in n.all("p") {let text=p.all("t").map(\.text).joined();if !text.isEmpty {parts.append(Segment("第 \(i+1) 页 · 演讲者备注",text))}}
            }
        }
        return ParsedDocument(segments:parts,parser:"OOXML PowerPoint",warnings:["检索幻灯片文字、表格及备注；SmartArt / 嵌入对象内文字尚未完整验证"])
    }
    static func xmindJSON(_ zip:ZipContainer) throws -> ParsedDocument {
        let json=try JSONSerialization.jsonObject(with:zip.read("content.json"));guard let sheets=json as? [[String:Any]] else {throw WMError.message("XMind JSON 结构未识别")}
        var parts:[Segment]=[]
        func topic(_ t:[String:Any],_ path:String,_ depth:Int) throws {
            guard depth<128,parts.count<200000 else {throw WMError.message("XMind 结构超限")}
            let title=t["title"] as? String ?? "未命名主题",here=path.isEmpty ? title : path+" / "+title
            parts.append(Segment(here,title))
            if let labels=t["labels"] as? [String] {for label in labels {parts.append(Segment(here+" · 标签",label))}}
            if let notes=t["notes"] as? [String:Any] {if let plain=notes["plain"] as? [String:Any],let content=plain["content"] as? String {parts.append(Segment(here+" · 备注",content))} else if let html=notes["realHTML"] as? [String:Any],let content=html["content"] as? String {parts.append(Segment(here+" · 备注",content.replacingOccurrences(of:"<[^>]+>",with:" ",options:.regularExpression)))}}
            if let children=t["children"] as? [String:Any] {for key in children.keys.sorted() {for child in children[key] as? [[String:Any]] ?? [] {try topic(child,here+(key=="detached" ? " / 自由主题" : ""),depth+1)}}}
        }
        for s in sheets {if let t=s["rootTopic"] as? [String:Any] {try topic(t,s["title"] as? String ?? "画布",0)}}
        return ParsedDocument(segments:parts,parser:"XMind JSON")
    }
    static func xmindXML(_ root:XMLNode) throws -> ParsedDocument {
        var parts:[Segment]=[]
        func topic(_ t:XMLNode,_ path:String) {
            let title=t.child("title")?.text ?? "未命名主题",here=path+" / "+title;parts.append(Segment(here,title))
            if let notes=t.child("notes") {parts.append(Segment(here+" · 备注",notes.text))}
            for label in t.child("labels")?.children ?? [] {parts.append(Segment(here+" · 标签",label.text))}
            for group in t.child("children")?.children ?? [] {for child in group.children where child.name=="topic" {topic(child,here+(group.attr("type")=="detached" ? " / 自由主题" : ""))}}
        }
        for sheet in root.all("sheet") {if let t=sheet.child("topic") {topic(t,sheet.child("title")?.text ?? "画布")}}
        return ParsedDocument(segments:parts,parser:"XMind XML")
    }
    static func openDocument(_ root:XMLNode) throws -> ParsedDocument {
        guard let body=root.child("body") else {throw WMError.message("开放文档缺少正文")}
        var parts:[Segment]=[]
        if let sheets=body.child("spreadsheet") {
            for table in sheets.children where table.name=="table" {
                let name=table.attr("name") ?? "工作表";var rowIndex=1
                for row in table.all("table-row") {
                    let repeatRows=min(Int(row.attr("number-rows-repeated") ?? "1") ?? 1,1048576);var col=1
                    for cell in row.children where cell.name=="table-cell" || cell.name=="covered-table-cell" {
                        let repeatCols=min(Int(cell.attr("number-columns-repeated") ?? "1") ?? 1,16384)
                        let text=cell.all("p").map(\.text).joined(separator:"\n")
                        let val=text.isEmpty ? (cell.attr("value") ?? cell.attr("date-value") ?? cell.attr("boolean-value") ?? "") : text
                        if !val.isEmpty {
                            guard repeatRows*repeatCols<=100000,parts.count+repeatRows*repeatCols<=200000 else {throw WMError.message("重复单元格展开超过预算")}
                            for rr in 0..<repeatRows {for cc in 0..<repeatCols {parts.append(Segment("\(name)!\(columnName(col+cc))\(rowIndex+rr)"+(row.attr("visibility")=="collapse" || table.attr("display")=="false" ? " · 隐藏" : ""),val))}}
                        }
                        col += repeatCols
                    };rowIndex += repeatRows
                }
            }
        } else if let slides=body.child("presentation") {
            for (i,page) in slides.children.filter({$0.name=="page"}).enumerated() {for p in page.all("p") {if !p.text.isEmpty {parts.append(Segment("第 \(i+1) 页（含备注）",p.text))}}}
        } else if let doc=body.child("text") {
            for (i,p) in (doc.all("p")+doc.all("h")).enumerated() {if !p.text.isEmpty {parts.append(Segment("段落 \(i+1)",p.text))}}
        } else {throw WMError.message("开放文档正文类型未识别")}
        return ParsedDocument(segments:parts,parser:"OpenDocument",warnings:["采用结构化文字；公式仅读取保存值，隐藏列标记和复杂显示格式尚未完整验证"])
    }
    static func columnName(_ number:Int) -> String {var n=number,s="";while n>0 {n-=1;s=String(UnicodeScalar(65+n%26)!)+s;n/=26};return s}
    static func delimited(_ text:String,separator:Character) throws -> ParsedDocument {
        var parts:[Segment]=[],value="",quoted=false,row=1,col=1;let chars=Array(text);var i=0
        func flush() {if !value.isEmpty {parts.append(Segment("\(columnName(col))\(row)",value))};value="";col+=1}
        while i<chars.count {
            let c=chars[i]
            if c=="\"" {if quoted && i+1<chars.count && chars[i+1]=="\"" {value.append("\"");i+=1} else if quoted || value.isEmpty {quoted.toggle()} else {value.append(c)}}
            else if c==separator && !quoted {flush()}
            else if (c=="\n" || c=="\r" || c=="\r\n") && !quoted {flush();row+=1;col=1;if c=="\r" && i+1<chars.count && chars[i+1]=="\n" {i+=1}}
            else {value.append(c)}
            i+=1;if parts.count>200000 {throw WMError.message("表格单元格数量超过预算")}
        }
        guard !quoted else {throw WMError.message("CSV / TSV 引号未闭合")};flush()
        return ParsedDocument(segments:parts,parser:"CSV / TSV")
    }
}

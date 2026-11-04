import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// SAX parsing keeps worksheet XML and empty formatting cells out of the object graph.
class BoundedXML:NSObject,XMLParserDelegate {
    var failure:Error?;var depth=0;var nodes=0;var intentionallyStopped=false
    func parse(_ stream:InputStream) throws {
        let parser=XMLParser(stream:stream);parser.delegate=self;parser.shouldResolveExternalEntities=false
        let ok=parser.parse()
        if let failure {throw failure}
        if (!ok || parser.parserError != nil || depth != 0) && !intentionallyStopped {throw WMError.message("XML 结构损坏："+(parser.parserError?.localizedDescription ?? "未知原因"))}
    }
    func stop(_ parser:XMLParser,_ error:Error) {failure=error;parser.abortParsing()}
    func local(_ name:String)->String {name.split(separator:":").last.map(String.init) ?? name}
    func parser(_ parser:XMLParser,didStartElement elementName:String,namespaceURI:String?,qualifiedName:String?,attributes:[String:String]) {
        depth+=1;nodes+=1
        if depth>128 || nodes>20_000_000 {stop(parser,WMError.message("流式 XML 节点 / 深度预算（2000 万节点 / 128 层）"))}
    }
    func parser(_ parser:XMLParser,didEndElement:String,namespaceURI:String?,qualifiedName:String?) {depth-=1}
    func parser(_ parser:XMLParser,foundInternalEntityDeclarationWithName name:String,value:String?) {stop(parser,WMError.message("文档含不允许的 XML 实体声明"))}
    func parser(_ parser:XMLParser,foundExternalEntityDeclarationWithName name:String,publicID:String?,systemID:String?) {stop(parser,WMError.message("文档含不允许的 XML 外部实体"))}
    func parser(_ parser:XMLParser,resolveExternalEntityName name:String,systemID:String?)->Data? {stop(parser,WMError.message("禁止读取 XML 外部实体"));return nil}
}
private final class SharedStrings:BoundedXML {
    let path:URL;let handle:FileHandle
    var offsets:[UInt64]=[];var lengths:[Int]=[];var offset:UInt64=0
    var current="";var inside=false;var inText=false;var phonetic=0
    var cache:[Int:String]=[:];var cacheBytes=0
    init(directory:URL) throws {
        path=directory.appendingPathComponent("wenmi-strings-"+UUID().uuidString)
        FileManager.default.createFile(atPath:path.path,contents:nil)
        handle=try FileHandle(forUpdating:path)
        super.init()
    }
    deinit {try? handle.close();try? FileManager.default.removeItem(at:path)}
    override func parser(_ parser:XMLParser,didStartElement name:String,namespaceURI:String?,qualifiedName:String?,attributes:[String:String]) {
        super.parser(parser,didStartElement:name,namespaceURI:namespaceURI,qualifiedName:qualifiedName,attributes:attributes)
        switch local(name) {case "si":inside=true;current="";case "rPh":phonetic+=1;case "t":inText=inside && phonetic==0;default:break}
    }
    func parser(_ parser:XMLParser,foundCharacters string:String) {
        if inText {current+=string;if current.utf8.count>Budget.textBytes {stop(parser,WMError.message("单个共享字符串文字字节预算（24 MiB）"))}}
    }
    override func parser(_ parser:XMLParser,didEndElement name:String,namespaceURI:String?,qualifiedName:String?) {
        switch local(name) {
        case "t":inText=false
        case "rPh":phonetic-=1
        case "si":
            inside=false
            do {
                let data=Data(current.utf8)
                guard offsets.count<2_000_000,offset+UInt64(data.count)<=192*1024*1024 else {throw WMError.message("共享字符串磁盘字节 / 条数预算（192 MiB / 200 万条）")}
                try handle.seek(toOffset:offset);try handle.write(contentsOf:data)
                offsets.append(offset);lengths.append(data.count);offset+=UInt64(data.count);current=""
            } catch {stop(parser,error)}
        default:break
        }
        super.parser(parser,didEndElement:name,namespaceURI:namespaceURI,qualifiedName:qualifiedName)
    }
    func value(_ index:Int) throws -> String {
        if let hit=cache[index] {return hit}
        guard index>=0,index<offsets.count else {throw WMError.message("共享字符串索引越界，工作表结构损坏")}
        try handle.seek(toOffset:offsets[index]);let data=try handle.read(upToCount:lengths[index]) ?? Data()
        guard data.count==lengths[index],let value=String(data:data,encoding:.utf8) else {throw WMError.message("共享字符串数据不完整")}
        if data.count<=64*1024 {if cacheBytes+data.count>4*1024*1024 || cache.count>=8192 {cache.removeAll(keepingCapacity:true);cacheBytes=0};cache[index]=value;cacheBytes+=data.count}
        return value
    }
}
private final class SheetStyles:BoundedXML {
    var formats:[Int:String]=[:];var ids:[Int]=[];var inCellXfs=false
    override func parser(_ parser:XMLParser,didStartElement name:String,namespaceURI:String?,qualifiedName:String?,attributes:[String:String]) {
        super.parser(parser,didStartElement:name,namespaceURI:namespaceURI,qualifiedName:qualifiedName,attributes:attributes)
        let name=local(name)
        if name=="cellXfs" {inCellXfs=true}
        if name=="xf",inCellXfs {ids.append(Int(attributes["numFmtId"] ?? "0") ?? 0)}
        if name=="numFmt",let id=Int(attributes["numFmtId"] ?? ""),let code=attributes["formatCode"] {formats[id]=code}
        if ids.count>100_000 || formats.count>100_000 {stop(parser,WMError.message("单元格样式条数预算（100000）"))}
    }
    override func parser(_ parser:XMLParser,didEndElement name:String,namespaceURI:String?,qualifiedName:String?) {
        if local(name)=="cellXfs" {inCellXfs=false}
        super.parser(parser,didEndElement:name,namespaceURI:namespaceURI,qualifiedName:qualifiedName)
    }
}
private final class SheetValues:BoundedXML {
    let shared:SharedStrings;let styles:SheetStyles;let output:SegmentOutput;let name:String;let hidden:Bool;let formulas:Bool;let epoch1904:Bool
    var rowHidden=false;var columns:[ClosedRange<Int>]=[];var cell:[String:String]?;var capture="";var value="";var inline="";var formula="";var hasFormula=false;var phonetic=0
    var missing=0;var formulaCount=0
    init(shared:SharedStrings,styles:SheetStyles,output:SegmentOutput,name:String,hidden:Bool,formulas:Bool,epoch1904:Bool) {
        self.shared=shared;self.styles=styles;self.output=output;self.name=name;self.hidden=hidden;self.formulas=formulas;self.epoch1904=epoch1904
    }
    override func parser(_ parser:XMLParser,didStartElement name:String,namespaceURI:String?,qualifiedName:String?,attributes:[String:String]) {
        super.parser(parser,didStartElement:name,namespaceURI:namespaceURI,qualifiedName:qualifiedName,attributes:attributes)
        switch local(name) {
        case "col":if attributes["hidden"]=="1",let a=Int(attributes["min"] ?? ""),let b=Int(attributes["max"] ?? ""),a<=b {columns.append(a...b)}
        case "row":rowHidden=attributes["hidden"]=="1"
        case "c":cell=attributes;value="";inline="";formula="";hasFormula=false
        case "rPh":phonetic+=1
        case "v":if cell != nil {capture="v"}
        case "t":if cell != nil && phonetic==0 {capture="t"}
        case "f":if cell != nil {capture="f";hasFormula=true}
        default:break
        }
    }
    func parser(_ parser:XMLParser,foundCharacters string:String) {
        switch capture {case "v":value+=string;case "t":inline+=string;case "f":formula+=string;default:break}
        if value.utf8.count+inline.utf8.count+formula.utf8.count>Budget.textBytes {stop(parser,WMError.message("单个单元格文字字节预算（24 MiB）"))}
    }
    func parser(_ parser:XMLParser,foundCDATA data:Data) {if let s=String(data:data,encoding:.utf8) {self.parser(parser,foundCharacters:s)}}
    override func parser(_ parser:XMLParser,didEndElement element:String,namespaceURI:String?,qualifiedName:String?) {
        let element=local(element)
        if ["v","t","f"].contains(element) {capture=""}
        if element=="rPh" {phonetic-=1}
        if element=="c",let cell {
            do {
                let ref=cell["r"] ?? "?",kind=cell["t"] ?? "n"
                var text=value
                if kind=="s",!value.isEmpty {guard let id=Int(value) else {throw WMError.message("共享字符串引用无效")};text=try shared.value(id)}
                else if kind=="inlineStr" {text=inline}
                else if kind=="b",!value.isEmpty {text=value=="1" ? "TRUE" : "FALSE"}
                else if kind=="n",let n=Double(value) {let style=Int(cell["s"] ?? "0") ?? 0;let fid=style>=0 && style<styles.ids.count ? styles.ids[style] : 0;text=DocumentParser.displayNumber(n,raw:value,formatID:fid,format:styles.formats[fid],epoch1904:epoch1904)}
                let column=ref.prefix(while:{$0.isLetter}).unicodeScalars.reduce(0){$0*26+Int($1.value)-64}
                let loc="\(name)!\(ref)"+(hidden || rowHidden || columns.contains(where:{$0.contains(column)}) ? " · 隐藏" : "")
                if hasFormula {formulaCount+=1;if value.isEmpty {missing+=1};if formulas {try output.append(Segment(loc+" · 公式",formula))}}
                if !text.isEmpty {try output.append(Segment(loc,text))}
                if output.limit != nil {intentionallyStopped=true;parser.abortParsing()}
            } catch {stop(parser,error)}
            self.cell=nil
        }
        super.parser(parser,didEndElement:element,namespaceURI:namespaceURI,qualifiedName:qualifiedName)
    }
}
extension DocumentParser {
    static func streamingWorkbook(_ zip:ZipContainer,formulas:Bool,directory:URL?) throws -> ParsedDocument {
        let start=Date(),book=try zip.xml("xl/workbook.xml"),rels=try relationship(zip,"xl/_rels/workbook.xml.rels")
        let shared=try SharedStrings(directory:FileManager.default.temporaryDirectory),styles=SheetStyles(),output=try SegmentOutput(directory:directory)
        if zip.entries["xl/sharedStrings.xml"] != nil {try zip.withXMLStream("xl/sharedStrings.xml") {try shared.parse($0)}}
        if zip.entries["xl/styles.xml"] != nil {try zip.withXMLStream("xl/styles.xml") {try styles.parse($0)}}
        let metadataSeconds=Date().timeIntervalSince(start);var missing=0,formulaCount=0,sheets=0
        for sheet in book.child("sheets")?.children.filter({$0.name=="sheet"}) ?? [] {
            guard let id=sheet.relationshipID(),let target=rels[id] else {throw WMError.message("工作表关系缺失")}
            let values=SheetValues(shared:shared,styles:styles,output:output,name:sheet.attr("name") ?? "工作表",hidden:sheet.attr("state") != nil && sheet.attr("state") != "visible",formulas:formulas,epoch1904:book.child("workbookPr")?.attr("date1904")=="1")
            do {try zip.withXMLStream(resolve(target,from:"xl")) {try values.parse($0)}}
            catch {if error.localizedDescription.contains("预算"),output.count>0 {var d=try output.document(parser:"OOXML Excel 流式",warnings:[error.localizedDescription+"；已保留此前工作表或单元格，后续内容未覆盖"],partial:true);d.limitReason=error.localizedDescription;return d};throw error}
            missing+=values.missing;formulaCount+=values.formulaCount;sheets+=1
            if output.limit != nil {break}
        }
        var warnings=["数字显示支持常见日期 / 百分比；复杂自定义格式保留原数值"]
        if formulaCount>0 {warnings.append("\(formulaCount) 个公式使用文件内缓存值，可能过期；未重算、未刷新外部链接")}
        if missing>0 {warnings.append("\(missing) 个公式缺少缓存结果")}
        var doc=try output.document(parser:"OOXML Excel 流式",warnings:warnings,partial:missing>0)
        doc.timings=["sheet_metadata_seconds":metadataSeconds,"sheet_values_seconds":Date().timeIntervalSince(start)-metadataSeconds,"worksheets_visited":Double(sheets)]
        return doc
    }
}

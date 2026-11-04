import SwiftUI

/// Offline block rendering. Remote images and HTML are never loaded.
struct MarkdownPreview:View {
    let source:String
    struct Block:Identifiable {var id:Int;var kind:String;var text:String;var level:Int=0}
    private var blocks:[Block] {
        var result:[Block]=[],buffer:[String]=[],code=false
        func flush(_ kind:String="paragraph") {if !buffer.isEmpty {result.append(Block(id:result.count,kind:kind,text:buffer.joined(separator:"\n")));buffer=[]}}
        for line in source.components(separatedBy:.newlines) {
            if line.hasPrefix("```") || line.hasPrefix("~~~") {flush(code ? "code" : "paragraph");code.toggle();continue}
            if code {buffer.append(line);continue}
            if line.trimmingCharacters(in:.whitespaces).isEmpty {flush();continue}
            let heading=line.prefix(while:{$0=="#"}).count
            if heading>0,heading<=6,line.dropFirst(heading).hasPrefix(" ") {flush();result.append(Block(id:result.count,kind:"heading",text:String(line.dropFirst(heading+1)),level:heading));continue}
            if line.hasPrefix("> ") {flush();result.append(Block(id:result.count,kind:"quote",text:String(line.dropFirst(2))));continue}
            if line=="---" || line=="***" {flush();result.append(Block(id:result.count,kind:"rule",text:""));continue}
            buffer.append(line)
        }
        flush(code ? "code" : "paragraph");return result
    }
    private func inline(_ string:String)->AttributedString {(try? AttributedString(markdown:string,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace))) ?? AttributedString(string)}
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                Text(source.count>=200000 ? "较长文档的排版视图显示前 20 万字；全部缓存及关键词定位请切回原文。" : "排版视图用于阅读；关键词定位请切回原文。").font(.caption).foregroundStyle(.secondary)
                ForEach(blocks) {block in
                    switch block.kind {
                    case "heading":Text(inline(block.text)).font(.system(size:CGFloat(max(16,30-block.level*3)),weight:.semibold)).padding(.top,8)
                    case "code":Text(block.text).font(.system(size:12,design:.monospaced)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding(15).background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:7))
                    case "quote":HStack(spacing:12) {RoundedRectangle(cornerRadius:2).fill(Color.accentColor.opacity(0.4)).frame(width:3);Text(inline(block.text)).foregroundStyle(.secondary)}
                    case "rule":Divider()
                    default:Text(inline(block.text)).font(.system(size:14)).lineSpacing(5)
                    }
                }
            }.textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding(24)
        }
    }
}

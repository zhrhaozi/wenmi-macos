import SwiftUI
import AppKit
import WenmiCore

struct TextPreview:NSViewRepresentable {
    var snapshot:PreviewSnapshot;var hitIndex:Int;var pageIndex:Int
    final class Coordinator {var signature="";var ranges:[NSRange]=[];var lastHit = -1}
    func makeCoordinator()->Coordinator {Coordinator()}
    func makeNSView(context:Context)->NSScrollView {
        let scroll=NSScrollView();scroll.hasVerticalScroller=true;scroll.drawsBackground=true;scroll.backgroundColor = .textBackgroundColor
        let text=NSTextView();text.isEditable=false;text.isSelectable=true;text.isRichText=true;text.drawsBackground=true;text.backgroundColor = .textBackgroundColor;text.textContainerInset=NSSize(width:24,height:22);text.autoresizingMask=[.width];text.isVerticallyResizable=true;text.isHorizontallyResizable=false;text.textContainer?.widthTracksTextView=true;text.textContainer?.containerSize=NSSize(width:0,height:CGFloat.greatestFiniteMagnitude);text.minSize=NSSize(width:0,height:0);text.maxSize=NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        text.setAccessibilityIdentifier("documentPreview");scroll.documentView=text;return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context) {
        guard let text=scroll.documentView as? NSTextView else {return}
        let result=snapshot.result
        let signature="\(result.revision):\(hitIndex):\(pageIndex)"
        guard context.coordinator.signature != signature else {return}
        let selected=hitIndex>=0 && hitIndex<result.hits.count ? result.hits[hitIndex] : nil
        let body=NSMutableAttributedString(string:"分段预览 · 上一段 / 下一段可浏览全部缓存，命中列表可直接定位。\n\n",attributes:[.font:NSFont.systemFont(ofSize:11),.foregroundColor:NSColor.secondaryLabelColor])
        let style=NSMutableParagraphStyle();style.lineSpacing=5;style.paragraphSpacing=5
        var selectedRange:NSRange?
        for span in snapshot.page(at:pageIndex)?.spans ?? [] {
            guard result.segments.indices.contains(span.segment) else {continue}
            let i=span.segment,segment=result.segments[i],source=segment.text as NSString
            guard let slice=span.composedRange(in:source,including:selected?.segment==i ? selected?.range : nil) else {continue}
            body.append(NSAttributedString(string:segment.location+(slice.length<source.length ? " · 节选" : "")+"\n",attributes:[.font:NSFont.systemFont(ofSize:11,weight:.semibold),.foregroundColor:NSColor.secondaryLabelColor,.paragraphStyle:style]))
            let offset=body.length
            body.append(NSAttributedString(string:source.substring(with:slice),attributes:[.font:NSFont.systemFont(ofSize:14),.foregroundColor:NSColor.labelColor,.paragraphStyle:style]))
            for (index,hit) in result.hits.enumerated() where hit.segment==i && PreviewRange.isValid(hit.range,length:source.length) && hit.range.location>=slice.location && NSMaxRange(hit.range)<=NSMaxRange(slice) {
                let range=NSRange(location:offset+hit.range.location-slice.location,length:hit.range.length)
                body.addAttributes([.backgroundColor:NSColor.systemYellow.withAlphaComponent(0.4),.foregroundColor:NSColor.labelColor],range:range)
                if index==hitIndex {selectedRange=range}
            }
            body.append(NSAttributedString(string:"\n\n"))
        }
        text.textStorage?.setAttributedString(body);context.coordinator.signature=signature
        if let selectedRange {text.setSelectedRange(selectedRange);text.scrollRangeToVisible(selectedRange)} else {text.setSelectedRange(NSRange(location:0,length:0));text.scrollToBeginningOfDocument(nil)}
    }
}

import SwiftUI
import AppKit
import WenmiCore

struct PreviewNavigation:Equatable {
    enum Target {case hit,beginning}
    let id=UUID()
    var target:Target = .hit
}

@MainActor struct TextPreview:NSViewRepresentable {
    var snapshot:PreviewSnapshot;var hitIndex:Int;var pageIndex:Int
    var navigation:PreviewNavigation
    func makeCoordinator()->Coordinator {Coordinator()}
    func makeNSView(context:Context)->NSScrollView {Self.makeScrollView()}
    static func makeScrollView()->NSScrollView {
        let scroll=NSScrollView();scroll.hasVerticalScroller=true;scroll.drawsBackground=true;scroll.backgroundColor = .textBackgroundColor
        let text=NSTextView();text.isEditable=false;text.isSelectable=true;text.isRichText=true;text.drawsBackground=true;text.backgroundColor = .textBackgroundColor;text.textContainerInset=NSSize(width:24,height:22);text.autoresizingMask=[.width];text.isVerticallyResizable=true;text.isHorizontallyResizable=false;text.textContainer?.widthTracksTextView=true;text.textContainer?.containerSize=NSSize(width:0,height:CGFloat.greatestFiniteMagnitude);text.minSize=NSSize(width:0,height:0);text.maxSize=NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        text.setAccessibilityIdentifier("documentPreview");scroll.documentView=text;return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context) {
        context.coordinator.update(scroll,snapshot:snapshot,hitIndex:hitIndex,pageIndex:pageIndex,navigation:navigation)
    }
    @MainActor final class Coordinator {
        private var previous:PreviewSnapshot?
        private var previousPage = -1,previousHit = -1
        private var previousNavigation:PreviewNavigation?
        private var selectedRange:NSRange?
        func update(_ scroll:NSScrollView,snapshot:PreviewSnapshot,hitIndex:Int,pageIndex:Int,navigation:PreviewNavigation) {
            guard let text=scroll.documentView as? NSTextView else {return}
            let result=snapshot.result
            let first=previous == nil,fileChanged=previous?.result.id != result.id
            let navigate=first || fileChanged || previousNavigation != navigation
            let pageChanged=previousPage != pageIndex,hitChanged=previousHit != hitIndex
            guard previous?.result.revision != result.revision || pageChanged || hitChanged || navigate else {return}
            // Search creates a fresh UUID even when the preview's content has
            // not changed. Compare actual text/hits; keep UUID snapshots for
            // pagination safety when a file really is reparsed.
            let contentChanged=first || fileChanged || previous?.result.segments != result.segments || previous?.result.hits != result.hits || previous?.result.terms != result.terms || previous?.result.hits.map(\.termIndex) != result.hits.map(\.termIndex)
            defer {previous=snapshot;previousPage=pageIndex;previousHit=hitIndex;previousNavigation=navigation}
            let rebuild=contentChanged || pageChanged || hitChanged
            guard rebuild || navigate else {return}
            // Finish lazy text layout before capturing the reading anchor.
            // Otherwise estimated document height can change underneath it.
            Self.finishLayout(text,scroll:scroll)
            let origin=scroll.contentView.bounds.origin,selection=text.selectedRange()
            let anchor=rebuild && !navigate ? Self.anchor(in:text,origin:origin) : nil
            if rebuild {
                selectedRange=Self.render(text,snapshot:snapshot,hitIndex:hitIndex,pageIndex:pageIndex)
                Self.finishLayout(text,scroll:scroll)
            }
            if navigate {
                if navigation.target == .hit,let selectedRange {
                    text.setSelectedRange(selectedRange);text.scrollRangeToVisible(selectedRange)
                } else {text.setSelectedRange(NSRange(location:0,length:0));text.scrollToBeginningOfDocument(nil)}
            } else if rebuild {
                // Passive content updates may shorten a document. Preserve the
                // reading position/selection, clamped to the new layout.
                text.setSelectedRange(PreviewRange.clamped(selection,length:text.string.utf16.count) ?? NSRange(location:0,length:0))
                var restored=origin
                if let anchor,let layout=text.layoutManager,layout.numberOfGlyphs>0 {
                    let character=min(anchor.character,max(0,text.string.utf16.count-1))
                    let glyph=layout.glyphIndexForCharacter(at:character)
                    if glyph<layout.numberOfGlyphs {
                        restored.y=layout.lineFragmentRect(forGlyphAt:glyph,effectiveRange:nil).minY+text.textContainerOrigin.y+anchor.offset
                    }
                }
                let rect=NSRect(origin:restored,size:scroll.contentView.bounds.size)
                scroll.contentView.scroll(to:scroll.contentView.constrainBoundsRect(rect).origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        private static func finishLayout(_ text:NSTextView,scroll:NSScrollView) {
            scroll.layoutSubtreeIfNeeded()
            if let container=text.textContainer {text.layoutManager?.ensureLayout(for:container)}
            text.sizeToFit()
        }
        private static func anchor(in text:NSTextView,origin:NSPoint)->(character:Int,offset:CGFloat)? {
            guard let layout=text.layoutManager,let container=text.textContainer,layout.numberOfGlyphs>0 else {return nil}
            let point=NSPoint(x:0,y:max(0,origin.y-text.textContainerOrigin.y))
            let glyph=layout.glyphIndex(for:point,in:container,fractionOfDistanceThroughGlyph:nil)
            guard glyph<layout.numberOfGlyphs else {return nil}
            let lineY=layout.lineFragmentRect(forGlyphAt:glyph,effectiveRange:nil).minY+text.textContainerOrigin.y
            return (layout.characterIndexForGlyph(at:glyph),origin.y-lineY)
        }
        private static func render(_ text:NSTextView,snapshot:PreviewSnapshot,hitIndex:Int,pageIndex:Int)->NSRange? {
            let result=snapshot.result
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
                let validHits=result.hits.enumerated().filter {_,hit in
                    hit.segment==i
                        && PreviewRange.isValid(hit.range,length:source.length)
                        && hit.range.location>=slice.location
                        && NSMaxRange(hit.range)<=NSMaxRange(slice)
                }
                for (index,hit) in validHits where index != hitIndex {
                    let range=NSRange(location:offset+hit.range.location-slice.location,length:hit.range.length)
                    body.addAttributes(HighlightPalette.attributes(for:hit.termIndex,isActive:false),range:range)
                }
                for (index,hit) in validHits where index==hitIndex {
                    let range=NSRange(location:offset+hit.range.location-slice.location,length:hit.range.length)
                    body.addAttributes(HighlightPalette.attributes(for:hit.termIndex,isActive:true),range:range)
                    selectedRange=range
                }
                body.append(NSAttributedString(string:"\n\n"))
            }
            text.textStorage?.setAttributedString(body)
            return selectedRange
        }
    }
}

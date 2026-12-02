import Foundation

public struct PreviewSpan:Sendable {
    public var segment:Int;public var range:NSRange
    public func composedRange(in source:NSString,including hit:NSRange?=nil)->NSRange? {
        guard let bounded=PreviewRange.clamped(range,length:source.length) else {return nil}
        var requested=bounded
        if let hit,PreviewRange.isValid(hit,length:source.length),NSLocationInRange(hit.location,requested) {
            requested.length=max(requested.length,hit.location+hit.length-requested.location)
        }
        // Foundation rejects out-of-bounds UTF-16 ranges with an Objective-C
        // exception, which Swift do/catch cannot recover from.
        guard requested.length>0 else {return requested}
        return source.rangeOfComposedCharacterSequences(for:requested)
    }
}
public enum PreviewRange {
    public static func clamped(_ range:NSRange,length:Int)->NSRange? {
        guard length>=0,range.location != NSNotFound,range.location>=0,
              range.length>=0,range.location<=length else {return nil}
        return NSRange(location:range.location,length:min(range.length,length-range.location))
    }
    public static func isValid(_ range:NSRange,length:Int)->Bool {clamped(range,length:length)==range}
}
public struct PreviewWindow:Sendable {
    public var spans:[PreviewSpan]
    public static func pages(_ segments:[Segment])->[PreviewWindow] {
        var pages:[PreviewWindow]=[],spans:[PreviewSpan]=[];var used=0
        func flush() {if !spans.isEmpty {pages.append(PreviewWindow(spans:spans));spans=[];used=0}}
        for (i,part) in segments.enumerated() {
            let length=part.text.utf16.count;var from=0
            if length==0 {spans.append(PreviewSpan(segment:i,range:NSRange(location:0,length:0)));if spans.count>=80 {flush()};continue}
            while from<length {
                if used>=32000 || spans.count>=80 {flush()}
                let count=min(length-from,32000-used)
                spans.append(PreviewSpan(segment:i,range:NSRange(location:from,length:count)));from+=count;used+=count
            }
        };flush();return pages
    }
    public func contains(_ hit:MatchHit)->Bool {spans.contains{$0.segment==hit.segment && NSLocationInRange(hit.range.location,$0.range)}}
}
public struct PreviewSnapshot:Sendable {
    public let result:SearchResult
    public let pages:[PreviewWindow]
    public init(_ result:SearchResult) {self.result=result;pages=PreviewWindow.pages(result.segments)}
    public func page(at index:Int)->PreviewWindow? {
        guard !pages.isEmpty else {return nil}
        return pages[min(max(0,index),pages.count-1)]
    }
}
extension SearchResult {
    public var estimatedMemoryBytes:Int {256+segments.reduce(0){$0+96+$1.location.utf8.count+$1.text.utf8.count}}
}

import Foundation

public enum MatchEngine {
    /// Case and width folding plus canonical composition. Each normalized UTF-16 unit points to its original grapheme.
    public static func normalized(_ text: String) -> (String, [NSRange]) {
        var value = "", mapping: [NSRange] = []; var offset = 0
        for character in text {
            let raw = String(character), length = raw.utf16.count
            let folded = raw.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX")).precomposedStringWithCanonicalMapping
            value += folded
            mapping.append(contentsOf: repeatElement(NSRange(location: offset, length: length), count: folded.utf16.count))
            offset += length
        }
        return (value, mapping)
    }
    public static func terms(_ query: String) -> [String] {
        var terms: [String] = [], current = "", quoted = false
        for c in query {
            if c == "\"" { quoted.toggle(); if !quoted && !current.isEmpty { terms.append(current); current = "" } }
            else if c.isWhitespace && !quoted { if !current.isEmpty { terms.append(current); current = "" } }
            else { current.append(c) }
        }
        if !current.isEmpty { terms.append(current) }
        var seen = Set<String>()
        return terms.map { normalized($0).0 }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    private static func makeTokens(_ text:String,cancel:Cancellation?) throws -> String {
        let normalized=text.folding(options:[.caseInsensitive,.widthInsensitive],locale:Locale(identifier:"en_US_POSIX")).precomposedStringWithCanonicalMapping
        var result="";result.reserveCapacity(min(normalized.utf8.count*4,32*1024*1024));var count=0
        for scalar in normalized.unicodeScalars {
            if count%4096==0 {try Budget.cancelled(cancel)}
            if count>0 {result.append(" ")};result.append("u");result.append(String(scalar.value,radix:16));count+=1
        };return result
    }
    public static func tokens(_ text:String)->String {try! makeTokens(text,cancel:nil)}
    public static func indexedText(_ segments:[Segment])->String {try! indexedText(segments,cancel:nil)}
    public static func indexedText(_ segments:[Segment],cancel:Cancellation?) throws -> String {
        var result=""
        for (i,segment) in segments.enumerated() {try Budget.cancelled(cancel);if i>0 {result+=" boundary "};result+=try makeTokens(segment.text,cancel:cancel)}
        return result
    }
    public static let displayHitLimit = 10000
    public static func match(_ segments: [Segment], terms: [String], all: Bool, cancel:Cancellation? = nil) -> [MatchHit]? {
        if terms.isEmpty { return [] }
        var found = Set<Int>(), hits = Set<MatchHit>()
        for (index, segment) in segments.enumerated() {
            if cancel?.isCancelled == true { return nil }
            let ns = segment.text as NSString
            for (ti, term) in terms.enumerated() {
                var from = 0
                while from < ns.length {
                    if cancel?.isCancelled == true { return nil }
                    let r = ns.range(of: term, options: [.caseInsensitive,.widthInsensitive], range: NSRange(location:from, length:ns.length-from),locale:Locale(identifier:"en_US_POSIX"))
                    if r.location == NSNotFound { break }
                    guard r.length > 0 else { break }
                    if hits.count < displayHitLimit { hits.insert(MatchHit(segment:index, range:r, termIndex: ti)) }
                    found.insert(ti); from = r.location + 1 // Include overlapping matches; equal ranges deduplicate.
                    if hits.count >= displayHitLimit { break } // Bounded navigation; all terms are still checked.
                }
            }
        }
        guard all ? found.count == terms.count : !found.isEmpty else { return nil }
        return hits.sorted { $0.segment == $1.segment ? ($0.range.location == $1.range.location ? $0.range.length < $1.range.length : $0.range.location < $1.range.location) : $0.segment < $1.segment }
    }
}

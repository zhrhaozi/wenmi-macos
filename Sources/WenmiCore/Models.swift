import Foundation
import CPlatform

public enum WMError: Error, LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let s) = self { return s }; return nil }
}
public struct Segment: Codable, Equatable, Sendable {
    public var location: String
    public var text: String
    public init(_ location: String, _ text: String) { self.location = location; self.text = text }
}
public struct ParsedDocument: Codable, Sendable {
    public var segments: [Segment]
    public var parser: String
    public var warnings: [String]
    public var partial: Bool
    public var segmentFile: String? = nil
    public var bodyBytes: Int? = nil
    public var segmentCount: Int? = nil
    public var limitReason: String? = nil
    public var timings: [String:Double]? = nil
    public init(segments: [Segment], parser: String, warnings: [String] = [], partial: Bool = false) {
        self.segments = segments; self.parser = parser; self.warnings = warnings; self.partial = partial
    }
}
public struct WorkerResponse: Codable { public var document: ParsedDocument?; public var error: String?; public init(document:ParsedDocument?,error:String?) {self.document=document;self.error=error} }
public struct FileStamp: Codable, Equatable, Sendable {
    public var size: Int64; public var modified: Int64; public var changed: Int64
    public var device: UInt64; public var inode: UInt64; public var dataless: Bool; public var directory: Bool
    var volumeUUID: String? = nil
    public static func read(_ path: String) throws -> FileStamp {
        let s = wm_file_info(path)
        guard s.error == 0 else { throw WMError.message("无法访问文件（系统错误 \(s.error)）") }
        guard s.mode & 0o170000 != 0o120000 else { throw WMError.message("跳过符号链接") }
        var uuid = [CChar](repeating: 0, count: 37)
        let hasUUID = wm_volume_uuid(path, s.device, &uuid) != 0
        return FileStamp(size: s.size, modified: s.modified_ns, changed: s.changed_ns, device: s.device, inode: s.inode, dataless: s.flags & 0x40000000 != 0, directory: s.mode & 0o170000 == 0o040000, volumeUUID: hasUUID ? String(cString: uuid) : nil)
    }
    private var fileFields: String { ":\(inode):\(size):\(modified):\(changed)" }
    public var key: String { (volumeUUID.map { "vol-" + $0 } ?? "dev-\(device)") + fileFields }

    // Legacy stamps contain a transient device number and no volume UUID. Only the
    // startup data volume is eligible for in-place adoption of such a cache.
    private static let startupDataUUID = (try? FileStamp.read("/System/Volumes/Data"))?.volumeUUID
    var onStartupDataVolume: Bool { volumeUUID != nil && volumeUUID == Self.startupDataUUID }
    static func legacyDevice(_ key: String) -> UInt64? {
        guard let separator = key.firstIndex(of: ":") else { return nil }
        return UInt64(key[..<separator])
    }
    func matchesLegacy(_ key: String) -> Bool {
        guard Self.legacyDevice(key) != nil, let separator = key.firstIndex(of: ":") else { return false }
        return key[separator...] == fileFields
    }
}
public struct RootFolder: Identifiable, Sendable, Equatable {
    public var id: Int64; public var path: String; public var status: String; public var message: String
}
public struct FileRecord: Identifiable, Sendable {
    public var id: Int64; public var rootID: Int64; public var path: String; public var ext: String
    public var stamp: String; public var indexedStamp: String; public var status: String
    public var warning: String; public var excluded: Bool = false; public var bodyState: String = "unknown"; public var size: Int64; public var modified: Double; public var indexedAt: Double
    public var name: String { URL(fileURLWithPath: path).lastPathComponent }
    public var stale: Bool { !indexedStamp.isEmpty && stamp != indexedStamp }
    public var needsAttention: Bool { stale || (status != "ready" && status != "cached") }
}
public struct MatchHit: Identifiable, Hashable, Sendable {
    public let segment: Int
    public let range: NSRange
    public var termIndex: Int
    public var id: String { "\(segment):\(range.location):\(range.length)" }
    public init(segment: Int, range: NSRange, termIndex: Int = 0) {
        self.segment = segment
        self.range = range
        self.termIndex = termIndex
    }
    public static func == (lhs: MatchHit, rhs: MatchHit) -> Bool {
        lhs.segment == rhs.segment && lhs.range == rhs.range
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(segment)
        hasher.combine(range.location)
        hasher.combine(range.length)
    }
}
public struct SearchResult: Identifiable, Sendable {
    // A search result is one immutable content-and-hit snapshot, including reparses
    // of an unchanged source file. File id/stamp alone cannot identify this snapshot.
    public let revision = UUID()
    public let file: FileRecord
    public let segments: [Segment]
    public let hits: [MatchHit]
    public let isSummaryOnly: Bool
    public let hitCount: Int
    public let terms: [String]
    public var id: Int64 { file.id }
    public init(file: FileRecord, segments: [Segment], hits: [MatchHit], terms: [String] = []) {
        self.file = file
        self.segments = segments
        self.hits = hits
        self.isSummaryOnly = false
        self.hitCount = hits.count
        self.terms = terms
    }
    public init(summaryFile: FileRecord, hitCount: Int, terms: [String] = []) {
        self.file = summaryFile
        self.segments = []
        self.hits = []
        self.isSummaryOnly = true
        self.hitCount = hitCount
        self.terms = terms
    }
    public var snippet: String {
        guard let h = hits.first(where:{$0.segment > 0}) ?? hits.first, h.segment < segments.count else { return file.warning.isEmpty ? file.path : file.warning }
        let t = segments[h.segment].text as NSString
        let start = max(0, h.range.location - 35), end = min(t.length, NSMaxRange(h.range) + 85)
        return t.substring(with: t.rangeOfComposedCharacterSequences(for:NSRange(location: start, length: end-start))).replacingOccurrences(of: "\n", with: " ")
    }
}
public struct SearchOptions: Sendable {
    public var query: String = ""; public var allTerms = true; public var semanticHybrid = false; public var rootID: Int64?; public var category = "全部类型"
    public var filename = ""; public var onlyIssues = false; public var issueKind: String = "all"; public var onlyExcluded = false; public var limit = 200; public var offset = 0; public var sort = SearchSort()
    public init() {}
}
public struct SearchPage: Sendable { public var results: [SearchResult]; public var hasMore: Bool; public var checked: Int; public var cancelled: Bool; public var nextOffset: Int }
public final class Cancellation: @unchecked Sendable {
    private let lock = NSLock(); private var value = false
    public init() {}
    public func cancel() { lock.lock(); value = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
public enum Formats {
    public static let word = Set("doc docx docm dot dotx dotm wps wpt rtf".split(separator:" ").map(String.init))
    public static let sheet = Set("xls xlsx xlsm xlsb xlt xltx xltm et ett csv tsv".split(separator:" ").map(String.init))
    public static let slide = Set("ppt pptx pptm pps ppsx ppsm pot potx potm dps dpt".split(separator:" ").map(String.init))
    public static let open = Set("odt ods odp ott ots otp".split(separator:" ").map(String.init))
    public static let text = Set(["txt", "md", "markdown"])
    public static let all = word.union(sheet).union(slide).union(open).union(text).union(["pdf", "xmind"])
    public static let categories = ["全部类型", "Word / WPS", "Excel / WPS", "PowerPoint / WPS", "开放文档", "PDF", "XMind", "Markdown / 文本"]
    public static func matches(_ ext: String, category: String) -> Bool {
        switch category {
        case "Word / WPS": return word.contains(ext)
        case "Excel / WPS": return sheet.contains(ext)
        case "PowerPoint / WPS": return slide.contains(ext)
        case "开放文档": return open.contains(ext)
        case "PDF": return ext == "pdf"
        case "XMind": return ext == "xmind"
        case "Markdown / 文本": return text.contains(ext)
        default: return true
        }
    }
}

public struct Coverage: Sendable, Equatable {
    public var states: [String:Int] = [:]
    public var body = 0; public var empty = 0; public var unknown = 0; public var excluded = 0
    public var total: Int {states.values.reduce(0,+)}
    public var pending: Int {(states["queued"] ?? 0)+(states["parsing"] ?? 0)}
    public var processed: Int {total-pending}
    public var issues: Int {["error","limited","partial","cloud"].reduce(0){$0+(states[$1] ?? 0)}}
    public init() {}
}
public enum Budget {
    public static let textBytes = 24*1024*1024
    public static let segments = 200_000
    public static func cancelled(_ token: Cancellation?) throws {
        if token?.isCancelled == true {throw WMError.message("解析已取消，等待续建")}
    }
}

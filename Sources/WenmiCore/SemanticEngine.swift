import Foundation
import Accelerate
import CoreML
import NaturalLanguage

/// Pure-Swift BERT WordPiece tokenizer matching `BAAI/bge-small-zh-v1.5` (`vocab.txt`).
public final class WordPieceTokenizer: @unchecked Sendable {
    public static let maxLength = 256
    private let vocab: [String: Int32]
    private let clsID: Int32
    private let sepID: Int32
    private let unkID: Int32
    private let padID: Int32

    public init(vocabURL: URL) throws {
        let content = try String(contentsOf: vocabURL, encoding: .utf8)
        var map: [String: Int32] = [:]
        map.reserveCapacity(22000)
        var idx: Int32 = 0
        content.enumerateLines { line, _ in
            map[line] = idx
            idx += 1
        }
        guard map.count > 1000 else {
            throw WMError.message("词表文件损坏或词条不足：\(vocabURL.path)")
        }
        self.vocab = map
        self.padID = map["[PAD]"] ?? 0
        self.unkID = map["[UNK]"] ?? 100
        self.clsID = map["[CLS]"] ?? 101
        self.sepID = map["[SEP]"] ?? 102
    }

    public func encode(_ text: String, maxLength: Int = WordPieceTokenizer.maxLength) -> (ids: [Int32], mask: [Int32], tokenCount: Int) {
        let basicTokens = basicTokenize(text)
        var pieceIDs: [Int32] = [clsID]
        pieceIDs.reserveCapacity(maxLength)
        let limit = max(2, maxLength - 1)
        for token in basicTokens {
            if pieceIDs.count >= limit { break }
            let subIDs = wordPieceTokenize(token)
            for id in subIDs {
                if pieceIDs.count >= limit { break }
                pieceIDs.append(id)
            }
        }
        pieceIDs.append(sepID)
        let validCount = pieceIDs.count
        var mask = [Int32](repeating: 1, count: validCount)
        if validCount < maxLength {
            pieceIDs.append(contentsOf: repeatElement(padID, count: maxLength - validCount))
            mask.append(contentsOf: repeatElement(0, count: maxLength - validCount))
        }
        return (pieceIDs, mask, validCount)
    }

    private func basicTokenize(_ text: String) -> [String] {
        var spaced = ""
        spaced.reserveCapacity(text.utf8.count * 2)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0 || v == 0xFFFD || isControl(scalar) { continue }
            if isWhitespace(scalar) {
                spaced.append(" ")
            } else if isChineseChar(v) || isPunctuation(scalar) {
                spaced.append(" ")
                spaced.append(Character(scalar))
                spaced.append(" ")
            } else {
                spaced.append(Character(scalar))
            }
        }
        var tokens: [String] = []
        for raw in spaced.split(whereSeparator: { $0.isWhitespace }) {
            let lowered = stripAccents(String(raw).lowercased())
            if !lowered.isEmpty { tokens.append(lowered) }
        }
        return tokens
    }

    private func wordPieceTokenize(_ token: String) -> [Int32] {
        if let direct = vocab[token] { return [direct] }
        let chars = Array(token)
        if chars.count > 100 { return [unkID] }
        var out: [Int32] = []
        var start = 0
        while start < chars.count {
            var end = chars.count
            var matched: Int32? = nil
            while start < end {
                var sub = String(chars[start..<end])
                if start > 0 { sub = "##" + sub }
                if let id = vocab[sub] {
                    matched = id
                    break
                }
                end -= 1
            }
            guard let id = matched else { return [unkID] }
            out.append(id)
            start = end
        }
        return out
    }

    private func stripAccents(_ s: String) -> String {
        var result = ""
        for scalar in s.decomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.properties.generalCategory != .nonspacingMark {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private func isWhitespace(_ s: Unicode.Scalar) -> Bool {
        s == " " || s == "\t" || s == "\n" || s == "\r" || s.properties.generalCategory == .spaceSeparator
    }

    private func isControl(_ s: Unicode.Scalar) -> Bool {
        if s == "\t" || s == "\n" || s == "\r" { return false }
        let cat = s.properties.generalCategory
        return cat == .control || cat == .format
    }

    private func isPunctuation(_ s: Unicode.Scalar) -> Bool {
        let cp = s.value
        if (cp >= 33 && cp <= 47) || (cp >= 58 && cp <= 64) || (cp >= 91 && cp <= 96) || (cp >= 123 && cp <= 126) {
            return true
        }
        switch s.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation:
            return true
        default:
            return false
        }
    }

    private func isChineseChar(_ cp: UInt32) -> Bool {
        (cp >= 0x4E00 && cp <= 0x9FFF) ||
        (cp >= 0x3400 && cp <= 0x4DBF) ||
        (cp >= 0x20000 && cp <= 0x2A6DF) ||
        (cp >= 0x2A700 && cp <= 0x2B73F) ||
        (cp >= 0x2B740 && cp <= 0x2B81F) ||
        (cp >= 0x2B820 && cp <= 0x2CEAF) ||
        (cp >= 0xF900 && cp <= 0xFAFF) ||
        (cp >= 0x2F800 && cp <= 0x2FA1F)
    }
}

/// Compact 512-dim quantized vector stored in SQLite (`64 B` 1-bit binary + `512 B` INT8 + `scale`).
public struct QuantizedVector: Sendable, Equatable {
    public static let dimension = 512
    public static let binaryWords = 8 // 8 * 64 = 512 bits
    public static let modelVersion: Int64 = 1

    public let scale: Float
    public let binaryData: Data
    public let int8Data: Data

    public init(scale: Float, binaryData: Data, int8Data: Data) {
        self.scale = scale
        self.binaryData = binaryData
        self.int8Data = int8Data
    }

    public static func encode(_ vector: [Float]) -> QuantizedVector {
        precondition(vector.count == dimension, "Expected \(dimension)-dim embedding")
        var maxAbs: Float = 0
        vDSP_maxmgv(vector, 1, &maxAbs, vDSP_Length(dimension))
        let scale = max(maxAbs / 127.0, 1e-12)
        let invScale = 1.0 / scale

        var int8Bytes = [Int8](repeating: 0, count: dimension)
        var words = [UInt64](repeating: 0, count: binaryWords)
        for i in 0..<dimension {
            let v = vector[i]
            let q = Int(roundf(v * invScale))
            int8Bytes[i] = Int8(clamping: max(-127, min(127, q)))
            if v > 0 {
                words[i >> 6] |= (UInt64(1) << UInt64(i & 63))
            }
        }
        let binData = words.withUnsafeBytes { Data($0) }
        let qData = int8Bytes.withUnsafeBytes { Data($0) }
        return QuantizedVector(scale: scale, binaryData: binData, int8Data: qData)
    }

    public static func packBinary(_ vector: [Float]) -> [UInt64] {
        var words = [UInt64](repeating: 0, count: binaryWords)
        let count = min(vector.count, dimension)
        for i in 0..<count where vector[i] > 0 {
            words[i >> 6] |= (UInt64(1) << UInt64(i & 63))
        }
        return words
    }

    /// ARM64 hardware `cnt` popcount Hamming similarity in [-512, +512].
    @inline(__always)
    public static func hammingSimilarity(queryWords: [UInt64], docBinaryData: Data) -> Int {
        guard docBinaryData.count == binaryWords * MemoryLayout<UInt64>.size else { return -512 }
        return docBinaryData.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt64.self)
            var diff = 0
            for i in 0..<binaryWords {
                diff += (queryWords[i] ^ ptr[i]).nonzeroBitCount
            }
            return dimension - 2 * diff
        }
    }

    /// Exact dequantized INT8 cosine dot product via Apple Accelerate `vDSP_dotpr`.
    @inline(__always)
    public static func cosineInt8(query: [Float], docInt8Data: Data, scale: Float) -> Float {
        guard query.count == dimension, docInt8Data.count == dimension else { return 0 }
        var floatBuf = [Float](repeating: 0, count: dimension)
        docInt8Data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int8.self)
            vDSP_vflt8(ptr.baseAddress!, 1, &floatBuf, 1, vDSP_Length(dimension))
        }
        var dot: Float = 0
        vDSP_dotpr(query, 1, floatBuf, 1, &dot, vDSP_Length(dimension))
        return dot * scale
    }
}

/// Thread-safe Apple Silicon CoreML semantic embedder (`BAAI/bge-small-zh-v1.5`, FP16 ANE/GPU/CPU).
public final class SemanticEmbedder: @unchecked Sendable {
    public static let shared = SemanticEmbedder()
    public static let queryInstruction = "为这个句子生成表示以用于检索相关文章："

    private let lock = NSLock()
    private var loaded = false
    private var model: MLModel?
    private var tokenizer: WordPieceTokenizer?
    private var loadError: String?
    private let customModelDir: URL?

    public init(modelDirectory: URL? = nil) {
        self.customModelDir = modelDirectory
    }

    public var isAvailable: Bool {
        ensureLoaded()
        return lock.withLock { model != nil && tokenizer != nil }
    }

    public var diagnosticMessage: String? {
        ensureLoaded()
        return lock.withLock { loadError }
    }

    public static func locateModelDirectory(custom: URL? = nil) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let custom { candidates.append(custom) }
        if let env = ProcessInfo.processInfo.environment["WENMI_SEMANTIC_MODEL_DIR"], !env.isEmpty {
            candidates.append(URL(fileURLWithPath: (env as NSString).expandingTildeInPath))
        }
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("SemanticModel"))
        }
        if let exe = Bundle.main.executableURL {
            candidates.append(exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/SemanticModel"))
        }
        // Development fallback when running swift test from repository root
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("Resources/SemanticModel"))
        for dir in candidates {
            let compiled = dir.appendingPathComponent("BgeSmallZh.mlmodelc")
            let vocab = dir.appendingPathComponent("vocab.txt")
            if fm.fileExists(atPath: compiled.path) && fm.fileExists(atPath: vocab.path) {
                return dir
            }
        }
        return nil
    }

    private func ensureLoaded() {
        lock.lock()
        if loaded { lock.unlock(); return }
        loaded = true
        lock.unlock()

        guard let dir = Self.locateModelDirectory(custom: customModelDir) else {
            lock.withLock { loadError = "未找到离线语义模型资源（SemanticModel/BgeSmallZh.mlmodelc）" }
            return
        }
        do {
            let tok = try WordPieceTokenizer(vocabURL: dir.appendingPathComponent("vocab.txt"))
            let config = MLModelConfiguration()
            config.computeUnits = .all
            let mlModel = try MLModel(contentsOf: dir.appendingPathComponent("BgeSmallZh.mlmodelc"), configuration: config)
            lock.withLock {
                self.tokenizer = tok
                self.model = mlModel
                self.loadError = nil
            }
        } catch {
            lock.withLock { loadError = "语义模型加载失败：\(error.localizedDescription)" }
        }
    }

    public func embedRaw(_ text: String) -> [Float]? {
        ensureLoaded()
        let pair: (MLModel, WordPieceTokenizer)? = lock.withLock {
            guard let m = model, let t = tokenizer else { return nil }
            return (m, t)
        }
        guard let (mlModel, tok) = pair else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let encoded = tok.encode(trimmed, maxLength: WordPieceTokenizer.maxLength)
        do {
            let idsArr = try MLMultiArray(shape: [1, NSNumber(value: WordPieceTokenizer.maxLength)], dataType: .int32)
            let maskArr = try MLMultiArray(shape: [1, NSNumber(value: WordPieceTokenizer.maxLength)], dataType: .int32)
            let idsPtr = idsArr.dataPointer.bindMemory(to: Int32.self, capacity: WordPieceTokenizer.maxLength)
            let maskPtr = maskArr.dataPointer.bindMemory(to: Int32.self, capacity: WordPieceTokenizer.maxLength)
            for i in 0..<WordPieceTokenizer.maxLength {
                idsPtr[i] = encoded.ids[i]
                maskPtr[i] = encoded.mask[i]
            }
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "input_ids": MLFeatureValue(multiArray: idsArr),
                "attention_mask": MLFeatureValue(multiArray: maskArr),
            ])
            let output = try mlModel.prediction(from: provider)
            guard let emb = output.featureValue(for: "embedding")?.multiArrayValue else { return nil }
            let count = emb.count
            guard count == QuantizedVector.dimension else { return nil }
            var vec = [Float](repeating: 0, count: count)
            if emb.dataType == .float32 {
                let ptr = emb.dataPointer.bindMemory(to: Float.self, capacity: count)
                for i in 0..<count { vec[i] = ptr[i] }
            } else {
                for i in 0..<count { vec[i] = emb[i].floatValue }
            }
            // Ensure unit L2 norm
            var sumSq: Float = 0
            vDSP_dotpr(vec, 1, vec, 1, &sumSq, vDSP_Length(count))
            let inv = 1.0 / max(sqrtf(sumSq), 1e-12)
            var scale = inv
            vDSP_vsmul(vec, 1, &scale, &vec, 1, vDSP_Length(count))
            return vec
        } catch {
            return nil
        }
    }

    public func embedQuery(_ query: String) -> [Float]? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return embedRaw(Self.queryInstruction + trimmed)
    }

    public func embedDocument(title: String, segments: [Segment]) -> QuantizedVector? {
        var text = title
        var charBudget = 420
        for seg in segments.dropFirst() {
            let clean = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty { continue }
            text.append("\n")
            if clean.count <= charBudget {
                text.append(clean)
                charBudget -= clean.count
            } else {
                text.append(String(clean.prefix(charBudget)))
                charBudget = 0
            }
            if charBudget <= 0 { break }
        }
        guard let vec = embedRaw(text) else { return nil }
        return QuantizedVector.encode(vec)
    }
}

/// Pure-Swift CJK word + character bigram extractor for hybrid BM25 lexical recall.
public enum LexicalQueryExpander {
    private static let stopWords: Set<String> = [
        "的", "了", "在", "是", "和", "与", "或", "及", "对", "把", "被", "从", "到",
        "吗", "呢", "啊", "吧", "这", "那", "有", "什么", "怎么", "如何", "哪些", "多少",
        "一下", "一个", "关于", "相关", "里面", "之后", "以后", "时候", "问题", "如果",
    ]

    /// Extract meaningful lexical keywords from a natural-language Chinese/English query
    /// using Apple's `NLTokenizer` plus exact tokens and fallback CJK bigrams.
    public static func extractKeywords(_ query: String, maxTerms: Int = 14) -> [String] {
        let normalized = MatchEngine.normalized(query).0
        var seen = Set<String>()
        var result: [String] = []

        func push(_ raw: String) {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty, s.count <= 64, !stopWords.contains(s) else { return }
            if s.count == 1, let first = s.unicodeScalars.first, first.value >= 0x4E00 && first.value <= 0x9FFF {
                return
            }
            if seen.insert(s).inserted { result.append(s) }
        }

        // 1. Preserve explicit space-separated / quoted short terms first (codes, IDs, numbers)
        for term in MatchEngine.terms(query) where term.count <= 16 {
            push(term)
        }

        // 2. Apple NaturalLanguage word segmentation (handles natural Chinese sentences!)
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = normalized
        tokenizer.enumerateTokens(in: normalized.startIndex..<normalized.endIndex) { range, _ in
            let token = String(normalized[range])
            push(token)
            return result.count < maxTerms * 2
        }

        // 3. Add CJK character bigrams from longer compound words for substring resilience
        if result.count < maxTerms {
            let words = result
            for w in words where w.count >= 4 {
                let chars = Array(w)
                var i = 0
                while i + 1 < chars.count && result.count < maxTerms {
                    let a = chars[i].unicodeScalars.first?.value ?? 0
                    let b = chars[i + 1].unicodeScalars.first?.value ?? 0
                    if (a >= 0x4E00 && a <= 0x9FFF) && (b >= 0x4E00 && b <= 0x9FFF) {
                        push(String(chars[i...i + 1]))
                    }
                    i += 1
                }
            }
        }

        return Array(result.prefix(maxTerms))
    }
}

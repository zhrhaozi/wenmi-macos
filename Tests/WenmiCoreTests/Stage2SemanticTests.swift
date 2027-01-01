import XCTest
import Foundation
@testable import WenmiCore

final class Stage2SemanticTests: XCTestCase {
    private func tempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wenmi-stage2-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testQuantizedVectorRoundTripAndHammingMonotonicity() {
        var a = [Float](repeating: 0, count: QuantizedVector.dimension)
        var b = [Float](repeating: 0, count: QuantizedVector.dimension)
        var c = [Float](repeating: 0, count: QuantizedVector.dimension)
        for i in 0..<QuantizedVector.dimension {
            a[i] = sinf(Float(i) * 0.13)
            b[i] = a[i] * 0.95 + cosf(Float(i) * 0.27) * 0.15
            c[i] = -a[i]
        }
        func normalize(_ v: inout [Float]) {
            let n = sqrtf(v.reduce(0) { $0 + $1 * $1 })
            for i in 0..<v.count { v[i] /= n }
        }
        normalize(&a); normalize(&b); normalize(&c)
        let qa = QuantizedVector.encode(a)
        let qb = QuantizedVector.encode(b)
        let qc = QuantizedVector.encode(c)

        XCTAssertEqual(qa.binaryData.count, 64)
        XCTAssertEqual(qa.int8Data.count, 512)

        let qBin = QuantizedVector.packBinary(a)
        let hSelf = QuantizedVector.hammingSimilarity(queryWords: qBin, docBinaryData: qa.binaryData)
        let hNear = QuantizedVector.hammingSimilarity(queryWords: qBin, docBinaryData: qb.binaryData)
        let hOpp = QuantizedVector.hammingSimilarity(queryWords: qBin, docBinaryData: qc.binaryData)
        XCTAssertEqual(hSelf, 512)
        XCTAssertGreaterThan(hNear, 350)
        XCTAssertLessThan(hOpp, -400)

        let cosSelf = QuantizedVector.cosineInt8(query: a, docInt8Data: qa.int8Data, scale: qa.scale)
        let cosNear = QuantizedVector.cosineInt8(query: a, docInt8Data: qb.int8Data, scale: qb.scale)
        let cosOpp = QuantizedVector.cosineInt8(query: a, docInt8Data: qc.int8Data, scale: qc.scale)
        XCTAssertGreaterThan(cosSelf, 0.998)
        XCTAssertGreaterThan(cosNear, 0.90)
        XCTAssertLessThan(cosOpp, -0.99)
    }

    func testLexicalQueryExpanderHandlesNaturalChineseSentences() {
        let keywords = LexicalQueryExpander.extractKeywords("员工调岗之后原来的系统账号怎么冻结防止越权")
        XCTAssertFalse(keywords.isEmpty)
        XCTAssertTrue(keywords.contains(where: { $0.contains("员工") || $0.contains("调岗") || $0.contains("账号") || $0.contains("冻结") }))
    }

    func testCoreMLModelTokenizationAndSemanticHybridRetrieval() throws {
        guard let modelDir = SemanticEmbedder.locateModelDirectory() else {
            throw XCTSkip("SemanticModel resources not present in test working directory")
        }
        let embedder = SemanticEmbedder(modelDirectory: modelDir)
        XCTAssertTrue(embedder.isAvailable, "CoreML BgeSmallZh model should load: \(embedder.diagnosticMessage ?? "")")

        // Verify WordPiece tokenizer & CoreML semantic similarity on oral-to-formal Chinese pair
        let qVec = try XCTUnwrap(embedder.embedQuery("员工调岗之后原来的工作账号怎么关掉防止乱看数据"))
        let posDoc = try XCTUnwrap(embedder.embedRaw("划转生效日T+0零时，原归属单位生产系统账号进入只读冻结态，避免跨区越权访问历史工单。"))
        let negDoc = try XCTUnwrap(embedder.embedRaw("园区班车冬季发车时刻表与地下车库充电桩使用公约。"))

        let posQ = QuantizedVector.encode(posDoc)
        let negQ = QuantizedVector.encode(negDoc)
        let posSim = QuantizedVector.cosineInt8(query: qVec, docInt8Data: posQ.int8Data, scale: posQ.scale)
        let negSim = QuantizedVector.cosineInt8(query: qVec, docInt8Data: negQ.int8Data, scale: negQ.scale)
        XCTAssertGreaterThan(posSim, 0.55, "Relevant formal doc should have high semantic cosine: \(posSim)")
        XCTAssertGreaterThan(posSim - negSim, 0.08, "Semantic gap should clearly separate relevant vs irrelevant doc (pos=\(posSim), neg=\(negSim))")

        // End-to-end Database vector backfill + semanticHybrid search + preview highlight
        let dir = try tempDir("hybrid")
        defer { try? FileManager.default.removeItem(at: dir) }
        let docsDir = dir.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        let f1 = docsDir.appendingPathComponent("人员跨省划转账号权限收口管理办法.txt")
        let f2 = docsDir.appendingPathComponent("超大表格截断预算规范.txt")
        let f3 = docsDir.appendingPathComponent("园区班车冬季发车时刻表.txt")
        try "划转生效日T+0零时，原归属单位生产系统账号进入只读冻结态，避免跨区越权访问历史工单。".write(to: f1, atomically: true, encoding: .utf8)
        try "表格达到24 MiB或200,000段正文预算上限时保存已提取部分并标为受限，已提取内容仍可正常检索与预览。".write(to: f2, atomically: true, encoding: .utf8)
        try "园区班车冬季发车时刻表与地下车库充电桩使用公约，请通过综合办公门户预约。".write(to: f3, atomically: true, encoding: .utf8)

        let db = try Database(url: dir.appendingPathComponent("index.sqlite"))
        try db.addRoot(docsDir.path)
        let rootID = try XCTUnwrap(try db.roots().first?.id)
        for url in [f1, f2, f3] {
            let stamp = try FileStamp.read(url.path)
            try db.discover(rootID: rootID, path: url.path, stamp: stamp)
            let rec = try XCTUnwrap(try db.record(path: url.path))
            let doc = try DocumentParser.parse(url, formulas: false, compatibility: false)
            try db.commit(rec, document: doc)
        }

        let backfilled = try db.backfillVectors(limit: 10, embedder: embedder)
        XCTAssertEqual(backfilled, 3)
        let cov = db.vectorCoverage()
        XCTAssertEqual(cov.vectorized, 3)
        XCTAssertEqual(cov.eligible, 3)

        // Exact AND query returns 0 hits for oral phrasing with zero exact phrase match
        var exactOpts = SearchOptions()
        exactOpts.query = "人调走以后旧系统怎么关掉防偷看"
        exactOpts.allTerms = true
        exactOpts.semanticHybrid = false
        let exactPage = try db.searchSummaries(exactOpts)
        XCTAssertTrue(exactPage.results.isEmpty)

        // Semantic Hybrid mode ranks f1 #1!
        var semOpts = SearchOptions()
        semOpts.query = "人调走以后旧系统怎么关掉防偷看"
        semOpts.semanticHybrid = true
        let semPage = try db.searchSemanticHybrid(semOpts, embedder: embedder)
        XCTAssertFalse(semPage.results.isEmpty)
        XCTAssertEqual(semPage.results.first?.file.name, f1.lastPathComponent)

        // Second oral query ranks f2 #1!
        semOpts.query = "表太大了切掉一半之后前面读出来的还能搜到吗"
        let semPage2 = try db.searchSemanticHybrid(semOpts, embedder: embedder)
        XCTAssertEqual(semPage2.results.first?.file.name, f2.lastPathComponent)

        // Preview loads cleanly in semanticHybrid mode
        let preview = try XCTUnwrap(try db.loadPreview(fileID: semPage2.results[0].id, query: semOpts.query, allTerms: false, semanticHybrid: true))
        XCTAssertEqual(preview.file.name, f2.lastPathComponent)
    }
}

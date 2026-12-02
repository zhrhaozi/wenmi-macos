import XCTest
@testable import WenmiCore

final class Stage1M1Tests: XCTestCase {
    var temp: URL!

    private static let cachedSheetsBinary: URL = {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let manifest = packageRoot.appendingPathComponent("SheetParser/Cargo.toml")
        let targetDir = ProcessInfo.processInfo.environment["CARGO_TARGET_DIR"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-stage1-m1-cargo", isDirectory: true)
        try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let cargo = findCargoExecutable()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cargo)
        process.arguments = ["build", "--release", "--locked", "--manifest-path", manifest.path]
        var env = ProcessInfo.processInfo.environment
        env["CARGO_TARGET_DIR"] = targetDir.path
        process.environment = env
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            fatalError("Failed to launch cargo at \(cargo): \(error)")
        }
        if process.terminationStatus != 0 {
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            fatalError("cargo build failed (\(process.terminationStatus)): \(output)")
        }
        return targetDir.appendingPathComponent("release/wenmi-sheets")
    }()

    private static func findCargoExecutable() -> String {
        if let env = ProcessInfo.processInfo.environment["CARGO_BIN"], FileManager.default.isExecutableFile(atPath: env) {
            return env
        }
        let homeCargo = ("~/.cargo/bin/cargo" as NSString).expandingTildeInPath
        if FileManager.default.isExecutableFile(atPath: homeCargo) {
            return homeCargo
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = String(dir) + "/cargo"
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return "/opt/homebrew/bin/cargo"
    }

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-m1-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    private func makeZip(_ parts: [String: String], name: String) throws -> URL {
        let dir = temp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (relPath, content) in parts {
            let fileURL = dir.appendingPathComponent(relPath)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        let out = temp.appendingPathComponent(name)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        p.currentDirectoryURL = dir
        p.arguments = ["-q", "-r", out.path, "."]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return out
    }

    private func makeXLSX(sheets: [(name: String, xml: String)], name: String = UUID().uuidString + ".xlsx") throws -> URL {
        var sheetEntries = ""
        var relEntries = ""
        var contentTypeEntries = ""
        var parts: [String: String] = [
            "_rels/.rels": "<?xml version='1.0' encoding='UTF-8'?><Relationships xmlns='http://schemas.openxmlformats.org/package/2006/relationships'><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument' Target='xl/workbook.xml'/></Relationships>"
        ]
        for (idx, sheet) in sheets.enumerated() {
            let n = idx + 1
            sheetEntries += "<sheet name='\(sheet.name)' sheetId='\(n)' r:id='r\(n)'/>"
            relEntries += "<Relationship Id='r\(n)' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet' Target='worksheets/sheet\(n).xml'/>"
            contentTypeEntries += "<Override PartName='/xl/worksheets/sheet\(n).xml' ContentType='application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml'/>"
            parts["xl/worksheets/sheet\(n).xml"] = sheet.xml
        }
        parts["[Content_Types].xml"] = "<?xml version='1.0' encoding='UTF-8'?><Types xmlns='http://schemas.openxmlformats.org/package/2006/content-types'><Default Extension='rels' ContentType='application/vnd.openxmlformats-officedocument.relationships+xml'/><Default Extension='xml' ContentType='application/xml'/><Override PartName='/xl/workbook.xml' ContentType='application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml'/>\(contentTypeEntries)</Types>"
        parts["xl/workbook.xml"] = "<?xml version='1.0' encoding='UTF-8'?><workbook xmlns='http://schemas.openxmlformats.org/spreadsheetml/2006/main' xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><sheets>\(sheetEntries)</sheets></workbook>"
        parts["xl/_rels/workbook.xml.rels"] = "<?xml version='1.0' encoding='UTF-8'?><Relationships xmlns='http://schemas.openxmlformats.org/package/2006/relationships'>\(relEntries)</Relationships>"
        return try makeZip(parts, name: name)
    }

    private func runWenmiSheets(_ file: URL, formulas: Bool = true) throws -> (status: Int32, doc: ParsedDocument?, stderr: String) {
        let output = temp.appendingPathComponent("sheets-\(UUID().uuidString).json")
        let errFile = temp.appendingPathComponent("sheets-\(UUID().uuidString).err")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        FileManager.default.createFile(atPath: errFile.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: output)
        let errHandle = try FileHandle(forWritingTo: errFile)
        defer { try? outHandle.close(); try? errHandle.close() }

        let p = Process()
        p.executableURL = Self.cachedSheetsBinary
        p.arguments = [file.path, formulas ? "formulas" : "values"]
        p.standardOutput = outHandle
        p.standardError = errHandle
        try p.run()
        p.waitUntilExit()

        let errStr = String(data: (try? Data(contentsOf: errFile)) ?? Data(), encoding: .utf8) ?? ""
        let doc: ParsedDocument?
        if p.terminationStatus == 0 {
            doc = try autoreleasepool {
                try JSONDecoder().decode(ParsedDocument.self, from: Data(contentsOf: output))
            }
        } else {
            doc = nil
        }
        return (p.terminationStatus, doc, errStr)
    }

    private func excelCol(_ index: Int) -> String {
        var n = index + 1
        var s = ""
        while n > 0 {
            n -= 1
            s = String(UnicodeScalar(65 + n % 26)!) + s
            n /= 26
        }
        return s
    }

    // MARK: - F1: MatchHit termIndex & Dedup

    func testMatchHitTermIndexAndOverlapRetention() throws {
        let segments = [Segment("正文", "中国移动 预算明细")]
        let terms = MatchEngine.terms("中国移动 移动 预算")
        XCTAssertEqual(terms, ["中国移动", "移动", "预算"])

        let hits = try XCTUnwrap(MatchEngine.match(segments, terms: terms, all: true))
        XCTAssertEqual(hits.count, 3)
        XCTAssertEqual(hits[0].range, NSRange(location: 0, length: 4))
        XCTAssertEqual(hits[0].termIndex, 0)
        XCTAssertEqual(hits[1].range, NSRange(location: 2, length: 2))
        XCTAssertEqual(hits[1].termIndex, 1)
        XCTAssertEqual(hits[2].range, NSRange(location: 5, length: 2))
        XCTAssertEqual(hits[2].termIndex, 2)

        let hitA = MatchHit(segment: 0, range: NSRange(location: 2, length: 2), termIndex: 0)
        let hitB = MatchHit(segment: 0, range: NSRange(location: 2, length: 2), termIndex: 2)
        XCTAssertEqual(hitA, hitB)
        XCTAssertEqual(hitA.hashValue, hitB.hashValue)
        var set = Set<MatchHit>()
        XCTAssertTrue(set.insert(hitA).inserted)
        XCTAssertFalse(set.insert(hitB).inserted)
        XCTAssertEqual(set.first?.termIndex, 0)
    }

    // MARK: - F2: SearchResult Summary / Snapshot & SearchOptions.issueKind

    func testSearchResultSummaryAndFullInitializersAndMemoryEstimate() {
        let file = FileRecord(
            id: 7, rootID: 1, path: "/tmp/report.xlsx", ext: "xlsx",
            stamp: "s1", indexedStamp: "s1", status: "partial", warning: "缺少缓存结果",
            size: 1024, modified: 100, indexedAt: 200
        )
        let seg = Segment("A1", "abc")
        let full = SearchResult(
            file: file,
            segments: [seg],
            hits: [MatchHit(segment: 0, range: NSRange(location: 0, length: 3), termIndex: 1)],
            terms: ["abc"]
        )
        XCTAssertFalse(full.isSummaryOnly)
        XCTAssertEqual(full.hitCount, 1)
        XCTAssertEqual(full.terms, ["abc"])
        XCTAssertEqual(full.estimatedMemoryBytes, 256 + 96 + "A1".utf8.count + "abc".utf8.count)

        let legacyCompat = SearchResult(file: file, segments: [], hits: [])
        XCTAssertFalse(legacyCompat.isSummaryOnly)
        XCTAssertEqual(legacyCompat.hitCount, 0)
        XCTAssertEqual(legacyCompat.terms, [])
        XCTAssertEqual(legacyCompat.estimatedMemoryBytes, 256)

        let summary = SearchResult(summaryFile: file, hitCount: 15, terms: ["alpha", "beta"])
        XCTAssertTrue(summary.isSummaryOnly)
        XCTAssertTrue(summary.segments.isEmpty)
        XCTAssertTrue(summary.hits.isEmpty)
        XCTAssertEqual(summary.hitCount, 15)
        XCTAssertEqual(summary.terms, ["alpha", "beta"])
        XCTAssertEqual(summary.estimatedMemoryBytes, 256)
        XCTAssertEqual(summary.snippet, "缺少缓存结果")

        let noWarnFile = FileRecord(
            id: 8, rootID: 1, path: "/tmp/clean.txt", ext: "txt",
            stamp: "s2", indexedStamp: "s2", status: "ready", warning: "",
            size: 10, modified: 100, indexedAt: 200
        )
        let cleanSummary = SearchResult(summaryFile: noWarnFile, hitCount: 0)
        XCTAssertEqual(cleanSummary.snippet, "/tmp/clean.txt")

        let options = SearchOptions()
        XCTAssertEqual(options.issueKind, "all")
    }

    // MARK: - F3: SheetParser Shared Budget & partial: false

    func testSheetParserNormalWithFormulasIsReadyAndSearchable() throws {
        let xlsx = try makeXLSX(sheets: [(
            name: "Summary",
            xml: "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>季度营收</t></is></c><c r='B1' t='str'><f>SUM(A2:A10)</f><v>4200</v></c></row></sheetData></worksheet>"
        )])
        let res = try runWenmiSheets(xlsx, formulas: true)
        XCTAssertEqual(res.status, 0, res.stderr)
        let doc = try XCTUnwrap(res.doc)
        XCTAssertFalse(doc.partial)
        XCTAssertNil(doc.limitReason)
        XCTAssertEqual(doc.warnings.count, 2)
        XCTAssertTrue(doc.segments.contains { $0.text == "季度营收" })
        XCTAssertTrue(doc.segments.contains { $0.text == "4200" })
        XCTAssertTrue(doc.segments.contains { $0.location.contains("公式") && $0.text == "SUM(A2:A10)" })

        let db = try Database(url: temp.appendingPathComponent("db-ready/index.sqlite"))
        try db.addRoot(temp.path)
        let root = try XCTUnwrap(db.roots().first)
        try db.discover(rootID: root.id, path: xlsx.path, stamp: FileStamp.read(xlsx.path))
        let file = try XCTUnwrap(db.queued())
        try db.commit(file, document: doc)
        XCTAssertEqual(try db.record(file.id)?.status, "ready")

        var q = SearchOptions()
        q.query = "SUM(A2:A10)"
        XCTAssertEqual(try db.search(q).results.count, 1)
    }

    func testSheetParserEmptyWorkbookIsPartial() throws {
        let xlsx = try makeXLSX(sheets: [(
            name: "Empty",
            xml: "<worksheet><sheetData></sheetData></worksheet>"
        )])
        let res = try runWenmiSheets(xlsx, formulas: true)
        XCTAssertEqual(res.status, 0, res.stderr)
        let doc = try XCTUnwrap(res.doc)
        XCTAssertTrue(doc.segments.isEmpty)
        XCTAssertTrue(doc.partial)
        XCTAssertNil(doc.limitReason)
    }

    func testSheetParserSegmentLimitBoundaryValuesAndFormulas() throws {
        // 1. Exact 200,000 segments (100,000 values + 100,000 formulas) -> ready, no limitReason
        var exactRows = String()
        exactRows.reserveCapacity(8_000_000)
        for r in 1...100_000 {
            exactRows += "<row r='\(r)'><c r='A\(r)' t='str'><f>F\(r)</f><v>V\(r)</v></c></row>"
        }
        let exactXLSX = try makeXLSX(sheets: [(
            name: "S1",
            xml: "<worksheet><sheetData>\(exactRows)</sheetData></worksheet>"
        )], name: "exact200k.xlsx")
        let exactRes = try runWenmiSheets(exactXLSX, formulas: true)
        XCTAssertEqual(exactRes.status, 0, exactRes.stderr)
        var exactDoc = try XCTUnwrap(exactRes.doc)
        XCTAssertEqual(exactDoc.segments.count, 200_000)
        XCTAssertNil(exactDoc.limitReason)
        XCTAssertFalse(exactDoc.partial)

        let db = try Database(url: temp.appendingPathComponent("db-seg/index.sqlite"))
        try db.addRoot(temp.path)
        let root = try XCTUnwrap(db.roots().first)
        try db.discover(rootID: root.id, path: exactXLSX.path, stamp: FileStamp.read(exactXLSX.path))
        let exactFile = try XCTUnwrap(db.queued())
        try exactDoc.spool(to: temp)
        try db.commit(exactFile, document: exactDoc)
        XCTAssertEqual(try db.record(exactFile.id)?.status, "ready")

        // 2. Over 200,000 inside formula loop (199,995 values + 10 formulas + Sheet2)
        var overFormulaRows = String()
        overFormulaRows.reserveCapacity(9_000_000)
        for r in 1...199_995 {
            if r <= 10 {
                overFormulaRows += "<row r='\(r)'><c r='A\(r)' t='str'><f>KEEP_FORMULA_\(r)</f><v>VAL_\(r)</v></c></row>"
            } else {
                overFormulaRows += "<row r='\(r)'><c r='A\(r)'><v>\(r)</v></c></row>"
            }
        }
        let overFormulaXLSX = try makeXLSX(sheets: [
            (name: "S1", xml: "<worksheet><sheetData>\(overFormulaRows)</sheetData></worksheet>"),
            (name: "S2", xml: "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>UNREACHED_SHEET2</t></is></c></row></sheetData></worksheet>")
        ], name: "over200k_formula.xlsx")
        let overRes = try runWenmiSheets(overFormulaXLSX, formulas: true)
        XCTAssertEqual(overRes.status, 0, overRes.stderr)
        var overDoc = try XCTUnwrap(overRes.doc)
        XCTAssertEqual(overDoc.segments.count, 200_000)
        XCTAssertEqual(overDoc.limitReason, "非空正文段数预算（200000 段）")
        XCTAssertFalse(overDoc.partial)
        XCTAssertTrue(overDoc.warnings.contains { $0.contains("达到非空正文段数预算（200000 段）；已保存已提取内容，后续内容尚未覆盖") })
        XCTAssertTrue(overDoc.segments.contains { $0.text == "KEEP_FORMULA_5" })
        XCTAssertFalse(overDoc.segments.contains { $0.text == "KEEP_FORMULA_6" })
        XCTAssertFalse(overDoc.segments.contains { $0.text == "UNREACHED_SHEET2" })

        try db.discover(rootID: root.id, path: overFormulaXLSX.path, stamp: FileStamp.read(overFormulaXLSX.path))
        let overFile = try XCTUnwrap(db.queued())
        try overDoc.spool(to: temp)
        try db.commit(overFile, document: overDoc)
        XCTAssertEqual(try db.record(overFile.id)?.status, "limited")
        var q = SearchOptions()
        q.query = "KEEP_FORMULA_5"
        XCTAssertEqual(try db.search(q).results.count, 1)
        q.query = "UNREACHED_SHEET2"
        XCTAssertEqual(try db.search(q).results.count, 0)

        // 3. Over 200,000 inside value loop (200,001 values + formula on Sheet1 + Sheet2)
        var overValueRows = String()
        overValueRows.reserveCapacity(9_000_000)
        overValueRows += "<row r='1'><c r='A1' t='str'><f>SKIPPED_FORMULA</f><v>V1</v></c></row>"
        for r in 2...200_001 {
            overValueRows += "<row r='\(r)'><c r='A\(r)'><v>\(r)</v></c></row>"
        }
        let overValueXLSX = try makeXLSX(sheets: [
            (name: "S1", xml: "<worksheet><sheetData>\(overValueRows)</sheetData></worksheet>"),
            (name: "S2", xml: "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>UNREACHED</t></is></c></row></sheetData></worksheet>")
        ], name: "over200k_value.xlsx")
        let valRes = try runWenmiSheets(overValueXLSX, formulas: true)
        XCTAssertEqual(valRes.status, 0, valRes.stderr)
        let valDoc = try XCTUnwrap(valRes.doc)
        XCTAssertEqual(valDoc.segments.count, 200_000)
        XCTAssertEqual(valDoc.limitReason, "非空正文段数预算（200000 段）")
        XCTAssertFalse(valDoc.segments.contains { $0.text == "SKIPPED_FORMULA" })
        XCTAssertFalse(valDoc.segments.contains { $0.text == "UNREACHED" })
    }

    func testSheetParserByteLimitBoundaryValuesAndFormulas() throws {
        let oneMiB = String(repeating: "A", count: 1_048_576)
        let almostOneMiB = String(repeating: "B", count: 1_048_000)
        let exactFormula = String(repeating: "F", count: 576)
        let overFormula = String(repeating: "F", count: 577)

        func build24MiBXLSX(formulaText: String, includeNextSheet: Bool, name: String) throws -> URL {
            var rows = ""
            for i in 0..<23 {
                let col = excelCol(i)
                rows += "<c r='\(col)1' t='inlineStr'><is><t>\(oneMiB)</t></is></c>"
            }
            rows += "<c r='X1' t='str'><f>\(formulaText)</f><v>\(almostOneMiB)</v></c>"
            var sheets: [(name: String, xml: String)] = [
                (name: "Bytes", xml: "<worksheet><sheetData><row r='1'>\(rows)</row></sheetData></worksheet>")
            ]
            if includeNextSheet {
                sheets.append((name: "Next", xml: "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>UNREACHED_BYTES</t></is></c></row></sheetData></worksheet>"))
            }
            return try makeXLSX(sheets: sheets, name: name)
        }

        // Exact 24 MiB = 23*1_048_576 + 1_048_000 + 576 = 25_165_824
        let exactURL = try build24MiBXLSX(formulaText: exactFormula, includeNextSheet: false, name: "exact24mib.xlsx")
        let exactRes = try runWenmiSheets(exactURL, formulas: true)
        XCTAssertEqual(exactRes.status, 0, exactRes.stderr)
        let exactDoc = try XCTUnwrap(exactRes.doc)
        XCTAssertNil(exactDoc.limitReason)
        XCTAssertFalse(exactDoc.partial)
        XCTAssertEqual(exactDoc.segments.count, 25) // 24 values + 1 formula

        // Over by 1 byte in formula loop (577 bytes)
        let overURL = try build24MiBXLSX(formulaText: overFormula, includeNextSheet: true, name: "over24mib.xlsx")
        let overRes = try runWenmiSheets(overURL, formulas: true)
        XCTAssertEqual(overRes.status, 0, overRes.stderr)
        var overDoc = try XCTUnwrap(overRes.doc)
        XCTAssertEqual(overDoc.limitReason, "正文文字字节预算（24 MiB）")
        XCTAssertFalse(overDoc.partial)
        XCTAssertEqual(overDoc.segments.count, 24)
        XCTAssertEqual(overDoc.segments.reduce(0) { $0 + $1.text.utf8.count }, 25_165_248)
        XCTAssertFalse(overDoc.segments.contains { $0.text == overFormula })
        XCTAssertFalse(overDoc.segments.contains { $0.text == "UNREACHED_BYTES" })

        let db = try Database(url: temp.appendingPathComponent("db-bytes/index.sqlite"))
        try db.addRoot(temp.path)
        let root = try XCTUnwrap(db.roots().first)
        try db.discover(rootID: root.id, path: overURL.path, stamp: FileStamp.read(overURL.path))
        let file = try XCTUnwrap(db.queued())
        try overDoc.spool(to: temp)
        try db.commit(file, document: overDoc)
        XCTAssertEqual(try db.record(file.id)?.status, "limited")

        // Single cell > 24 MiB edge case
        let hugeCell = String(repeating: "Z", count: 24 * 1024 * 1024 + 1)
        let hugeURL = try makeXLSX(sheets: [(
            name: "Huge",
            xml: "<worksheet><sheetData><row r='1'><c r='A1' t='inlineStr'><is><t>\(hugeCell)</t></is></c></row></sheetData></worksheet>"
        )], name: "singlehuge.xlsx")
        let hugeRes = try runWenmiSheets(hugeURL, formulas: true)
        XCTAssertEqual(hugeRes.status, 0, hugeRes.stderr)
        let hugeDoc = try XCTUnwrap(hugeRes.doc)
        XCTAssertTrue(hugeDoc.segments.isEmpty)
        XCTAssertEqual(hugeDoc.limitReason, "正文文字字节预算（24 MiB）")
        XCTAssertFalse(hugeDoc.partial)
        XCTAssertTrue(hugeDoc.warnings.contains { $0.contains("单个单元格超出预算") })

        try db.discover(rootID: root.id, path: hugeURL.path, stamp: FileStamp.read(hugeURL.path))
        let hugeFile = try XCTUnwrap(db.queued())
        try db.commit(hugeFile, document: hugeDoc)
        XCTAssertEqual(try db.record(hugeFile.id)?.status, "limited")
    }

    // MARK: - F4: Spooling, 192 MiB JSONL Line Buffer, WorkerRunner 96 MiB Guard

    func testSpoolPreservesMetadataAndKeepsWorkerResponseTiny() throws {
        let longLocPrefix = String(repeating: "项目/主题/", count: 40) // >240 bytes, with slashes
        let segments = (0..<200_000).map { i in
            Segment("\(longLocPrefix)\(i)", "行内容_\(i)")
        }
        var doc = ParsedDocument(segments: segments, parser: "test-parser", warnings: ["w1"], partial: false)
        doc.limitReason = "非空正文段数预算（200000 段）"
        doc.timings = ["parse_seconds": 0.42]

        try doc.spool(to: temp)
        XCTAssertNotNil(doc.segmentFile)
        XCTAssertTrue(doc.segments.isEmpty)
        XCTAssertEqual(doc.segmentCount, 200_000)
        XCTAssertEqual(doc.limitReason, "非空正文段数预算（200000 段）")
        XCTAssertFalse(doc.partial)
        XCTAssertEqual(doc.warnings, ["w1"])
        XCTAssertEqual(doc.timings?["parse_seconds"], 0.42)

        let responseData = try JSONEncoder().encode(WorkerResponse(document: doc, error: nil))
        XCTAssertLessThan(responseData.count, 16 * 1024)

        let materialized = try doc.materialized()
        XCTAssertEqual(materialized.segments.count, 200_000)
        XCTAssertEqual(materialized.segments.last?.text, "行内容_199999")
    }

    func testForEachChunkHandlesSingleLargeEscapedSegmentLine() throws {
        // 24 MiB of 0x01 control characters JSON-encodes to ~144 MiB (\u0001 = 6x) on a single line.
        let controlText = String(repeating: "\u{0001}", count: 24 * 1024 * 1024)
        var doc = ParsedDocument(segments: [Segment("S1", controlText)], parser: "test")
        try doc.spool(to: temp)
        var collected: [Segment] = []
        try doc.forEachChunk { collected.append(contentsOf: $0) }
        XCTAssertEqual(collected.count, 1)
        XCTAssertEqual(collected[0].text.utf8.count, 24 * 1024 * 1024)
    }

    func testWorkerRunnerRejectsOver96MiBOutputAndNonZeroExit() throws {
        let inputFile = temp.appendingPathComponent("dummy.txt")
        try "hello".write(to: inputFile, atomically: true, encoding: .utf8)

        let oversizeWorker = temp.appendingPathComponent("oversize-worker.sh")
        let oversizeScript = """
        #!/bin/sh
        dd if=/dev/zero of="$2" bs=1048576 count=97 2>/dev/null
        exit 0
        """
        try oversizeScript.write(to: oversizeWorker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: oversizeWorker.path)

        XCTAssertThrowsError(try WorkerRunner.parse(inputFile, worker: oversizeWorker)) { err in
            XCTAssertTrue(err.localizedDescription.contains("96 MiB"), "Unexpected error: \(err.localizedDescription)")
        }

        let failingWorker = temp.appendingPathComponent("failing-worker.sh")
        let failingScript = """
        #!/bin/sh
        exit 7
        """
        try failingScript.write(to: failingWorker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failingWorker.path)

        XCTAssertThrowsError(try WorkerRunner.parse(inputFile, worker: failingWorker)) { err in
            XCTAssertTrue(err.localizedDescription.contains("独立解析器异常退出（7）"), "Unexpected error: \(err.localizedDescription)")
        }
    }

    func testDocumentParserSpoolsNonStreamingOutputWhenSpoolDirectoryProvided() throws {
        let csvURL = temp.appendingPathComponent("sample.csv")
        try "列1,列2\n值A,值B\n".write(to: csvURL, atomically: true, encoding: .utf8)
        let doc = try DocumentParser.parse(csvURL, spoolDirectory: temp)
        XCTAssertNotNil(doc.segmentFile)
        XCTAssertTrue(doc.segments.isEmpty)
        XCTAssertEqual(doc.segmentCount, 4)
        XCTAssertFalse(doc.partial)
        let loaded = try doc.materialized()
        XCTAssertEqual(loaded.segments.map(\.text), ["列1", "列2", "值A", "值B"])
    }

    // MARK: - F5: DataDirGuardrail

    func testDataDirGuardrailDetectsBundleAndSymlinkedCli() throws {
        func makeFakeApp(name: String, isolatedFlag: Bool?) throws -> (app: URL, cli: URL) {
            let app = temp.appendingPathComponent(name, isDirectory: true)
            let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
            try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
            let flagXML = isolatedFlag.map { "<key>WenmiIsolatedTestBuild</key><\($0 ? "true" : "false")/>" } ?? ""
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.local.wenmi.test</string>
            <key>CFBundleExecutable</key><string>Wenmi</string>
            \(flagXML)
            </dict></plist>
            """
            try plist.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
            let cli = macOS.appendingPathComponent("wenmi-cli")
            try "#!/bin/sh\nexit 0\n".write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
            return (app, cli)
        }

        let isolatedApp = try makeFakeApp(name: "Isolated.app", isolatedFlag: true)
        let isolatedBundle = try XCTUnwrap(Bundle(url: isolatedApp.app))
        let cliSymlink = temp.appendingPathComponent("cli-link")
        try FileManager.default.createSymbolicLink(at: cliSymlink, withDestinationURL: isolatedApp.cli)

        XCTAssertTrue(DataDirGuardrail.isIsolatedTestBuild(bundle: isolatedBundle, executablePath: nil))
        XCTAssertTrue(DataDirGuardrail.isIsolatedTestBuild(bundle: .main, executablePath: cliSymlink.path))

        #if !WENMI_ISOLATED_TEST_BUILD
        let falseApp = try makeFakeApp(name: "NormalFalse.app", isolatedFlag: false)
        let falseBundle = try XCTUnwrap(Bundle(url: falseApp.app))
        XCTAssertFalse(DataDirGuardrail.isIsolatedTestBuild(bundle: falseBundle, executablePath: falseApp.cli.path))

        let missingApp = try makeFakeApp(name: "NormalMissing.app", isolatedFlag: nil)
        let missingBundle = try XCTUnwrap(Bundle(url: missingApp.app))
        XCTAssertFalse(DataDirGuardrail.isIsolatedTestBuild(bundle: missingBundle, executablePath: missingApp.cli.path))
        #endif
    }

    func testDataDirGuardrailBlocksProductionPathsAndSymlinksSafely() throws {
        // Empty / nil inputs
        XCTAssertNil(DataDirGuardrail.resolveUserPath(nil))
        XCTAssertNil(DataDirGuardrail.resolveUserPath(""))
        XCTAssertNil(DataDirGuardrail.resolveUserPath("   \n"))
        XCTAssertThrowsError(try DataDirGuardrail.validateDataDirectory(nil, isolatedTestBuild: true))
        XCTAssertThrowsError(try DataDirGuardrail.validateDataDirectory(DataDirGuardrail.resolveUserPath(""), isolatedTestBuild: true))

        // Lexical production paths (never touching ~/Library/Application Support/Wenmi)
        let forbiddenInputs = [
            "~/Library/Application Support/Wenmi",
            "~/Library/Application Support/Wenmi/",
            "~/Library/Application Support/Wenmi/sub",
            "~/Library/Application Support/Other/../Wenmi",
            "~/library/application support/wenmi",
            "~/LIBRARY/APPLICATION SUPPORT/WENMI/cache"
        ]
        for raw in forbiddenInputs {
            let candidate = DataDirGuardrail.resolveUserPath(raw)
            XCTAssertNotNil(candidate, raw)
            XCTAssertThrowsError(try DataDirGuardrail.validateDataDirectory(candidate, isolatedTestBuild: true), raw)
        }

        // Symlink directly to production path (pure string destination, never touches Wenmi)
        let prodPath = ("~/Library/Application Support/Wenmi" as NSString).expandingTildeInPath
        let directSymlink = temp.appendingPathComponent("prod-link")
        try FileManager.default.createSymbolicLink(atPath: directSymlink.path, withDestinationPath: prodPath)
        XCTAssertThrowsError(try DataDirGuardrail.validateDataDirectory(directSymlink, isolatedTestBuild: true))

        // Symlink to Application Support parent + /Wenmi/sub
        let appSupportPath = ("~/Library/Application Support" as NSString).expandingTildeInPath
        let parentSymlink = temp.appendingPathComponent("appsupport-link")
        try FileManager.default.createSymbolicLink(atPath: parentSymlink.path, withDestinationPath: appSupportPath)
        XCTAssertThrowsError(try DataDirGuardrail.validateDataDirectory(parentSymlink.appendingPathComponent("Wenmi"), isolatedTestBuild: true))
        XCTAssertThrowsError(try DataDirGuardrail.validateDataDirectory(parentSymlink.appendingPathComponent("Wenmi/nested"), isolatedTestBuild: true))

        // Symlink to production subdirectory + /.. (must expand symlink before collapsing ..)
        let holder = temp.appendingPathComponent("holder", isDirectory: true)
        try FileManager.default.createDirectory(at: holder, withIntermediateDirectories: true)
        let prodSubLink = holder.appendingPathComponent("prod-sub-link")
        try FileManager.default.createSymbolicLink(atPath: prodSubLink.path, withDestinationPath: prodPath + "/sub_nonexistent")
        XCTAssertThrowsError(try DataDirGuardrail.validateDataDirectory(prodSubLink.appendingPathComponent(".."), isolatedTestBuild: true))
        XCTAssertThrowsError(try DataDirGuardrail.validateDataDirectory(URL(fileURLWithPath: prodSubLink.path + "/./..//", isDirectory: true), isolatedTestBuild: true))
        XCTAssertThrowsError(try DataDirGuardrail.validateDataDirectory(URL(fileURLWithPath: prodSubLink.path + "/a/../..", isDirectory: true), isolatedTestBuild: true))

        let savedCwd = FileManager.default.currentDirectoryPath
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(holder.path))
        defer { _ = FileManager.default.changeCurrentDirectoryPath(savedCwd) }
        let relResolved = try XCTUnwrap(DataDirGuardrail.resolveUserPath("prod-sub-link/.."))
        XCTAssertThrowsError(try DataDirGuardrail.validateDataDirectory(relResolved, isolatedTestBuild: true))
        XCTAssertThrowsError(try DataDirGuardrail.validateDataDirectory(URL(fileURLWithPath: "prod-sub-link/..", isDirectory: true), isolatedTestBuild: true))

        // Sibling name must be allowed (checked in-memory only)
        let sibling = DataDirGuardrail.resolveUserPath("~/Library/Application Support/WenmiTest")
        XCTAssertNoThrow(try DataDirGuardrail.validateDataDirectory(sibling, isolatedTestBuild: true))

        // Valid isolated directory in temp
        let validIsolated = temp.appendingPathComponent("isolated-data", isDirectory: true)
        let validated = try DataDirGuardrail.validateDataDirectory(validIsolated, isolatedTestBuild: true)
        XCTAssertTrue(validated.path.hasSuffix("/isolated-data"))

        // Non-isolated build allows nil (returns default production URL in-memory)
        let defaultURL = try DataDirGuardrail.validateDataDirectory(nil, isolatedTestBuild: false)
        XCTAssertEqual(defaultURL.lastPathComponent, "Wenmi")
    }
}

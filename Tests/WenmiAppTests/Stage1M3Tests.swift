import XCTest
import AppKit
import SwiftUI
@testable import WenmiApp
@testable import WenmiCore

final class Stage1M3Tests: XCTestCase {
    private var temp: URL!
    private static let autosaveDefaultsKeys = [
        "NSTableView Columns v3 WenmiSearchResultsColumns",
        "NSTableView Columns WenmiSearchResultsColumns"
    ]

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-m3-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        for key in Self.autosaveDefaultsKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDownWithError() throws {
        for key in Self.autosaveDefaultsKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try? FileManager.default.removeItem(at: temp)
    }

    private func writeFile(_ url: URL, _ content: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func resolvedComponents(_ color: NSColor, appearanceName: NSAppearance.Name) throws -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        let appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        let srgb = try XCTUnwrap(resolved)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        srgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (r, g, b, a)
    }

    // MARK: - F11: Uncapped Summary Pagination & Non-Blocking Background Refresh

    @MainActor
    func testAppModelUncappedSummaryPaginationPast300And32MiB() async throws {
        let dataDir = temp.appendingPathComponent("data-f11")
        let docsDir = temp.appendingPathComponent("docs-f11")
        let model = try AppModel.makeValidated(dataURL: dataDir, isolatedTestBuild: true, startIndexing: false)
        defer { model.stop() }

        try model.database.addRoot(docsDir.path)
        let rootID = try XCTUnwrap(model.database.roots().first?.id)

        // Seed 305 matching files with > 32 MiB cumulative source text (old AppModel capped at 300 rows & 32 MiB).
        let heavyBody = String(repeating: "超大文档内存预算测试文本 ", count: 6000) + "targetkey"
        for i in 0..<305 {
            let fileURL = docsDir.appendingPathComponent(String(format: "doc_%03d.txt", i))
            try writeFile(fileURL, "targetkey \(i)")
            try model.database.discover(rootID: rootID, path: fileURL.path, stamp: FileStamp.read(fileURL.path))
            let record = try XCTUnwrap(model.database.record(path: fileURL.path))
            let segments = i < 200
                ? [Segment("正文", heavyBody)]
                : [Segment("正文", "targetkey small \(i)")]
            try model.database.commit(record, document: ParsedDocument(segments: segments, parser: "test"))
        }

        model.query = "targetkey"
        model.search()
        try await waitUntil(timeout: 15) { !model.searching && model.results.count == 100 }

        XCTAssertTrue(model.hasMore)
        XCTAssertTrue(model.results.allSatisfy(\.isSummaryOnly))
        XCTAssertTrue(model.results.allSatisfy { $0.estimatedMemoryBytes == 256 })

        var pagesLoaded = 1
        while model.hasMore {
            model.search(loadMore: true)
            try await waitUntil(timeout: 15) { !model.searching }
            pagesLoaded += 1
            if pagesLoaded > 10 {
                XCTFail("Pagination loop exceeded expected page count")
                break
            }
        }

        XCTAssertEqual(model.results.count, 305)
        XCTAssertFalse(model.hasMore)
        XCTAssertFalse(model.status.contains("已达本页内存预算"))
        XCTAssertTrue(model.status.contains("305 个文件"))
    }

    @MainActor
    func testAppModelBackgroundRefreshDoesNotBlockMainActorUnderActiveWriter() async throws {
        let dataDir = temp.appendingPathComponent("data-refresh")
        let docsDir = temp.appendingPathComponent("docs-refresh")
        let model = try AppModel.makeValidated(dataURL: dataDir, isolatedTestBuild: true, startIndexing: false)
        defer { model.stop() }

        try model.database.addRoot(docsDir.path)
        let rootID = try XCTUnwrap(model.database.roots().first?.id)
        let fileURL = docsDir.appendingPathComponent("sample.txt")
        try writeFile(fileURL, "hello world")
        try model.database.discover(rootID: rootID, path: fileURL.path, stamp: FileStamp.read(fileURL.path))
        let record = try XCTUnwrap(model.database.record(path: fileURL.path))
        try model.database.commit(record, document: ParsedDocument(segments: [Segment("正文", "hello world")], parser: "test"))

        let db = model.database
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let writerQueue = DispatchQueue(label: "test.m3.writer.hold")
        writerQueue.async {
            try? db.holdWriteTransactionForTest(entered: entered, release: release)
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        defer { release.signal() }

        let start = Date()
        model.refresh(force: true)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 0.2, "refresh() must not run blocking SQLite work on @MainActor")

        try await waitUntil(timeout: 3) {
            model.roots.count == 1 && model.coverage.body == 1 && model.rootCoverages[rootID]?.body == 1
        }
    }

    // MARK: - F12: On-Demand Preview Cache (indexedAt), LRU Eviction, Race Guard & 200k Pagination

    @MainActor
    func testPreviewCacheIndexedAtVersioningAndWriteInvalidation() async throws {
        let dataDir = temp.appendingPathComponent("data-f12-version")
        let docsDir = temp.appendingPathComponent("docs-f12-version")
        let model = try AppModel.makeValidated(dataURL: dataDir, isolatedTestBuild: true, startIndexing: false)
        defer { model.stop() }

        try model.database.addRoot(docsDir.path)
        let rootID = try XCTUnwrap(model.database.roots().first?.id)
        let fileURL = docsDir.appendingPathComponent("versioned.txt")
        try writeFile(fileURL, "alpha placeholder")
        let fixedStamp = try FileStamp.read(fileURL.path)
        try model.database.discover(rootID: rootID, path: fileURL.path, stamp: fixedStamp)
        let recV1 = try XCTUnwrap(model.database.record(path: fileURL.path))
        try model.database.commit(recV1, document: ParsedDocument(segments: [Segment("正文", "alpha version_one")], parser: "test"))

        model.query = "alpha"
        model.search()
        try await waitUntil { !model.searching && model.results.count == 1 }
        try await waitUntil { model.selectedPreview?.result.segments.last?.text == "alpha version_one" }

        // Ensure indexedAt advances strictly with identical stamp.
        try await Task.sleep(nanoseconds: 50_000_000)
        let recV2 = try XCTUnwrap(model.database.record(path: fileURL.path))
        XCTAssertEqual(recV1.stamp, recV2.stamp)
        try model.database.commit(recV2, document: ParsedDocument(segments: [Segment("正文", "alpha version_two_reindexed")], parser: "test"))

        model.search()
        try await waitUntil { !model.searching && !model.loadingPreview && model.selectedPreview?.result.segments.last?.text == "alpha version_two_reindexed" }
        XCTAssertGreaterThan(try XCTUnwrap(model.selectedPreview?.result.file.indexedAt), recV1.indexedAt)
    }

    @MainActor
    func testPreviewCacheLRUCapacity5Eviction() async throws {
        let dataDir = temp.appendingPathComponent("data-f12-lru")
        let docsDir = temp.appendingPathComponent("docs-f12-lru")
        let model = try AppModel.makeValidated(dataURL: dataDir, isolatedTestBuild: true, startIndexing: false)
        defer { model.stop() }

        try model.database.addRoot(docsDir.path)
        let rootID = try XCTUnwrap(model.database.roots().first?.id)
        var ids: [Int64] = []
        for i in 1...6 {
            let url = docsDir.appendingPathComponent("file_\(i).txt")
            try writeFile(url, "alpha item \(i)")
            try model.database.discover(rootID: rootID, path: url.path, stamp: FileStamp.read(url.path))
            let rec = try XCTUnwrap(model.database.record(path: url.path))
            try model.database.commit(rec, document: ParsedDocument(segments: [Segment("正文", "alpha body \(i)")], parser: "test"))
            ids.append(rec.id)
        }

        model.query = "alpha"
        model.search()
        try await waitUntil { !model.searching && model.results.count == 6 }

        // Visit all 6 files in order; capacity-5 LRU retains [2,3,4,5,6] and evicts 1.
        for id in ids {
            model.selected = id
            model.updatePreview()
            try await waitUntil { !model.loadingPreview && model.selectedPreview?.result.id == id }
        }

        // Corrupt DB chunks for both f1 (evicted) and f2 (still in LRU).
        try model.database.overwriteChunkPayloadForTest(fileID: ids[0], payload: Data([0x01, 0x02, 0x03]))
        try model.database.overwriteChunkPayloadForTest(fileID: ids[1], payload: Data([0x01, 0x02, 0x03]))

        // f2 should serve synchronously from LRU without hitting DB.
        model.message = ""
        model.selected = ids[1]
        model.updatePreview()
        XCTAssertFalse(model.loadingPreview)
        XCTAssertEqual(model.selectedPreview?.result.id, ids[1])
        XCTAssertTrue(model.message.isEmpty)

        // f1 was evicted, so selecting it must hit DB and fail on corrupted chunk.
        model.selected = ids[0]
        model.updatePreview()
        try await waitUntil { !model.loadingPreview && !model.message.isEmpty }
        XCTAssertNil(model.selectedPreview)
    }

    @MainActor
    func testAsyncLoadPreviewRaceGuardAnd200kSegmentLastPageNavigation() async throws {
        let dataDir = temp.appendingPathComponent("data-f12-race")
        let docsDir = temp.appendingPathComponent("docs-f12-race")
        let model = try AppModel.makeValidated(dataURL: dataDir, isolatedTestBuild: true, startIndexing: false)
        defer { model.stop() }

        try model.database.addRoot(docsDir.path)
        let rootID = try XCTUnwrap(model.database.roots().first?.id)

        let largeURL = docsDir.appendingPathComponent("large_200k.txt")
        let smallURL = docsDir.appendingPathComponent("small.txt")
        try writeFile(largeURL, "large")
        try writeFile(smallURL, "small")
        try model.database.discover(rootID: rootID, path: largeURL.path, stamp: FileStamp.read(largeURL.path))
        try model.database.discover(rootID: rootID, path: smallURL.path, stamp: FileStamp.read(smallURL.path))

        let largeRec = try XCTUnwrap(model.database.record(path: largeURL.path))
        let smallRec = try XCTUnwrap(model.database.record(path: smallURL.path))

        // Build 200,000 segments in largeRec with "needle" at segment index 0 (filename) and last body segment.
        var largeSegments: [Segment] = []
        largeSegments.reserveCapacity(200_000)
        for i in 0..<199_999 {
            largeSegments.append(Segment("R\(i)", "row \(i)"))
        }
        largeSegments.append(Segment("R199999", "final needle tail"))
        try model.database.commit(largeRec, document: ParsedDocument(segments: largeSegments, parser: "test"))
        try model.database.commit(smallRec, document: ParsedDocument(segments: [Segment("正文", "small needle doc")], parser: "test"))

        model.query = "needle"
        model.search()
        try await waitUntil(timeout: 15) { !model.searching && model.results.count == 2 }

        // Trigger async loadPreview on largeRec, then immediately switch to smallRec.
        model.selected = largeRec.id
        model.updatePreview()
        model.selected = smallRec.id
        model.updatePreview()

        try await waitUntil(timeout: 10) { !model.loadingPreview && model.selectedPreview?.result.id == smallRec.id }
        // Let any cancelled/superseded large load settle; it must NOT overwrite smallRec.
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(model.selected, smallRec.id)
        XCTAssertEqual(model.selectedPreview?.result.id, smallRec.id)
        XCTAssertEqual(model.selectedPreview?.result.segments.last?.text, "small needle doc")

        // Now select largeRec cleanly and verify 200k-segment pagination & last-page hit navigation.
        model.selected = largeRec.id
        model.updatePreview()
        try await waitUntil(timeout: 15) { !model.loadingPreview && model.selectedPreview?.result.id == largeRec.id }

        let preview = try XCTUnwrap(model.selectedPreview)
        XCTAssertGreaterThan(preview.pages.count, 100)
        XCTAssertEqual(preview.result.segments.count, 200_001) // 1 filename + 200,000 body segments
        XCTAssertEqual(preview.result.hits.count, 1)
        XCTAssertEqual(model.previewPage, preview.pages.count - 1)

        // Verify manual page jump then moveHit(0) returns to the last page using selectedPreview?.result.hits.
        model.showPreviewPage(0)
        XCTAssertEqual(model.previewPage, 0)
        model.moveHit(0)
        XCTAssertEqual(model.previewPage, preview.pages.count - 1)

        let scroll = TextPreview.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 520, height: 320)
        scroll.documentView?.frame = NSRect(x: 0, y: 0, width: 500, height: 320)
        scroll.tile()
        let coordinator = TextPreview.Coordinator()
        coordinator.update(scroll, snapshot: preview, hitIndex: model.hitIndex, pageIndex: model.previewPage, navigation: model.previewNavigation)
        let textView = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertTrue(textView.string.contains("final needle tail"))
    }

    // MARK: - F13 & F14-UI: ResultsTable Columns, Autosave, "已截断", Tooltips, Icons & Context Menu

    @MainActor
    func testResultsTableColumnMasksAutosaveLimitedLabelIconsAndContextMenu() throws {
        let readyFile = FileRecord(id: 1, rootID: 1, path: "/tmp/a.xlsx", ext: "xlsx", stamp: "1", indexedStamp: "1", status: "ready", warning: "通用兼容提示", size: 100, modified: 10, indexedAt: 10)
        let limitedFile = FileRecord(id: 2, rootID: 1, path: "/tmp/b.xls", ext: "xls", stamp: "2", indexedStamp: "2", status: "limited", warning: "超出 200,000 段上限", size: 200, modified: 20, indexedAt: 20)
        let rows = [
            SearchResult(summaryFile: readyFile, hitCount: 3, terms: ["预算"]),
            SearchResult(summaryFile: limitedFile, hitCount: 1, terms: ["预算"])
        ]

        var retriedIDs: [Int64] = []
        let tableViewRep = ResultsTable(
            results: rows,
            selection: .constant(nil),
            sort: .constant(SearchSort()),
            open: { _ in },
            reveal: { _ in },
            copy: { _ in },
            retry: { retriedIDs.append($0) }
        )
        let coordinator = tableViewRep.makeCoordinator()
        let scroll = ResultsTable.makeScrollView(coordinator: coordinator)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)

        XCTAssertEqual(table.autosaveName, "WenmiSearchResultsColumns")
        XCTAssertTrue(table.autosaveTableColumns)

        let colByID = Dictionary(uniqueKeysWithValues: table.tableColumns.map { ($0.identifier.rawValue, $0) })
        XCTAssertTrue(colByID["name"]?.resizingMask.contains(.autoresizingMask) == true)
        XCTAssertTrue(colByID["directory"]?.resizingMask.contains(.autoresizingMask) == true)
        for fixedID in ["modified", "type", "size"] {
            let mask = try XCTUnwrap(colByID[fixedID]?.resizingMask)
            XCTAssertTrue(mask.contains(.userResizingMask))
            XCTAssertFalse(mask.contains(.autoresizingMask), "\(fixedID) must not stretch automatically")
        }

        // Persist modified column width and confirm a new ResultsTable restores it.
        scroll.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        scroll.layoutSubtreeIfNeeded()
        colByID["modified"]?.width = 168
        NotificationCenter.default.post(name: NSTableView.columnDidResizeNotification, object: table)

        let coordinator2 = tableViewRep.makeCoordinator()
        let scroll2 = ResultsTable.makeScrollView(coordinator: coordinator2)
        let table2 = try XCTUnwrap(scroll2.documentView as? NSTableView)
        let restoredModified = table2.tableColumns.first { $0.identifier.rawValue == "modified" }
        XCTAssertEqual(Double(try XCTUnwrap(restoredModified?.width)), 168, accuracy: 0.5)

        // Verify cell icon, tint, hitCount tooltip, and "已截断" status text.
        let nameCol = try XCTUnwrap(colByID["name"])
        let readyCell = try XCTUnwrap(coordinator.tableView(table, viewFor: nameCol, row: 0) as? NSTableCellView)
        XCTAssertEqual(readyCell.imageView?.contentTintColor, .secondaryLabelColor)
        XCTAssertTrue(readyCell.toolTip?.contains("正文可用 · 3 处命中") == true)

        let limitedCell = try XCTUnwrap(coordinator.tableView(table, viewFor: nameCol, row: 1) as? NSTableCellView)
        XCTAssertEqual(limitedCell.imageView?.contentTintColor, .systemOrange)
        XCTAssertTrue(limitedCell.toolTip?.contains("已截断 · 1 处命中") == true)
        XCTAssertFalse(limitedCell.toolTip?.contains("达到预算") == true)

        // Verify context menu contains "重新解析此文件" and triggers retry for selected row.
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let menu = try XCTUnwrap(table.menu)
        coordinator.menuNeedsUpdate(menu)
        let retryItem = try XCTUnwrap(menu.items.first { $0.title == "重新解析此文件" })
        XCTAssertTrue(retryItem.isEnabled)
        _ = retryItem.target?.perform(retryItem.action, with: retryItem)
        XCTAssertEqual(retriedIDs, [2])
    }

    @MainActor
    func testResultsTableFiveColumnOverflowPersistenceAcrossTwoCyclesAndHeightChanges() throws {
        let makeTable: () -> (NSScrollView, NSTableView) = {
            let rep = ResultsTable(
                results: [],
                selection: .constant(nil),
                sort: .constant(SearchSort()),
                open: { _ in },
                reveal: { _ in },
                copy: { _ in }
            )
            let scroll = ResultsTable.makeScrollView(coordinator: rep.makeCoordinator())
            let table = scroll.documentView as! NSTableView
            return (scroll, table)
        }

        let resizeColumn: (NSTableView, NSScrollView, String, CGFloat) throws -> Void = { table, scroll, id, width in
            let col = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == id })
            let old = col.width
            col.width = width
            NotificationCenter.default.post(
                name: NSTableView.columnDidResizeNotification,
                object: table,
                userInfo: ["NSTableColumn": col, "NSOldWidth": NSNumber(value: Double(old))]
            )
            scroll.layoutSubtreeIfNeeded()
        }

        // Cycle 1: sequentially resize all 5 columns past a 620pt viewport (822pt total) and trigger height changes.
        let targets1: [(String, CGFloat)] = [
            ("name", 280), ("modified", 140), ("directory", 190), ("type", 72), ("size", 90)
        ]
        let (scroll1, table1) = makeTable()
        scroll1.frame = NSRect(x: 0, y: 0, width: 620, height: 360)
        scroll1.layoutSubtreeIfNeeded()

        for (cid, width) in targets1 {
            try resizeColumn(table1, scroll1, cid, width)
        }
        scroll1.frame = NSRect(x: 0, y: 0, width: 620, height: 340)
        scroll1.layoutSubtreeIfNeeded()
        table1.sizeToFit()
        XCTAssertGreaterThanOrEqual(table1.frame.width, 822)
        for (cid, expected) in targets1 {
            let actual = try XCTUnwrap(table1.tableColumns.first { $0.identifier.rawValue == cid }?.width)
            XCTAssertEqual(Double(actual), Double(expected), accuracy: 0.5, "Cycle 1 live width mismatch for \(cid)")
        }

        // Relaunch inside a narrower 520pt scroll view: all 5 Cycle 1 widths must restore without crushing.
        let (scroll2, table2) = makeTable()
        scroll2.frame = NSRect(x: 0, y: 0, width: 520, height: 360)
        scroll2.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(table2.frame.width, 822)
        for (cid, expected) in targets1 {
            let actual = try XCTUnwrap(table2.tableColumns.first { $0.identifier.rawValue == cid }?.width)
            XCTAssertEqual(Double(actual), Double(expected), accuracy: 0.5, "Cycle 1 restored width mismatch for \(cid)")
        }

        // Cycle 2: resize in reverse order to 848pt total, plus verify minWidth clamping.
        let targets2Reverse: [(String, CGFloat)] = [
            ("size", 104), ("type", 84), ("directory", 150), ("modified", 130), ("name", 330)
        ]
        for (cid, width) in targets2Reverse {
            try resizeColumn(table2, scroll2, cid, width)
        }
        scroll2.frame = NSRect(x: 0, y: 0, width: 620, height: 420)
        scroll2.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(table2.frame.width, 848)

        let (scroll3, table3) = makeTable()
        scroll3.frame = NSRect(x: 0, y: 0, width: 620, height: 360)
        scroll3.layoutSubtreeIfNeeded()
        for (cid, expected) in targets2Reverse {
            let actual = try XCTUnwrap(table3.tableColumns.first { $0.identifier.rawValue == cid }?.width)
            XCTAssertEqual(Double(actual), Double(expected), accuracy: 0.5, "Cycle 2 restored width mismatch for \(cid)")
        }

        // Verify minWidth floor clamping on size (64) and type (46).
        try resizeColumn(table3, scroll3, "size", 10)
        try resizeColumn(table3, scroll3, "type", 10)
        let sizeW = try XCTUnwrap(table3.tableColumns.first { $0.identifier.rawValue == "size" }?.width)
        let typeW = try XCTUnwrap(table3.tableColumns.first { $0.identifier.rawValue == "type" }?.width)
        XCTAssertGreaterThanOrEqual(sizeW, 64)
        XCTAssertGreaterThanOrEqual(typeW, 46)
    }

    @MainActor
    func testResultsTableFlexColumnsExpandOnViewportGrowthWhenUncustomized() throws {
        let rep = ResultsTable(
            results: [],
            selection: .constant(nil),
            sort: .constant(SearchSort()),
            open: { _ in },
            reveal: { _ in },
            copy: { _ in }
        )
        let scroll = ResultsTable.makeScrollView(coordinator: rep.makeCoordinator())
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)

        scroll.frame = NSRect(x: 0, y: 0, width: 440, height: 320)
        scroll.layoutSubtreeIfNeeded()
        let colsBefore = Dictionary(uniqueKeysWithValues: table.tableColumns.map { ($0.identifier.rawValue, $0.width) })

        scroll.frame = NSRect(x: 0, y: 0, width: 620, height: 360)
        scroll.layoutSubtreeIfNeeded()
        let colsAfter = Dictionary(uniqueKeysWithValues: table.tableColumns.map { ($0.identifier.rawValue, $0.width) })

        for fixedID in ["modified", "type", "size"] {
            XCTAssertEqual(
                Double(try XCTUnwrap(colsAfter[fixedID])),
                Double(try XCTUnwrap(colsBefore[fixedID])),
                accuracy: 0.5,
                "\(fixedID) must remain stable when viewport grows"
            )
        }
        let flexGrowth = (try XCTUnwrap(colsAfter["name"]) - XCTUnwrap(colsBefore["name"]))
            + (try XCTUnwrap(colsAfter["directory"]) - XCTUnwrap(colsBefore["directory"]))
        XCTAssertGreaterThan(flexGrowth, 20)
    }

    // MARK: - F14: Warning Denoising, issueKind Sub-Filter, Retry Outcomes & Conditional Settings Rescan

    @MainActor
    func testWarningColorDenoisingIssueKindSubFilterRetryAndConditionalSettingsRescan() async throws {
        let ready = FileRecord(id: 1, rootID: 1, path: "/a.xls", ext: "xls", stamp: "1", indexedStamp: "1", status: "ready", warning: "兼容提取", size: 10, modified: 0, indexedAt: 1)
        let readyStale = FileRecord(id: 2, rootID: 1, path: "/b.xls", ext: "xls", stamp: "2", indexedStamp: "1", status: "ready", warning: "兼容提取", size: 10, modified: 0, indexedAt: 1)
        let partial = FileRecord(id: 3, rootID: 1, path: "/c.xlsx", ext: "xlsx", stamp: "1", indexedStamp: "1", status: "partial", warning: "缺少缓存", size: 10, modified: 0, indexedAt: 1)
        XCTAssertEqual(ContentView.warningColor(for: ready), .secondary)
        XCTAssertEqual(ContentView.warningColor(for: readyStale), .orange)
        XCTAssertEqual(ContentView.warningColor(for: partial), .orange)
        XCTAssertTrue(ContentView.warningText(for: readyStale).contains("原文件已变化"))

        let dataDir = temp.appendingPathComponent("data-f14")
        let docsDir = temp.appendingPathComponent("docs-f14")
        let model = try AppModel.makeValidated(dataURL: dataDir, isolatedTestBuild: true, startIndexing: false)
        defer { model.stop() }

        try model.database.addRoot(docsDir.path)
        let rootID = try XCTUnwrap(model.database.roots().first?.id)

        let readyURL = docsDir.appendingPathComponent("ready.txt")
        let partialURL = docsDir.appendingPathComponent("partial.txt")
        let limitedURL = docsDir.appendingPathComponent("limited.txt")
        let errorURL = docsDir.appendingPathComponent("error.txt")
        let cloudURL = docsDir.appendingPathComponent("cloud.txt")
        for u in [readyURL, partialURL, limitedURL, errorURL] {
            try writeFile(u, "body")
            try model.database.discover(rootID: rootID, path: u.path, stamp: FileStamp.read(u.path))
        }
        // Discover cloud file with synthetic stamp then remove from disk to simulate cloud-only missing/dataless path.
        try writeFile(cloudURL, "cloud")
        try model.database.discover(rootID: rootID, path: cloudURL.path, stamp: FileStamp.read(cloudURL.path))
        try FileManager.default.removeItem(at: cloudURL)

        let readyRec = try XCTUnwrap(model.database.record(path: readyURL.path))
        let partialRec = try XCTUnwrap(model.database.record(path: partialURL.path))
        let limitedRec = try XCTUnwrap(model.database.record(path: limitedURL.path))
        let errorRec = try XCTUnwrap(model.database.record(path: errorURL.path))
        let cloudRec = try XCTUnwrap(model.database.record(path: cloudURL.path))

        try model.database.commit(readyRec, document: ParsedDocument(segments: [Segment("正文", "ready ok")], parser: "test", warnings: ["兼容说明"], partial: false))
        try model.database.commit(partialRec, document: ParsedDocument(segments: [Segment("正文", "partial body")], parser: "test", warnings: ["3 个公式缺少缓存结果"], partial: true))
        var limDoc = ParsedDocument(segments: [Segment("正文", "limited body")], parser: "test", warnings: ["达到预算"], partial: false)
        limDoc.limitReason = "预算上限"
        try model.database.commit(limitedRec, document: limDoc)
        try model.database.setStatus(errorRec.id, "error", "损坏文件")
        try model.database.markCloud(cloudRec.id)

        model.onlyIssues = true
        for (kind, expectedIDs) in [
            ("all", Set([partialRec.id, limitedRec.id, errorRec.id, cloudRec.id])),
            ("error", Set([errorRec.id])),
            ("limited", Set([limitedRec.id])),
            ("partial", Set([partialRec.id])),
            ("cloud", Set([cloudRec.id]))
        ] {
            model.issueKind = kind
            model.search()
            try await waitUntil { !model.searching }
            XCTAssertEqual(Set(model.results.map(\.id)), expectedIDs, "Failed issueKind=\(kind)")
        }

        model.onlyIssues = false
        model.search()
        try await waitUntil { !model.searching && model.results.count == 5 }

        // Retry cloud file -> refuses without queuing & sets helpful message.
        let cloudOutcome = model.retryFile(cloudRec.id)
        XCTAssertEqual(cloudOutcome, .datalessNeedsDownload(path: cloudRec.path))
        XCTAssertTrue(model.message.contains("仍在云端"))
        XCTAssertEqual(try model.database.record(cloudRec.id)?.status, "cloud")

        // Retry while paused -> queues without unpausing.
        model.indexer.pause(true)
        model.message = ""
        let pausedOutcome = model.retryFile(errorRec.id)
        XCTAssertEqual(pausedOutcome, .queuedWhilePaused)
        XCTAssertTrue(model.indexer.snapshot().paused)
        XCTAssertEqual(try model.database.record(errorRec.id)?.status, "queued")
        XCTAssertTrue(model.message.contains("索引已暂停"))

        // Retry missing ID -> .notFound.
        XCTAssertEqual(model.retryFile(999_999), .notFound)

        // Conditional settings rescan: mode-only save must NOT request scan; exclusions change MUST.
        model.mode = "均衡"
        model.saveSettings()
        XCTAssertFalse(model.indexer.snapshot().scanPending)

        model.exclusions += "\ncustom_ignored_dir"
        model.saveSettings()
        XCTAssertTrue(model.indexer.snapshot().scanPending)
    }

    // MARK: - F15: HighlightPalette, 2-Pass Overlap Focus Orange Priority & Snippet Alignment

    func testHighlightPaletteAdaptiveLightDarkAndCycling() throws {
        let expectedAlphas: [(CGFloat, CGFloat)] = [
            (0.34, 0.38),
            (0.26, 0.34),
            (0.25, 0.32),
            (0.24, 0.34),
            (0.22, 0.32),
            (0.22, 0.32)
        ]
        for (i, pair) in expectedAlphas.enumerated() {
            let light = try resolvedComponents(HighlightPalette.backgroundColor(for: i), appearanceName: .aqua)
            let dark = try resolvedComponents(HighlightPalette.backgroundColor(for: i), appearanceName: .darkAqua)
            XCTAssertEqual(light.a, pair.0, accuracy: 0.02, "Light alpha mismatch for slot \(i)")
            XCTAssertEqual(dark.a, pair.1, accuracy: 0.02, "Dark alpha mismatch for slot \(i)")
        }

        // Cycling wrap-around including >= 6 and negative indices.
        XCTAssertEqual(HighlightPalette.slot(for: 6), 0)
        XCTAssertEqual(HighlightPalette.slot(for: 7), 1)
        XCTAssertEqual(HighlightPalette.slot(for: -1), 5)

        let activeLightBg = try resolvedComponents(HighlightPalette.activeBackgroundColor, appearanceName: .aqua)
        let activeDarkBg = try resolvedComponents(HighlightPalette.activeBackgroundColor, appearanceName: .darkAqua)
        let activeLightFg = try resolvedComponents(HighlightPalette.activeForegroundColor, appearanceName: .aqua)
        let activeDarkFg = try resolvedComponents(HighlightPalette.activeForegroundColor, appearanceName: .darkAqua)
        XCTAssertEqual(activeLightBg.a, 0.62, accuracy: 0.02)
        XCTAssertEqual(activeDarkBg.a, 0.80, accuracy: 0.02)
        XCTAssertLessThan(activeLightFg.r, 0.1) // black
        XCTAssertGreaterThan(activeDarkFg.r, 0.9) // white

        let activeAttrs = HighlightPalette.attributes(for: 2, isActive: true)
        XCTAssertEqual(activeAttrs[.underlineStyle] as? Int, NSUnderlineStyle.thick.rawValue)
        XCTAssertEqual(activeAttrs[.underlineColor] as? NSColor, .systemOrange)
    }

    @MainActor
    func testTextPreviewTwoPassFocusOrangePriorityOnOverlappingTerms() throws {
        _ = NSApplication.shared
        let scroll = TextPreview.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 460, height: 300)
        scroll.documentView?.frame = NSRect(x: 0, y: 0, width: 440, height: 300)
        scroll.tile()

        let text = "中国移动通信"
        let file = FileRecord(id: 1, rootID: 1, path: "/tmp/overlap.txt", ext: "txt", stamp: "1", indexedStamp: "1", status: "ready", warning: "", size: 18, modified: 0, indexedAt: 1)
        let hits = [
            MatchHit(segment: 0, range: NSRange(location: 0, length: 4), termIndex: 0), // "中国移动"
            MatchHit(segment: 0, range: NSRange(location: 2, length: 2), termIndex: 1)  // "移动"
        ]
        let result0 = SearchResult(file: file, segments: [Segment("正文", text)], hits: hits, terms: ["中国移动", "移动"])
        let coordinator = TextPreview.Coordinator()

        // Active hit 0 ("中国移动"): Pass 2 must overwrite overlap (2,2) so entire "中国移动" stays focal orange + thick underline.
        coordinator.update(scroll, snapshot: PreviewSnapshot(result0), hitIndex: 0, pageIndex: 0, navigation: PreviewNavigation())
        let textView = try XCTUnwrap(scroll.documentView as? NSTextView)
        let storage0 = try XCTUnwrap(textView.textStorage)
        let baseRange0 = (storage0.string as NSString).range(of: text)
        XCTAssertNotEqual(baseRange0.location, NSNotFound)

        let overlapLoc = baseRange0.location + 2
        let overlapBg0 = try XCTUnwrap(storage0.attribute(.backgroundColor, at: overlapLoc, effectiveRange: nil) as? NSColor)
        let activeOrange = try resolvedComponents(HighlightPalette.activeBackgroundColor, appearanceName: .aqua)
        let gotOverlapBg0 = try resolvedComponents(overlapBg0, appearanceName: .aqua)
        XCTAssertEqual(gotOverlapBg0.r, activeOrange.r, accuracy: 0.03)
        XCTAssertEqual(gotOverlapBg0.g, activeOrange.g, accuracy: 0.03)
        XCTAssertEqual(storage0.attribute(.underlineStyle, at: overlapLoc, effectiveRange: nil) as? Int, NSUnderlineStyle.thick.rawValue)

        // Active hit 1 ("移动"): prefix "中国" retains non-active slot 0 yellow, while "移动" has focal orange + thick underline.
        coordinator.update(scroll, snapshot: PreviewSnapshot(result0), hitIndex: 1, pageIndex: 0, navigation: PreviewNavigation())
        let storage1 = try XCTUnwrap(textView.textStorage)
        let prefixBg1 = try XCTUnwrap(storage1.attribute(.backgroundColor, at: baseRange0.location, effectiveRange: nil) as? NSColor)
        let slot0Yellow = try resolvedComponents(HighlightPalette.backgroundColor(for: 0), appearanceName: .aqua)
        let gotPrefixBg1 = try resolvedComponents(prefixBg1, appearanceName: .aqua)
        XCTAssertEqual(gotPrefixBg1.a, slot0Yellow.a, accuracy: 0.03)
        XCTAssertNil(storage1.attribute(.underlineStyle, at: baseRange0.location, effectiveRange: nil))

        let overlapBg1 = try XCTUnwrap(storage1.attribute(.backgroundColor, at: overlapLoc, effectiveRange: nil) as? NSColor)
        let gotOverlapBg1 = try resolvedComponents(overlapBg1, appearanceName: .aqua)
        XCTAssertEqual(gotOverlapBg1.r, activeOrange.r, accuracy: 0.03)
        XCTAssertEqual(storage1.attribute(.underlineStyle, at: overlapLoc, effectiveRange: nil) as? Int, NSUnderlineStyle.thick.rawValue)

        // Updating only termIndex/terms (same segment text & hit ranges) must still trigger attribute re-render.
        let reindexedHits = [
            MatchHit(segment: 0, range: NSRange(location: 0, length: 4), termIndex: 3),
            MatchHit(segment: 0, range: NSRange(location: 2, length: 2), termIndex: 1)
        ]
        let resultReindexed = SearchResult(file: file, segments: [Segment("正文", text)], hits: reindexedHits, terms: ["移动", "中国移动"])
        coordinator.update(scroll, snapshot: PreviewSnapshot(resultReindexed), hitIndex: 1, pageIndex: 0, navigation: PreviewNavigation())
        let updatedPrefixBg = try XCTUnwrap(textView.textStorage?.attribute(.backgroundColor, at: baseRange0.location, effectiveRange: nil) as? NSColor)
        let slot3Purple = try resolvedComponents(HighlightPalette.backgroundColor(for: 3), appearanceName: .aqua)
        let gotUpdatedPrefixBg = try resolvedComponents(updatedPrefixBg, appearanceName: .aqua)
        XCTAssertEqual(gotUpdatedPrefixBg.a, slot3Purple.a, accuracy: 0.03)
        XCTAssertEqual(gotUpdatedPrefixBg.b, slot3Purple.b, accuracy: 0.03)
    }

    func testSnippetAttributedStringPreservesAlignmentWithNewlinesAndCJK() {
        let source = "第一行说明\n🚀 测试\n关键命中词在中间\n尾部说明"
        let ns = source as NSString
        let range = ns.range(of: "关键命中词")
        XCTAssertNotEqual(range.location, NSNotFound)

        let attributed = HighlightPalette.snippetAttributedString(text: source, range: range, termIndex: 1)
        XCTAssertFalse(String(attributed.characters).contains("\n"))
        let boldRuns = attributed.runs.filter { $0.font != nil }
        XCTAssertEqual(boldRuns.count, 1)
        if let run = boldRuns.first {
            XCTAssertEqual(String(attributed[run.range].characters), "关键命中词")
            XCTAssertEqual(run.foregroundColor, HighlightPalette.snippetTextColor(for: 1))
        }
    }

    func testSnippetAttributedStringGuardsInvalidRangesAndSplitsSafely() {
        for invalidRange in [
            NSRange(location: 100, length: 5),
            NSRange(location: NSNotFound, length: 1),
            NSRange(location: -1, length: 2),
            NSRange(location: 2, length: -1)
        ] {
            let attributed = HighlightPalette.snippetAttributedString(text: "hello\nworld", range: invalidRange, termIndex: 0)
            XCTAssertEqual(String(attributed.characters), "hello world")
            XCTAssertTrue(attributed.runs.allSatisfy { $0.font == nil })
        }

        let zeroLen = HighlightPalette.snippetAttributedString(text: "hello", range: NSRange(location: 2, length: 0), termIndex: 1)
        XCTAssertEqual(String(zeroLen.characters), "hello")

        let emptyInput = HighlightPalette.snippetAttributedString(text: "", range: NSRange(location: 0, length: 10), termIndex: 0)
        XCTAssertEqual(String(emptyInput.characters), "")

        // ZWJ grapheme split ("💻" inside "前缀👩🏽‍💻后缀" at UTF-16 range 7..9)
        let zwj = "前缀👩🏽‍💻后缀"
        let zwjAttr = HighlightPalette.snippetAttributedString(text: zwj, range: NSRange(location: 7, length: 2), termIndex: 2)
        XCTAssertEqual(String(zwjAttr.characters), zwj)
        let zwjBoldRuns = zwjAttr.runs.filter { $0.font != nil }
        XCTAssertEqual(zwjBoldRuns.count, 1)
        if let run = zwjBoldRuns.first {
            XCTAssertEqual(String(String.UnicodeScalarView(zwjAttr[run.range].unicodeScalars)), "💻")
            XCTAssertEqual(run.foregroundColor, HighlightPalette.snippetTextColor(for: 2))
        }

        // Decomposed combining mark ("e\u{0301}" inside "cafe\u{0301} test" at UTF-16 range 3..5)
        let decomposed = "cafe\u{0301} test"
        let decAttr = HighlightPalette.snippetAttributedString(text: decomposed, range: NSRange(location: 3, length: 2), termIndex: 3)
        XCTAssertEqual(String(decAttr.characters), decomposed)
        let decBoldRuns = decAttr.runs.filter { $0.font != nil }
        XCTAssertEqual(decBoldRuns.count, 1)
        if let run = decBoldRuns.first {
            XCTAssertEqual(String(decAttr[run.range].characters), "e\u{0301}")
        }
    }

    // MARK: - F16: AppModel Isolated Test Guardrail Enforcement Before SQLite Open

    @MainActor
    func testAppModelIsolatedGuardrailBlocksMissingAndProductionDataDirs() throws {
        // 1. Unset / empty WENMI_DATA_DIR must throw before creating any directory or SQLite file.
        XCTAssertThrowsError(try AppModel.makeValidated(dataURL: nil, environment: [:], isolatedTestBuild: true, startIndexing: false))

        // 2. Production paths (~, absolute, subpath, case variant, symlink) must all be rejected before DB open.
        let homeProd = ("~/Library/Application Support/Wenmi" as NSString).expandingTildeInPath
        let symlinkDir = temp.appendingPathComponent("prod-link")
        try FileManager.default.createSymbolicLink(atPath: symlinkDir.path, withDestinationPath: homeProd)

        for rawDir in [
            "~/Library/Application Support/Wenmi",
            homeProd,
            homeProd + "/nested",
            homeProd.lowercased(),
            symlinkDir.path
        ] {
            XCTAssertThrowsError(
                try AppModel.makeValidated(
                    dataURL: nil,
                    environment: ["WENMI_DATA_DIR": rawDir],
                    isolatedTestBuild: true,
                    startIndexing: false
                ),
                "Expected isolated guardrail to reject \(rawDir)"
            )
        }

        // 3. Valid isolated temp directory succeeds cleanly.
        let validDir = temp.appendingPathComponent("isolated-ok")
        let model = try AppModel.makeValidated(
            dataURL: nil,
            environment: ["WENMI_DATA_DIR": validDir.path],
            isolatedTestBuild: true,
            startIndexing: false
        )
        defer { model.stop() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: validDir.appendingPathComponent("index.sqlite").path))
    }
}

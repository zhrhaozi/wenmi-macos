import XCTest
import Darwin
import CPlatform
@testable import WenmiCore

final class Stage1M2Tests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-m2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    private func write(_ path: URL, _ text: String, modifiedOffset: TimeInterval = -10) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(modifiedOffset)], ofItemAtPath: path.path)
    }

    private func wait(_ condition: () -> Bool, seconds: Double = 8, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func execRawSQLite(at dbURL: URL, statements: [String]) throws {
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { if let rawDB { sqlite3_close(rawDB) } }
        guard let rawDB else { XCTFail("Failed to open raw sqlite3"); return }
        for sql in statements {
            let code = sqlite3_exec(rawDB, sql, nil, nil, nil)
            if code != SQLITE_OK {
                XCTFail("SQLite exec failed: \(String(cString: sqlite3_errmsg(rawDB))) for \(sql)")
            }
        }
    }

    func testCompletedIndexSurvivesTwoPauseResumeCyclesWithNewDeviceNumber() throws {
        let db = try Database(url: temp.appendingPathComponent("data/index.sqlite"))
        let directory = temp.appendingPathComponent("docs")
        let url = directory.appendingPathComponent("example.txt")
        try write(url, "首次正文")
        try db.addRoot(directory.path)
        let root = try XCTUnwrap(db.roots().first)
        let initial = try FileStamp.read(url.path)
        XCTAssertNotNil(initial.volumeUUID)
        try db.discover(rootID: root.id, path: url.path, stamp: initial)
        let file = try XCTUnwrap(db.queued())
        try db.commit(file, document: ParsedDocument(segments: [Segment("正文", "首次正文")], parser: "test"))
        let indexedAt = try XCTUnwrap(db.record(file.id)).indexedAt
        try db.setSetting("paused", "1")
        let indexer = Indexer(database: db, worker: URL(fileURLWithPath: "/unused")) { path in
            var stamp = try FileStamp.read(path)
            stamp.device += 5
            return stamp
        }
        defer { indexer.shutdown() }
        indexer.start(watching: false)
        for _ in 0..<2 {
            indexer.requestScan()
            indexer.pause(false)
            wait { let p = indexer.snapshot(); return !p.working && !p.scanPending }
            XCTAssertEqual(db.coverage().pending, 0)
            XCTAssertEqual(try db.record(file.id)?.indexedAt, indexedAt)
            XCTAssertEqual(try db.record(file.id)?.status, "ready")
            indexer.pause(true)
        }
        try write(url, "更新正文")
        indexer.requestScan()
        indexer.pause(false)
        wait { (try? db.record(file.id)?.indexedAt) != indexedAt && !indexer.snapshot().working }
        XCTAssertEqual(try db.segments(file.id).last?.text, "更新正文")
    }

    func testVolumeIdentityKeepsRealChangesAndMissingUUIDConservative() throws {
        let path = temp.appendingPathComponent("source.txt")
        try write(path, "same size")
        let original = try FileStamp.read(path.path)
        var changed = original
        changed.device += 1
        XCTAssertEqual(original.key, changed.key)
        for field in [\FileStamp.size, \FileStamp.changed, \FileStamp.modified] {
            changed = original
            changed[keyPath: field] += 1
            XCTAssertNotEqual(original.key, changed.key)
        }
        changed = original
        changed.inode += 1
        XCTAssertNotEqual(original.key, changed.key)
        let db = try Database(url: temp.appendingPathComponent("data/index.sqlite"))
        try db.addRoot(temp.path)
        let id = try XCTUnwrap(db.roots().first?.id)
        try db.discover(rootID: id, path: path.path, stamp: original)
        let file = try XCTUnwrap(db.queued())
        try db.commit(file, document: ParsedDocument(segments: [Segment("正文", "original")], parser: "test"))
        changed = original
        changed.volumeUUID = UUID().uuidString
        XCTAssertTrue(try db.discover(rootID: id, path: path.path, stamp: changed))
        XCTAssertTrue(try XCTUnwrap(db.record(file.id)).stale)
        XCTAssertEqual(try db.queued()?.id, file.id)
        changed.volumeUUID = nil
        let fallback = changed.key
        changed.device += 1
        XCTAssertNotEqual(changed.key, fallback)
    }

    func testRepairOfAlreadyQueuedLegacyFilesPreservesPauseCacheAndExplicitWork() throws {
        let dbURL = temp.appendingPathComponent("data/index.sqlite")
        let directory = temp.appendingPathComponent("docs")
        let names = ["cached", "empty", "changed", "uncached", "rebuild", "retry", "excluded", "inaccessible", "missingCache", "limited"]
        var ids: [String:Int64] = [:]
        var oldIndexedAt: TimeInterval = 0
        var legacySQL: [String] = []
        do {
            let db = try Database(url: dbURL)
            try db.addRoot(directory.path)
            let rootID = try XCTUnwrap(db.roots().first?.id)
            for name in names {
                let path = directory.appendingPathComponent(name + ".txt")
                try write(path, "正文")
                let stamp = try FileStamp.read(path.path)
                try XCTSkipUnless(stamp.onStartupDataVolume, "Legacy adoption is restricted to the startup data volume")
                try db.discover(rootID: rootID, path: path.path, stamp: stamp)
                let file = try XCTUnwrap(db.record(path: path.path))
                ids[name] = file.id
                if name != "uncached" {
                    let parts = name == "empty" ? [] : [Segment("正文", "保留的命中")]
                    try db.commit(file, document: ParsedDocument(segments: parts, parser: "test"))
                }
                if name == "cached" { oldIndexedAt = try XCTUnwrap(db.record(file.id)).indexedAt }
                let fields = ":\(stamp.inode):\(stamp.size):\(stamp.modified):\(stamp.changed)"
                let observed = "\(stamp.device)" + fields
                let indexed = name == "rebuild" ? observed : "\(stamp.device + 1)" + fields
                legacySQL.append("UPDATE files SET stamp='\(observed)',indexed_stamp='\(name == "uncached" ? "" : indexed)',status='queued',warning='' WHERE id=\(file.id)")
                if name == "retry" { try db.retryFile(file.id) }
                if name == "excluded" { try db.setExcluded(file.id, true) }
                if name == "changed" { try write(path, "替换的新文件") }
                if name == "inaccessible" { try FileManager.default.removeItem(at: path) }
                if name == "missingCache" { legacySQL.append("DELETE FROM chunks WHERE file_id=\(file.id) AND ordinal>0") }
                if name == "limited" {
                    legacySQL.append("UPDATE files SET stamp=indexed_stamp,status='limited',warning='原提取达到预算' WHERE id=\(file.id)")
                }
            }
            try db.setSetting("paused", "1")
        }
        try execRawSQLite(at: dbURL, statements: legacySQL + ["DELETE FROM settings WHERE key='legacyDeviceQueueRepair'"])
        for _ in 0..<2 {
            let db = try Database(url: dbURL)
            func get(_ name: String) throws -> FileRecord { try XCTUnwrap(db.record(try XCTUnwrap(ids[name]))) }
            let cached = try get("cached")
            XCTAssertEqual(cached.status, "cached")
            XCTAssertFalse(cached.stale)
            XCTAssertEqual(cached.indexedAt, oldIndexedAt)
            var options = SearchOptions()
            options.query = "保留的命中"
            XCTAssertTrue(try db.search(options).results.contains { $0.id == cached.id })
            XCTAssertEqual(try get("empty").status, "partial")
            XCTAssertEqual(db.setting("paused"), "1")
            for name in ["changed", "uncached", "rebuild", "retry", "excluded", "inaccessible", "missingCache"] {
                XCTAssertEqual(try get(name).status, "queued", name)
            }
            for name in ["rebuild", "retry", "limited"] {
                let file = try get(name)
                try db.discover(rootID: file.rootID, path: file.path, stamp: FileStamp.read(file.path))
            }
            XCTAssertEqual(try get("limited").warning, "原提取达到预算")
            XCTAssertEqual(try get("limited").status, "limited")
            XCTAssertEqual(try get("retry").status, "queued")
            XCTAssertEqual(try get("rebuild").status, "queued")
        }
    }

    func testResumeWithoutScanAdoptsLegacyQueueAndHonorsSubsequentRetry() throws {
        let dbURL = temp.appendingPathComponent("data/index.sqlite")
        let directory = temp.appendingPathComponent("docs")
        let path = directory.appendingPathComponent("resume.txt")
        try write(path, "重新解析结果")
        let db = try Database(url: dbURL)
        try db.addRoot(directory.path)
        let root = try XCTUnwrap(db.roots().first)
        let stamp = try FileStamp.read(path.path)
        try XCTSkipUnless(stamp.onStartupDataVolume)
        try db.discover(rootID: root.id, path: path.path, stamp: stamp)
        let file = try XCTUnwrap(db.queued())
        try db.commit(file, document: ParsedDocument(segments: [Segment("正文", "原有缓存")], parser: "test"))
        let indexedAt = try XCTUnwrap(db.record(file.id)).indexedAt
        let fields = ":\(stamp.inode):\(stamp.size):\(stamp.modified):\(stamp.changed)"
        try execRawSQLite(at: dbURL, statements: [
            "UPDATE files SET status='queued',stamp='19\(fields)',indexed_stamp='17\(fields)' WHERE id=\(file.id)"
        ])
        try db.setSetting("paused", "1")
        let indexer = Indexer(database: db, worker: URL(fileURLWithPath: "/unused"))
        defer { indexer.shutdown() }
        indexer.pause(false)
        wait { !indexer.snapshot().working && db.coverage().pending == 0 }
        XCTAssertEqual(try db.record(file.id)?.indexedAt, indexedAt)
        XCTAssertEqual(try db.record(file.id)?.status, "cached")
        XCTAssertEqual(try db.segments(file.id).last?.text, "原有缓存")

        indexer.pause(true)
        XCTAssertEqual(try indexer.retryFile(file.id), .queuedWhilePaused)
        indexer.pause(false)
        wait { !indexer.snapshot().working && db.coverage().pending == 0 }
        XCTAssertEqual(try db.record(file.id)?.status, "ready")
        XCTAssertEqual(try db.segments(file.id).last?.text, "重新解析结果")
    }

    func testWALConcurrentReadsAndSnapshotIsolation() throws {
        let db = try Database(url: temp.appendingPathComponent("data/index.sqlite"))
        let rootDir = temp.appendingPathComponent("docs")
        let fileURL = rootDir.appendingPathComponent("multi_chunk.txt")
        let overflowURL = rootDir.appendingPathComponent("overflow.txt")
        try write(fileURL, "placeholder")
        try write(overflowURL, "placeholder")
        try db.addRoot(rootDir.path)
        let rootID = try XCTUnwrap(db.roots().first?.id)

        try db.discover(rootID: rootID, path: fileURL.path, stamp: FileStamp.read(fileURL.path))
        let multiRecord = try XCTUnwrap(db.record(path: fileURL.path))
        // Force two separate >64 KiB compressed chunks: chunk 1 has alphaTerm, chunk 2 has betaTerm.
        let chunk1Pad = String(repeating: "填充文本一 ", count: 8000)
        let chunk2Pad = String(repeating: "填充文本二 ", count: 8000)
        try db.commit(multiRecord, document: ParsedDocument(segments: [
            Segment("S1", chunk1Pad + " alphaTerm"),
            Segment("S2", chunk2Pad + " betaTerm")
        ], parser: "test"))

        try db.discover(rootID: rootID, path: overflowURL.path, stamp: FileStamp.read(overflowURL.path))
        let overflowRecord = try XCTUnwrap(db.record(path: overflowURL.path))
        // Exceed displayHitLimit (10,000) in chunk 1 with "aaa", put "bbb" in chunk 2.
        let tenKPlusA = String(repeating: "aaa ", count: 10050)
        try db.commit(overflowRecord, document: ParsedDocument(segments: [
            Segment("P1", chunk1Pad + " " + tenKPlusA),
            Segment("P2", chunk2Pad + " bbb")
        ], parser: "test"))

        var multiOpts = SearchOptions()
        multiOpts.query = "alphaTerm betaTerm"
        multiOpts.allTerms = true
        let multiPage = try db.searchSummaries(multiOpts)
        XCTAssertEqual(multiPage.results.count, 1)
        let summary = try XCTUnwrap(multiPage.results.first)
        XCTAssertTrue(summary.isSummaryOnly)
        XCTAssertTrue(summary.segments.isEmpty)
        XCTAssertTrue(summary.hits.isEmpty)
        XCTAssertEqual(summary.hitCount, 2)
        XCTAssertEqual(summary.terms, ["alphaterm", "betaterm"])

        let preview = try XCTUnwrap(db.loadPreview(fileID: multiRecord.id, query: "alphaTerm betaTerm", allTerms: true))
        XCTAssertFalse(preview.isSummaryOnly)
        XCTAssertEqual(preview.hits.count, 2)
        XCTAssertEqual(Set(preview.hits.map(\.termIndex)), [0, 1])

        var overflowOpts = SearchOptions()
        overflowOpts.query = "aaa bbb"
        overflowOpts.allTerms = true
        let overflowPage = try db.searchSummaries(overflowOpts)
        XCTAssertEqual(overflowPage.results.map(\.id), [overflowRecord.id])

        // Hold writer in BEGIN IMMEDIATE and verify concurrent readers never block or hit SQLITE_BUSY.
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let writeQueue = DispatchQueue(label: "test.wal.writer")
        let writeErrorLock = NSLock()
        var writeError: Error?
        writeQueue.async {
            do {
                try db.holdWriteTransactionForTest(entered: entered, release: release)
            } catch {
                writeErrorLock.lock(); writeError = error; writeErrorLock.unlock()
            }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)

        let readStart = Date()
        let readErrorsLock = NSLock()
        var readErrors: [Error] = []
        DispatchQueue.concurrentPerform(iterations: 6) { idx in
            do {
                if idx % 3 == 0 {
                    let page = try db.searchSummaries(multiOpts)
                    XCTAssertEqual(page.results.count, 1)
                } else if idx % 3 == 1 {
                    let cov = try db.allCoverages()
                    XCTAssertEqual(cov.global.body, 2)
                } else {
                    let prev = try db.loadPreview(fileID: multiRecord.id, query: "alphaTerm", allTerms: true)
                    XCTAssertEqual(prev?.hits.count, 1)
                }
            } catch {
                readErrorsLock.lock(); readErrors.append(error); readErrorsLock.unlock()
            }
        }
        let readElapsed = Date().timeIntervalSince(readStart)
        release.signal()
        writeQueue.sync {}
        XCTAssertNil(writeError)
        XCTAssertTrue(readErrors.isEmpty, "Unexpected concurrent read errors: \(readErrors)")
        XCTAssertLessThan(readElapsed, 1.0)

        // Concurrent rapid writer updates vs loadPreview must yield single-revision MVCC snapshots.
        let snapshotURL = rootDir.appendingPathComponent("snapshot_race.txt")
        try write(snapshotURL, "rev_init_disk")
        let initStamp = try FileStamp.read(snapshotURL.path)
        try db.discover(rootID: rootID, path: snapshotURL.path, stamp: initStamp)
        let initRec = try XCTUnwrap(db.record(path: snapshotURL.path))
        let bigPad = String(repeating: "快照填充文本 ", count: 8000)
        try db.commit(initRec, document: ParsedDocument(segments: [
            Segment("C1", "rev_init stamp_\(initStamp.key) " + bigPad),
            Segment("C2", "rev_init stamp_\(initStamp.key) " + bigPad)
        ], parser: "test"))

        let group = DispatchGroup()
        let snapshotErrorsLock = NSLock()
        var snapshotErrors: [String] = []
        let writerFinished = DispatchSemaphore(value: 0)

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { writerFinished.signal(); group.leave() }
            for rev in 0..<20 {
                do {
                    try self.write(snapshotURL, "rev_\(rev)_disk_\(UUID().uuidString)")
                    let stamp = try FileStamp.read(snapshotURL.path)
                    try db.discover(rootID: rootID, path: snapshotURL.path, stamp: stamp)
                    guard let rec = try db.record(initRec.id) else {
                        snapshotErrorsLock.lock(); snapshotErrors.append("missing record at rev \(rev)"); snapshotErrorsLock.unlock()
                        return
                    }
                    let body = [
                        Segment("C1", "rev_\(rev) stamp_\(stamp.key) " + bigPad),
                        Segment("C2", "rev_\(rev) stamp_\(stamp.key) " + bigPad)
                    ]
                    try db.commit(rec, document: ParsedDocument(segments: body, parser: "test"))
                } catch {
                    snapshotErrorsLock.lock(); snapshotErrors.append("writer err \(rev): \(error)"); snapshotErrorsLock.unlock()
                    return
                }
            }
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            for _ in 0..<40 {
                do {
                    if let snap = try db.loadPreview(fileID: initRec.id, query: "rev_", allTerms: false) {
                        let bodySegs = Array(snap.segments.dropFirst())
                        XCTAssertEqual(bodySegs.count, 2)
                        if let firstSeg = bodySegs.first {
                            let tagPrefix = firstSeg.text.components(separatedBy: " ").first ?? ""
                            for seg in bodySegs {
                                if !seg.text.hasPrefix(tagPrefix + " ") || !seg.text.contains("stamp_\(snap.file.indexedStamp)") {
                                    snapshotErrorsLock.lock()
                                    snapshotErrors.append("torn snapshot: indexedStamp=\(snap.file.indexedStamp) segPrefix=\(seg.text.prefix(120))")
                                    snapshotErrorsLock.unlock()
                                    break
                                }
                            }
                        }
                        for hit in snap.hits {
                            if hit.segment < 0 || hit.segment >= snap.segments.count {
                                snapshotErrorsLock.lock(); snapshotErrors.append("hit segment OOB"); snapshotErrorsLock.unlock()
                            } else {
                                let len = (snap.segments[hit.segment].text as NSString).length
                                if NSMaxRange(hit.range) > len {
                                    snapshotErrorsLock.lock(); snapshotErrors.append("hit range OOB"); snapshotErrorsLock.unlock()
                                }
                            }
                        }
                    }
                } catch {
                    snapshotErrorsLock.lock(); snapshotErrors.append("reader err: \(error)"); snapshotErrorsLock.unlock()
                }
                if writerFinished.wait(timeout: .now()) == .success { break }
            }
        }
        group.wait()
        XCTAssertTrue(snapshotErrors.isEmpty, "Snapshot isolation errors: \(snapshotErrors)")
    }

    func testUncappedMulti200kPaginationLoadPreviewAndEmptyQueryZeroChunkRead() throws {
        let db = try Database(url: temp.appendingPathComponent("data/index.sqlite"))
        let rootDir = temp.appendingPathComponent("sheets")
        try db.addRoot(rootDir.path)
        let rootID = try XCTUnwrap(db.roots().first?.id)

        var fileIDs: [Int64] = []
        for idx in 1...3 {
            let fileURL = rootDir.appendingPathComponent("big_\(idx).xlsx")
            try write(fileURL, "sheet-\(idx)", modifiedOffset: TimeInterval(-100 + idx))
            try db.discover(rootID: rootID, path: fileURL.path, stamp: FileStamp.read(fileURL.path))
            let rec = try XCTUnwrap(db.record(path: fileURL.path))
            fileIDs.append(rec.id)
            let segments = (0..<200_000).map { row in
                Segment("S!\(row)", "共用词 文档\(idx) 条目_\(row)")
            }
            try db.commit(rec, document: ParsedDocument(segments: segments, parser: "test"))
        }

        // 3 * 200,000 segments far exceeds the legacy 24 MiB SearchResult break.
        var opts = SearchOptions()
        opts.query = "共用词"
        opts.limit = 2
        opts.offset = 0
        opts.sort = SearchSort(column: .name, ascending: true)

        let page1 = try db.searchSummaries(opts)
        XCTAssertEqual(page1.results.count, 2)
        XCTAssertTrue(page1.hasMore)
        XCTAssertEqual(page1.nextOffset, 2)

        opts.offset = page1.nextOffset
        let page2 = try db.searchSummaries(opts)
        XCTAssertEqual(page2.results.count, 1)
        XCTAssertFalse(page2.hasMore)

        let combinedIDs = page1.results.map(\.id) + page2.results.map(\.id)
        XCTAssertEqual(Set(combinedIDs).count, 3)
        XCTAssertEqual(Set(combinedIDs), Set(fileIDs))

        // Load preview for the 3rd document and verify the final segment hit lands on the last page.
        let thirdID = fileIDs[2]
        let preview = try XCTUnwrap(db.loadPreview(fileID: thirdID, query: "条目_199999", allTerms: true))
        XCTAssertEqual(preview.segments.count, 200_001)
        XCTAssertEqual(preview.hits.count, 1)
        let hit = try XCTUnwrap(preview.hits.first)
        XCTAssertEqual(hit.segment, 200_000)
        let pages = PreviewWindow.pages(preview.segments)
        let hitPageIndex = try XCTUnwrap(pages.firstIndex(where: { $0.contains(hit) }))
        XCTAssertEqual(hitPageIndex, pages.count - 1)

        // Query that does not match still returns preview segments with hits == [].
        let noHitPreview = try XCTUnwrap(db.loadPreview(fileID: thirdID, query: "绝对不存在的词", allTerms: true))
        XCTAssertEqual(noHitPreview.segments.count, 200_001)
        XCTAssertTrue(noHitPreview.hits.isEmpty)
        XCTAssertNil(try db.loadPreview(fileID: 999_999, query: "共用词", allTerms: true))

        // Corrupt the chunks of file 1; empty-query searchSummaries must succeed without reading chunks.
        try db.overwriteChunkPayloadForTest(fileID: fileIDs[0], payload: Data([0xff, 0x00, 0xfe, 0x01]))
        let emptyPage = try db.searchSummaries(SearchOptions())
        XCTAssertEqual(emptyPage.results.count, 3)
        XCTAssertTrue(emptyPage.results.allSatisfy { $0.isSummaryOnly && $0.hitCount == 0 })
        // Empty-query Database.search("") must also skip chunk decompression and bypass the 24 MiB cap.
        let legacyEmptyPage = try db.search(SearchOptions())
        XCTAssertEqual(legacyEmptyPage.results.count, 3)
        XCTAssertFalse(legacyEmptyPage.hasMore)
        XCTAssertTrue(legacyEmptyPage.results.allSatisfy { !$0.isSummaryOnly && $0.segments.isEmpty && $0.hits.isEmpty })
        XCTAssertThrowsError(try db.loadPreview(fileID: fileIDs[0], query: "共用词", allTerms: true))
    }

    func testEmptyAndLargePayloadSummarySearchDoesNotTruncateAt24MiB() throws {
        let db = try Database(url: temp.appendingPathComponent("data/index.sqlite"))
        let rootDir = temp.appendingPathComponent("cli_equiv")
        try db.addRoot(rootDir.path)
        let rootID = try XCTUnwrap(db.roots().first?.id)

        // 3 large ~200k-segment sheets (>24 MiB total uncompressed text) + 12 small files = 15 files.
        for idx in 1...3 {
            let fileURL = rootDir.appendingPathComponent("sheet_\(idx).xlsx")
            try write(fileURL, "sheet-\(idx)", modifiedOffset: TimeInterval(-20 + idx))
            try db.discover(rootID: rootID, path: fileURL.path, stamp: FileStamp.read(fileURL.path))
            let rec = try XCTUnwrap(db.record(path: fileURL.path))
            let segments = (0..<200_000).map { row in
                Segment("S!\(row)", "共用大表词 条目_\(row)")
            }
            try db.commit(rec, document: ParsedDocument(segments: segments, parser: "test"))
        }
        for idx in 1...12 {
            let fileURL = rootDir.appendingPathComponent("note_\(idx).txt")
            try write(fileURL, "note-\(idx)", modifiedOffset: TimeInterval(-100 + idx))
            try db.discover(rootID: rootID, path: fileURL.path, stamp: FileStamp.read(fileURL.path))
            let rec = try XCTUnwrap(db.record(path: fileURL.path))
            try db.commit(rec, document: ParsedDocument(segments: [Segment("正文", "共用大表词 小文件_\(idx)")], parser: "test"))
        }

        // Non-empty WenmiCLI-equivalent searchSummaries + per-item autoreleasepool loadPreview returns all 15 files.
        var termOpts = SearchOptions()
        termOpts.query = "共用大表词"
        let summaryPage = try db.searchSummaries(termOpts)
        XCTAssertEqual(summaryPage.results.count, 15)
        XCTAssertFalse(summaryPage.hasMore)
        var emittedCounts: [Int] = []
        for r in summaryPage.results {
            try autoreleasepool {
                let preview = try XCTUnwrap(db.loadPreview(fileID: r.id, query: termOpts.query, allTerms: termOpts.allTerms))
                emittedCounts.append(preview.hits.count)
                XCTAssertGreaterThan(preview.hits.count, 0)
            }
        }
        XCTAssertEqual(emittedCounts.count, 15)

        // Corrupt the large sheet chunks and verify Database.search("") and searchSummaries("") still return all 15 files.
        for idx in 1...3 {
            let rec = try XCTUnwrap(db.record(path: rootDir.appendingPathComponent("sheet_\(idx).xlsx").path))
            try db.overwriteChunkPayloadForTest(fileID: rec.id, payload: Data([0xde, 0xad, 0xbe, 0xef]))
        }
        let legacyEmpty = try db.search(SearchOptions())
        XCTAssertEqual(legacyEmpty.results.count, 15)
        XCTAssertFalse(legacyEmpty.hasMore)

        let summaryEmpty = try db.searchSummaries(SearchOptions())
        XCTAssertEqual(summaryEmpty.results.count, 15)
        XCTAssertFalse(summaryEmpty.hasMore)
        XCTAssertTrue(summaryEmpty.results.allSatisfy { $0.isSummaryOnly && $0.hitCount == 0 })
    }

    func testStatusUpgrade124MigrationAndIssueKindFiltering() throws {
        let dbURL = temp.appendingPathComponent("data/index.sqlite")
        let rootDir = temp.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        var paths: [String: URL] = [:]
        let names = [
            "calamine_ok.xls",
            "word_ok.doc",
            "libre_ok.ppt",
            "xlsx_formula.xlsx",
            "calamine_formula.xls",
            "pdf_scan.pdf",
            "calamine_empty.xls",
            "broken.docx",
            "capped.xlsx",
            "icloud.docx"
        ]
        for name in names {
            let u = rootDir.appendingPathComponent(name)
            try write(u, "content-\(name)")
            paths[name] = u
        }

        do {
            let db = try Database(url: dbURL)
            try db.addRoot(rootDir.path)
            let rootID = try XCTUnwrap(db.roots().first?.id)
            for name in names {
                let u = paths[name]!
                try db.discover(rootID: rootID, path: u.path, stamp: FileStamp.read(u.path))
                let rec = try XCTUnwrap(db.record(path: u.path))
                try db.commit(rec, document: ParsedDocument(segments: [Segment("正文", "样本内容 \(name)")], parser: "seed"))
            }
            try db.setSetting("paused", "1")
        }

        let calamineWarning = "仅读取保存值，不重算公式；可能存在过期或缺失的缓存结果；旧版表格的隐藏行列标记、复杂数字格式和缺失公式缓存尚未完整验证"
        let wordWarning = "只读临时副本；仅对结构核验无附属正文的旧 Word 启用轻量提取；复杂排版仍请核对原文"
        let libreWarning = "由只读临时副本转换；复杂对象 / 旧格式结构可能缺失，请核对原文"

        func esc(_ s: String) -> String { s.replacingOccurrences(of: "'", with: "''") }
        try execRawSQLite(at: dbURL, statements: [
            "DELETE FROM settings WHERE key='statusUpgrade';",
            "UPDATE files SET status='partial', body_state='body', body_bytes=120, parser='Calamine 0.31.0 (ARM64)', warning='\(esc(calamineWarning))' WHERE path='\(esc(Paths.canonical(paths["calamine_ok.xls"]!.path)))';",
            "UPDATE files SET status='partial', body_state='body', body_bytes=80, parser='系统 Word 轻量提取', warning='\(esc(wordWarning))' WHERE path='\(esc(Paths.canonical(paths["word_ok.doc"]!.path)))';",
            "UPDATE files SET status='partial', body_state='body', body_bytes=200, parser='LibreOffice 独立兼容进程 → OOXML Word', warning='\(esc(libreWarning))' WHERE path='\(esc(Paths.canonical(paths["libre_ok.ppt"]!.path)))';",
            "UPDATE files SET status='partial', body_state='body', body_bytes=100, parser='OOXML Excel 流式', warning='2 个公式缺少缓存结果；仅显示已缓存值' WHERE path='\(esc(Paths.canonical(paths["xlsx_formula.xlsx"]!.path)))';",
            "UPDATE files SET status='partial', body_state='body', body_bytes=100, parser='Calamine 0.31.0 (ARM64)', warning='3 个公式缺少缓存结果' WHERE path='\(esc(Paths.canonical(paths["calamine_formula.xls"]!.path)))';",
            "UPDATE files SET status='partial', body_state='body', body_bytes=50, parser='PDFKit', warning='2 页没有可提取文字，可能是扫描页；未执行 OCR' WHERE path='\(esc(Paths.canonical(paths["pdf_scan.pdf"]!.path)))';",
            "UPDATE files SET status='partial', body_state='empty', body_bytes=0, parser='Calamine 0.31.0 (ARM64)', warning='未提取到正文；仅可按文件名检索' WHERE path='\(esc(Paths.canonical(paths["calamine_empty.xls"]!.path)))';",
            "UPDATE files SET status='error', body_state='empty', body_bytes=0, parser='error', warning='解析失败' WHERE path='\(esc(Paths.canonical(paths["broken.docx"]!.path)))';",
            "UPDATE files SET status='limited', body_state='body', body_bytes=100, parser='OOXML Excel 流式', warning='达到正文文字字节预算（24 MiB）；已保存已提取内容，后续内容尚未覆盖' WHERE path='\(esc(Paths.canonical(paths["capped.xlsx"]!.path)))';",
            "UPDATE files SET status='cloud', body_state='empty', body_bytes=0, parser='', warning='文件未下载，仅检索文件名' WHERE path='\(esc(Paths.canonical(paths["icloud.docx"]!.path)))';"
        ])

        do {
            let db = try Database(url: dbURL)
            XCTAssertEqual(db.setting("statusUpgrade"), "1.2.4")
            XCTAssertEqual(db.setting("paused"), "1")

            let calamineRec = try XCTUnwrap(db.record(path: paths["calamine_ok.xls"]!.path))
            XCTAssertEqual(calamineRec.status, "ready")
            XCTAssertEqual(calamineRec.warning, calamineWarning)

            let wordRec = try XCTUnwrap(db.record(path: paths["word_ok.doc"]!.path))
            XCTAssertEqual(wordRec.status, "ready")
            XCTAssertEqual(wordRec.warning, wordWarning)

            let libreRec = try XCTUnwrap(db.record(path: paths["libre_ok.ppt"]!.path))
            XCTAssertEqual(libreRec.status, "ready")
            XCTAssertEqual(libreRec.warning, libreWarning)

            XCTAssertEqual(try db.record(path: paths["xlsx_formula.xlsx"]!.path)?.status, "partial")
            XCTAssertEqual(try db.record(path: paths["calamine_formula.xls"]!.path)?.status, "partial")
            XCTAssertEqual(try db.record(path: paths["pdf_scan.pdf"]!.path)?.status, "partial")
            XCTAssertEqual(try db.record(path: paths["calamine_empty.xls"]!.path)?.status, "partial")
            XCTAssertEqual(try db.record(path: paths["broken.docx"]!.path)?.status, "error")
            XCTAssertEqual(try db.record(path: paths["capped.xlsx"]!.path)?.status, "limited")
            XCTAssertEqual(try db.record(path: paths["icloud.docx"]!.path)?.status, "cloud")

            // Verify issueKind filtering on searchSummaries.
            var opts = SearchOptions()
            opts.onlyIssues = true
            opts.issueKind = "all"
            XCTAssertEqual(try db.searchSummaries(opts).results.count, 7)

            opts.issueKind = "partial"
            let partials = Set(try db.searchSummaries(opts).results.map(\.file.name))
            XCTAssertEqual(partials, ["xlsx_formula.xlsx", "calamine_formula.xls", "pdf_scan.pdf", "calamine_empty.xls"])

            opts.issueKind = "error"
            XCTAssertEqual(try db.searchSummaries(opts).results.map(\.file.name), ["broken.docx"])

            opts.issueKind = "limited"
            XCTAssertEqual(try db.searchSummaries(opts).results.map(\.file.name), ["capped.xlsx"])

            opts.issueKind = "cloud"
            XCTAssertEqual(try db.searchSummaries(opts).results.map(\.file.name), ["icloud.docx"])

            // When onlyIssues == false, issueKind is ignored.
            opts.onlyIssues = false
            opts.issueKind = "partial"
            XCTAssertEqual(try db.searchSummaries(opts).results.count, 10)
        }

        // Idempotency: revert calamine_ok.xls to partial while statusUpgrade == '1.2.4', reopen DB.
        try execRawSQLite(at: dbURL, statements: [
            "UPDATE files SET status='partial' WHERE path='\(esc(Paths.canonical(paths["calamine_ok.xls"]!.path)))';"
        ])
        let reopened = try Database(url: dbURL)
        XCTAssertEqual(reopened.setting("statusUpgrade"), "1.2.4")
        XCTAssertEqual(try reopened.record(path: paths["calamine_ok.xls"]!.path)?.status, "partial")
    }

    func testRetryFileDatalessPausedSafetyAndProcessNextGuard() throws {
        let db = try Database(url: temp.appendingPathComponent("data/index.sqlite"))
        try db.setSetting("mode", "快速")
        try db.setSetting("reconcileSeconds", "0")
        let rootDir = temp.appendingPathComponent("docs")
        let cloudFile = rootDir.appendingPathComponent("cloud.txt")
        let normalFile = rootDir.appendingPathComponent("normal.txt")
        let excludedFile = rootDir.appendingPathComponent("excluded.txt")
        try write(cloudFile, "cloud body ready after download")
        try write(normalFile, "normal body ready")
        try write(excludedFile, "excluded body")
        try db.addRoot(rootDir.path)
        let rootID = try XCTUnwrap(db.roots().first?.id)

        let cloudRealStamp = try FileStamp.read(cloudFile.path)
        let normalRealStamp = try FileStamp.read(normalFile.path)
        let excludedRealStamp = try FileStamp.read(excludedFile.path)

        try db.discover(rootID: rootID, path: cloudFile.path, stamp: cloudRealStamp)
        try db.discover(rootID: rootID, path: normalFile.path, stamp: normalRealStamp)
        try db.discover(rootID: rootID, path: excludedFile.path, stamp: excludedRealStamp)

        let cloudRec = try XCTUnwrap(db.record(path: cloudFile.path))
        let normalRec = try XCTUnwrap(db.record(path: normalFile.path))
        let excludedRec = try XCTUnwrap(db.record(path: excludedFile.path))

        try db.commit(cloudRec, document: ParsedDocument(segments: [Segment("正文", "旧云端缓存")], parser: "test"))
        try db.setStatus(cloudRec.id, "error", "模拟错误")
        try db.setStatus(normalRec.id, "error", "模拟错误")
        try db.setExcluded(excludedRec.id, true)

        final class MockStampState: @unchecked Sendable {
            private let lock = NSLock()
            var datalessPaths: Set<String> = []
            func setDataless(_ path: String, _ value: Bool) {
                lock.lock(); defer { lock.unlock() }
                let canonical = Paths.canonical(path)
                if value { datalessPaths.insert(canonical) } else { datalessPaths.remove(canonical) }
            }
            func isDataless(_ path: String) -> Bool {
                lock.lock(); defer { lock.unlock() }
                return datalessPaths.contains(Paths.canonical(path))
            }
        }

        let state = MockStampState()
        state.setDataless(cloudFile.path, true)

        let indexer = Indexer(database: db, worker: URL(fileURLWithPath: "/unused")) { path in
            var stamp = try FileStamp.read(path)
            if state.isDataless(path) {
                stamp.dataless = true
            }
            return stamp
        }
        defer { indexer.shutdown() }

        // 1. Unknown and excluded IDs return .notFound.
        XCTAssertEqual(try indexer.retryFile(999_999), .notFound)
        XCTAssertEqual(try indexer.retryFile(excludedRec.id), .notFound)

        // 2. Dataless file refuses enqueue, marks cloud, and preserves indexed_stamp & chunks.
        let canonicalCloudPath = Paths.canonical(cloudFile.path)
        XCTAssertEqual(try indexer.retryFile(cloudRec.id), .datalessNeedsDownload(path: canonicalCloudPath))
        let afterCloudCheck = try XCTUnwrap(db.record(cloudRec.id))
        XCTAssertEqual(afterCloudCheck.status, "cloud")
        XCTAssertEqual(afterCloudCheck.indexedStamp, cloudRealStamp.key)
        XCTAssertEqual(try db.segments(cloudRec.id).last?.text, "旧云端缓存")

        // 3. Downloaded cloud file while paused -> .queuedWhilePaused, clears cloud warning, stays paused & queued until pause(false).
        state.setDataless(cloudFile.path, false)
        indexer.pause(true)
        wait { indexer.snapshot().paused }
        XCTAssertEqual(try indexer.retryFile(cloudRec.id), .queuedWhilePaused)
        XCTAssertTrue(indexer.snapshot().paused)
        let queuedCloud = try XCTUnwrap(db.record(cloudRec.id))
        XCTAssertEqual(queuedCloud.status, "queued")
        XCTAssertEqual(queuedCloud.warning, "")
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertEqual(try db.record(cloudRec.id)?.status, "queued")

        indexer.pause(false)
        wait { (try? db.record(cloudRec.id))?.status == "ready" }

        // 4. Unpaused retryFile -> .queued and completes parsing.
        XCTAssertEqual(try indexer.retryFile(normalRec.id), .queued)
        wait { (try? db.record(normalRec.id))?.status == "ready" }

        // 5. processNext() guard: queued file with identical FileStamp.key but dataless == true becomes cloud without parsing.
        let guardFile = rootDir.appendingPathComponent("guard_dataless.txt")
        try write(guardFile, "must not materialize")
        try db.discover(rootID: rootID, path: guardFile.path, stamp: FileStamp.read(guardFile.path))
        let guardRec = try XCTUnwrap(db.record(path: guardFile.path))
        XCTAssertEqual(guardRec.status, "queued")
        state.setDataless(guardFile.path, true)
        XCTAssertEqual(try indexer.retryFile(guardRec.id), .datalessNeedsDownload(path: Paths.canonical(guardFile.path)))

        // Bypass retryFile and force status='queued' with identical stamp.key to test processNext() directly.
        try db.setStatus(guardRec.id, "queued", "")
        indexer.pause(true)
        indexer.pause(false)
        wait { (try? db.record(guardRec.id))?.status == "cloud" }
        XCTAssertEqual(try db.record(guardRec.id)?.indexedStamp, "")
    }

    func testAllCoveragesAndIncrementalScan() throws {
        let db = try Database(url: temp.appendingPathComponent("data/index.sqlite"))
        try db.setSetting("mode", "快速")
        try db.setSetting("reconcileSeconds", "0")

        let rootA = temp.appendingPathComponent("rootA")
        let rootEmpty = temp.appendingPathComponent("rootEmpty")
        let sub1File = rootA.appendingPathComponent("sub1/alpha.txt")
        let sub2File = rootA.appendingPathComponent("sub2/beta.txt")
        let pkgFile = rootA.appendingPathComponent("note.rtfd/TXT.rtf")
        try write(sub1File, "sub1 initial")
        try write(sub2File, "sub2 untouched")
        try write(pkgFile, "{\\rtf1 package}")
        try FileManager.default.createDirectory(at: rootEmpty, withIntermediateDirectories: true)

        try db.addRoot(rootA.path)
        try db.addRoot(rootEmpty.path)
        let roots = try db.roots()
        let rootAID = try XCTUnwrap(roots.first(where: { $0.path == Paths.canonical(rootA.path) })?.id)
        let emptyRootID = try XCTUnwrap(roots.first(where: { $0.path == Paths.canonical(rootEmpty.path) })?.id)

        let indexer = Indexer(database: db, worker: URL(fileURLWithPath: "/unused"))
        indexer.start(watching: false)
        defer { indexer.shutdown() }

        wait { db.coverage().body == 2 && indexer.snapshot().phase == "索引已就绪" }
        XCTAssertNil(try db.record(path: pkgFile.path))

        let allCov = try db.allCoverages()
        XCTAssertEqual(allCov.global, db.coverage())
        XCTAssertEqual(allCov.byRoot[rootAID], db.coverage(rootID: rootAID))
        XCTAssertEqual(allCov.byRoot[emptyRootID], Coverage())
        XCTAssertEqual(allCov.byRoot[emptyRootID], db.coverage(rootID: emptyRootID))

        // Change exclusions to "sub2", then send targeted FSEvent only for sub1/new_sub1.txt.
        // Targeted FSEvent must NOT recompute exclusions across unrelated sub2, while discovering new_sub1.txt
        // and skipping pkgFile2 inside .rtfd package via cached isPackage lookup.
        try db.setSetting("exclusions", "sub2")
        let newSub1 = rootA.appendingPathComponent("sub1/new_sub1.txt")
        let pkgFile2 = rootA.appendingPathComponent("note.rtfd/second.txt")
        try write(newSub1, "new sub1 doc")
        try write(pkgFile2, "inside rtfd")
        indexer.requestScan(paths: [newSub1.path, pkgFile2.path], eventID: 10)
        wait { (try? db.record(path: newSub1.path))?.status == "ready" && !indexer.snapshot().scanning }
        XCTAssertNil(try db.record(path: pkgFile2.path))
        XCTAssertFalse(try XCTUnwrap(db.record(path: sub2File.path)).excluded)
        XCTAssertEqual(try db.record(path: sub2File.path)?.status, "ready")

        // Selected root refresh (or full scan) MUST recompute exclusions across the root.
        indexer.requestScan(rootID: rootAID)
        wait { (try? db.record(path: sub2File.path))?.excluded == true && !indexer.snapshot().scanning }
        let updatedCov = try db.allCoverages()
        XCTAssertEqual(updatedCov.global.excluded, 1)
        XCTAssertEqual(updatedCov.byRoot[rootAID]?.excluded, 1)
        XCTAssertEqual(updatedCov.byRoot[rootAID]?.body, 2)
    }

    func testClaimQueuedAtomicityAndHasActivePendingWork() throws {
        let db = try Database(url: temp.appendingPathComponent("data/index.sqlite"))
        let rootDir = temp.appendingPathComponent("docs")
        let docA = rootDir.appendingPathComponent("docA.txt")
        let docB = rootDir.appendingPathComponent("docB.txt")
        let excludedDoc = rootDir.appendingPathComponent("excluded.txt")
        try write(docA, "alpha content")
        try write(docB, "beta content")
        try write(excludedDoc, "excluded content")
        try db.addRoot(rootDir.path)
        let rootID = try XCTUnwrap(db.roots().first?.id)

        try db.discover(rootID: rootID, path: docA.path, stamp: FileStamp.read(docA.path))
        try db.discover(rootID: rootID, path: docB.path, stamp: FileStamp.read(docB.path))
        try db.discover(rootID: rootID, path: excludedDoc.path, stamp: FileStamp.read(excludedDoc.path))

        let recA = try XCTUnwrap(db.record(path: docA.path))
        let recB = try XCTUnwrap(db.record(path: docB.path))
        let recExcluded = try XCTUnwrap(db.record(path: excludedDoc.path))
        try db.setExcluded(recExcluded.id, true)

        XCTAssertTrue(try db.hasActivePendingWork())

        // Atomic claimQueued: first succeeds, second returns false without overwriting warning.
        XCTAssertTrue(try db.claimQueued(recA.id, warning: "first-claim"))
        XCTAssertEqual(try db.record(recA.id)?.status, "parsing")
        XCTAssertEqual(try db.record(recA.id)?.warning, "first-claim")
        XCTAssertFalse(try db.claimQueued(recA.id, warning: "second-claim"))
        XCTAssertEqual(try db.record(recA.id)?.warning, "first-claim")

        // Commit docA and docB to ready; excludedDoc remains queued, so hasActivePendingWork must be false.
        try db.commit(recA, document: ParsedDocument(segments: [Segment("正文", "alpha")], parser: "test"))
        XCTAssertTrue(try db.hasActivePendingWork())
        try db.commit(recB, document: ParsedDocument(segments: [Segment("正文", "beta")], parser: "test"))
        XCTAssertFalse(try db.hasActivePendingWork())

        // Re-queue docB: online queued -> true; offline queued -> false; offline parsing -> true.
        try db.setStatus(recB.id, "queued", "")
        XCTAssertTrue(try db.hasActivePendingWork())
        try db.rootStatus(rootID, "offline", "模拟离线")
        XCTAssertFalse(try db.hasActivePendingWork())
        XCTAssertTrue(try db.claimQueued(recB.id, warning: ""))
        XCTAssertTrue(try db.hasActivePendingWork())
        try db.commit(recB, document: ParsedDocument(segments: [Segment("正文", "beta2")], parser: "test"))
        XCTAssertFalse(try db.hasActivePendingWork())
    }

    func testIndexerWaitsForExternalParsingBeforeBecomingReady() throws {
        let dbURL = temp.appendingPathComponent("data/index.sqlite")
        let rootDir = temp.appendingPathComponent("docs")
        let extFile = rootDir.appendingPathComponent("live_brief.txt")
        // Fresh modified timestamp (-0.2s) puts Indexer.processNext() in the age < 3s debounce window
        // so the external DB can claim the row mid-flight, reproducing the dual-Indexer T4-S6 race.
        try write(extFile, "external v2 content", modifiedOffset: -0.2)

        let db1 = try Database(url: dbURL)
        try db1.setSetting("mode", "快速")
        try db1.setSetting("reconcileSeconds", "0")
        try db1.addRoot(rootDir.path)
        let rootID = try XCTUnwrap(db1.roots().first?.id)
        try db1.discover(rootID: rootID, path: extFile.path, stamp: FileStamp.read(extFile.path))
        let rec = try XCTUnwrap(db1.record(path: extFile.path))

        let db2 = try Database(url: dbURL)
        let indexer2 = Indexer(database: db2, worker: URL(fileURLWithPath: "/unused"))
        indexer2.start(watching: false)
        defer { indexer2.shutdown() }

        wait { indexer2.snapshot().working }
        XCTAssertTrue(try db1.claimQueued(rec.id, warning: "external-app-parsing"))

        // While db1 holds 'parsing', indexer2 must stay active/waiting rather than exiting to "等待目录恢复".
        Thread.sleep(forTimeInterval: 0.5)
        let mid = indexer2.snapshot()
        XCTAssertTrue(mid.working)
        XCTAssertNotEqual(mid.phase, "等待目录恢复 · 未完成任务已保留")

        // External process finishes committing 'ready'; indexer2 must now settle cleanly to "索引已就绪".
        try db1.commit(rec, document: ParsedDocument(segments: [Segment("正文", "external v2 content")], parser: "test"))
        wait { !indexer2.snapshot().working && indexer2.snapshot().phase == "索引已就绪" }
    }

    func testReaderPoolSaturationWithConcurrentThrownErrorsAndRollback() throws {
        let db = try Database(url: temp.appendingPathComponent("data/index.sqlite"))
        let rootDir = temp.appendingPathComponent("docs")
        let okURL = rootDir.appendingPathComponent("ok.txt")
        let badURL = rootDir.appendingPathComponent("bad.txt")
        try write(okURL, "ok content")
        try write(badURL, "bad content")
        try db.addRoot(rootDir.path)
        let rootID = try XCTUnwrap(db.roots().first?.id)

        try db.discover(rootID: rootID, path: okURL.path, stamp: FileStamp.read(okURL.path))
        try db.discover(rootID: rootID, path: badURL.path, stamp: FileStamp.read(badURL.path))
        let okRec = try XCTUnwrap(db.record(path: okURL.path))
        let badRec = try XCTUnwrap(db.record(path: badURL.path))

        try db.commit(okRec, document: ParsedDocument(segments: [Segment("正文", "pooltest oktoken alpha")], parser: "test"))
        try db.commit(badRec, document: ParsedDocument(segments: [Segment("正文", "pooltest badtoken beta")], parser: "test"))
        try db.overwriteChunkPayloadForTest(fileID: badRec.id, payload: Data([0xde, 0xad, 0xbe, 0xef]))

        let lock = NSLock()
        var errCount = 0
        var okCount = 0
        var unexpectedErrors: [String] = []

        let start = Date()
        DispatchQueue.concurrentPerform(iterations: 24) { idx in
            if idx % 2 == 0 {
                do {
                    _ = try db.loadPreview(fileID: badRec.id, query: "pooltest", allTerms: true)
                    lock.lock(); unexpectedErrors.append("expected throw at \(idx)"); lock.unlock()
                } catch {
                    lock.lock(); errCount += 1; lock.unlock()
                }
            } else {
                do {
                    let preview = try db.loadPreview(fileID: okRec.id, query: "oktoken", allTerms: true)
                    guard let preview, preview.hits.count == 1 else {
                        lock.lock(); unexpectedErrors.append("unexpected ok preview at \(idx)"); lock.unlock()
                        return
                    }
                    if idx % 4 == 1 {
                        var opts = SearchOptions()
                        opts.query = "oktoken"
                        let page = try db.searchSummaries(opts)
                        guard page.results.map(\.id) == [okRec.id] else {
                            lock.lock(); unexpectedErrors.append("unexpected searchSummaries at \(idx)"); lock.unlock()
                            return
                        }
                    } else {
                        let cov = try db.allCoverages()
                        guard cov.global.body == 2 else {
                            lock.lock(); unexpectedErrors.append("unexpected coverages at \(idx)"); lock.unlock()
                            return
                        }
                    }
                    lock.lock(); okCount += 1; lock.unlock()
                } catch {
                    lock.lock(); unexpectedErrors.append("unexpected error at \(idx): \(error)"); lock.unlock()
                }
            }
        }
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertTrue(unexpectedErrors.isEmpty, "Unexpected errors: \(unexpectedErrors)")
        XCTAssertEqual(errCount, 12)
        XCTAssertEqual(okCount, 12)
        XCTAssertLessThan(elapsed, 2.0)
        XCTAssertEqual(try db.integrity(), "ok")
    }
}

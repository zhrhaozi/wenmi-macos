import XCTest
@testable import WenmiCore

final class SearchSortTests: XCTestCase {
    var temp: URL!
    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-sort-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {try? FileManager.default.removeItem(at: temp)}
    private func fixture() throws -> Database {
        let db = try Database(url: temp.appendingPathComponent("data/index.sqlite"))
        let root = temp.appendingPathComponent("documents")
        try db.addRoot(root.path)
        let id = try XCTUnwrap(db.roots().first?.id)
        let rows: [(String, Int, Double)] = [
            ("z/name2.txt",20,400), ("a/name10.md",3,100),
            ("b/Alpha.txt",120,300), ("a/Alpha.txt",2,200),
            ("b/emoji😀.md",11,300), ("z/报告.txt",8,500)
        ]
        for (index, row) in rows.enumerated() {
            let path = root.appendingPathComponent(row.0)
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try String(repeating: "x", count: row.1).write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: row.2)], ofItemAtPath: path.path)
            try db.discover(rootID: id, path: path.path, stamp: FileStamp.read(path.path))
            let record = try XCTUnwrap(db.record(path: path.path))
            try db.commit(record, document: ParsedDocument(segments: [Segment("正文", "品质管理部 " + (index < 4 ? "排序核心" : "附加"))], parser: "fixture"))
        }
        return db
    }
    func testNameSortUsesBasenameAndNaturalNumericOrderAcrossDirectories() throws {
        let db = try fixture()
        var options = SearchOptions(); options.query = "排序核心"
        options.sort = SearchSort(column: .name, ascending: true)
        let ascending = try db.search(options).results.map {($0.file.path as NSString).lastPathComponent}
        XCTAssertEqual(ascending, ["Alpha.txt", "Alpha.txt", "name2.txt", "name10.md"])
        options.sort.ascending = false
        XCTAssertEqual(try db.search(options).results.map(\.file.name), ["name10.md", "name2.txt", "Alpha.txt", "Alpha.txt"])
    }
    func testAllFiveSortsAreGlobalStableAndPaginateWithoutDuplicates() throws {
        let db = try fixture()
        for key in SearchSortColumn.allCases {
            for ascending in [true, false] {
                var options = SearchOptions(); options.query = "品质管理部"
                options.sort = SearchSort(column: key, ascending: ascending)
                let all = try db.search(options).results.map(\.file)
                XCTAssertEqual(all.count, 6)
                for pair in zip(all, all.dropFirst()) {
                    let comparison: ComparisonResult
                    switch key {
                    case .name: comparison = pair.0.name.localizedStandardCompare(pair.1.name)
                    case .directory: comparison = (pair.0.path as NSString).deletingLastPathComponent.localizedStandardCompare((pair.1.path as NSString).deletingLastPathComponent)
                    case .type: comparison = pair.0.ext.localizedStandardCompare(pair.1.ext)
                    case .size: comparison = pair.0.size == pair.1.size ? .orderedSame : pair.0.size < pair.1.size ? .orderedAscending : .orderedDescending
                    case .modified: comparison = pair.0.modified == pair.1.modified ? .orderedSame : pair.0.modified < pair.1.modified ? .orderedAscending : .orderedDescending
                    }
                    XCTAssertNotEqual(comparison, ascending ? .orderedDescending : .orderedAscending, "\(key) \(ascending)")
                }
                options.limit = 2
                var ids: [Int64] = [], pages = 0
                while true {
                    let page = try db.search(options); ids += page.results.map(\.id); pages += 1
                    if !page.hasMore {break}
                    XCTAssertGreaterThan(page.nextOffset, options.offset)
                    options.offset = page.nextOffset
                    if pages > 4 {XCTFail("pagination did not finish");break}
                }
                XCTAssertEqual(ids, all.map(\.id))
                XCTAssertEqual(Set(ids).count, 6)
            }
        }
    }
    func testSortedPagesKeepFiltersExclusionsAndNumericSizes() throws {
        let db = try fixture()
        var options = SearchOptions(); options.sort = SearchSort(column: .size, ascending: true)
        XCTAssertEqual(try db.search(options).results.map(\.file.size), [2,3,8,11,20,120])
        let first = try XCTUnwrap(db.search(options).results.first)
        try db.setExcluded(first.id, true)
        options.query = "品质管理部"; options.category = "Markdown / 文本"; options.filename = "Alpha"; options.limit = 1
        options.rootID = first.file.rootID
        XCTAssertEqual(try db.search(options).results.map(\.file.size), [120])
        options.onlyExcluded = true
        XCTAssertEqual(try db.search(options).results.map(\.id), [first.id])
        options.onlyExcluded = false; options.filename = ""; options.onlyIssues = true
        let record = try XCTUnwrap(db.record(path: temp.appendingPathComponent("documents/z/name2.txt").path))
        try db.setStatus(record.id, "partial", "test")
        XCTAssertEqual(try db.search(options).results.map(\.id), [record.id])
    }
    func testTypeAndNormalizedFilenameFilterBeforeCandidateScanBudget() throws {
        let db = try Database(url: temp.appendingPathComponent("bulk/index.sqlite"))
        try db.addRoot(temp.path)
        let rootID = try XCTUnwrap(db.roots().first?.id)
        let stamp = FileStamp(size:1,modified:1_000_000_000,changed:1,device:1,inode:1,dataless:false,directory:false)
        for n in 0..<2001 {
            try db.discover(rootID:rootID,path:temp.appendingPathComponent("small\(n).txt").path,stamp:stamp)
        }
        var large = stamp; large.size = 100000
        let path = temp.appendingPathComponent("ＲéSUMÉ 报告.pdf").path
        try db.discover(rootID:rootID,path:path,stamp:large)
        var options = SearchOptions(); options.sort = SearchSort(column:.size,ascending:true)
        options.category = "PDF"
        let pdf = try db.search(options)
        XCTAssertEqual(pdf.results.map(\.file.path),[path]); XCTAssertFalse(pdf.hasMore)
        options.category = "全部类型"; options.filename = "résumé"
        let named = try db.search(options)
        XCTAssertEqual(named.results.map(\.file.path),[path]); XCTAssertFalse(named.hasMore)
        options.category = "PDF"; options.filename = ".xlsx"
        let empty = try db.search(options)
        XCTAssertTrue(empty.results.isEmpty); XCTAssertFalse(empty.hasMore)
    }
}

import XCTest
@testable import WenmiCore

final class CoreTests:XCTestCase {
    func testUnicodeSubstringAndOffsets() throws {
        let segments=[Segment("正文","ＡＢＣ １２３ 中国移动 Cafe\u{301} 👩🏽‍💻 aaa")]
        let terms=MatchEngine.terms("bc 23 国移 CAFÉ 👩🏽‍💻 aa")
        let hits=try XCTUnwrap(MatchEngine.match(segments,terms:terms,all:true))
        XCTAssertEqual(hits.count,7) // aa overlaps twice.
        let raw=segments[0].text as NSString
        XCTAssertTrue(hits.contains {raw.substring(with:$0.range)=="ＢＣ"})
        XCTAssertTrue(hits.contains {raw.substring(with:$0.range)=="Cafe\u{301}"})
        XCTAssertTrue(hits.contains {raw.substring(with:$0.range)=="👩🏽‍💻"})
    }
    func testBoundariesAndFileWideAllTerms() {
        let cells=[Segment("A1","中国"),Segment("B1","移动"),Segment("C1","hello-world")]
        XCTAssertNil(MatchEngine.match(cells,terms:MatchEngine.terms("国移"),all:true))
        XCTAssertNotNil(MatchEngine.match(cells,terms:MatchEngine.terms("中国 移动 orld"),all:true))
        XCTAssertNil(MatchEngine.match(cells,terms:MatchEngine.terms("helloworld"),all:true))
        XCTAssertEqual(MatchEngine.terms("\"中国 移动\" abc"),["中国 移动","abc"])
    }
    func testAtomicReplaceDeleteAndCompressedFTS() throws {
        let tmp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:tmp,withIntermediateDirectories:true);defer {try? FileManager.default.removeItem(at:tmp)}
        let source=tmp.appendingPathComponent("文档.txt");try "first".write(to:source,atomically:true,encoding:.utf8)
        let db=try Database(url:tmp.appendingPathComponent("db/index.sqlite"));try db.addRoot(tmp.path)
        let root=try XCTUnwrap(db.roots().first)
        try db.discover(rootID:root.id,path:source.path,stamp:FileStamp.read(source.path))
        let f=try XCTUnwrap(db.queued());try db.commit(f,document:ParsedDocument(segments:[Segment("A1","中国"),Segment("B1","移动"),Segment("C1","abC12345")],parser:"test"))
        var q=SearchOptions();q.query="中国 移动 C123"
        XCTAssertEqual(try db.search(q).results.count,1)
        q.query="国移";XCTAssertEqual(try db.search(q).results.count,0)
        q.query="2";XCTAssertEqual(try db.search(q).results.count,1)
        try "replacement".write(to:source,atomically:true,encoding:.utf8)
        try db.discover(rootID:root.id,path:source.path,stamp:FileStamp.read(source.path))
        XCTAssertTrue(try XCTUnwrap(db.record(f.id)).stale)
        q.query="中国";XCTAssertEqual(try db.search(q).results.count,1)
        let new=try XCTUnwrap(db.queued());try db.commit(new,document:ParsedDocument(segments:[Segment("正文","新的版本")],parser:"test"))
        XCTAssertEqual(try db.search(q).results.count,0)
        q.query="版本";XCTAssertEqual(try db.search(q).results.count,1)
        XCTAssertThrowsError(try db.commit(f,document:ParsedDocument(segments:[Segment("正文","错误旧版本")],parser:"test")))
        XCTAssertEqual(try db.search(q).results.count,1)
        try db.removeFile(f.id);XCTAssertEqual(try db.search(q).results.count,0);XCTAssertEqual(try db.integrity(),"ok")
    }
    func testCSVQuotedCellsAndMalformedInput() throws {
        let parsed=try DocumentParser.delimited("名称,备注\r\n甲,\"中国,移动\n项目\"\r\n",separator:",")
        XCTAssertTrue(parsed.segments.contains {$0.location=="B2" && $0.text=="中国,移动\n项目"})
        XCTAssertThrowsError(try DocumentParser.delimited("a,\"open",separator:","))
    }
    func testXMLRejectsExternalEntityAndPreservesMixedText() throws {
        XCTAssertThrowsError(try XMLTree.parse(Data("<!DOCTYPE x [<!ENTITY a SYSTEM 'file:///etc/passwd'>]><x>&a;</x>".utf8)))
        let node=try XMLTree.parse(Data("<p>中国<span>移动</span>服务</p>".utf8));XCTAssertEqual(node.text,"中国移动服务")
    }
    func testSearchCancellation() throws {
        let tmp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer {try? FileManager.default.removeItem(at:tmp)}
        let db=try Database(url:tmp.appendingPathComponent("index.sqlite")),cancel=Cancellation();cancel.cancel()
        XCTAssertTrue(try db.search(SearchOptions(),cancel:cancel).cancelled)
    }
    func testCapacityFailureRollsBackOldSearchableVersion() throws {
        let tmp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);try FileManager.default.createDirectory(at:tmp,withIntermediateDirectories:true);defer {try? FileManager.default.removeItem(at:tmp)}
        let source=tmp.appendingPathComponent("原文.txt");try "baseline".write(to:source,atomically:true,encoding:.utf8)
        let db=try Database(url:tmp.appendingPathComponent("index.sqlite"));try db.addRoot(tmp.path);let root=try XCTUnwrap(db.roots().first)
        try db.discover(rootID:root.id,path:source.path,stamp:FileStamp.read(source.path));let f=try XCTUnwrap(db.queued());try db.commit(f,document:ParsedDocument(segments:[Segment("正文","保留的基线")],parser:"test"))
        try db.constrainCapacityForTest()
        let large=(0..<12000).map {_ in UUID().uuidString}.joined()
        XCTAssertThrowsError(try db.commit(f,document:ParsedDocument(segments:[Segment("正文",large)],parser:"test")))
        var q=SearchOptions();q.query="保留的基线";XCTAssertEqual(try db.search(q).results.count,1);XCTAssertEqual(try db.integrity(),"ok")
    }
    func testFrequentQueryHasBoundedNavigation() throws {
        let hits=try XCTUnwrap(MatchEngine.match([Segment("正文",String(repeating:"a",count:12000)),Segment("尾段","required")],terms:["a","required"],all:true))
        XCTAssertEqual(hits.count,MatchEngine.displayHitLimit)
    }
    func testSnippetNeverCutsEmojiIntoInvalidJSON() throws {
        let file=FileRecord(id:1,rootID:1,path:"test.txt",ext:"txt",stamp:"a",indexedStamp:"a",status:"ready",warning:"",size:100,modified:0,indexedAt:0)
        let text="星河"+String(repeating:"x",count:84)+"👩🏽‍💻suffix"
        let result=SearchResult(file:file,segments:[Segment("文件名","test.txt"),Segment("正文",text)],hits:[MatchHit(segment:1,range:NSRange(location:0,length:2))])
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject:["snippet":result.snippet]))
        XCTAssertTrue(result.snippet.contains("👩🏽‍💻"))
    }
}

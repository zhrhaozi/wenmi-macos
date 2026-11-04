import XCTest
@testable import WenmiCore

final class PreviewRegressionTests:XCTestCase {
    private func result(_ text:String,extra:Bool=false)->SearchResult {
        let file=FileRecord(id:1,rootID:1,path:"same.txt",ext:"txt",stamp:"unchanged",indexedStamp:"unchanged",status:"ready",warning:"",size:1,modified:0,indexedAt:0)
        return SearchResult(file:file,segments:[Segment("文件名","same.txt"),Segment("正文",text)]+(extra ? [Segment("尾段","末尾")] : []),hits:[])
    }
    func testSwitchFromLongLastPageToShortDocumentUsesNewSnapshot() throws {
        let long=PreviewSnapshot(result(String(repeating:"长",count:100000),extra:true))
        let short=PreviewSnapshot(result("品质管理部"))
        XCTAssertEqual(long.pages.count,4)
        let page=try XCTUnwrap(short.page(at:long.pages.count-1))
        let texts=try page.spans.map {span in
            let source=short.result.segments[span.segment].text as NSString
            let range=try XCTUnwrap(span.composedRange(in:source))
            XCTAssertTrue(PreviewRange.isValid(range,length:source.length))
            return source.substring(with:range)
        }
        XCTAssertEqual(texts,["same.txt","品质管理部"])
        XCTAssertEqual(short.page(at:-1)?.spans.count,2)
    }
    func testSameFileAndStampReparseGetsFreshPaginationIdentity() {
        let first=result(String(repeating:"甲",count:100000)),next=result("乙")
        XCTAssertEqual(first.file.indexedStamp,next.file.indexedStamp)
        XCTAssertNotEqual(first.revision,next.revision)
        XCTAssertEqual(PreviewSnapshot(first).pages.count,4)
        XCTAssertEqual(PreviewSnapshot(next).pages.count,1)
    }
    func testStaleAndInvalidRangesCannotEscapeStringBounds() {
        let text="短文" as NSString
        XCTAssertEqual(PreviewSpan(segment:1,range:NSRange(location:0,length:32000)).composedRange(in:text),NSRange(location:0,length:2))
        for range in [NSRange(location:32000,length:32000),NSRange(location:NSNotFound,length:1),NSRange(location:-1,length:1),NSRange(location:0,length:-1)] {
            XCTAssertNil(PreviewSpan(segment:1,range:range).composedRange(in:text))
        }
        XCTAssertEqual(PreviewSpan(segment:1,range:NSRange(location:0,length:Int.max)).composedRange(in:text,including:NSRange(location:1,length:Int.max)),NSRange(location:0,length:2))
        XCTAssertEqual(PreviewSpan(segment:1,range:NSRange(location:0,length:0)).composedRange(in:""),NSRange(location:0,length:0))
    }
    func testGraphemePageBoundaryAndCrossPageHighlightAreSafe() throws {
        let source=(String(repeating:"x",count:31999)+"👩🏽‍💻e\u{301}品质管理部尾") as NSString
        let emoji=source.range(of:"👩🏽‍💻")
        let span=PreviewSpan(segment:0,range:NSRange(location:0,length:32000))
        let slice=try XCTUnwrap(span.composedRange(in:source,including:emoji))
        XCTAssertTrue(PreviewRange.isValid(slice,length:source.length))
        XCTAssertTrue(source.substring(with:slice).hasSuffix("👩🏽‍💻"))
        let boundary=PreviewSpan(segment:0,range:NSRange(location:32000,length:source.length-32000))
        let rest=try XCTUnwrap(boundary.composedRange(in:source))
        XCTAssertTrue(source.substring(with:rest).hasPrefix("👩🏽‍💻"))
        XCTAssertFalse(PreviewRange.isValid(NSRange(location:source.length,length:1),length:source.length))
    }
}

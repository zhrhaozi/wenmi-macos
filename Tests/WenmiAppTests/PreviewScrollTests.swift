import XCTest
import AppKit
@testable import WenmiApp
@testable import WenmiCore

final class PreviewScrollTests:XCTestCase {
    private func result(_ text:String,id:Int64=1,indexedAt:Double=0,hits:[MatchHit]?=nil)->SearchResult {
        let file=FileRecord(id:id,rootID:1,path:"/fixture/reading.txt",ext:"txt",stamp:"same",indexedStamp:"same",status:"ready",warning:"",size:Int64(text.utf8.count),modified:0,indexedAt:indexedAt)
        return SearchResult(file:file,segments:[Segment("正文",text)],hits:hits ?? [MatchHit(segment:0,range:NSRange(location:0,length:2))])
    }
    private var longText:String {"排班\n"+(0..<400).map{"第 \($0) 行：正文阅读位置应当保持，不受后台索引刷新影响。\n"}.joined()}
    @MainActor private func scrollView()->NSScrollView {
        _ = NSApplication.shared
        let scroll=TextPreview.makeScrollView()
        scroll.frame=NSRect(x:0,y:0,width:460,height:300)
        scroll.documentView?.frame=NSRect(x:0,y:0,width:440,height:300)
        scroll.tile()
        return scroll
    }
    @MainActor private func scrollDown(_ scroll:NSScrollView)->CGFloat {
        let text=scroll.documentView as! NSTextView
        text.layoutManager?.ensureLayout(for:text.textContainer!)
        text.sizeToFit()
        scroll.contentView.scroll(to:NSPoint(x:0,y:900))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY,500)
        return scroll.contentView.bounds.minY
    }
    @MainActor func testRepeatedFreshSearchSnapshotsKeepManualScrollAndSelection() async {
        let scroll=scrollView(),coordinator=TextPreview.Coordinator(),navigation=PreviewNavigation()
        let first=result(longText)
        coordinator.update(scroll,snapshot:PreviewSnapshot(first),hitIndex:0,pageIndex:0,navigation:navigation)
        let y=scrollDown(scroll),text=scroll.documentView as! NSTextView
        let selection=NSRange(location:200,length:3);text.setSelectedRange(selection)
        for iteration in 1...20 {
            let refreshed=result(longText,indexedAt:Double(iteration))
            XCTAssertNotEqual(first.revision,refreshed.revision)
            coordinator.update(scroll,snapshot:PreviewSnapshot(refreshed),hitIndex:0,pageIndex:0,navigation:navigation)
            XCTAssertEqual(scroll.contentView.bounds.minY,y,accuracy:0.5)
            XCTAssertEqual(text.selectedRange(),selection)
        }
    }
    @MainActor func testClickingCurrentHitAgainStillNavigatesAfterManualScroll() async {
        let scroll=scrollView(),coordinator=TextPreview.Coordinator(),snapshot=PreviewSnapshot(result(longText))
        coordinator.update(scroll,snapshot:snapshot,hitIndex:0,pageIndex:0,navigation:PreviewNavigation())
        _=scrollDown(scroll)
        coordinator.update(scroll,snapshot:snapshot,hitIndex:0,pageIndex:0,navigation:PreviewNavigation())
        XCTAssertLessThan(scroll.contentView.bounds.minY,200)
        XCTAssertEqual((scroll.documentView as! NSTextView).selectedText(),"排班")
    }
    @MainActor func testPassiveReparseUpdatesTextWithoutJumpingToHit() async {
        let scroll=scrollView(),coordinator=TextPreview.Coordinator(),navigation=PreviewNavigation()
        coordinator.update(scroll,snapshot:PreviewSnapshot(result(longText)),hitIndex:0,pageIndex:0,navigation:navigation)
        let y=scrollDown(scroll)
        coordinator.update(scroll,snapshot:PreviewSnapshot(result(longText+"新的末尾内容")),hitIndex:0,pageIndex:0,navigation:navigation)
        XCTAssertTrue((scroll.documentView as! NSTextView).string.contains("新的末尾内容"))
        XCTAssertEqual(scroll.contentView.bounds.minY,y,accuracy:0.5)
        coordinator.update(scroll,snapshot:PreviewSnapshot(result("很短的新正文",hits:[])),hitIndex:0,pageIndex:0,navigation:navigation)
        let text=scroll.documentView as! NSTextView
        XCTAssertTrue(text.string.contains("很短的新正文"))
        XCTAssertTrue(PreviewRange.isValid(text.selectedRange(),length:text.string.utf16.count))
        XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.minY,0)
    }
    @MainActor func testInitialRenderHasStableDocumentHeightBeforeManualScrolling() async {
        let scroll=scrollView(),coordinator=TextPreview.Coordinator(),navigation=PreviewNavigation()
        coordinator.update(scroll,snapshot:PreviewSnapshot(result(longText)),hitIndex:0,pageIndex:0,navigation:navigation)
        let text=scroll.documentView as! NSTextView,initialHeight=text.frame.height
        text.layoutManager?.ensureLayout(for:text.textContainer!)
        text.sizeToFit()
        XCTAssertEqual(text.frame.height,initialHeight,accuracy:0.5)
        scroll.contentView.scroll(to:NSPoint(x:0,y:initialHeight*0.65))
        scroll.reflectScrolledClipView(scroll.contentView)
        let y=scroll.contentView.bounds.minY
        coordinator.update(scroll,snapshot:PreviewSnapshot(result(longText+"末尾新增正文")),hitIndex:0,pageIndex:0,navigation:navigation)
        XCTAssertEqual(scroll.contentView.bounds.minY,y,accuracy:0.5)
    }
    @MainActor func testExplicitPageNavigationStartsAtTopAndRefreshKeepsItsScroll() async {
        let scroll=scrollView(),coordinator=TextPreview.Coordinator(),snapshot=PreviewSnapshot(result(String(repeating:longText,count:4)))
        XCTAssertGreaterThan(snapshot.pages.count,1)
        coordinator.update(scroll,snapshot:snapshot,hitIndex:0,pageIndex:0,navigation:PreviewNavigation())
        _=scrollDown(scroll)
        let navigation=PreviewNavigation(target:.beginning)
        coordinator.update(scroll,snapshot:snapshot,hitIndex:0,pageIndex:1,navigation:navigation)
        XCTAssertEqual(scroll.contentView.bounds.minY,0,accuracy:0.5)
        let y=scrollDown(scroll)
        let refreshed=PreviewSnapshot(result(String(repeating:longText,count:4)))
        coordinator.update(scroll,snapshot:refreshed,hitIndex:0,pageIndex:1,navigation:navigation)
        XCTAssertEqual(scroll.contentView.bounds.minY,y,accuracy:0.5)
    }
    @MainActor func testModelRefreshPreservesManualPageButHitAndFileChangesNavigate() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-scroll-model-\(UUID())")
        let model=AppModel(dataURL:directory,startIndexing:false)
        defer {model.stop();try? FileManager.default.removeItem(at:directory)}
        let body=String(repeating:longText,count:4)
        model.results=[result(body)];model.selected=1;model.updatePreview()
        model.showPreviewPage(1)
        let request=model.previewNavigation
        model.results=[result(body,indexedAt:99)];model.updatePreview()
        XCTAssertEqual(model.previewPage,1)
        XCTAssertEqual(model.previewNavigation,request)
        model.selectHit(0)
        XCTAssertEqual(model.previewPage,0)
        XCTAssertNotEqual(model.previewNavigation,request)
        model.showPreviewPage(1)
        model.results=[result("其他文档",id:2)];model.selected=2;model.updatePreview()
        XCTAssertEqual(model.previewPage,0)
        XCTAssertEqual(model.selectedPreview?.result.id,2)
    }
    @MainActor func testShortenedContentRebuildsPaginationWithoutAutomaticHitNavigation() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-scroll-model-\(UUID())")
        let model=AppModel(dataURL:directory,startIndexing:false)
        defer {model.stop();try? FileManager.default.removeItem(at:directory)}
        model.results=[result(String(repeating:longText,count:4))];model.selected=1;model.updatePreview()
        model.showPreviewPage(2)
        let request=model.previewNavigation,revision=model.selectedPreview?.result.revision
        model.results=[result("短内容",hits:[])];model.updatePreview()
        XCTAssertNotEqual(model.selectedPreview?.result.revision,revision)
        XCTAssertEqual(model.previewPages.count,1)
        XCTAssertEqual(model.previewPage,0)
        XCTAssertEqual(model.previewNavigation,request)
    }
}

private extension NSTextView {
    func selectedText()->String {(string as NSString).substring(with:selectedRange())}
}

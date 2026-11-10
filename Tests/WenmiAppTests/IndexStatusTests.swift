import XCTest
import WenmiCore
@testable import WenmiApp

final class IndexStatusTests:XCTestCase {
    private func coverage(_ states:[String:Int],unknown:Int=0)->Coverage {
        var c=Coverage();c.states=states;c.unknown=unknown;return c
    }
    private func status(_ p:IndexProgress,_ c:Coverage,roots:Int=2,attention:Bool=false)->IndexStatusPresentation {
        IndexStatusPresentation(progress:p,coverage:c,rootCount:roots,rootsNeedAttention:attention)
    }
    func testCompletedFileQueueDoesNotHidePausedPendingScan() {
        var p=IndexProgress();p.paused=true;p.scanPending=true;p.refreshMessage="已安排刷新全部文件夹"
        let s=status(p,coverage(["ready":12445,"partial":889,"error":32,"limited":289]))
        XCTAssertEqual(s.queueStatus,"待核对");XCTAssertNil(s.fraction);XCTAssertFalse(s.indeterminate)
        XCTAssertTrue(s.queueDetail.contains("已发现文件已处理完"));XCTAssertTrue(s.queueDetail.contains("待核对"))
        XCTAssertEqual(s.toggleTitle,"恢复自动更新");XCTAssertEqual(s.refreshTitle,"安排刷新")
        XCTAssertTrue(s.refreshFeedback.contains("恢复后执行"));XCTAssertTrue(s.footer.contains("自动更新已暂停"))
    }
    func testPendingFileTasksCanContinueAndShowTheirOwnProgress() {
        var p=IndexProgress();p.paused=true
        let s=status(p,coverage(["ready":8,"queued":1,"parsing":1]))
        XCTAssertEqual(s.toggleTitle,"继续索引");XCTAssertEqual(s.fraction,0.8);XCTAssertTrue(s.footer.contains("待处理 2"))
        p.paused=false
        XCTAssertEqual(status(p,coverage(["ready":8,"queued":2])).toggleTitle,"暂停索引")
    }
    func testDirectoryScanUsesIndeterminateProgressInsteadOfOneHundredPercent() {
        var p=IndexProgress();p.scanning=true;p.working=true
        for c in [coverage([:]),coverage(["ready":30])] {
            let s=status(p,c);XCTAssertNil(s.fraction);XCTAssertTrue(s.indeterminate);XCTAssertEqual(s.queueStatus,"核对中")
        }
    }
    func testIdleQueueAndAutomaticUpdatesAreSeparate() {
        var p=IndexProgress();let c=coverage(["ready":8,"partial":1,"error":1])
        let active=status(p,c);XCTAssertEqual(active.queueStatus,"已处理完");XCTAssertNil(active.fraction)
        XCTAssertEqual(active.toggleTitle,"暂停自动更新");XCTAssertTrue(active.footer.contains("自动更新已开启"))
        p.paused=true
        let paused=status(p,c);XCTAssertEqual(paused.queueStatus,"已处理完");XCTAssertEqual(paused.toggleTitle,"恢复自动更新")
    }
    func testPausingTakesPrecedenceOverScanAndPercentage() {
        var p=IndexProgress();p.paused=true;p.pausing=true;p.scanning=true
        let s=status(p,coverage(["ready":8,"queued":2]));XCTAssertEqual(s.toggleTitle,"正在暂停…");XCTAssertEqual(s.queueStatus,"正在暂停");XCTAssertNil(s.fraction)
    }
    func testEmptyAndUnavailableLibrariesDoNotClaimCompletion() {
        let p=IndexProgress(),c=coverage([:])
        XCTAssertEqual(status(p,c,roots:0).queueStatus,"未添加目录")
        XCTAssertEqual(status(p,c).queueStatus,"暂无文件")
        XCTAssertEqual(status(p,coverage(["ready":20]),attention:true).queueStatus,"需关注")
        XCTAssertTrue(status(p,coverage(["queued":2]),attention:true).footer.contains("等待目录恢复"))
    }
    func testMaintenanceUnknownCoverageAndWorkingDoNotClaimCompletion() {
        var p=IndexProgress();p.paused=true;p.maintenancePending=true
        let c=coverage(["ready":20])
        XCTAssertEqual(status(p,c).queueStatus,"待整理");XCTAssertEqual(status(p,c).toggleTitle,"继续索引")
        p.maintenancePending=false
        XCTAssertEqual(status(p,coverage(["ready":20],unknown:5)).queueStatus,"待核验")
        p.paused=false;p.working=true
        XCTAssertEqual(status(p,c).queueStatus,"整理中")
    }
    func testErrorAndThermalWaitRemainVisible() {
        var p=IndexProgress();p.error="可用磁盘不足";p.paused=true;p.scanPending=true
        XCTAssertEqual(status(p,coverage(["ready":20])).queueStatus,"需关注")
        p.error="";p.paused=false;p.phase="设备温度较高，等待降温"
        XCTAssertEqual(status(p,coverage(["queued":2])).queueStatus,"等待降温")
    }
}

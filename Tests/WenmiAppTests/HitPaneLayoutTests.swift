import XCTest
@testable import WenmiApp

final class HitPaneLayoutTests: XCTestCase {
    func testDragMovesBothWaysAndKeepsEachPaneReadable() {
        let layout = HitPaneLayout(totalHeight: 600)
        XCTAssertEqual(layout.height(for: 160), 160)
        XCTAssertEqual(layout.height(for: 160, translation: -100), 260)
        XCTAssertEqual(layout.height(for: 260, translation: 60), 200)
        XCTAssertEqual(layout.height(for: 160, translation: 900), 80)
        XCTAssertEqual(600 - HitPaneLayout.dividerHeight - layout.height(for: 160, translation: -900), 128)
    }

    func testDragStartsFromVisibleHeightWhenWindowConstrainsSavedPreference() {
        let layout = HitPaneLayout(totalHeight: 360)
        XCTAssertEqual(layout.height(for: 400), 220)
        XCTAssertEqual(layout.height(for: 400, translation: 15), 205)
        XCTAssertEqual(HitPaneLayout(totalHeight: 680).height(for: 400), 400)
    }

    func testTinyWindowAndInvalidPreferenceProduceUsableBounds() {
        let layout = HitPaneLayout(totalHeight: 104)
        let height = layout.height(for: 400, translation: -900)
        XCTAssertGreaterThan(height, 0)
        XCTAssertGreaterThan(104 - HitPaneLayout.dividerHeight - height, 0)
        XCTAssertEqual(HitPaneLayout(totalHeight: 0).height(for: 160), 0)
        XCTAssertEqual(HitPaneLayout(totalHeight: 600).height(for: .nan), 160)
    }
}

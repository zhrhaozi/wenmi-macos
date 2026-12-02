import AppKit
import SwiftUI

struct HitPaneLayout {
    static let defaultHeight: CGFloat = 160
    static let dividerHeight: CGFloat = 12
    private let range: ClosedRange<CGFloat>

    init(totalHeight: CGFloat) {
        let available = max(0, totalHeight - Self.dividerHeight)
        let minimumHits: CGFloat = 80
        let minimumPreview: CGFloat = 128
        // If the window is unusually short, share the remaining room between both panes.
        let previewReserve = min(minimumPreview, available * minimumPreview / (minimumPreview + minimumHits))
        let maximum = available - previewReserve
        range = min(minimumHits, maximum)...maximum
    }

    func height(for preferred: CGFloat, translation: CGFloat = 0) -> CGFloat {
        let visible = clamp(preferred.isFinite ? preferred : Self.defaultHeight)
        // Start from the visible divider, even if a smaller window constrained the saved height.
        return clamp(visible - translation)
    }

    private func clamp(_ height: CGFloat) -> CGFloat {
        min(max(height, range.lowerBound), range.upperBound)
    }
}

struct PreviewPaneSplit<Preview: View, Hits: View>: View {
    let hasHits: Bool
    @ViewBuilder var preview: Preview
    @ViewBuilder var hits: Hits
    @AppStorage("WenmiHitPaneHeight") private var preferredHeight = Double(HitPaneLayout.defaultHeight)
    @GestureState private var dragTranslation: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let layout = HitPaneLayout(totalHeight: geometry.size.height)
            VStack(spacing: 0) {
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
                if hasHits {
                    divider(layout)
                    hits.frame(height: layout.height(for: preferredHeight, translation: dragTranslation))
                }
            }
        }
    }

    private func divider(_ layout: HitPaneLayout) -> some View {
        ZStack {
            Divider()
            Capsule().fill(.secondary).frame(width: 32, height: 3)
        }
        .frame(maxWidth: .infinity)
        .frame(height: HitPaneLayout.dividerHeight)
        .background(VerticalResizeCursor())
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($dragTranslation) { value, translation, _ in
                translation = value.translation.height
            }
            .onEnded { value in
                preferredHeight = layout.height(for: preferredHeight, translation: value.translation.height)
            })
        .help("上下拖动以调整命中片段高度")
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("hitPaneDivider")
        .accessibilityLabel("命中片段高度")
        .accessibilityValue("\(Int(layout.height(for: preferredHeight, translation: dragTranslation).rounded())) 点")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: preferredHeight = layout.height(for: preferredHeight, translation: -24)
            case .decrement: preferredHeight = layout.height(for: preferredHeight, translation: 24)
            @unknown default: break
            }
        }
    }
}

private struct VerticalResizeCursor: NSViewRepresentable {
    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ view: CursorView, context: Context) {}

    final class CursorView: NSView {
        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: .resizeUpDown)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

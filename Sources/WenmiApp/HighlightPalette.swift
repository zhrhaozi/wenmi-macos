import AppKit
import SwiftUI
import WenmiCore

enum HighlightPalette {
    private struct PaletteEntry {
        let base: NSColor
        let lightAlpha: CGFloat
        let darkAlpha: CGFloat
    }

    private static let entries: [PaletteEntry] = [
        PaletteEntry(base: .systemYellow, lightAlpha: 0.34, darkAlpha: 0.38),
        PaletteEntry(base: .systemTeal, lightAlpha: 0.26, darkAlpha: 0.34),
        PaletteEntry(base: .systemGreen, lightAlpha: 0.25, darkAlpha: 0.32),
        PaletteEntry(base: .systemPurple, lightAlpha: 0.24, darkAlpha: 0.34),
        PaletteEntry(base: .systemBlue, lightAlpha: 0.22, darkAlpha: 0.32),
        PaletteEntry(base: .systemPink, lightAlpha: 0.22, darkAlpha: 0.32)
    ]

    static func slot(for termIndex: Int) -> Int {
        ((termIndex % entries.count) + entries.count) % entries.count
    }

    static func baseNSColor(for termIndex: Int) -> NSColor {
        entries[slot(for: termIndex)].base
    }

    static func adaptiveColor(_ base: NSColor, lightAlpha: CGFloat, darkAlpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return base.withAlphaComponent(isDark ? darkAlpha : lightAlpha)
        }
    }

    static func backgroundColor(for termIndex: Int) -> NSColor {
        let entry = entries[slot(for: termIndex)]
        return adaptiveColor(entry.base, lightAlpha: entry.lightAlpha, darkAlpha: entry.darkAlpha)
    }

    static let activeBackgroundColor: NSColor = adaptiveColor(.systemOrange, lightAlpha: 0.62, darkAlpha: 0.80)

    static let activeForegroundColor: NSColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .white : .black
    }

    static func attributes(for termIndex: Int, isActive: Bool) -> [NSAttributedString.Key: Any] {
        if isActive {
            return [
                .backgroundColor: activeBackgroundColor,
                .foregroundColor: activeForegroundColor,
                .underlineStyle: NSUnderlineStyle.thick.rawValue,
                .underlineColor: NSColor.systemOrange
            ]
        }
        return [
            .backgroundColor: backgroundColor(for: termIndex),
            .foregroundColor: NSColor.labelColor
        ]
    }

    static func pillColor(for termIndex: Int) -> Color {
        Color(nsColor: baseNSColor(for: termIndex))
    }

    static func pillBackground(for termIndex: Int) -> Color {
        Color(nsColor: backgroundColor(for: termIndex))
    }

    static func snippetTextColor(for termIndex: Int) -> Color {
        let index = slot(for: termIndex)
        if index == 0 {
            let yellowReadable = NSColor(name: nil) { appearance in
                if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                    return .systemYellow
                }
                return NSColor(calibratedRed: 0.65, green: 0.48, blue: 0.0, alpha: 1.0)
            }
            return Color(nsColor: yellowReadable)
        }
        return Color(nsColor: baseNSColor(for: termIndex))
    }

    static func snippetAttributedString(text: String, range: NSRange, termIndex: Int) -> AttributedString {
        let ns = text as NSString
        guard ns.length > 0 else {
            return AttributedString("")
        }
        guard PreviewRange.isValid(range, length: ns.length) else {
            let fallbackLen = min(ns.length, 85)
            let fallback = ns.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: fallbackLen))
            return AttributedString(ns.substring(with: fallback).replacingOccurrences(of: "\n", with: " "))
        }
        let rawStart = range.location > 25 ? range.location - 25 : 0
        let tail = ns.length - NSMaxRange(range)
        let rawEnd = tail > 60 ? NSMaxRange(range) + 60 : ns.length
        let windowLen = rawEnd - rawStart
        let window = windowLen > 0
            ? ns.rangeOfComposedCharacterSequences(for: NSRange(location: rawStart, length: windowLen))
            : NSRange(location: rawStart, length: 0)
        guard range.location >= window.location,
              NSMaxRange(range) <= NSMaxRange(window) else {
            return AttributedString(ns.substring(with: window).replacingOccurrences(of: "\n", with: " "))
        }

        let prefixRange = NSRange(location: window.location, length: range.location - window.location)
        let suffixRange = NSRange(location: NSMaxRange(range), length: NSMaxRange(window) - NSMaxRange(range))

        var result = AttributedString(ns.substring(with: prefixRange).replacingOccurrences(of: "\n", with: " "))
        var matchAttr = AttributedString(ns.substring(with: range).replacingOccurrences(of: "\n", with: " "))
        matchAttr.font = .system(size: 11, weight: .bold)
        matchAttr.foregroundColor = snippetTextColor(for: termIndex)
        result += matchAttr
        result += AttributedString(ns.substring(with: suffixRange).replacingOccurrences(of: "\n", with: " "))
        return result
    }
}

import CoreGraphics
import CoreText
import Foundation

/// Deterministic typography measurement and font-fallback engine backed by Apple Core Text.
enum TypographyService {
    struct FontMetrics: Sendable, Equatable {
        let postScriptName: String
        let familyName: String
        let weight: TextStyle.Weight
        let fontSize: Double
        let ascender: Double
        let descender: Double
        let leading: Double
        let capHeight: Double
        let xHeight: Double

        var naturalLineHeight: Double {
            max(fontSize * 1.15, ascender + descender + leading)
        }
    }

    struct FitEvaluation: Sendable, Equatable {
        let fits: Bool
        let measuredWidth: Double
        let measuredHeight: Double
        let lineCount: Int
        let availableWidth: Double
        let availableHeight: Double
        let missingGlyphCharacters: [String]
        let usedFallbackFont: String?
        let reason: String?
    }

    private static let weightValues: [TextStyle.Weight: CGFloat] = [
        .regular: 0.0,
        .medium: 0.23,
        .semibold: 0.30,
        .bold: 0.40
    ]

    /// Creates a Core Text font matching the requested family, weight, italic flag, and point size.
    static func resolveFont(family: String = "Helvetica Neue",
                            weight: TextStyle.Weight = .regular,
                            italic: Bool = false,
                            size: Double) -> CTFont {
        let clampedSize = max(4.0, min(144.0, size))
        let canonicalFamily = canonicalFamilyName(family)
        let weightValue = weightValues[weight] ?? 0.0
        var traits: [CFString: Any] = [
            kCTFontWeightTrait: weightValue
        ]
        if italic {
            traits[kCTFontSymbolicTrait] = CTFontSymbolicTraits.traitItalic.rawValue
        }
        let attributes: [CFString: Any] = [
            kCTFontFamilyNameAttribute: canonicalFamily,
            kCTFontTraitsAttribute: traits
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, CGFloat(clampedSize), nil)
    }

    static func resolveFont(style: TextStyle, overrideSize: Double? = nil) -> CTFont {
        resolveFont(
            family: style.fontFamily,
            weight: style.weight,
            italic: style.italic,
            size: overrideSize ?? style.fontSize
        )
    }

    static func metrics(for style: TextStyle, overrideSize: Double? = nil) -> FontMetrics {
        let size = overrideSize ?? style.fontSize
        let font = resolveFont(style: style, overrideSize: size)
        return FontMetrics(
            postScriptName: CTFontCopyPostScriptName(font) as String,
            familyName: CTFontCopyFamilyName(font) as String,
            weight: style.weight,
            fontSize: size,
            ascender: Double(CTFontGetAscent(font)),
            descender: Double(CTFontGetDescent(font)),
            leading: Double(CTFontGetLeading(font)),
            capHeight: Double(CTFontGetCapHeight(font)),
            xHeight: Double(CTFontGetXHeight(font))
        )
    }

    static func measureWidth(_ text: String, style: TextStyle, overrideSize: Double? = nil) -> Double {
        guard !text.isEmpty else { return 0 }
        let font = resolveFont(style: style, overrideSize: overrideSize)
        let attr = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ])
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        return max(0, Double(width))
    }

    static func missingGlyphs(in text: String, font: CTFont) -> [String] {
        var missing: [String] = []
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            var utf16 = Array(String(scalar).utf16)
            var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
            let ok = CTFontGetGlyphsForCharacters(font, &utf16, &glyphs, utf16.count)
            if !ok || glyphs.contains(0) {
                missing.append(String(scalar))
            }
        }
        return missing
    }

    static func fallbackFont(for text: String, baseFont: CTFont) -> CTFont? {
        let missing = missingGlyphs(in: text, font: baseFont)
        guard !missing.isEmpty else { return nil }
        let range = CFRange(location: 0, length: (text as NSString).length)
        return CTFontCreateForString(baseFont, text as CFString, range)
    }

    /// Evaluates whether `text` fits cleanly inside `container` using Core Text framesetting.
    static func evaluateFit(_ text: String,
                            in container: LayoutContainer,
                            style: TextStyle,
                            singleLine: Bool = false) -> FitEvaluation {
        let rect = container.cgRect
        let pad = container.padding ?? LayoutPadding(top: 1.5, right: 2.0, bottom: 1.5, left: 2.0)
        let availW = max(1.0, Double(rect.width) - pad.left - pad.right)
        let availH = max(1.0, Double(rect.height) - pad.top - pad.bottom)

        let font = resolveFont(style: style)
        let missing = missingGlyphs(in: text, font: font)
        var activeFont = font
        var fallbackName: String?
        if !missing.isEmpty {
            let candidate = fallbackFont(for: text, baseFont: font)
            if let candidate, missingGlyphs(in: text, font: candidate).isEmpty {
                activeFont = candidate
                fallbackName = CTFontCopyPostScriptName(candidate) as String
            }
        }

        let singleLineW = measureWidth(text, style: style)
        let attr = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): activeFont
        ])
        let framesetter = CTFramesetterCreateWithAttributedString(attr)
        let constraint = CGSize(width: availW, height: .greatestFiniteMagnitude)
        var fitRange = CFRange()
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(), nil, constraint, &fitRange)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: availW, height: max(availH * 4, Double(suggested.height) + 20)), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(), path, nil)
        let lines = CTFrameGetLines(frame) as? [CTLine] ?? []
        let lineCount = max(1, lines.count)

        let measuredH = Double(suggested.height)
        let measuredW = singleLine ? singleLineW : min(availW, Double(suggested.width))

        var fits = true
        var reason: String?
        let unresolvedGlyphs = missingGlyphs(in: text, font: activeFont)
        if !unresolvedGlyphs.isEmpty {
            fits = false
            reason = "Missing glyph(s): \(unresolvedGlyphs.joined(separator: ", "))"
        } else if singleLine && singleLineW > availW + 0.5 {
            fits = false
            reason = String(format: "Single-line width %.1f pt exceeds available width %.1f pt", singleLineW, availW)
        } else if singleLine && lineCount > 1 {
            fits = false
            reason = "Single-line text wrapped onto \(lineCount) lines"
        } else if measuredH > availH + 1.0 {
            fits = false
            reason = String(format: "Text height %.1f pt exceeds available height %.1f pt", measuredH, availH)
        }

        return FitEvaluation(
            fits: fits,
            measuredWidth: measuredW,
            measuredHeight: measuredH,
            lineCount: lineCount,
            availableWidth: availW,
            availableHeight: availH,
            missingGlyphCharacters: unresolvedGlyphs,
            usedFallbackFont: fallbackName,
            reason: reason
        )
    }

    private static func canonicalFamilyName(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "sans", "helv", "hebo", "heit", "hebi", "helvetica", "helvetica neue":
            return "Helvetica Neue"
        case "serif", "tiro", "tibo", "tiit", "tibi", "times", "times new roman":
            return "Times New Roman"
        case "mono", "cour", "cobo", "coit", "cobi", "courier", "courier new":
            return "Courier New"
        default:
            return raw
        }
    }
}

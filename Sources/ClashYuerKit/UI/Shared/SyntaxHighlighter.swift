import AppKit
import Foundation

public enum SyntaxLanguage: Equatable, Sendable {
    case plain
    case yaml
    case javascript
    case ruleSet

    public static func forProvider(
        kind: ProviderKind,
        format: String?,
        isMonospaced: Bool,
        sampleText: String
    ) -> Self {
        guard isMonospaced else { return .plain }
        if kind == .proxy { return .yaml }
        if let fmt = format?.lowercased() {
            if fmt.contains("yaml") { return .yaml }
            if fmt.contains("mrs") { return .plain }
            if fmt.contains("text") { return .ruleSet }
        }
        var idx = sampleText.startIndex
        var inspectedNonEmptyLines = 0
        while idx < sampleText.endIndex && inspectedNonEmptyLines < 16 {
            var lineEnd = idx
            while lineEnd < sampleText.endIndex && sampleText[lineEnd] != "\n" && sampleText[lineEnd] != "\r"
            {
                sampleText.formIndex(after: &lineEnd)
            }
            let trimmed = sampleText[idx..<lineEnd].trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                inspectedNonEmptyLines += 1
                if !trimmed.hasPrefix("#") && trimmed != "---" {
                    if trimmed.hasPrefix("payload:") || trimmed.hasPrefix("proxies:")
                        || trimmed.hasPrefix("rules:")
                    {
                        return .yaml
                    }
                    break
                }
            }
            idx = lineEnd
            while idx < sampleText.endIndex && (sampleText[idx] == "\n" || sampleText[idx] == "\r") {
                sampleText.formIndex(after: &idx)
            }
        }
        return .ruleSet
    }
}

public enum SyntaxTokenKind: UInt8, Equatable, Sendable {
    case comment
    case key
    case overrideModifier
    case keyword
    case boolean
    case number
    case string
    case function
    case policyDirect
    case policyReject
    case policyGroup
    case punctuation
}

public struct SyntaxSpan: Equatable, Sendable {
    public let range: NSRange
    public let kind: SyntaxTokenKind

    public init(range: NSRange, kind: SyntaxTokenKind) {
        self.range = range
        self.kind = kind
    }
}

public enum SyntaxPalette {
    private static func dynamicColor(dark: (CGFloat, CGFloat, CGFloat), light: (CGFloat, CGFloat, CGFloat))
        -> NSColor
    {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1.0)
        }
    }

    public static let plain = NSColor.labelColor
    public static let comment = dynamicColor(dark: (0.50, 0.56, 0.63), light: (0.42, 0.48, 0.54))
    public static let key = dynamicColor(dark: (0.44, 0.75, 1.00), light: (0.04, 0.40, 0.80))
    public static let overrideModifier = dynamicColor(dark: (0.96, 0.56, 0.36), light: (0.78, 0.30, 0.08))
    public static let keyword = dynamicColor(dark: (0.84, 0.56, 0.98), light: (0.61, 0.14, 0.58))
    public static let boolean = dynamicColor(dark: (0.95, 0.52, 0.72), light: (0.68, 0.12, 0.44))
    public static let number = dynamicColor(dark: (0.94, 0.78, 0.42), light: (0.66, 0.39, 0.02))
    public static let string = dynamicColor(dark: (0.53, 0.85, 0.62), light: (0.11, 0.49, 0.24))
    public static let function = dynamicColor(dark: (0.40, 0.84, 0.84), light: (0.05, 0.47, 0.52))
    public static let policyDirect = dynamicColor(dark: (0.32, 0.84, 0.55), light: (0.11, 0.56, 0.29))
    public static let policyReject = dynamicColor(dark: (0.98, 0.45, 0.45), light: (0.82, 0.16, 0.18))
    public static let policyGroup = dynamicColor(dark: (0.44, 0.75, 1.00), light: (0.06, 0.44, 0.86))
    public static let punctuation = dynamicColor(dark: (0.62, 0.66, 0.72), light: (0.45, 0.49, 0.55))

    public static func color(for kind: SyntaxTokenKind) -> NSColor {
        switch kind {
        case .comment: comment
        case .key: key
        case .overrideModifier: overrideModifier
        case .keyword: keyword
        case .boolean: boolean
        case .number: number
        case .string: string
        case .function: function
        case .policyDirect: policyDirect
        case .policyReject: policyReject
        case .policyGroup: policyGroup
        case .punctuation: punctuation
        }
    }
}

/// Lightweight single-pass line/viewport highlighter (`[3.7]`, `[4.5]`, `[5.2]`).
/// Uses `NSLayoutManager` temporary attributes so syntax coloring never mutates `NSTextStorage`
/// or invalidates glyph/line-wrap layout during scrolling.
public enum SyntaxHighlighter {
    /// Covers all bounded 512 KB subscription & provider previews in a single upfront pass.
    static let viewportHighlightThreshold = 589_824

    public static func tokenize(_ text: String, language: SyntaxLanguage) -> [SyntaxSpan] {
        guard language != .plain, !text.isEmpty else { return [] }
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }
        return tokenizeUnits(units, baseOffset: 0, language: language)
    }

    @MainActor
    @discardableResult
    public static func apply(
        to textView: NSTextView,
        language: SyntaxLanguage,
        editedParagraphOnly: NSRange? = nil
    ) -> NSRange {
        guard let storage = textView.textStorage else { return NSRange(location: 0, length: 0) }
        let totalLength = storage.length
        let font = textView.font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let defaultTyping: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: SyntaxPalette.plain,
        ]
        textView.typingAttributes = defaultTyping
        guard totalLength > 0 else { return NSRange(location: 0, length: 0) }

        let fullRange = NSRange(location: 0, length: totalLength)
        guard let layoutManager = textView.layoutManager else {
            return fullRange
        }

        guard language != .plain else {
            layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)
            return fullRange
        }

        let nsString = storage.string as NSString
        let targetRange: NSRange
        let clearWholeDocument: Bool

        if let subRange = editedParagraphOnly,
            subRange.location >= 0,
            NSMaxRange(subRange) <= totalLength
        {
            targetRange = nsString.paragraphRange(for: subRange)
            clearWholeDocument = false
        } else if totalLength > viewportHighlightThreshold {
            targetRange = visibleParagraphRange(
                for: textView,
                nsString: nsString,
                totalLength: totalLength,
                verticalPad: 1600
            )
            clearWholeDocument = false
        } else {
            targetRange = fullRange
            clearWholeDocument = true
        }

        guard targetRange.length > 0 else { return targetRange }
        let slice = nsString.substring(with: targetRange)
        let spans = tokenizeUnits(Array(slice.utf16), baseOffset: targetRange.location, language: language)

        layoutManager.removeTemporaryAttribute(
            .foregroundColor,
            forCharacterRange: clearWholeDocument ? fullRange : targetRange
        )
        for span in spans where NSMaxRange(span.range) <= totalLength {
            layoutManager.addTemporaryAttribute(
                .foregroundColor,
                value: SyntaxPalette.color(for: span.kind),
                forCharacterRange: span.range
            )
        }
        return clearWholeDocument ? fullRange : targetRange
    }

    @MainActor
    static func visibleParagraphRange(
        for textView: NSTextView,
        nsString: NSString,
        totalLength: Int,
        verticalPad: CGFloat = 800
    ) -> NSRange {
        if let scrollView = textView.enclosingScrollView,
            let layoutManager = textView.layoutManager,
            let textContainer = textView.textContainer
        {
            var visibleRect = textView.convert(scrollView.contentView.bounds, from: scrollView.contentView)
            if visibleRect.height > 1 {
                visibleRect = visibleRect.insetBy(dx: 0, dy: -verticalPad)
                visibleRect.origin.y = max(0, visibleRect.origin.y)
                let glyphs = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
                let chars = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                if chars.length > 0, NSMaxRange(chars) <= totalLength {
                    return nsString.paragraphRange(for: chars)
                }
            }
        }
        return nsString.paragraphRange(
            for: NSRange(location: 0, length: min(totalLength, viewportHighlightThreshold)))
    }

    private static func tokenizeUnits(
        _ units: [UInt16],
        baseOffset: Int,
        language: SyntaxLanguage
    ) -> [SyntaxSpan] {
        switch language {
        case .plain: []
        case .yaml: scanYAML(units, baseOffset: baseOffset)
        case .javascript: scanJavaScript(units, baseOffset: baseOffset)
        case .ruleSet: scanRuleSet(units, baseOffset: baseOffset)
        }
    }

    // MARK: - Lightweight Scanners

    private static func isSpace(_ u: UInt16) -> Bool { u == 0x20 || u == 0x09 }
    private static func isNewline(_ u: UInt16) -> Bool { u == 0x0A || u == 0x0D }
    private static func isDigit(_ u: UInt16) -> Bool { u >= 0x30 && u <= 0x39 }
    private static func isIdent(_ u: UInt16) -> Bool {
        (u >= 0x30 && u <= 0x39) || (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A)
            || u == 0x5F || u == 0x24 || u > 0x7F
    }

    private static func scanYAML(_ u: [UInt16], baseOffset: Int) -> [SyntaxSpan] {
        var spans: [SyntaxSpan] = []
        let n = u.count
        var lineStart = 0
        while lineStart < n {
            var lineEnd = lineStart
            while lineEnd < n && !isNewline(u[lineEnd]) { lineEnd += 1 }
            scanYAMLLine(u, start: lineStart, end: lineEnd, base: baseOffset, into: &spans)
            lineStart = lineEnd
            while lineStart < n && isNewline(u[lineStart]) { lineStart += 1 }
        }
        return spans
    }

    private static func scanYAMLLine(
        _ u: [UInt16], start: Int, end: Int, base: Int, into spans: inout [SyntaxSpan]
    ) {
        var i = start
        while i < end && isSpace(u[i]) { i += 1 }
        guard i < end else { return }
        if u[i] == 0x23 {  // '#'
            spans.append(SyntaxSpan(range: NSRange(location: base + i, length: end - i), kind: .comment))
            return
        }

        var isSeqItem = false
        if u[i] == 0x2D && (i + 1 == end || isSpace(u[i + 1])) {  // '-'
            isSeqItem = true
            i += 1
            while i < end && isSpace(u[i]) { i += 1 }
            guard i < end else { return }
        }

        // Mapping key at start of line: only when the FIRST unquoted ':' is followed by space or EOL
        // (avoids misclassifying IPv6 literals like `- 2001:db8::` as keys `[2.12]`).
        if u[i] != 0x7B && u[i] != 0x5B && u[i] != 0x22 && u[i] != 0x27 {
            var k = i
            var firstColon: Int?
            while k < end {
                let ch = u[k]
                if ch == 0x23 && k > i && isSpace(u[k - 1]) { break }
                if ch == 0x3A {
                    firstColon = k
                    break
                }
                k += 1
            }
            if let colon = firstColon, colon > i, colon + 1 == end || isSpace(u[colon + 1]) {
                var keyStart = i
                var keyEnd = colon
                while keyEnd > keyStart && isSpace(u[keyEnd - 1]) { keyEnd -= 1 }
                if u[keyStart] == 0x2B {  // leading '+rules'
                    spans.append(
                        SyntaxSpan(
                            range: NSRange(location: base + keyStart, length: 1), kind: .overrideModifier))
                    keyStart += 1
                }
                var trailingMod: Int?
                // Trailing override modifier ('proxies+' / 'dns!')
                if keyEnd > keyStart && (u[keyEnd - 1] == 0x2B || u[keyEnd - 1] == 0x21) {
                    trailingMod = keyEnd - 1
                    keyEnd -= 1
                }
                if keyEnd > keyStart {
                    spans.append(
                        SyntaxSpan(
                            range: NSRange(location: base + keyStart, length: keyEnd - keyStart), kind: .key))
                }
                if let trailingMod {
                    spans.append(
                        SyntaxSpan(
                            range: NSRange(location: base + trailingMod, length: 1), kind: .overrideModifier))
                }
                i = colon + 1
                isSeqItem = false
            }
        }

        // Clash comma-delimited rule item (`- DOMAIN-SUFFIX,google.com,Policy` / `- MATCH,REJECT`)
        if isSeqItem && u[i] != 0x7B && u[i] != 0x5B && u[i] != 0x22 && u[i] != 0x27 {
            var contentEnd = end
            for p in i..<end where u[p] == 0x23 && p > i && isSpace(u[p - 1]) {
                contentEnd = p
                break
            }
            if (i..<contentEnd).contains(where: { u[$0] == 0x2C }) {
                scanClashRuleSegments(u, start: i, end: contentEnd, base: base, into: &spans)
                if contentEnd < end {
                    spans.append(
                        SyntaxSpan(
                            range: NSRange(location: base + contentEnd, length: end - contentEnd),
                            kind: .comment))
                }
                return
            }
        }

        scanYAMLScalarOrFlow(u, start: i, end: end, base: base, into: &spans)
    }

    private static func scanClashRuleSegments(
        _ u: [UInt16], start: Int, end: Int, base: Int, into spans: inout [SyntaxSpan]
    ) {
        var segs: [(Int, Int)] = []
        var s = start
        for p in start...end {
            if p == end || u[p] == 0x2C {
                var a = s
                var b = p
                while a < b && isSpace(u[a]) { a += 1 }
                while b > a && isSpace(u[b - 1]) { b -= 1 }
                segs.append((a, b))
                s = p + 1
            }
        }
        guard let first = segs.first, first.1 > first.0 else { return }
        let ruleType = asciiSlice(u, first.0, first.1)
        let isUpperRule =
            ruleType?.utf8.allSatisfy {
                ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D
            } == true
        if isUpperRule {
            spans.append(
                SyntaxSpan(
                    range: NSRange(location: base + first.0, length: first.1 - first.0), kind: .keyword))
        }
        let policyIdx = (ruleType == "MATCH" || ruleType == "FINAL") ? 1 : 2
        for (idx, seg) in segs.enumerated() where idx > 0 && seg.1 > seg.0 {
            let r = NSRange(location: base + seg.0, length: seg.1 - seg.0)
            let token = asciiSlice(u, seg.0, seg.1)
            if idx == policyIdx {
                if token == "DIRECT" {
                    spans.append(SyntaxSpan(range: r, kind: .policyDirect))
                } else if token == "REJECT" || token == "REJECT-DROP" {
                    spans.append(SyntaxSpan(range: r, kind: .policyReject))
                } else {
                    spans.append(SyntaxSpan(range: r, kind: .policyGroup))
                }
            } else if isYAMLNumber(u, seg.0, seg.1) {
                spans.append(SyntaxSpan(range: r, kind: .number))
            }
        }
    }

    private static func scanYAMLScalarOrFlow(
        _ u: [UInt16], start: Int, end: Int, base: Int, into spans: inout [SyntaxSpan]
    ) {
        var i = start
        var braceDepth = 0
        while i < end {
            let c = u[i]
            if isSpace(c) {
                i += 1
                continue
            }
            if c == 0x23 && (i == start || isSpace(u[i - 1])) {
                spans.append(SyntaxSpan(range: NSRange(location: base + i, length: end - i), kind: .comment))
                return
            }
            if c == 0x22 || c == 0x27 {
                let q = c
                let s = i
                i += 1
                while i < end {
                    if q == 0x22 && u[i] == 0x5C && i + 1 < end {
                        i += 2
                        continue
                    }
                    if u[i] == q {
                        i += 1
                        break
                    }
                    i += 1
                }
                spans.append(SyntaxSpan(range: NSRange(location: base + s, length: i - s), kind: .string))
                continue
            }
            if c == 0x7B {
                braceDepth += 1
                i += 1
                continue
            }
            if c == 0x7D {
                braceDepth = max(0, braceDepth - 1)
                i += 1
                continue
            }
            if c == 0x5B || c == 0x5D || c == 0x2C || c == 0x3A {
                i += 1
                continue
            }
            let tokStart = i
            while i < end && !isSpace(u[i]) && u[i] != 0x2C && u[i] != 0x7D && u[i] != 0x5D {
                if braceDepth > 0 && u[i] == 0x3A && (i + 1 == end || isSpace(u[i + 1])) { break }
                if u[i] == 0x23 && isSpace(u[i - 1]) { break }
                i += 1
            }
            let tokEnd = i
            guard tokEnd > tokStart else {
                i += 1
                continue
            }
            if braceDepth > 0 && i < end && u[i] == 0x3A && (i + 1 == end || isSpace(u[i + 1])) {
                spans.append(
                    SyntaxSpan(
                        range: NSRange(location: base + tokStart, length: tokEnd - tokStart), kind: .key))
                i += 1
                continue
            }
            let r = NSRange(location: base + tokStart, length: tokEnd - tokStart)
            if let word = asciiSlice(u, tokStart, tokEnd) {
                if word == "true" || word == "false" || word == "True" || word == "False" {
                    spans.append(SyntaxSpan(range: r, kind: .boolean))
                } else if word == "DIRECT" {
                    spans.append(SyntaxSpan(range: r, kind: .policyDirect))
                } else if word == "REJECT" || word == "REJECT-DROP" {
                    spans.append(SyntaxSpan(range: r, kind: .policyReject))
                } else if isYAMLNumber(u, tokStart, tokEnd) {
                    spans.append(SyntaxSpan(range: r, kind: .number))
                }
            }
        }
    }

    private static let jsKeywords: Set<String> = [
        "function", "return", "if", "else", "var", "let", "const", "for", "while", "do",
        "switch", "case", "default", "break", "continue", "new", "typeof", "in", "of", "try", "catch",
        "throw",
    ]
    private static let jsRegexKeywords: Set<String> = [
        "return", "case", "throw", "typeof", "void", "delete", "in", "instanceof", "new", "else", "do",
    ]
    private static let jsRegexPunct: Set<UInt16> = [
        0x28, 0x2C, 0x3D, 0x3A, 0x5B, 0x21, 0x26, 0x7C, 0x3F, 0x7B, 0x7D, 0x3B, 0x2B, 0x2D, 0x2A, 0x2F, 0x25,
        0x7E, 0x5E, 0x3C, 0x3E,
    ]

    private static func scanJavaScript(_ u: [UInt16], baseOffset: Int) -> [SyntaxSpan] {
        var spans: [SyntaxSpan] = []
        let n = u.count
        var canStartRegex = true
        var i = 0
        while i < n {
            let c = u[i]
            if isSpace(c) || isNewline(c) {
                i += 1
                continue
            }
            if c == 0x2F && i + 1 < n && u[i + 1] == 0x2F {
                let s = i
                while i < n && !isNewline(u[i]) { i += 1 }
                spans.append(
                    SyntaxSpan(range: NSRange(location: baseOffset + s, length: i - s), kind: .comment))
                continue
            }
            if c == 0x2F && i + 1 < n && u[i + 1] == 0x2A {
                let s = i
                i += 2
                while i < n {
                    if u[i] == 0x2A && i + 1 < n && u[i + 1] == 0x2F {
                        i += 2
                        break
                    }
                    i += 1
                }
                spans.append(
                    SyntaxSpan(range: NSRange(location: baseOffset + s, length: i - s), kind: .comment))
                continue
            }
            if c == 0x2F && canStartRegex {
                let s = i
                i += 1
                var inClass = false
                while i < n && !isNewline(u[i]) {
                    if u[i] == 0x5C && i + 1 < n {
                        i += 2
                        continue
                    }
                    if u[i] == 0x5B {
                        inClass = true
                    } else if u[i] == 0x5D {
                        inClass = false
                    } else if u[i] == 0x2F && !inClass {
                        i += 1
                        while i < n && isIdent(u[i]) { i += 1 }
                        break
                    }
                    i += 1
                }
                spans.append(
                    SyntaxSpan(range: NSRange(location: baseOffset + s, length: i - s), kind: .string))
                canStartRegex = false
                continue
            }
            if c == 0x22 || c == 0x27 || c == 0x60 {
                let q = c
                var segStart = i
                i += 1
                while i < n {
                    if u[i] == 0x5C && i + 1 < n {
                        i += 2
                        continue
                    }
                    // Highlight `%proxy-host%` / `%proxy-chain%` placeholders inside PAC strings (`[2.20]`).
                    if u[i] == 0x25 {
                        var p = i + 1
                        while p < n
                            && ((u[p] >= 0x41 && u[p] <= 0x5A) || (u[p] >= 0x61 && u[p] <= 0x7A)
                                || u[p] == 0x2D || u[p] == 0x5F)
                        {
                            p += 1
                        }
                        if p > i + 1 && p < n && u[p] == 0x25 {
                            if i > segStart {
                                spans.append(
                                    SyntaxSpan(
                                        range: NSRange(location: baseOffset + segStart, length: i - segStart),
                                        kind: .string))
                            }
                            spans.append(
                                SyntaxSpan(
                                    range: NSRange(location: baseOffset + i, length: p + 1 - i),
                                    kind: .overrideModifier))
                            i = p + 1
                            segStart = i
                            continue
                        }
                    }
                    if u[i] == q {
                        i += 1
                        break
                    }
                    i += 1
                }
                if i > segStart {
                    spans.append(
                        SyntaxSpan(
                            range: NSRange(location: baseOffset + segStart, length: i - segStart),
                            kind: .string))
                }
                canStartRegex = false
                continue
            }
            if isDigit(c) {
                let s = i
                while i < n && (isIdent(u[i]) || u[i] == 0x2E) { i += 1 }
                spans.append(
                    SyntaxSpan(range: NSRange(location: baseOffset + s, length: i - s), kind: .number))
                canStartRegex = false
                continue
            }
            if isIdent(c) {
                let s = i
                while i < n && isIdent(u[i]) { i += 1 }
                let word = asciiSlice(u, s, i) ?? ""
                var next = i
                while next < n && isSpace(u[next]) { next += 1 }
                let r = NSRange(location: baseOffset + s, length: i - s)
                if jsKeywords.contains(word) {
                    spans.append(SyntaxSpan(range: r, kind: .keyword))
                    canStartRegex = jsRegexKeywords.contains(word)
                } else if word == "true" || word == "false" {
                    spans.append(SyntaxSpan(range: r, kind: .boolean))
                    canStartRegex = false
                } else if next < n && u[next] == 0x28 {
                    spans.append(SyntaxSpan(range: r, kind: .function))
                    canStartRegex = false
                } else {
                    canStartRegex = false
                }
                continue
            }
            canStartRegex = jsRegexPunct.contains(c)
            i += 1
        }
        return spans
    }

    private static func scanRuleSet(_ u: [UInt16], baseOffset: Int) -> [SyntaxSpan] {
        var spans: [SyntaxSpan] = []
        let n = u.count
        var lineStart = 0
        while lineStart < n {
            var lineEnd = lineStart
            while lineEnd < n && !isNewline(u[lineEnd]) { lineEnd += 1 }
            var i = lineStart
            while i < lineEnd && isSpace(u[i]) { i += 1 }
            if i < lineEnd {
                if u[i] == 0x23 {
                    spans.append(
                        SyntaxSpan(
                            range: NSRange(location: baseOffset + i, length: lineEnd - i), kind: .comment))
                } else if u[i] == 0x2B && i + 1 < lineEnd && u[i + 1] == 0x2E {
                    spans.append(
                        SyntaxSpan(
                            range: NSRange(location: baseOffset + i, length: 2), kind: .overrideModifier))
                } else if let comma = (i..<lineEnd).first(where: { u[$0] == 0x2C }), comma > i {
                    spans.append(
                        SyntaxSpan(
                            range: NSRange(location: baseOffset + i, length: comma - i), kind: .keyword))
                    scanRuleSetNumbers(u, start: comma + 1, end: lineEnd, base: baseOffset, into: &spans)
                } else {
                    scanRuleSetNumbers(u, start: i, end: lineEnd, base: baseOffset, into: &spans)
                }
            }
            lineStart = lineEnd
            while lineStart < n && isNewline(u[lineStart]) { lineStart += 1 }
        }
        return spans
    }

    private static func scanRuleSetNumbers(
        _ u: [UInt16], start: Int, end: Int, base: Int, into spans: inout [SyntaxSpan]
    ) {
        var i = start
        while i < end {
            if isDigit(u[i]) {
                let s = i
                while i < end && (isDigit(u[i]) || u[i] == 0x2E || u[i] == 0x2F || u[i] == 0x3A) { i += 1 }
                spans.append(SyntaxSpan(range: NSRange(location: base + s, length: i - s), kind: .number))
            } else {
                i += 1
            }
        }
    }

    private static func asciiSlice(_ u: [UInt16], _ start: Int, _ end: Int) -> String? {
        guard end > start, end - start <= 48 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(end - start)
        for idx in start..<end {
            guard u[idx] < 0x80 else { return nil }
            bytes.append(UInt8(u[idx]))
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func isYAMLNumber(_ u: [UInt16], _ start: Int, _ end: Int) -> Bool {
        guard end > start else { return false }
        var i = start
        if u[i] == 0x2B || u[i] == 0x2D { i += 1 }
        guard i < end, isDigit(u[i]) else { return false }
        var sawDigit = false
        var sawDot = false
        var sawExp = false
        while i < end {
            let c = u[i]
            if isDigit(c) || c == 0x5F {
                sawDigit = true
            } else if c == 0x2E && !sawDot && !sawExp {
                sawDot = true
            } else if (c == 0x65 || c == 0x45) && sawDigit && !sawExp {
                sawExp = true
                sawDigit = false
                if i + 1 < end && (u[i + 1] == 0x2B || u[i + 1] == 0x2D) { i += 1 }
            } else if !sawDot && !sawExp && c == 0x2F {
                // CIDR suffix digits
            } else {
                return false
            }
            i += 1
        }
        return sawDigit
    }
}

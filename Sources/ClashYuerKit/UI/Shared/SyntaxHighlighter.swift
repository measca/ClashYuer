import AppKit
import Foundation

enum SyntaxLanguage: Equatable, Sendable {
    case plain, yaml, javascript, ruleSet

    static func forProvider(
        kind: ProviderKind, format: String?, isMonospaced: Bool, sampleText: String
    ) -> Self {
        guard isMonospaced else { return .plain }
        if kind == .proxy { return .yaml }
        if let fmt = format?.lowercased() {
            if fmt.contains("yaml") { return .yaml }
            if fmt.contains("mrs") || fmt.contains("text") { return fmt.contains("mrs") ? .plain : .ruleSet }
        }
        var detected = Self.ruleSet
        let ns = sampleText as NSString
        ns.enumerateSubstrings(in: NSRange(location: 0, length: min(ns.length, 16_384)), options: .byLines) {
            line, _, _, stop in
            guard let t = line?.trimmingCharacters(in: .whitespaces), !t.isEmpty, !t.hasPrefix("#"),
                t != "---"
            else { return }
            if ["payload:", "proxies:", "rules:"].contains(where: t.hasPrefix) { detected = .yaml }
            stop.pointee = true
        }
        return detected
    }
}

enum SyntaxTokenKind: UInt8, Equatable, Sendable {
    case comment, key, overrideModifier, keyword, boolean, number, string, function
    case policyDirect, policyReject, policyGroup, punctuation
}

struct SyntaxSpan: Equatable, Sendable {
    let range: NSRange
    let kind: SyntaxTokenKind
    static func at(_ loc: Int, _ len: Int, _ kind: SyntaxTokenKind) -> Self {
        Self(range: NSRange(location: loc, length: len), kind: kind)
    }
    static func slice(_ r: Range<String.Index>, in s: String, base: Int, _ kind: SyntaxTokenKind) -> Self {
        let nr = NSRange(r, in: s)
        return .at(base + nr.location, nr.length, kind)
    }
}

enum SyntaxPalette {
    static let plain = NSColor.labelColor
    private static func c(
        _ dr: CGFloat, _ dg: CGFloat, _ db: CGFloat, _ lr: CGFloat, _ lg: CGFloat, _ lb: CGFloat
    ) -> NSColor {
        NSColor(name: nil) { a in
            let dark = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(srgbRed: dark ? dr : lr, green: dark ? dg : lg, blue: dark ? db : lb, alpha: 1.0)
        }
    }
    private static let table: [SyntaxTokenKind: NSColor] = [
        .comment: c(0.50, 0.56, 0.63, 0.42, 0.48, 0.54), .key: c(0.44, 0.75, 1.00, 0.04, 0.40, 0.80),
        .overrideModifier: c(0.96, 0.56, 0.36, 0.78, 0.30, 0.08),
        .keyword: c(0.84, 0.56, 0.98, 0.61, 0.14, 0.58), .boolean: c(0.95, 0.52, 0.72, 0.68, 0.12, 0.44),
        .number: c(0.94, 0.78, 0.42, 0.66, 0.39, 0.02), .string: c(0.53, 0.85, 0.62, 0.11, 0.49, 0.24),
        .function: c(0.40, 0.84, 0.84, 0.05, 0.47, 0.52),
        .policyDirect: c(0.32, 0.84, 0.55, 0.11, 0.56, 0.29),
        .policyReject: c(0.98, 0.45, 0.45, 0.82, 0.16, 0.18),
        .policyGroup: c(0.44, 0.75, 1.00, 0.06, 0.44, 0.86),
        .punctuation: c(0.62, 0.66, 0.72, 0.45, 0.49, 0.55),
    ]
    static func color(for kind: SyntaxTokenKind) -> NSColor { table[kind] ?? plain }
}

/// Lightweight single-pass line/viewport highlighter using `NSLayoutManager` temporary attributes.
enum SyntaxHighlighter {
    static let viewportHighlightThreshold = 589_824

    private static func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    private static let yamlStructRegex = rx(
        #""(?:\\.|[^"\\])*(?:"|$)|'(?:''|[^'])*(?:'|$)|(?:^|[ \t])(#)|(:)"#)
    private static let yamlTailRegex = rx(
        #"([{}])|"(?:\\.|[^"\\])*(?:"|$)|'(?:''|[^'])*(?:'|$)|([A-Za-z0-9_.-]+)(?=:(?:[ \t]|$))|(?<![^\s,\[\]{}:])([+-]?\d[\d_]*(?:\.[\d_]+)?(?:[eE][+-]?\d[\d_]*|/\d+)?|true|false|True|False|DIRECT|REJECT(?:-DROP)?)(?![^\s,\[\]{}])"#
    )
    private static let yamlNumberRegex = rx(#"^[+-]?\d[\d_]*(?:\.[\d_]+)?(?:[eE][+-]?\d[\d_]*|/\d+)?$"#)
    private static let ruleSetNumberRegex = rx(#"\d[\d.:/]*"#)
    private static let jsPlaceholderRegex = rx(#"%[A-Za-z_-]+%"#)
    private static let jsCommentRegex = rx(#"//[^\r\n]*|/\*[\s\S]*?(?:\*/|$)"#)
    private static let jsTokenRegex = rx(
        #"//[^\r\n]*|/\*[\s\S]*?(?:\*/|$)|(?:^|([(,=:\[!&|?{};*%~^<>]|(?<!\+)\+|(?<!\-)\-)|\b(return|case|throw|typeof|void|delete|in|instanceof|new|else|do)\b)(?:\s|//[^\r\n]*|/\*[\s\S]*?\*/)*(/(?![/*])(?:\\.|\[(?:\\.|[^\]\\])*\]|[^/\\\r\n])+/[a-zA-Z]*)|("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`)|\b(true|false)\b|\b(function|return|if|else|var|let|const|for|while|do|switch|case|default|break|continue|new|typeof|in|of|try|catch|throw)\b|\b([A-Za-z_$][\w$]*)(?=\s*\()|\b(\d[\w.]*)"#
    )

    static func tokenize(_ text: String, language: SyntaxLanguage) -> [SyntaxSpan] {
        let ns = text as NSString
        guard language != .plain, ns.length > 0 else { return [] }
        return tokenizeNS(ns, in: NSRange(location: 0, length: ns.length), language: language)
    }

    @MainActor
    @discardableResult
    static func apply(
        to textView: NSTextView, language: SyntaxLanguage, editedParagraphOnly: NSRange? = nil
    ) -> NSRange {
        guard let storage = textView.textStorage else { return NSRange(location: 0, length: 0) }
        let totalLength = storage.length
        let font = textView.font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.typingAttributes = [.font: font, .foregroundColor: SyntaxPalette.plain]
        guard totalLength > 0 else { return NSRange(location: 0, length: 0) }

        let fullRange = NSRange(location: 0, length: totalLength)
        guard let lm = textView.layoutManager else { return fullRange }
        guard language != .plain else {
            lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)
            return fullRange
        }
        let ns = storage.string as NSString
        let (targetRange, clearWhole): (NSRange, Bool) =
            if let sub = editedParagraphOnly, sub.location >= 0, NSMaxRange(sub) <= totalLength {
                (ns.paragraphRange(for: sub), false)
            } else if totalLength > viewportHighlightThreshold {
                (
                    visibleParagraphRange(
                        for: textView, nsString: ns, totalLength: totalLength, verticalPad: 1600), false
                )
            } else {
                (fullRange, true)
            }
        guard targetRange.length > 0 else { return targetRange }
        let spans = tokenizeNS(ns, in: targetRange, language: language)
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: clearWhole ? fullRange : targetRange)
        for span in spans where NSMaxRange(span.range) <= totalLength {
            lm.addTemporaryAttribute(
                .foregroundColor, value: SyntaxPalette.color(for: span.kind), forCharacterRange: span.range)
        }
        return clearWhole ? fullRange : targetRange
    }

    @MainActor
    static func visibleParagraphRange(
        for textView: NSTextView, nsString: NSString, totalLength: Int, verticalPad: CGFloat = 800
    ) -> NSRange {
        if let sv = textView.enclosingScrollView, let lm = textView.layoutManager,
            let tc = textView.textContainer
        {
            var rect = textView.convert(sv.contentView.bounds, from: sv.contentView)
            if rect.height > 1 {
                rect = rect.insetBy(dx: 0, dy: -verticalPad)
                rect.origin.y = max(0, rect.origin.y)
                let chars = lm.characterRange(
                    forGlyphRange: lm.glyphRange(forBoundingRect: rect, in: tc), actualGlyphRange: nil)
                if chars.length > 0, NSMaxRange(chars) <= totalLength {
                    return nsString.paragraphRange(for: chars)
                }
            }
        }
        return nsString.paragraphRange(
            for: NSRange(location: 0, length: min(totalLength, viewportHighlightThreshold)))
    }

    private static func tokenizeNS(_ ns: NSString, in targetRange: NSRange, language: SyntaxLanguage)
        -> [SyntaxSpan]
    {
        var spans: [SyntaxSpan] = []
        switch language {
        case .plain:
            break
        case .javascript:
            let (base, slice) = (targetRange.location, ns.substring(with: targetRange))
            let nsSlice = slice as NSString
            let simple: [(Int, SyntaxTokenKind)] = [
                (5, .boolean), (6, .keyword), (7, .function), (8, .number),
            ]
            for m in jsTokenRegex.matches(in: slice, range: NSRange(location: 0, length: nsSlice.length)) {
                if m.range(at: 3).location != NSNotFound {
                    let (rx, kw) = (m.range(at: 3), m.range(at: 2))
                    if kw.location != NSNotFound,
                        !["void", "delete", "instanceof"].contains(nsSlice.substring(with: kw))
                    {
                        spans.append(.at(base + kw.location, kw.length, .keyword))
                    }
                    if rx.location > m.range.location {
                        for cm in jsCommentRegex.matches(
                            in: slice,
                            range: NSRange(location: m.range.location, length: rx.location - m.range.location)
                        ) {
                            spans.append(.at(base + cm.range.location, cm.range.length, .comment))
                        }
                    }
                    spans.append(.at(base + rx.location, rx.length, .string))
                } else if m.range(at: 4).location != NSNotFound {
                    let sr = m.range(at: 4)
                    var cur = sr.location
                    for pm in jsPlaceholderRegex.matches(in: slice, range: sr) {
                        if pm.range.location > cur {
                            spans.append(.at(base + cur, pm.range.location - cur, .string))
                        }
                        spans.append(.at(base + pm.range.location, pm.range.length, .overrideModifier))
                        cur = NSMaxRange(pm.range)
                    }
                    if cur < NSMaxRange(sr) { spans.append(.at(base + cur, NSMaxRange(sr) - cur, .string)) }
                } else if let hit = simple.first(where: { m.range(at: $0.0).location != NSNotFound }) {
                    spans.append(.at(base + m.range(at: hit.0).location, m.range(at: hit.0).length, hit.1))
                } else {
                    spans.append(.at(base + m.range.location, m.range.length, .comment))
                }
            }
        case .ruleSet, .yaml:
            func isWS(_ c: Character) -> Bool { c == " " || c == "\t" }
            ns.enumerateSubstrings(in: targetRange, options: .byLines) { line, lr, _, _ in
                guard let line, !line.isEmpty else { return }
                let base = lr.location
                var s = line.drop(while: isWS).startIndex
                guard s < line.endIndex else { return }
                if line[s] == "#" {
                    return spans.append(.slice(s..<line.endIndex, in: line, base: base, .comment))
                }
                if language == .ruleSet {
                    if line[s...].hasPrefix("+.") {
                        return spans.append(
                            .slice(s..<line.index(s, offsetBy: 2), in: line, base: base, .overrideModifier))
                    }
                    if let comma = line[s...].firstIndex(of: ","), comma > s {
                        spans.append(.slice(s..<comma, in: line, base: base, .keyword))
                        s = line.index(after: comma)
                    }
                    for m in ruleSetNumberRegex.matches(in: line, range: NSRange(s..<line.endIndex, in: line))
                    {
                        spans.append(.at(base + m.range.location, m.range.length, .number))
                    }
                    return
                }
                scanYAMLBody(line, from: s, base: base, into: &spans)
            }
        }
        return spans
    }

    private static func policyKind(_ tok: String) -> SyntaxTokenKind? {
        tok == "DIRECT" ? .policyDirect : (tok == "REJECT" || tok == "REJECT-DROP" ? .policyReject : nil)
    }

    private static func scanYAMLBody(
        _ line: String, from start: String.Index, base: Int, into spans: inout [SyntaxSpan]
    ) {
        func isWS(_ c: Character) -> Bool { c == " " || c == "\t" }
        var (s, isSeq) = (start, false)
        if line[s] == "-", line.index(after: s) == line.endIndex || isWS(line[line.index(after: s)]) {
            (isSeq, s) = (true, line[line.index(after: s)...].drop(while: isWS).startIndex)
            guard s < line.endIndex else { return }
        }
        var (commentIdx, firstColon): (String.Index, String.Index?) = (line.endIndex, nil)
        for m in yamlStructRegex.matches(in: line, range: NSRange(s..<line.endIndex, in: line)) {
            if m.range(at: 1).location != NSNotFound, let r = Range(m.range(at: 1), in: line) {
                commentIdx = r.lowerBound
                break
            }
            if firstColon == nil, m.range(at: 2).location != NSNotFound,
                let r = Range(m.range(at: 2), in: line)
            {
                firstColon = r.lowerBound
            }
        }
        if !"{[\"'".contains(line[s]), let colon = firstColon, colon > s,
            line.index(after: colon) == line.endIndex || isWS(line[line.index(after: colon)])
        {
            var (ks, ke) = (s, colon)
            while ke > ks && isWS(line[line.index(before: ke)]) { ke = line.index(before: ke) }
            if line[ks] == "+" {
                spans.append(.slice(ks..<line.index(after: ks), in: line, base: base, .overrideModifier))
                ks = line.index(after: ks)
            }
            let trail =
                (ke > ks && "+!".contains(line[line.index(before: ke)])) ? line.index(before: ke) : nil
            if let trail { ke = trail }
            if ke > ks { spans.append(.slice(ks..<ke, in: line, base: base, .key)) }
            if let trail {
                spans.append(
                    .slice(trail..<line.index(after: trail), in: line, base: base, .overrideModifier))
            }
            (s, isSeq) = (line.index(after: colon), false)
        }
        if isSeq, s < commentIdx, !"{[\"'".contains(line[s]), line[s..<commentIdx].contains(",") {
            let segs = line[s..<commentIdx].split(separator: ",", omittingEmptySubsequences: false).map {
                sub -> Range<String.Index> in
                let a = sub.drop(while: isWS).startIndex
                var b = sub.endIndex
                while b > a && isWS(line[line.index(before: b)]) { b = line.index(before: b) }
                return a..<b
            }
            if let first = segs.first, !first.isEmpty {
                let rt = String(line[first])
                if rt.unicodeScalars.allSatisfy({ "A"..."Z" ~= $0 || "0"..."9" ~= $0 || $0 == "-" }) {
                    spans.append(.slice(first, in: line, base: base, .keyword))
                }
                let pIdx = (rt == "MATCH" || rt == "FINAL") ? 1 : 2
                for (i, seg) in segs.enumerated() where i > 0 && !seg.isEmpty {
                    let tok = String(line[seg])
                    if i == pIdx {
                        spans.append(.slice(seg, in: line, base: base, policyKind(tok) ?? .policyGroup))
                    } else if yamlNumberRegex.firstMatch(
                        in: tok, range: NSRange(location: 0, length: tok.utf16.count))
                        != nil
                    {
                        spans.append(.slice(seg, in: line, base: base, .number))
                    }
                }
            }
            if commentIdx < line.endIndex {
                spans.append(.slice(commentIdx..<line.endIndex, in: line, base: base, .comment))
            }
            return
        }
        var braceDepth = 0
        let nsLine = line as NSString
        for m in yamlTailRegex.matches(in: line, range: NSRange(s..<commentIdx, in: line)) {
            let r = NSRange(location: base + m.range.location, length: m.range.length)
            if m.range(at: 1).location != NSNotFound {
                braceDepth =
                    nsLine.substring(with: m.range(at: 1)) == "{" ? braceDepth + 1 : max(0, braceDepth - 1)
            } else if m.range(at: 2).location != NSNotFound {
                if braceDepth > 0 { spans.append(SyntaxSpan(range: r, kind: .key)) }
            } else if m.range(at: 3).location != NSNotFound {
                let tok = nsLine.substring(with: m.range(at: 3))
                let kind: SyntaxTokenKind =
                    (tok == "true" || tok == "false" || tok == "True" || tok == "False")
                    ? .boolean : (policyKind(tok) ?? .number)
                spans.append(SyntaxSpan(range: r, kind: kind))
            } else {
                spans.append(SyntaxSpan(range: r, kind: .string))
            }
        }
        if commentIdx < line.endIndex {
            spans.append(.slice(commentIdx..<line.endIndex, in: line, base: base, .comment))
        }
    }
}

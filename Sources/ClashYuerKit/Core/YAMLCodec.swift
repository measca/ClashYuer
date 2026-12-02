internal import CYaml
import CryptoKit
import Foundation

enum YAMLScalar: Equatable, Sendable {
    case null
    case boolean(Bool)
    case integer(Int64)
    case decimal(Double)
    case string(String)
}

enum YAMLValue: Equatable, Sendable {
    case scalar(YAMLScalar)
    case sequence([YAMLValue])
    case mapping(YAMLMapping)
}

typealias YAMLMapping = [String: YAMLValue]

/// Unified `CYaml` (`libyaml`) parser/emitter with node & scalar-expansion bomb protection,
/// zero-AST validation, bounded preview serialization, and deterministic key ordering.
enum YAMLCodec {
    static let maxBytes = 16 * 1024 * 1024
    static let maxExpandedScalarBytes = 16 * 1024 * 1024
    static let maxDepth = 48
    static let maxNodes = 250_000
    private static let emptyByte: UInt8 = 0

    struct SerializedDocument: Sendable {
        let yaml: String
        let sha256: String
        let hotPatchBaseSHA256: String
    }

    static func parseOptionalMapping(_ text: String) throws -> YAMLMapping {
        try parseOrValidate(text, allowEmpty: true, buildAST: true)
    }

    static func parseMapping(_ text: String) throws -> YAMLMapping {
        try parseOrValidate(text, allowEmpty: false, buildAST: true)
    }

    /// Zero-AST streaming validation sharing the exact grammar and scalar/tag/alias rules of `parseMapping`.
    static func validateMapping(_ text: String) throws {
        _ = try parseOrValidate(text, allowEmpty: false, buildAST: false)
    }

    private static func parseOrValidate(
        _ text: String, allowEmpty: Bool, buildAST: Bool
    ) throws -> YAMLMapping {
        let utf8View = text.utf8
        guard utf8View.count <= maxBytes else {
            throw AppError.invalidInput("YAML configuration exceeds size limit.")
        }
        if utf8View.isEmpty {
            if allowEmpty { return [:] }
            throw AppError.invalidInput("YAML root must be a mapping.")
        }
        if let result = try utf8View.withContiguousStorageIfAvailable({
            try parseOrValidateUTF8Buffer($0, allowEmpty: allowEmpty, buildAST: buildAST)
        }) {
            return result
        }
        let contiguous = Array(utf8View)
        return try contiguous.withUnsafeBufferPointer {
            try parseOrValidateUTF8Buffer($0, allowEmpty: allowEmpty, buildAST: buildAST)
        }
    }

    private struct AnchorRecord {
        enum Kind {
            case scalar(YAMLScalar)
            case sequence(allMappings: Bool)
            case mapping

            var isNull: Bool {
                if case .scalar(.null) = self { true } else { false }
            }
        }
        let kind: Kind
        let nodes: Int
        let scalarBytes: Int
        let maxSubDepth: Int
        let astValue: YAMLValue?
    }

    private struct ParsedNodeOutcome {
        let costNodes: Int
        let costScalarBytes: Int
        let maxSubDepth: Int
        let kind: AnchorRecord.Kind
        let value: YAMLValue?
    }

    private static func parseOrValidateUTF8Buffer(
        _ buffer: UnsafeBufferPointer<UInt8>,
        allowEmpty: Bool,
        buildAST: Bool
    ) throws -> YAMLMapping {
        guard buffer.count > 0, let basePtr = buffer.baseAddress else {
            if allowEmpty { return [:] }
            throw AppError.invalidInput("YAML root must be a mapping.")
        }

        var parser = yaml_parser_t()
        guard yaml_parser_initialize(&parser) == 1 else {
            throw AppError.invalidInput("YAML parser initialization failed.")
        }
        defer { yaml_parser_delete(&parser) }

        yaml_parser_set_input_string(&parser, basePtr, buffer.count)
        var nodeCount = 0
        var expandedScalarBytes = 0
        var anchors: [String: AnchorRecord] = [:]

        func nextEvent() throws -> yaml_event_t {
            var event = yaml_event_t()
            guard yaml_parser_parse(&parser, &event) == 1 else {
                let problem = parser.problem.map { String(cString: $0) } ?? "Invalid YAML syntax"
                let line = parser.problem_mark.line + 1
                let col = parser.problem_mark.column + 1
                throw AppError.invalidInput("YAML syntax error at line \(line), column \(col): \(problem).")
            }
            return event
        }

        func scalarKeyText(_ scalar: YAMLScalar) -> String {
            switch scalar {
            case .string(let s): s
            case .integer(let i): String(i)
            case .boolean(let b): b ? "true" : "false"
            case .decimal(let d):
                if d.isNaN {
                    ".nan"
                } else if d == .infinity {
                    ".inf"
                } else if d == -.infinity {
                    "-.inf"
                } else {
                    String(d)
                }
            case .null: "null"
            }
        }

        func decodeScalar(from event: yaml_event_t) throws -> (
            scalar: YAMLScalar, rawText: String, byteLen: Int
        ) {
            let raw: String
            let len: Int
            if let ptr = event.data.scalar.value {
                len = Int(event.data.scalar.length)
                expandedScalarBytes += len
                guard expandedScalarBytes <= maxExpandedScalarBytes else {
                    throw AppError.invalidInput("YAML exceeds expanded scalar size limit.")
                }
                raw = String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
            } else {
                len = 0
                raw = ""
            }
            let style = event.data.scalar.style
            let tag = event.data.scalar.tag.map { String(cString: $0) }
            if let tag {
                switch tag {
                case "tag:yaml.org,2002:null":
                    return (.null, raw, len)
                case "tag:yaml.org,2002:str":
                    return (.string(raw), raw, len)
                case "tag:yaml.org,2002:bool":
                    guard let b = parseYAMLBool(raw) else {
                        let line = event.start_mark.line + 1
                        throw AppError.invalidInput("Invalid explicit !!bool scalar at line \(line).")
                    }
                    return (.boolean(b), raw, len)
                case "tag:yaml.org,2002:int":
                    guard let i = parseYAMLInt(raw) else {
                        let line = event.start_mark.line + 1
                        throw AppError.invalidInput("Invalid explicit !!int scalar at line \(line).")
                    }
                    return (.integer(i), raw, len)
                case "tag:yaml.org,2002:float":
                    guard let d = parseYAMLFloat(raw, allowSpecial: true) ?? Double(raw) else {
                        let line = event.start_mark.line + 1
                        throw AppError.invalidInput("Invalid explicit !!float scalar at line \(line).")
                    }
                    return (.decimal(d), raw, len)
                default:
                    break
                }
            }
            guard style == YAML_PLAIN_SCALAR_STYLE else {
                return (.string(raw), raw, len)
            }
            if raw.isEmpty || raw == "~" || raw == "null" || raw == "Null" || raw == "NULL" {
                return (.null, raw, len)
            }
            if let b = parseYAMLBool(raw) {
                return (.boolean(b), raw, len)
            }
            if let i = parseYAMLInt(raw) {
                return (.integer(i), raw, len)
            }
            if let d = parseYAMLFloat(raw, allowSpecial: true) {
                return (.decimal(d), raw, len)
            }
            return (.string(raw), raw, len)
        }

        func resolveAlias(name: String, line: Int, depth: Int) throws -> AnchorRecord {
            guard let record = anchors[name] else {
                throw AppError.invalidInput("Undefined YAML alias '*\(name)' at line \(line).")
            }
            nodeCount += max(0, record.nodes - 1)
            expandedScalarBytes += record.scalarBytes
            guard nodeCount <= maxNodes,
                depth + record.maxSubDepth <= maxDepth
            else {
                throw AppError.invalidInput("YAML exceeds node or depth limit (possible alias bomb).")
            }
            guard expandedScalarBytes <= maxExpandedScalarBytes else {
                throw AppError.invalidInput(
                    "YAML exceeds expanded scalar size limit (possible alias bomb).")
            }
            return record
        }

        func parseNode(firstEvent: yaml_event_t, depth: Int) throws -> ParsedNodeOutcome {
            nodeCount += 1
            guard nodeCount <= maxNodes, depth <= maxDepth else {
                var ev = firstEvent
                yaml_event_delete(&ev)
                throw AppError.invalidInput("YAML exceeds node or depth limit.")
            }

            var current = firstEvent
            switch current.type {
            case YAML_ALIAS_EVENT:
                let line = Int(current.start_mark.line + 1)
                let aliasName = current.data.alias.anchor.map { String(cString: $0) } ?? ""
                yaml_event_delete(&current)
                let rec = try resolveAlias(name: aliasName, line: line, depth: depth)
                return ParsedNodeOutcome(
                    costNodes: rec.nodes,
                    costScalarBytes: rec.scalarBytes,
                    maxSubDepth: rec.maxSubDepth,
                    kind: rec.kind,
                    value: rec.astValue)

            case YAML_SCALAR_EVENT:
                let anchorName = current.data.scalar.anchor.map { String(cString: $0) }
                if !buildAST, anchorName == nil || anchorName?.isEmpty == true, current.data.scalar.tag == nil
                {
                    let len = Int(current.data.scalar.length)
                    yaml_event_delete(&current)
                    expandedScalarBytes += len
                    guard expandedScalarBytes <= maxExpandedScalarBytes else {
                        throw AppError.invalidInput("YAML exceeds expanded scalar size limit.")
                    }
                    let cost = max(len, 4)
                    return ParsedNodeOutcome(
                        costNodes: 1,
                        costScalarBytes: cost,
                        maxSubDepth: 0,
                        kind: .scalar(.null),
                        value: nil)
                }
                let decoded: (scalar: YAMLScalar, rawText: String, byteLen: Int)
                do {
                    decoded = try decodeScalar(from: current)
                } catch {
                    yaml_event_delete(&current)
                    throw error
                }
                yaml_event_delete(&current)
                let val: YAMLValue? = buildAST ? .scalar(decoded.scalar) : nil
                let kind: AnchorRecord.Kind = .scalar(decoded.scalar)
                if let anchorName, !anchorName.isEmpty {
                    anchors[anchorName] = AnchorRecord(
                        kind: kind,
                        nodes: 1,
                        scalarBytes: max(decoded.byteLen, 4),
                        maxSubDepth: 0,
                        astValue: val)
                }
                return ParsedNodeOutcome(
                    costNodes: 1,
                    costScalarBytes: max(decoded.byteLen, 4),
                    maxSubDepth: 0,
                    kind: kind,
                    value: val)

            case YAML_SEQUENCE_START_EVENT:
                let anchorName = current.data.sequence_start.anchor.map { String(cString: $0) }
                yaml_event_delete(&current)
                var items: [YAMLValue] = []
                var allItemsAreMappings = true
                var totalNodes = 1
                var totalBytes = 0
                var maxChildDepth = 0
                while true {
                    var ev = try nextEvent()
                    if ev.type == YAML_SEQUENCE_END_EVENT {
                        yaml_event_delete(&ev)
                        break
                    }
                    let child = try parseNode(firstEvent: ev, depth: depth + 1)
                    if case .mapping = child.kind {
                        // Valid merge-sequence item
                    } else {
                        allItemsAreMappings = false
                    }
                    totalNodes += child.costNodes
                    totalBytes += child.costScalarBytes
                    maxChildDepth = max(maxChildDepth, 1 + child.maxSubDepth)
                    if buildAST, let v = child.value {
                        items.append(v)
                    }
                }
                let result: YAMLValue? = buildAST ? .sequence(items) : nil
                let seqKind: AnchorRecord.Kind = .sequence(allMappings: allItemsAreMappings)
                if let anchorName, !anchorName.isEmpty {
                    anchors[anchorName] = AnchorRecord(
                        kind: seqKind,
                        nodes: totalNodes,
                        scalarBytes: totalBytes,
                        maxSubDepth: maxChildDepth,
                        astValue: result)
                }
                return ParsedNodeOutcome(
                    costNodes: totalNodes,
                    costScalarBytes: totalBytes,
                    maxSubDepth: maxChildDepth,
                    kind: seqKind,
                    value: result)

            case YAML_MAPPING_START_EVENT:
                let anchorName = current.data.mapping_start.anchor.map { String(cString: $0) }
                yaml_event_delete(&current)
                var dict: YAMLMapping = [:]
                var deferredMerges: [YAMLMapping] = []
                var totalNodes = 1
                var totalBytes = 0
                var maxChildDepth = 0

                while true {
                    var keyEvent = try nextEvent()
                    if keyEvent.type == YAML_MAPPING_END_EVENT {
                        yaml_event_delete(&keyEvent)
                        break
                    }
                    let keyString: String
                    let isMergeKey: Bool
                    let keyCostNodes: Int
                    let keyCostBytes: Int

                    if keyEvent.type == YAML_ALIAS_EVENT {
                        let line = Int(keyEvent.start_mark.line + 1)
                        let aliasName = keyEvent.data.alias.anchor.map { String(cString: $0) } ?? ""
                        yaml_event_delete(&keyEvent)
                        nodeCount += 1
                        guard nodeCount <= maxNodes else {
                            throw AppError.invalidInput("YAML exceeds maximum node count.")
                        }
                        let resolved = try resolveAlias(name: aliasName, line: line, depth: depth + 1)
                        guard case .scalar(let s) = resolved.kind else {
                            throw AppError.invalidInput("YAML mapping keys must be scalars (line \(line)).")
                        }
                        keyString = buildAST ? scalarKeyText(s) : ""
                        isMergeKey = false
                        keyCostNodes = resolved.nodes
                        keyCostBytes = resolved.scalarBytes
                    } else if keyEvent.type == YAML_SCALAR_EVENT {
                        let style = keyEvent.data.scalar.style
                        let hasAnchor =
                            keyEvent.data.scalar.anchor != nil
                            && keyEvent.data.scalar.anchor?.pointee != 0
                        if !buildAST, !hasAnchor, keyEvent.data.scalar.tag == nil {
                            let len = Int(keyEvent.data.scalar.length)
                            let mergeMatch =
                                style == YAML_PLAIN_SCALAR_STYLE && len == 2
                                && keyEvent.data.scalar.value != nil
                                && keyEvent.data.scalar.value![0] == UInt8(ascii: "<")
                                && keyEvent.data.scalar.value![1] == UInt8(ascii: "<")
                            yaml_event_delete(&keyEvent)
                            expandedScalarBytes += len
                            guard expandedScalarBytes <= maxExpandedScalarBytes else {
                                throw AppError.invalidInput("YAML exceeds expanded scalar size limit.")
                            }
                            nodeCount += 1
                            guard nodeCount <= maxNodes else {
                                throw AppError.invalidInput("YAML exceeds maximum node count.")
                            }
                            keyString = ""
                            isMergeKey = mergeMatch
                            keyCostNodes = 1
                            keyCostBytes = max(len, 4)
                        } else {
                            let keyAnchor = keyEvent.data.scalar.anchor.map { String(cString: $0) }
                            let decodedKey: (scalar: YAMLScalar, rawText: String, byteLen: Int)
                            do {
                                decodedKey = try decodeScalar(from: keyEvent)
                            } catch {
                                yaml_event_delete(&keyEvent)
                                throw error
                            }
                            yaml_event_delete(&keyEvent)
                            nodeCount += 1
                            guard nodeCount <= maxNodes else {
                                throw AppError.invalidInput("YAML exceeds maximum node count.")
                            }
                            if style == YAML_PLAIN_SCALAR_STYLE, decodedKey.rawText == "<<" {
                                keyString = "<<"
                                isMergeKey = true
                            } else if style == YAML_PLAIN_SCALAR_STYLE {
                                keyString =
                                    decodedKey.rawText.isEmpty ? "" : scalarKeyText(decodedKey.scalar)
                                isMergeKey = false
                            } else {
                                keyString = decodedKey.rawText
                                isMergeKey = false
                            }
                            let costB = max(decodedKey.byteLen, 4)
                            if let keyAnchor, !keyAnchor.isEmpty {
                                anchors[keyAnchor] = AnchorRecord(
                                    kind: .scalar(decodedKey.scalar),
                                    nodes: 1,
                                    scalarBytes: costB,
                                    maxSubDepth: 0,
                                    astValue: buildAST ? .scalar(decodedKey.scalar) : nil)
                            }
                            keyCostNodes = 1
                            keyCostBytes = costB
                        }
                    } else {
                        let line = keyEvent.start_mark.line + 1
                        yaml_event_delete(&keyEvent)
                        throw AppError.invalidInput("YAML mapping keys must be scalars (line \(line)).")
                    }

                    let valueEvent = try nextEvent()
                    let parsedChild = try parseNode(firstEvent: valueEvent, depth: depth + 1)
                    totalNodes += keyCostNodes + parsedChild.costNodes
                    totalBytes += keyCostBytes + parsedChild.costScalarBytes
                    maxChildDepth = max(maxChildDepth, 1 + parsedChild.maxSubDepth)

                    if isMergeKey {
                        switch parsedChild.kind {
                        case .mapping:
                            if buildAST, case .mapping(let merged) = parsedChild.value, !merged.isEmpty {
                                deferredMerges.append(merged)
                            }
                        case .sequence(let allMappings):
                            guard allMappings else {
                                throw AppError.invalidInput(
                                    "YAML merge key '<<' sequence items must be mappings.")
                            }
                            if buildAST, case .sequence(let items) = parsedChild.value {
                                for item in items {
                                    if case .mapping(let merged) = item, !merged.isEmpty {
                                        deferredMerges.append(merged)
                                    }
                                }
                            }
                        default:
                            throw AppError.invalidInput(
                                "YAML merge key '<<' value must be a mapping or sequence of mappings.")
                        }
                    } else if buildAST, let parsedValue = parsedChild.value {
                        dict[keyString] = parsedValue
                    }
                }

                if buildAST && !deferredMerges.isEmpty {
                    for merged in deferredMerges {
                        for (k, v) in merged where dict[k] == nil {
                            dict[k] = v
                        }
                    }
                }

                let result: YAMLValue? = buildAST ? .mapping(dict) : nil
                if let anchorName, !anchorName.isEmpty {
                    anchors[anchorName] = AnchorRecord(
                        kind: .mapping,
                        nodes: totalNodes,
                        scalarBytes: totalBytes,
                        maxSubDepth: maxChildDepth,
                        astValue: result)
                }
                return ParsedNodeOutcome(
                    costNodes: totalNodes,
                    costScalarBytes: totalBytes,
                    maxSubDepth: maxChildDepth,
                    kind: .mapping,
                    value: result)

            default:
                yaml_event_delete(&current)
                throw AppError.invalidInput("Unexpected YAML event.")
            }
        }

        var rootOutcome: ParsedNodeOutcome?
        var documentCount = 0
        while true {
            var ev = try nextEvent()
            switch ev.type {
            case YAML_STREAM_START_EVENT:
                yaml_event_delete(&ev)
            case YAML_DOCUMENT_START_EVENT:
                documentCount += 1
                yaml_event_delete(&ev)
                if documentCount > 1 {
                    throw AppError.invalidInput("Multi-document YAML streams are not supported.")
                }
            case YAML_DOCUMENT_END_EVENT:
                yaml_event_delete(&ev)
            case YAML_STREAM_END_EVENT, YAML_NO_EVENT:
                yaml_event_delete(&ev)
                if allowEmpty {
                    if rootOutcome == nil || rootOutcome?.kind.isNull == true {
                        return [:]
                    }
                }
                guard let rootOutcome, case .mapping = rootOutcome.kind else {
                    throw AppError.invalidInput("YAML root must be a mapping.")
                }
                if buildAST, case .mapping(let root) = rootOutcome.value {
                    return root
                }
                return [:]
            default:
                if rootOutcome == nil {
                    rootOutcome = try parseNode(firstEvent: ev, depth: 1)
                } else {
                    yaml_event_delete(&ev)
                    throw AppError.invalidInput("Unexpected trailing content after root YAML mapping.")
                }
            }
        }
    }

    private static func parseYAMLBool(_ raw: String) -> Bool? {
        switch raw {
        case "true", "True", "TRUE": true
        case "false", "False", "FALSE": false
        default: nil
        }
    }

    private static func stripValidUnderscores(_ raw: String) -> String? {
        guard raw.contains("_") else { return raw }
        guard !raw.hasPrefix("_"), !raw.hasSuffix("_"), !raw.contains("__") else { return nil }
        return raw.replacingOccurrences(of: "_", with: "")
    }

    private static func parseYAMLInt(_ raw: String) -> Int64? {
        guard !raw.isEmpty, let cleaned = stripValidUnderscores(raw) else { return nil }
        if cleaned != raw {
            let afterRawSign = raw.drop { $0 == "+" || $0 == "-" }
            if afterRawSign.hasPrefix("_")
                || raw.contains("x_") || raw.contains("X_")
                || raw.contains("o_") || raw.contains("O_")
                || raw.contains("b_") || raw.contains("B_")
            {
                return nil
            }
        }
        var signSlice = Substring(cleaned)
        var isNegative = false
        if signSlice.first == "-" {
            isNegative = true
            signSlice = signSlice.dropFirst()
        } else if signSlice.first == "+" {
            signSlice = signSlice.dropFirst()
        }
        if signSlice.hasPrefix("0x") || signSlice.hasPrefix("0X") {
            let hex = signSlice.dropFirst(2)
            guard !hex.isEmpty else { return nil }
            return Int64((isNegative ? "-" : "") + hex, radix: 16)
        }
        if signSlice.hasPrefix("0o") || signSlice.hasPrefix("0O") {
            let oct = signSlice.dropFirst(2)
            guard !oct.isEmpty else { return nil }
            return Int64((isNegative ? "-" : "") + oct, radix: 8)
        }
        if signSlice.hasPrefix("0b") || signSlice.hasPrefix("0B") {
            let bin = signSlice.dropFirst(2)
            guard !bin.isEmpty else { return nil }
            return Int64((isNegative ? "-" : "") + bin, radix: 2)
        }
        guard let first = signSlice.first, first.isASCII, first.isNumber else { return nil }
        if first == "0" && signSlice.count > 1 {
            return nil
        }
        guard signSlice.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int64(cleaned)
    }

    private static func parseYAMLFloat(_ raw: String, allowSpecial: Bool = false) -> Double? {
        if allowSpecial, raw.utf8.count <= 5 {
            switch raw.lowercased() {
            case ".inf", "+.inf": return .infinity
            case "-.inf": return -.infinity
            case ".nan": return .nan
            default: break
            }
        }
        guard let cleaned = stripValidUnderscores(raw) else { return nil }
        if cleaned != raw {
            if raw.contains("._") || raw.contains("_.")
                || raw.contains("e_") || raw.contains("E_")
                || raw.contains("_e") || raw.contains("_E")
                || raw.hasPrefix("-_") || raw.hasPrefix("+_")
            {
                return nil
            }
        }
        let hasDot = cleaned.contains(".")
        let hasSignedExp =
            cleaned.contains("e+") || cleaned.contains("e-") || cleaned.contains("E+")
            || cleaned.contains("E-")
        guard hasDot || hasSignedExp else { return nil }
        var body = Substring(cleaned)
        if body.first == "+" || body.first == "-" {
            body = body.dropFirst()
        }
        guard let first = body.first, (first.isASCII && first.isNumber) || first == "." else { return nil }
        if first == "0", body.count > 1 {
            let second = body[body.index(after: body.startIndex)]
            if second != "." && second != "e" && second != "E" {
                return nil
            }
        }
        guard let d = Double(cleaned), d.isFinite else { return nil }
        return d
    }

    // MARK: - Direct `CYaml` Streaming Emitter

    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
    }

    private static func isReservedAmbiguousWord(_ utf8: String.UTF8View) -> Bool {
        let n = utf8.count
        guard n >= 1 && n <= 5 else { return false }
        var b0: UInt8 = 0
        var b1: UInt8 = 0
        var b2: UInt8 = 0
        var b3: UInt8 = 0
        var b4: UInt8 = 0
        var idx = 0
        for byte in utf8 {
            let l = asciiLower(byte)
            switch idx {
            case 0: b0 = l
            case 1: b1 = l
            case 2: b2 = l
            case 3: b3 = l
            default: b4 = l
            }
            idx += 1
        }
        switch n {
        case 1:
            return b0 == UInt8(ascii: "~") || b0 == UInt8(ascii: "y") || b0 == UInt8(ascii: "n")
        case 2:
            return (b0 == UInt8(ascii: "n") && b1 == UInt8(ascii: "o"))
                || (b0 == UInt8(ascii: "o") && b1 == UInt8(ascii: "n"))
                || (b0 == UInt8(ascii: "<") && b1 == UInt8(ascii: "<"))
        case 3:
            return (b0 == UInt8(ascii: "y") && b1 == UInt8(ascii: "e") && b2 == UInt8(ascii: "s"))
                || (b0 == UInt8(ascii: "o") && b1 == UInt8(ascii: "f") && b2 == UInt8(ascii: "f"))
                || (b0 == UInt8(ascii: "n") && b1 == UInt8(ascii: "a") && b2 == UInt8(ascii: "n"))
                || (b0 == UInt8(ascii: "i") && b1 == UInt8(ascii: "n") && b2 == UInt8(ascii: "f"))
        case 4:
            return
                (b0 == UInt8(ascii: "n") && b1 == UInt8(ascii: "u") && b2 == UInt8(ascii: "l")
                && b3 == UInt8(ascii: "l"))
                || (b0 == UInt8(ascii: "t") && b1 == UInt8(ascii: "r") && b2 == UInt8(ascii: "u")
                    && b3 == UInt8(ascii: "e"))
                || (b0 == UInt8(ascii: ".") && b1 == UInt8(ascii: "n") && b2 == UInt8(ascii: "a")
                    && b3 == UInt8(ascii: "n"))
                || (b0 == UInt8(ascii: ".") && b1 == UInt8(ascii: "i") && b2 == UInt8(ascii: "n")
                    && b3 == UInt8(ascii: "f"))
        case 5:
            return
                (b0 == UInt8(ascii: "f") && b1 == UInt8(ascii: "a") && b2 == UInt8(ascii: "l")
                && b3 == UInt8(ascii: "s") && b4 == UInt8(ascii: "e"))
                || ((b0 == UInt8(ascii: "+") || b0 == UInt8(ascii: "-"))
                    && b1 == UInt8(ascii: ".") && b2 == UInt8(ascii: "i")
                    && b3 == UInt8(ascii: "n") && b4 == UInt8(ascii: "f"))
        default:
            return false
        }
    }

    private static func hasHTTPPrefix(_ utf8: String.UTF8View) -> Bool {
        guard utf8.count >= 7 else { return false }
        var iter = utf8.makeIterator()
        guard asciiLower(iter.next()!) == UInt8(ascii: "h"),
            asciiLower(iter.next()!) == UInt8(ascii: "t"),
            asciiLower(iter.next()!) == UInt8(ascii: "t"),
            asciiLower(iter.next()!) == UInt8(ascii: "p"),
            let fifth = iter.next()
        else { return false }
        if asciiLower(fifth) == UInt8(ascii: "s") {
            return iter.next() == UInt8(ascii: ":")
                && iter.next() == UInt8(ascii: "/")
                && iter.next() == UInt8(ascii: "/")
        }
        return fifth == UInt8(ascii: ":")
            && iter.next() == UInt8(ascii: "/")
            && iter.next() == UInt8(ascii: "/")
    }

    /// Zero-allocation fast-path scalar quoting check (`[4.6]`): skips `.lowercased()`, `Int64`, and `Double`
    /// for 99%+ of non-numeric rule/domain strings.
    private static func requiresDoubleQuoting(_ s: String) -> Bool {
        let utf8 = s.utf8
        guard let first = utf8.first, let last = utf8.last, utf8.count <= 512 else { return true }
        if first == 0x20 || last == 0x20 || last == UInt8(ascii: ":") { return true }
        switch first {
        case UInt8(ascii: "-"), UInt8(ascii: "?"), UInt8(ascii: ":"), UInt8(ascii: ","),
            UInt8(ascii: "["), UInt8(ascii: "]"), UInt8(ascii: "{"), UInt8(ascii: "}"),
            UInt8(ascii: "#"), UInt8(ascii: "&"), UInt8(ascii: "*"), UInt8(ascii: "!"),
            UInt8(ascii: "|"), UInt8(ascii: ">"), UInt8(ascii: "'"), UInt8(ascii: "\""),
            UInt8(ascii: "%"), UInt8(ascii: "@"), UInt8(ascii: "`"), UInt8(ascii: "~"),
            UInt8(ascii: "+"), UInt8(ascii: "."), UInt8(ascii: "="):
            return true
        default:
            break
        }
        if isReservedAmbiguousWord(utf8) { return true }

        if first >= UInt8(ascii: "0") && first <= UInt8(ascii: "9") {
            if first == UInt8(ascii: "0"), utf8.count >= 2 {
                let second = asciiLower(utf8[utf8.index(after: utf8.startIndex)])
                if second == UInt8(ascii: "x") || second == UInt8(ascii: "o") || second == UInt8(ascii: "b") {
                    return true
                }
            }
            if Int64(s) != nil || Double(s) != nil {
                return true
            }
            if utf8.contains(UInt8(ascii: "_")) {
                let stripped = s.replacingOccurrences(of: "_", with: "")
                if Int64(stripped) != nil || Double(stripped) != nil { return true }
            }
            if utf8.count >= 8, looksLikeYAMLTimestamp(utf8) {
                return true
            }
        }

        let isURL = hasHTTPPrefix(utf8)
        var prev: UInt8 = 0
        for b in utf8 {
            if b < 0x20 || b == 0x7F { return true }
            if b == UInt8(ascii: "\"") || b == UInt8(ascii: "'") || b == UInt8(ascii: "\\")
                || b == UInt8(ascii: "[") || b == UInt8(ascii: "]")
                || b == UInt8(ascii: "{") || b == UInt8(ascii: "}")
                || b == UInt8(ascii: "\t")
            {
                return true
            }
            if b == UInt8(ascii: ":") && !isURL {
                return true
            }
            if prev == UInt8(ascii: ":") && b == 0x20 { return true }
            if prev == UInt8(ascii: " ") && b == UInt8(ascii: "#") { return true }
            prev = b
        }
        return false
    }

    private static func looksLikeYAMLTimestamp(_ utf8: String.UTF8View) -> Bool {
        var iter = utf8.makeIterator()
        for _ in 0..<4 {
            guard let b = iter.next(), b >= 0x30 && b <= 0x39 else { return false }
        }
        guard iter.next() == UInt8(ascii: "-") else { return false }
        guard let m1 = iter.next(), m1 >= 0x30 && m1 <= 0x39,
            let nextAfterM1 = iter.next()
        else { return false }
        if nextAfterM1 == UInt8(ascii: "-") {
            guard let d1 = iter.next(), d1 >= 0x30 && d1 <= 0x39 else { return false }
            return true
        }
        guard nextAfterM1 >= 0x30 && nextAfterM1 <= 0x39,
            iter.next() == UInt8(ascii: "-"),
            let d1 = iter.next(), d1 >= 0x30 && d1 <= 0x39
        else { return false }
        return true
    }

    static func serialize(_ mapping: YAMLMapping) throws -> String {
        try serializeInternal(mapping, computeHashes: false, previewByteCap: nil).yaml
    }

    /// Serializes a compiled configuration and computes both full SHA-256 and structural hot-patch base SHA-256
    /// without relying on `libyaml` event-lookahead buffer offsets.
    static func serializeDocument(
        _ mapping: YAMLMapping,
        hotPatchExcludedTopKeys: Set<String> = ["mode", "log-level"],
        estimatedBytes: Int = 0
    ) throws -> SerializedDocument {
        let out = try serializeInternal(
            mapping,
            computeHashes: true,
            hotPatchExcludedTopKeys: hotPatchExcludedTopKeys,
            previewByteCap: nil,
            estimatedBytes: estimatedBytes)
        return SerializedDocument(
            yaml: out.yaml,
            sha256: out.sha256,
            hotPatchBaseSHA256: out.hotPatchBaseSHA256)
    }

    /// Bounded preview serializer that stops `libyaml` emission immediately once `maxPreviewBytes` is reached.
    static func serializePreview(
        _ mapping: YAMLMapping,
        maxPreviewBytes: Int
    ) throws -> (yaml: String, truncated: Bool) {
        let out = try serializeInternal(
            mapping,
            computeHashes: false,
            previewByteCap: max(64, maxPreviewBytes))
        return (out.yaml, out.truncatedPreview)
    }

    private struct BufferedSHA256 {
        private static let chunkCapacity = 4096
        private var hasher = SHA256()
        private var buffer: [UInt8] = []

        init() {
            buffer.reserveCapacity(Self.chunkCapacity)
        }

        mutating func feedByte(_ byte: UInt8) {
            if buffer.count == Self.chunkCapacity {
                flush()
            }
            buffer.append(byte)
        }

        mutating func feedUInt64LE(_ value: UInt64) {
            if buffer.count + 8 > Self.chunkCapacity {
                flush()
            }
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { raw in
                buffer.append(contentsOf: raw)
            }
        }

        mutating func feedString(_ s: String) {
            let utf8Count = s.utf8.count
            feedUInt64LE(UInt64(utf8Count))
            guard utf8Count > 0 else { return }
            if utf8Count >= Self.chunkCapacity {
                flush()
                var str = s
                str.withUTF8 { buf in
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
                }
                return
            }
            if buffer.count + utf8Count > Self.chunkCapacity {
                flush()
            }
            buffer.append(contentsOf: s.utf8)
        }

        private mutating func flush() {
            guard !buffer.isEmpty else { return }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: $0) }
            buffer.removeAll(keepingCapacity: true)
        }

        mutating func finalizeHex() -> String {
            flush()
            return HexEncoding.lowercaseHex(hasher.finalize(), count: 32)
        }
    }

    private static func hashStructuralValue(_ value: YAMLValue, into hasher: inout BufferedSHA256) {
        switch value {
        case .scalar(let s):
            switch s {
            case .null:
                hasher.feedByte(0x01)
            case .boolean(let b):
                hasher.feedByte(b ? 0x02 : 0x03)
            case .integer(let n):
                hasher.feedByte(0x04)
                hasher.feedUInt64LE(UInt64(bitPattern: n))
            case .decimal(let d):
                hasher.feedByte(0x05)
                hasher.feedUInt64LE(d.isNaN ? UInt64(0x7ff8_0000_0000_0000) : d.bitPattern)
            case .string(let str):
                hasher.feedByte(0x06)
                hasher.feedString(str)
            }
        case .sequence(let items):
            hasher.feedByte(0x10)
            hasher.feedUInt64LE(UInt64(items.count))
            for item in items {
                hashStructuralValue(item, into: &hasher)
            }
        case .mapping(let dict):
            hasher.feedByte(0x20)
            hasher.feedUInt64LE(UInt64(dict.count))
            for key in dict.keys.sorted() {
                hasher.feedString(key)
                hashStructuralValue(dict[key]!, into: &hasher)
            }
        }
    }

    private static func serializeInternal(
        _ mapping: YAMLMapping,
        computeHashes: Bool,
        hotPatchExcludedTopKeys: Set<String> = [],
        previewByteCap: Int?,
        estimatedBytes: Int = 0
    ) throws -> (
        yaml: String, sha256: String, hotPatchBaseSHA256: String, truncatedPreview: Bool
    ) {
        let initialCap = min(
            previewByteCap ?? maxBytes,
            max(256, max(estimatedBytes, mapping.count * 64)))
        let output = YAMLEmitterOutputBuffer(
            initialCapacity: initialCap,
            computeFullHash: computeHashes,
            previewByteCap: previewByteCap)
        var baseHasher = computeHashes ? BufferedSHA256() : nil

        var emitter = yaml_emitter_t()
        guard yaml_emitter_initialize(&emitter) == 1 else {
            throw AppError.invalidInput("Failed to initialize YAML emitter.")
        }
        defer { yaml_emitter_delete(&emitter) }

        yaml_emitter_set_encoding(&emitter, YAML_UTF8_ENCODING)
        yaml_emitter_set_unicode(&emitter, 1)
        yaml_emitter_set_indent(&emitter, 2)
        yaml_emitter_set_width(&emitter, -1)

        struct PreviewCutoffSignal: Error {}

        do {
            try withExtendedLifetime(output) {
                yaml_emitter_set_output(
                    &emitter, yamlEmitterWriteHandler, Unmanaged.passUnretained(output).toOpaque())

                func emit(_ event: inout yaml_event_t) throws {
                    guard yaml_emitter_emit(&emitter, &event) == 1 else {
                        if output.hitPreviewCap {
                            throw PreviewCutoffSignal()
                        }
                        if output.exceededLimit {
                            throw AppError.invalidInput("Serialized YAML exceeds size limit.")
                        }
                        let problem = emitter.problem.map { String(cString: $0) } ?? "YAML emission failed"
                        throw AppError.invalidInput("Failed to serialize YAML: \(problem)")
                    }
                    if output.hitPreviewCap {
                        throw PreviewCutoffSignal()
                    }
                }

                func emitScalarString(_ text: String, forceStyle: yaml_scalar_style_t? = nil) throws {
                    let style =
                        forceStyle
                        ?? (requiresDoubleQuoting(text)
                            ? YAML_DOUBLE_QUOTED_SCALAR_STYLE : YAML_PLAIN_SCALAR_STYLE)
                    var event = yaml_event_t()
                    let initialized: Int32
                    if text.isEmpty {
                        initialized = withUnsafePointer(to: Self.emptyByte) { ptr in
                            yaml_scalar_event_initialize(&event, nil, nil, ptr, 0, 1, 1, style)
                        }
                    } else {
                        initialized =
                            text.utf8.withContiguousStorageIfAvailable { buf in
                                guard let ptr = buf.baseAddress else { return 0 }
                                return yaml_scalar_event_initialize(
                                    &event, nil, nil, ptr, Int32(buf.count), 1, 1, style)
                            }
                            ?? {
                                let copy = Array(text.utf8)
                                return copy.withUnsafeBufferPointer { buf in
                                    guard let ptr = buf.baseAddress else { return 0 }
                                    return yaml_scalar_event_initialize(
                                        &event, nil, nil, ptr, Int32(buf.count), 1, 1, style)
                                }
                            }()
                    }
                    guard initialized == 1 else {
                        throw AppError.invalidInput("Failed to initialize YAML scalar.")
                    }
                    try emit(&event)
                }

                func emitValue(_ value: YAMLValue, isRootMapping: Bool = false) throws {
                    switch value {
                    case .scalar(let scalar):
                        switch scalar {
                        case .null:
                            try emitScalarString("null", forceStyle: YAML_PLAIN_SCALAR_STYLE)
                        case .boolean(let b):
                            try emitScalarString(b ? "true" : "false", forceStyle: YAML_PLAIN_SCALAR_STYLE)
                        case .integer(let i):
                            try emitScalarString(String(i), forceStyle: YAML_PLAIN_SCALAR_STYLE)
                        case .decimal(let d):
                            let formatted: String
                            if d.isNaN {
                                formatted = ".nan"
                            } else if d == .infinity {
                                formatted = ".inf"
                            } else if d == -.infinity {
                                formatted = "-.inf"
                            } else {
                                formatted = String(d)
                            }
                            try emitScalarString(formatted, forceStyle: YAML_PLAIN_SCALAR_STYLE)
                        case .string(let s):
                            try emitScalarString(s)
                        }

                    case .sequence(let items):
                        var startEvent = yaml_event_t()
                        let seqStyle = items.isEmpty ? YAML_FLOW_SEQUENCE_STYLE : YAML_BLOCK_SEQUENCE_STYLE
                        guard yaml_sequence_start_event_initialize(&startEvent, nil, nil, 1, seqStyle) == 1
                        else {
                            throw AppError.invalidInput("Failed to initialize YAML sequence.")
                        }
                        try emit(&startEvent)
                        for item in items {
                            try emitValue(item)
                        }
                        var endEvent = yaml_event_t()
                        guard yaml_sequence_end_event_initialize(&endEvent) == 1 else {
                            throw AppError.invalidInput("Failed to finalize YAML sequence.")
                        }
                        try emit(&endEvent)

                    case .mapping(let dict):
                        var startEvent = yaml_event_t()
                        let mapStyle = dict.isEmpty ? YAML_FLOW_MAPPING_STYLE : YAML_BLOCK_MAPPING_STYLE
                        guard yaml_mapping_start_event_initialize(&startEvent, nil, nil, 1, mapStyle) == 1
                        else {
                            throw AppError.invalidInput("Failed to initialize YAML mapping.")
                        }
                        try emit(&startEvent)
                        for key in dict.keys.sorted() {
                            let val = dict[key]!
                            if isRootMapping, var hasher = baseHasher,
                                !hotPatchExcludedTopKeys.contains(key)
                            {
                                hasher.feedString(key)
                                hashStructuralValue(val, into: &hasher)
                                baseHasher = hasher
                            }
                            try emitScalarString(key)
                            try emitValue(val)
                        }
                        var endEvent = yaml_event_t()
                        guard yaml_mapping_end_event_initialize(&endEvent) == 1 else {
                            throw AppError.invalidInput("Failed to finalize YAML mapping.")
                        }
                        try emit(&endEvent)
                    }
                }

                var streamStart = yaml_event_t()
                guard yaml_stream_start_event_initialize(&streamStart, YAML_UTF8_ENCODING) == 1 else {
                    throw AppError.invalidInput("Failed to start YAML stream.")
                }
                try emit(&streamStart)

                var docStart = yaml_event_t()
                guard yaml_document_start_event_initialize(&docStart, nil, nil, nil, 1) == 1 else {
                    throw AppError.invalidInput("Failed to start YAML document.")
                }
                try emit(&docStart)

                try emitValue(.mapping(mapping), isRootMapping: true)

                var docEnd = yaml_event_t()
                guard yaml_document_end_event_initialize(&docEnd, 1) == 1 else {
                    throw AppError.invalidInput("Failed to finish YAML document.")
                }
                try emit(&docEnd)

                var streamEnd = yaml_event_t()
                guard yaml_stream_end_event_initialize(&streamEnd) == 1 else {
                    throw AppError.invalidInput("Failed to finish YAML stream.")
                }
                try emit(&streamEnd)
            }
        } catch is PreviewCutoffSignal {
            let rawText = String(decoding: output.bytes, as: UTF8.self)
            let clean = UTF8Truncator.truncate(rawText, maxBytes: previewByteCap ?? rawText.utf8.count)
            return (clean, "", "", true)
        }

        let text = String(decoding: output.bytes, as: UTF8.self)
        let fullHex = output.finalizeFullHash()
        let baseHex = baseHasher?.finalizeHex() ?? ""
        return (text, fullHex, baseHex, false)
    }

    // MARK: - Deterministic Multi-Tier Override Merge (`key -> key! -> +key -> key+`)

    private enum MergeOperation {
        case forceReplace(String)
        case normal(String)
        case prepend(String)
        case append(String)
    }

    private static func unwrapEscapedKey(_ raw: String) -> String {
        if raw.count >= 2, raw.hasPrefix("<"), raw.hasSuffix(">") {
            return String(raw.dropFirst().dropLast())
        }
        return raw
    }

    private static func parseMergeOperation(for rawKey: String) -> MergeOperation {
        if rawKey.count >= 2, rawKey.hasPrefix("<"), rawKey.hasSuffix(">") {
            return .normal(String(rawKey.dropFirst().dropLast()))
        }
        if rawKey.count > 1, rawKey.hasSuffix("!") {
            return .forceReplace(unwrapEscapedKey(String(rawKey.dropLast())))
        }
        if rawKey.count > 1, rawKey.hasPrefix("+"), !rawKey.hasPrefix("+.") {
            return .prepend(unwrapEscapedKey(String(rawKey.dropFirst())))
        }
        if rawKey.count > 1, rawKey.hasSuffix("+"), !rawKey.lowercased().hasPrefix("regexp:") {
            return .append(unwrapEscapedKey(String(rawKey.dropLast())))
        }
        return .normal(rawKey)
    }

    private enum NormalMergeAccumulator {
        case value(YAMLValue?)
        case mappingChain(baseMap: YAMLMapping, children: [YAMLMapping])

        static func initial(from existing: YAMLValue?) -> Self {
            if case .mapping(let map) = existing {
                return .mappingChain(baseMap: map, children: [])
            }
            return .value(existing)
        }

        mutating func apply(_ incoming: YAMLValue) {
            switch incoming {
            case .scalar(.null):
                self = .value(nil)
            case .mapping(let right):
                switch self {
                case .mappingChain(let baseMap, var children):
                    children.append(right)
                    self = .mappingChain(baseMap: baseMap, children: children)
                case .value:
                    self = .mappingChain(baseMap: [:], children: [right])
                }
            default:
                self = .value(incoming)
            }
        }

        func resolve() -> YAMLValue? {
            switch self {
            case .value(let maybeVal):
                return maybeVal
            case .mappingChain(let baseMap, let children):
                if children.isEmpty {
                    return .mapping(baseMap)
                }
                return .mapping(YAMLCodec.merge(baseMap, overlays: children))
            }
        }
    }

    static func merge(_ base: YAMLMapping, overlay: YAMLMapping) -> YAMLMapping {
        merge(base, overlays: [overlay])
    }

    /// Deterministic four-stage override merge (`key -> key! -> +key -> key+`):
    /// 1. `key`: merges across overlays starting from `base[key]` (deep-merges mappings, replaces sequences/scalars, `null` deletes).
    /// 2. `key!`: discards `base[key]` and all Stage-1 `key` entries, then merges all `key!` entries across overlays from a blank base using the exact same rules as Stage 1 (nested `+key`/`key+` inside `key!` mappings remain fully supported even without a base array).
    /// 3. `+key`: prepends sequence items to the top of the resolved Stage-1/2 base (`null` is a safe no-op).
    /// 4. `key+`: appends sequence items to the bottom of the resolved base (`null` is a safe no-op).
    static func merge(_ base: YAMLMapping, overlays: [YAMLMapping]) -> YAMLMapping {
        guard !overlays.isEmpty else { return base }
        var result = base

        var normalAccumulators: [String: NormalMergeAccumulator] = [:]
        var forceAccumulators: [String: NormalMergeAccumulator] = [:]
        var prepends: [(String, YAMLValue)] = []
        var appends: [(String, YAMLValue)] = []

        for overlay in overlays {
            for key in overlay.keys.sorted() {
                guard let value = overlay[key] else { continue }
                switch parseMergeOperation(for: key) {
                case .normal(let target):
                    var acc = normalAccumulators[target] ?? .initial(from: result[target])
                    acc.apply(value)
                    normalAccumulators[target] = acc
                case .forceReplace(let target):
                    var acc = forceAccumulators[target] ?? .initial(from: nil)
                    acc.apply(value)
                    forceAccumulators[target] = acc
                case .prepend(let target):
                    prepends.append((target, value))
                case .append(let target):
                    appends.append((target, value))
                }
            }
        }

        // Stage 1: `key` (skipped when any overlay declares Stage-2 `key!` for `target`)
        for target in normalAccumulators.keys.sorted() where forceAccumulators[target] == nil {
            if let resolved = normalAccumulators[target]?.resolve() {
                result[target] = resolved
            } else {
                result.removeValue(forKey: target)
            }
        }

        // Stage 2: `key!` (discards subscription base & Stage-1 `key`, merging all `key!` entries from blank base)
        for target in forceAccumulators.keys.sorted() {
            if let resolved = forceAccumulators[target]?.resolve() {
                result[target] = resolved
            } else {
                result.removeValue(forKey: target)
            }
        }

        // Stage 3: `+key` (prepend to top of resolved base; `null` is a safe no-op)
        for (target, value) in prepends {
            if case .sequence(let incoming) = value {
                if case .sequence(let existing) = result[target] {
                    result[target] = .sequence(incoming + existing)
                } else {
                    result[target] = .sequence(incoming)
                }
            } else if case .scalar(.null) = value {
                continue
            } else if case .mapping(let right) = value {
                if case .mapping(let existing) = result[target] {
                    result[target] = .mapping(merge(existing, overlays: [right]))
                } else {
                    result[target] = .mapping(merge([:], overlays: [right]))
                }
            } else {
                result[target] = value
            }
        }

        // Stage 4: `key+` (append to bottom of resolved base; `null` is a safe no-op)
        for (target, value) in appends {
            if case .sequence(let incoming) = value {
                if case .sequence(let existing) = result[target] {
                    result[target] = .sequence(existing + incoming)
                } else {
                    result[target] = .sequence(incoming)
                }
            } else if case .scalar(.null) = value {
                continue
            } else if case .mapping(let right) = value {
                if case .mapping(let existing) = result[target] {
                    result[target] = .mapping(merge(existing, overlays: [right]))
                } else {
                    result[target] = .mapping(merge([:], overlays: [right]))
                }
            } else {
                result[target] = value
            }
        }

        return result
    }
}

private final class YAMLEmitterOutputBuffer {
    var bytes: [UInt8] = []
    var exceededLimit = false
    var hitPreviewCap = false

    private let previewByteCap: Int?
    private var fullHasher: SHA256?

    init(initialCapacity: Int = 4096, computeFullHash: Bool = false, previewByteCap: Int? = nil) {
        self.previewByteCap = previewByteCap
        if computeFullHash {
            self.fullHasher = SHA256()
        }
        bytes.reserveCapacity(initialCapacity)
    }

    func append(_ chunk: UnsafeBufferPointer<UInt8>) -> Bool {
        if bytes.count + chunk.count > YAMLCodec.maxBytes {
            exceededLimit = true
            return false
        }
        if let cap = previewByteCap, bytes.count + chunk.count >= cap {
            let take = max(0, cap - bytes.count)
            if take > 0 {
                bytes.append(contentsOf: chunk.prefix(take))
            }
            hitPreviewCap = true
            return false
        }
        bytes.append(contentsOf: chunk)
        if fullHasher != nil, !chunk.isEmpty {
            fullHasher?.update(bufferPointer: UnsafeRawBufferPointer(chunk))
        }
        return true
    }

    func finalizeFullHash() -> String {
        guard let fullHasher else { return "" }
        return HexEncoding.lowercaseHex(fullHasher.finalize(), count: 32)
    }
}

private func yamlEmitterWriteHandler(
    context: UnsafeMutableRawPointer?,
    buffer: UnsafeMutablePointer<UInt8>?,
    size: Int
) -> Int32 {
    guard let context, let buffer else { return 0 }
    let box = Unmanaged<YAMLEmitterOutputBuffer>.fromOpaque(context).takeUnretainedValue()
    if size == 0 { return 1 }
    return box.append(UnsafeBufferPointer(start: buffer, count: size)) ? 1 : 0
}

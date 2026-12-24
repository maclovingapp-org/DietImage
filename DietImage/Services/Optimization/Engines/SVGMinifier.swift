import Foundation
import os

/// Native SVG optimizer. It parses with external entity loading disabled,
/// refuses documents that reference external resources, and applies only
/// transformations that preserve rendering. Precision reduction (lossy) is
/// optional and every result is render-compared before acceptance.
public enum SVGMinifier {
    public struct Options: Sendable, Hashable {
        public var removeComments: Bool
        public var removeMetadataElement: Bool
        public var removeEditorData: Bool
        public var removeXMLDeclaration: Bool
        /// Decimal places for lossy rounding; nil = exact (lossless).
        public var precision: Int?

        public init(removeComments: Bool = true, removeMetadataElement: Bool = true, removeEditorData: Bool = true,
                    removeXMLDeclaration: Bool = true, precision: Int? = nil) {
            self.removeComments = removeComments
            self.removeMetadataElement = removeMetadataElement
            self.removeEditorData = removeEditorData
            self.removeXMLDeclaration = removeXMLDeclaration
            self.precision = precision
        }
    }

    public enum MinifyError: Error, Sendable, Equatable {
        case malformed(String)
        case notSVG
        case externalReferences
        case entityDeclarations
    }

    /// Namespaces written by editors that never affect rendering.
    static let editorNamespaces: Set<String> = [
        "http://www.inkscape.org/namespaces/inkscape",
        "http://sodipodi.sourceforge.net/DTD/sodipodi-0.dtd",
        "http://www.bohemiancoding.com/sketch/ns",
        "http://ns.adobe.com/AdobeIllustrator/10.0/",
        "http://ns.adobe.com/AdobeSVGViewerExtensions/3.0/",
        "http://ns.adobe.com/Extensibility/1.0/",
        "http://ns.adobe.com/Flows/1.0/",
        "http://ns.adobe.com/ImageReplacement/1.0/",
        "http://ns.adobe.com/GenericCustomNamespace/1.0/",
        "http://ns.adobe.com/XPath/1.0/",
        "http://ns.adobe.com/SaveForWeb/1.0/",
        "http://ns.adobe.com/Variables/1.0/",
        "http://ns.adobe.com/Graphs/1.0/",
        "http://www.serif.com/",
        "http://www.figma.com/figma/ns",
        "http://www.vectornator.io",
    ]

    static let whitespaceSensitive: Set<String> = ["text", "tspan", "textPath", "style", "script", "title", "desc", "pre",
                                                    // HTML inside: spaces between inline elements matter.
                                                    "foreignObject"]
    static let colorAttributes: Set<String> = ["fill", "stroke", "stop-color", "flood-color", "lighting-color", "color"]
    static let numericAttributes: Set<String> = ["x", "y", "x1", "y1", "x2", "y2", "cx", "cy", "r", "rx", "ry", "width",
                                                  "height", "stroke-width", "opacity", "fill-opacity", "stroke-opacity",
                                                  "offset", "fx", "fy", "stop-opacity", "font-size"]

    // MARK: - Security checks

    /// Rejects DTD entity declarations (billion-laughs / XXE vectors).
    public static func containsEntityDeclarations(_ text: String) -> Bool {
        text.range(of: "<!ENTITY", options: .caseInsensitive) != nil
    }

    /// Deepest element nesting accepted (libxml2's own default). The XML and SVG
    /// frameworks recurse per level, so thousands of levels overflow the stack.
    static let maximumDepth = 256

    /// Checks nesting on the raw bytes, before any recursive parser sees them.
    static func isNestedTooDeeply(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes -> Bool in
            let end = bytes.count
            var index = 0, depth = 0
            func skip(past terminator: StaticString) {
                let length = terminator.utf8CodeUnitCount
                while index + length <= end, memcmp(bytes.baseAddress! + index, terminator.utf8Start, length) != 0 { index += 1 }
                index = min(end, index + length)
            }
            func starts(with prefix: StaticString) -> Bool {
                index + prefix.utf8CodeUnitCount <= end
                    && memcmp(bytes.baseAddress! + index, prefix.utf8Start, prefix.utf8CodeUnitCount) == 0
            }
            while index < end {
                guard bytes[index] == UInt8(ascii: "<") else { index += 1; continue }
                if starts(with: "<!--") { skip(past: "-->"); continue }
                if starts(with: "<![CDATA[") { skip(past: "]]>"); continue }
                if starts(with: "<?") { skip(past: "?>"); continue }
                if starts(with: "</") { depth -= 1; skip(past: ">"); continue }
                let isElement = !starts(with: "<!")
                index += 1
                var quote: UInt8 = 0, previous: UInt8 = 0
                while index < end {
                    let byte = bytes[index]
                    index += 1
                    if quote != 0 {
                        if byte == quote { quote = 0 }
                    } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                        quote = byte
                    } else if byte == UInt8(ascii: ">") {
                        break
                    }
                    previous = byte
                }
                if isElement, previous != UInt8(ascii: "/") {
                    depth += 1
                    if depth > maximumDepth { return true }
                }
            }
            return false
        }
    }

    /// True when the document references anything outside itself.
    public static func hasExternalReferences(_ document: XMLDocument) -> Bool {
        guard let root = document.rootElement() else { return false }
        if let children = document.children,
           children.contains(where: { $0.kind == .processingInstruction && ($0.name ?? "").hasPrefix("xml-stylesheet") }) {
            return true
        }
        var stack: [XMLElement] = [root]
        while let element = stack.popLast() {
            for attribute in element.attributes ?? [] {
                let name = attribute.localName ?? attribute.name ?? ""
                let value = (attribute.stringValue ?? "").trimmingCharacters(in: .whitespaces)
                if name == "href" || name == "src" {
                    if !value.isEmpty && !value.hasPrefix("#") && !value.lowercased().hasPrefix("data:") { return true }
                }
                if name == "style" && styleReferencesExternal(value) { return true }
                if value.range(of: #"url\(\s*['"]?(?!#)(?!data:)[^)]+\)"#, options: .regularExpression) != nil
                    && !value.contains("url(#") {
                    return true
                }
            }
            if element.localName == "style", styleReferencesExternal(element.stringValue ?? "") { return true }
            stack.append(contentsOf: (element.children ?? []).compactMap { $0 as? XMLElement })
        }
        return false
    }

    static func styleReferencesExternal(_ css: String) -> Bool {
        if css.range(of: "@import", options: .caseInsensitive) != nil { return true }
        let pattern = #"url\(\s*['"]?([^)'"]*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(css.startIndex..., in: css)
        for match in regex.matches(in: css, range: range) {
            guard let valueRange = Range(match.range(at: 1), in: css) else { continue }
            let target = css[valueRange].trimmingCharacters(in: .whitespaces)
            if !target.hasPrefix("#") && !target.lowercased().hasPrefix("data:") { return true }
        }
        return false
    }

    public static func parse(_ data: Data) throws -> XMLDocument {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            throw MinifyError.malformed("unsupported text encoding")
        }
        if containsEntityDeclarations(text) { throw MinifyError.entityDeclarations }
        if isNestedTooDeeply(data) { throw MinifyError.malformed("elements are nested too deeply") }
        let document: XMLDocument
        do {
            document = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever, .nodePreserveCDATA,
                                                             .nodePreserveWhitespace])
        } catch {
            throw MinifyError.malformed(error.localizedDescription)
        }
        guard let root = document.rootElement(), root.localName == "svg" else { throw MinifyError.notSVG }
        return document
    }

    // MARK: - Minification

    /// Runs on its own thread: `process` recurses per nesting level, and the
    /// 512 KB stacks of Swift's concurrency threads don't fit `maximumDepth` levels.
    public static func minify(_ data: Data, options: Options, keepCopyright: Bool = false) throws -> Data {
        let result = OSAllocatedUnfairLock<Result<Data, any Error>?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            let outcome = Result { try autoreleasepool { try minifyRecursively(data, options: options, keepCopyright: keepCopyright) } }
            result.withLock { $0 = outcome }
            done.signal()
        }
        thread.stackSize = 16 << 20
        thread.qualityOfService = Thread.current.qualityOfService
        thread.start()
        done.wait()
        return try result.withLock { $0 }!.get()
    }

    private static func minifyRecursively(_ data: Data, options: Options, keepCopyright: Bool) throws -> Data {
        let document = try parse(data)
        if hasExternalReferences(document) { throw MinifyError.externalReferences }
        guard let root = document.rootElement() else { throw MinifyError.notSVG }

        // Document-level nodes: comments, processing instructions, DOCTYPE.
        if let children = document.children {
            for (index, node) in children.enumerated().reversed() {
                if node.kind == .comment && options.removeComments { document.removeChild(at: index) }
            }
        }
        document.dtd = nil

        let editorPrefixes = collectEditorPrefixes(root)
        process(element: root, options: options, editorPrefixes: editorPrefixes, preserveSpace: false,
                keepCopyright: keepCopyright)
        if options.removeEditorData { removeNamespaceDeclarations(root, prefixes: editorPrefixes) }

        var output = root.xmlString(options: [.nodeCompactEmptyElement])
        if !options.removeXMLDeclaration {
            output = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" + output
        }
        return Data(output.utf8)
    }

    static func collectEditorPrefixes(_ root: XMLElement) -> Set<String> {
        var prefixes = Set<String>()
        for namespace in root.namespaces ?? [] {
            if let uri = namespace.stringValue, editorNamespaces.contains(uri), let name = namespace.name, !name.isEmpty {
                prefixes.insert(name)
            }
        }
        return prefixes
    }

    static func removeNamespaceDeclarations(_ root: XMLElement, prefixes: Set<String>) {
        for prefix in prefixes { root.removeNamespace(forPrefix: prefix) }
    }

    static func isEditorNode(_ node: XMLNode, editorPrefixes: Set<String>) -> Bool {
        guard let name = node.name, let colon = name.firstIndex(of: ":") else { return false }
        return editorPrefixes.contains(String(name[..<colon]))
    }

    static func process(element: XMLElement, options: Options, editorPrefixes: Set<String>, preserveSpace: Bool,
                        keepCopyright: Bool) {
        var preserve = preserveSpace
        if let space = element.attribute(forName: "xml:space")?.stringValue { preserve = space == "preserve" }
        let localName = element.localName ?? ""
        let sensitive = preserve || whitespaceSensitive.contains(localName)

        // Attributes.
        for attribute in element.attributes ?? [] {
            let name = attribute.name ?? ""
            if options.removeEditorData, isEditorNode(attribute, editorPrefixes: editorPrefixes) {
                element.removeAttribute(forName: name)
                continue
            }
            if options.removeEditorData, name.hasPrefix("data-name") {
                element.removeAttribute(forName: name)
                continue
            }
            guard var value = attribute.stringValue else { continue }
            let local = attribute.localName ?? name
            if colorAttributes.contains(local) { value = shortenColor(value) }
            if local == "d" { value = minifyPathData(value, precision: options.precision) }
            if local == "points" { value = minifyNumberList(value, precision: options.precision) }
            if local == "viewBox" { value = minifyNumberList(value, precision: nil) }
            if local == "transform" || local == "gradientTransform" || local == "patternTransform" {
                value = minifyTransform(value, precision: options.precision)
            }
            if numericAttributes.contains(local) { value = minifyStandaloneNumber(value, precision: options.precision) }
            if local == "style" { value = minifyStyle(value) }
            attribute.stringValue = value
        }

        // Children.
        guard let children = element.children else { return }
        for index in stride(from: children.count - 1, through: 0, by: -1) {
            let child = children[index]
            switch child.kind {
            case .comment:
                if options.removeComments { element.removeChild(at: index) }
            case .processingInstruction:
                element.removeChild(at: index)
            case .text:
                guard !sensitive else { continue }
                let text = child.stringValue ?? ""
                if text.allSatisfy({ $0.isWhitespace }) { element.removeChild(at: index) }
            case .element:
                guard let childElement = child as? XMLElement else { continue }
                let childName = childElement.localName ?? ""
                if options.removeEditorData, isEditorNode(childElement, editorPrefixes: editorPrefixes) {
                    element.removeChild(at: index)
                    continue
                }
                if options.removeMetadataElement, childName == "metadata" {
                    let text = childElement.xmlString
                    let hasRights = text.contains("dc:rights") || text.contains("cc:license") || text.contains("dc:creator")
                    if !(keepCopyright && hasRights) {
                        element.removeChild(at: index)
                        continue
                    }
                }
                process(element: childElement, options: options, editorPrefixes: editorPrefixes, preserveSpace: sensitive,
                        keepCopyright: keepCopyright)
                // Drop empty, attribute-less groups and empty defs.
                if (childName == "g" || childName == "defs"), (childElement.children ?? []).isEmpty,
                   (childElement.attributes ?? []).isEmpty {
                    element.removeChild(at: index)
                }
            default:
                break
            }
        }
    }

    // MARK: - Value minification (exact unless precision is set)

    static let namedShortColors: [String: String] = [
        "#ff0000": "red", "#d2b48c": "tan", "#f0ffff": "azure", "#f5f5dc": "beige", "#ffe4c4": "bisque",
        "#a52a2a": "brown", "#ff7f50": "coral", "#ffd700": "gold", "#808080": "gray", "#008000": "green",
        "#4b0082": "indigo", "#fffff0": "ivory", "#f0e68c": "khaki", "#faf0e6": "linen", "#800000": "maroon",
        "#000080": "navy", "#808000": "olive", "#ffa500": "orange", "#da70d6": "orchid", "#cd853f": "peru",
        "#ffc0cb": "pink", "#dda0dd": "plum", "#800080": "purple", "#fa8072": "salmon", "#a0522d": "sienna",
        "#c0c0c0": "silver", "#fffafa": "snow", "#008080": "teal", "#ff6347": "tomato", "#ee82ee": "violet",
        "#f5deb3": "wheat",
    ]

    static func shortenColor(_ value: String) -> String {
        var color = value.trimmingCharacters(in: .whitespaces)
        let lower = color.lowercased()
        if let match = lower.wholeMatch(of: /rgb\(\s*(\d{1,3})\s*,\s*(\d{1,3})\s*,\s*(\d{1,3})\s*\)/),
           let r = Int(match.1), let g = Int(match.2), let b = Int(match.3), r <= 255, g <= 255, b <= 255 {
            color = String(format: "#%02x%02x%02x", r, g, b)
        } else if lower.hasPrefix("#") {
            color = lower
        } else {
            return value
        }
        if let named = namedShortColors[color], named.count < color.count { return named }
        if color.count == 7 {
            let chars = Array(color)
            if chars[1] == chars[2] && chars[3] == chars[4] && chars[5] == chars[6] {
                return "#" + String([chars[1], chars[3], chars[5]])
            }
        }
        return color
    }

    /// Formats a number: exact textual shortening, or rounding when precision is set.
    static func formatNumber(_ token: Substring, precision: Int?) -> String {
        guard var value = Double(token) else { return String(token) }
        if let precision {
            let factor = pow(10.0, Double(precision))
            value = (value * factor).rounded() / factor
            if value == 0 { return "0" }
            var text = String(format: "%.\(precision)f", value)
            text = trimNumber(text)
            return text
        }
        return trimNumber(String(token))
    }

    /// Exact textual shortening: "+1.500" → "1.5", "0.5" → ".5", "-0.50" → "-.5", "1e+2" kept.
    static func trimNumber(_ text: String) -> String {
        var number = text
        if number.hasPrefix("+") { number.removeFirst() }
        if number.lowercased().contains("e") { return number }
        if number.contains(".") {
            while number.hasSuffix("0") { number.removeLast() }
            if number.hasSuffix(".") { number.removeLast() }
        }
        var negative = false
        if number.hasPrefix("-") {
            negative = true
            number.removeFirst()
        }
        while number.count > 1, number.hasPrefix("0"), !number.hasPrefix("0.") { number.removeFirst() }
        if number.hasPrefix("0.") { number.removeFirst() }
        if number.isEmpty || number == "0" { return "0" }
        return (negative ? "-" : "") + number
    }

    static var numberPattern: Regex<Substring> { /[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?/ }

    static func minifyStandaloneNumber(_ value: String, precision: Int?) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if let match = trimmed.wholeMatch(of: numberPattern) { return formatNumber(match.output, precision: precision) }
        // Units such as "12px" or "50%": shorten the number part only.
        if let match = trimmed.firstMatch(of: numberPattern), match.range.lowerBound == trimmed.startIndex {
            let unit = trimmed[match.range.upperBound...]
            if unit.allSatisfy({ $0.isLetter || $0 == "%" }) {
                return formatNumber(match.output, precision: precision) + unit
            }
        }
        return value
    }

    static func minifyNumberList(_ value: String, precision: Int?) -> String {
        let numbers = value.matches(of: numberPattern).map { formatNumber($0.output, precision: precision) }
        guard !numbers.isEmpty else { return value }
        // Verify the list consisted only of numbers and separators.
        let stripped = value.replacing(numberPattern, with: "")
        guard stripped.allSatisfy({ $0.isWhitespace || $0 == "," }) else { return value }
        return joinNumbers(numbers)
    }

    /// Joins numbers with the fewest separators: a space is omitted before a
    /// negative sign or before a leading "." when the previous number already
    /// contains a decimal point.
    static func joinNumbers(_ numbers: [String]) -> String {
        var output = ""
        var previous: String?
        for number in numbers {
            if let previous {
                let needsSpace = !(number.hasPrefix("-") || (number.hasPrefix(".") && previous.contains(".")
                    && !previous.lowercased().contains("e")))
                if needsSpace { output += " " }
            }
            output += number
            previous = number
        }
        return output
    }

    static func minifyPathData(_ value: String, precision: Int?) -> String {
        // Arc flags may legally be written without separators ("a1 1 0 00 1 1"),
        // which a generic number tokenizer would misread. Paths with arcs are
        // kept exactly as written.
        if value.contains(where: { $0 == "A" || $0 == "a" }) {
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var output = ""
        var numbers: [String] = []
        var index = value.startIndex
        func flush() {
            output += joinNumbers(numbers)
            numbers.removeAll()
        }
        while index < value.endIndex {
            let character = value[index]
            if character.isWhitespace || character == "," {
                index = value.index(after: index)
                continue
            }
            if "MmZzLlHhVvCcSsQqTt".contains(character) {
                flush()
                output.append(character)
                index = value.index(after: index)
                continue
            }
            let rest = value[index...]
            guard let match = rest.prefixMatch(of: numberPattern) else { return value }
            numbers.append(formatNumber(match.output, precision: precision))
            index = match.range.upperBound
        }
        flush()
        return output
    }

    static func minifyTransform(_ value: String, precision: Int?) -> String {
        let pattern = /([a-zA-Z]+)\s*\(([^)]*)\)/
        var output = ""
        var consumed = value.startIndex
        for match in value.matches(of: pattern) {
            let between = value[consumed..<match.range.lowerBound]
            guard between.allSatisfy({ $0.isWhitespace || $0 == "," }) else { return value }
            if !output.isEmpty { output += " " }
            output += match.output.1 + "(" + minifyNumberList(String(match.output.2), precision: precision) + ")"
            consumed = match.range.upperBound
        }
        guard value[consumed...].allSatisfy({ $0.isWhitespace }) , !output.isEmpty else { return value }
        return output
    }

    static func minifyStyle(_ value: String) -> String {
        let declarations = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var parts: [String] = []
        for declaration in declarations {
            guard let colon = declaration.firstIndex(of: ":") else { return value }
            let property = declaration[..<colon].trimmingCharacters(in: .whitespaces)
            var propertyValue = declaration[declaration.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if colorAttributes.contains(property) { propertyValue = shortenColor(propertyValue) }
            parts.append(property + ":" + propertyValue)
        }
        return parts.joined(separator: ";")
    }
}

/// Lightweight SVG analysis for the inspector.
public enum SVGAnalyzer {
    public static func analyze(url: URL, fileSize: Int64) throws -> ImageAnalysis {
        let data = try Data(contentsOf: url)
        var analysis = ImageAnalysis(format: .svg, fileSize: fileSize)
        analysis.hasAlpha = true
        analysis.isLosslessEncoding = true
        do {
            let document = try SVGMinifier.parse(data)
            analysis.hasExternalReferences = SVGMinifier.hasExternalReferences(document)
            if let root = document.rootElement() {
                let size = intrinsicSize(root)
                analysis.pixelWidth = Int(min(size.width.rounded(), 1_000_000_000))
                analysis.pixelHeight = Int(min(size.height.rounded(), 1_000_000_000))
                let text = root.xmlString
                if text.contains("<metadata") || text.contains("<!--") { analysis.presentMetadata.insert(.commentsAndHistory) }
                if text.contains("dc:rights") || text.contains("dc:creator") { analysis.presentMetadata.insert(.copyrightAndAuthorship) }
                analysis.frameCount = 1
            }
        } catch SVGMinifier.MinifyError.entityDeclarations {
            throw ItemFailure(kind: .corrupt, message: "The SVG declares XML entities, which Diet Image refuses for safety.",
                              recovery: "Re-export the SVG without a DOCTYPE entity section.")
        } catch {
            throw ItemFailure(kind: .corrupt, message: "The SVG isn't well-formed XML.",
                              recovery: "Open it in a vector editor and re-export it.")
        }
        return analysis
    }

    public static func intrinsicSize(_ root: XMLElement) -> CGSize {
        func length(_ name: String) -> Double? {
            guard let text = root.attribute(forName: name)?.stringValue?.trimmingCharacters(in: .whitespaces),
                  !text.hasSuffix("%") else { return nil }
            let number = text.prefix { $0.isNumber || $0 == "." || $0 == "-" }
            return Double(number).flatMap { $0.isFinite ? $0 : nil }
        }
        if let width = length("width"), let height = length("height"), width > 0, height > 0 {
            return CGSize(width: width, height: height)
        }
        if let viewBox = root.attribute(forName: "viewBox")?.stringValue {
            let parts = viewBox.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
            if parts.count == 4, parts[2] > 0, parts[3] > 0, parts[2].isFinite, parts[3].isFinite { return CGSize(width: parts[2], height: parts[3]) }
        }
        return CGSize(width: 300, height: 150)
    }
}

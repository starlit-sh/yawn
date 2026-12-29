import Foundation

/// Edits JSON as text, so everything Yawn doesn't own keeps its exact order, spacing and numbers.
/// Only made from text that JSONSerialization already accepted, so the scanner can stay simple.
struct JSONText {
    final class Node {
        /// `range` is the value. `start` is where its key begins, or the value itself if it has no key.
        var range = 0..<0, start = 0
        var key: String?
        var children: [Node] = []
        var opening: UInt8 = 0
        var isObject: Bool { opening == UInt8(ascii: "{") }
        var isArray: Bool { opening == UInt8(ascii: "[") }
        subscript(key: String) -> Node? { isObject ? children.last { $0.key == key } : nil }
    }

    /// What it was made from, before any change.
    let source: Data
    private(set) var bytes: [UInt8]
    private(set) var root = Node()

    init?(_ source: Data) {
        // To Claude Code, an empty file just has no settings in it.
        let data = source.allSatisfy(Self.isSpace) ? Data("{}\n".utf8) : source
        // JSONSerialization also reads UTF-16, which is full of zero bytes. JSON in UTF-8 never has any.
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil, (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return nil }
        self.source = source
        bytes = Array(data)
        guard bytes.first(where: { !Self.isSpace($0) }) == UInt8(ascii: "{") else { return nil }
        scan()
    }

    var data: Data { Data(bytes) }

    /// Whether a comma comes after the last entry of an object or array. JSONSerialization allows that, but Claude Code doesn't.
    var hasExtraComma: Bool { hasExtraComma(root) }

    static func quoted(_ text: String) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
    }

    func string(_ node: Node?) -> String? {
        guard let node, node.opening == UInt8(ascii: "\"") else { return nil }
        return Self.decode(bytes[node.range])
    }

    /// Adds `item` at the end of an object or array. `level` says how far to indent the item: 1 is directly inside the root.
    mutating func append(_ item: String, to parent: Node, level: Int) {
        if let last = parent.children.last {
            replace(last.range.upperBound..<last.range.upperBound, with: "," + line(level) + item)
        } else {
            replace(parent.range.lowerBound + 1..<parent.range.upperBound - 1, with: line(level) + item + line(level - 1))
        }
    }

    /// Removes the last node of `path`, and any parents it leaves empty, except the root.
    mutating func remove(_ path: [Node]) {
        var path = path
        while path.count > 2, path[path.count - 2].children.count == 1 { path.removeLast() }
        let item = path[path.count - 1], siblings = path[path.count - 2].children
        let index = siblings.firstIndex { $0 === item }!
        if index > 0 { replace(siblings[index - 1].range.upperBound..<item.range.upperBound, with: "") }
        else if siblings.count > 1 { replace(item.start..<siblings[1].start, with: "") }
        else { replace(path[0].range.lowerBound + 1..<path[0].range.upperBound - 1, with: "") }
    }

    /// A line break and indent in the file's own style, or nothing if the file is all on one line.
    private func line(_ level: Int) -> String {
        guard let first = root.children.first else { return "\n" + String(repeating: "  ", count: level) }
        let gap = String(decoding: bytes[root.range.lowerBound + 1..<first.start], as: UTF8.self)
        guard let newline = gap.lastIndex(where: \.isNewline) else { return "" }
        return "\n" + String(repeating: String(gap[gap.index(after: newline)...]), count: level)
    }

    private func hasExtraComma(_ node: Node) -> Bool {
        guard let last = node.children.last else { return false }
        return bytes[last.range.upperBound..<node.range.upperBound].contains(UInt8(ascii: ",")) || node.children.contains(where: hasExtraComma)
    }

    private mutating func replace(_ range: Range<Int>, with text: String) {
        bytes.replaceSubrange(range, with: Array(text.utf8))
        scan()
    }

    private mutating func scan() { var i = 0; root = value(&i) }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }
    private static func decode(_ bytes: ArraySlice<UInt8>) -> String? {
        try? JSONSerialization.jsonObject(with: Data(bytes), options: .fragmentsAllowed) as? String
    }

    private func value(_ i: inout Int) -> Node {
        func skip(_ i: inout Int) { while i < bytes.count, Self.isSpace(bytes[i]) || bytes[i] == UInt8(ascii: ",") || bytes[i] == UInt8(ascii: ":") { i += 1 } }
        func skipString(_ i: inout Int) {
            i += 1
            while bytes[i] != UInt8(ascii: "\"") { i += bytes[i] == UInt8(ascii: "\\") ? 2 : 1 }
            i += 1
        }
        skip(&i)
        let node = Node(), start = i
        node.opening = bytes[i]
        if node.isObject || node.isArray {
            i += 1
            while true {
                skip(&i)
                if bytes[i] == UInt8(ascii: "}") || bytes[i] == UInt8(ascii: "]") { i += 1; break }
                let keyStart = i
                if node.isObject { skipString(&i) }
                let keyEnd = i, child = value(&i)
                if node.isObject { child.key = Self.decode(bytes[keyStart..<keyEnd]); child.start = keyStart }
                node.children.append(child)
            }
        } else if node.opening == UInt8(ascii: "\"") {
            skipString(&i)
        } else {
            while i < bytes.count, !Self.isSpace(bytes[i]), !Array(",]}".utf8).contains(bytes[i]) { i += 1 }
        }
        node.range = start..<i
        node.start = start
        return node
    }
}

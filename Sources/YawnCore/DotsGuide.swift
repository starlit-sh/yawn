import Foundation

/// The guide for connecting Dots. ChatGPT has no link that fills in its form, so the user pastes two texts there. Yawn copies
/// one after the other. It never sees the browser's page, and hears only that some program took what it copied.
public struct DotsGuide: Equatable, Sendable {
    public enum Field: CaseIterable, Sendable {
        case name, address

        /// `address` is the connector's.
        public func text(for address: String) -> String { self == .name ? "Wake Mac" : address }
    }

    /// Nobody opens the form and pastes within this many seconds. A program that keeps everything that is copied does.
    public static let tooFast = 2.0

    public private(set) var filled: Set<Field> = []
    /// What the user can paste now.
    public private(set) var copied: Field?
    /// Another program takes what is copied, or the user copied something else. Then Yawn can't tell what was pasted, and the user
    /// copies the texts with buttons.
    public private(set) var isByHand = false
    /// The page that the user went to. Nil: the page turns by itself.
    private var chosen: Int?
    private var copiedAt = -Double.infinity

    public init() {}

    private var isFull: Bool { filled.count == Field.allCases.count }
    /// The first page has the steps up to pasting, the second one the rest.
    public var page: Int { chosen ?? (isFull ? 1 : 0) }

    public mutating func copies(_ field: Field, at now: Double) { (copied, copiedAt) = (field, now) }

    /// A program took what Yawn copied. Returns what to copy next.
    public mutating func wasTaken(at now: Double) -> Field? {
        guard !isByHand, let field = copied else { return nil }
        // The address may be pasted right after the name.
        guard field == .address || now - copiedAt >= Self.tooFast else { isByHand = true; return nil }
        filled.insert(field)
        chosen = nil
        copied = Field.allCases.first { !filled.contains($0) }
        return copied
    }

    /// Something else was copied. It stays where it is.
    public mutating func wasReplaced() { if copied != nil { (copied, isByHand) = (nil, true) } }

    /// Someone who goes back after pasting everything wants to copy something once more.
    public mutating func turn(to page: Int) {
        if page == 0, isFull { (filled, copied, isByHand) = ([], nil, true) }
        chosen = page
    }
}

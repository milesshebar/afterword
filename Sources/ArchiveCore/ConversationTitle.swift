import Foundation

/// The title of a conversation that is not shown under one person (a group, or a thread no person owns). The Mac app and the
/// web app both call this, so the two titles follow one rule; each side supplies its own member names (the app's come from
/// Contacts when it can read them, the web's from the archive).
public enum ConversationTitle {
    /// The stored title when there is one (blank and the literal "null" do not count); otherwise the members' names: one name
    /// as is, two or three sorted and joined with ", ", more than three as the first two sorted names and "& N others".
    public static func make(stored: String?, memberNames names: [String]) -> String {
        if let t = stored?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, t != "null" { return t }
        if names.isEmpty { return "Unknown" }
        if names.count == 1 { return names[0] }
        let sorted = names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        if sorted.count <= 3 { return sorted.joined(separator: ", ") }
        return sorted.prefix(2).joined(separator: ", ") + " & \(sorted.count - 2) others"
    }
}

extension ConversationSummary {
    /// This conversation's title under `ConversationTitle.make`, with `memberName` naming each member.
    /// A hand-set group (`handGroup`) with no stored title takes the title given by hand, else its by-hand members' names.
    public func title(memberName: (ThreadMember) -> String) -> String {
        if let g = handGroup, (storedTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty || storedTitle == "null" {
            let names = g.members.map(\.name).filter { !$0.isEmpty }
            if g.title != nil || !names.isEmpty { return ConversationTitle.make(stored: g.title, memberNames: names) }
        }
        return ConversationTitle.make(stored: storedTitle, memberNames: members.map(memberName))
    }
}

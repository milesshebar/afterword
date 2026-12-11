import Foundation

/// A group chat set by hand on a conversation: the anonymous member handle it hangs on (normalized), and the title and members the
/// user gave in people.sqlite (`group_chat`, `group_member`).
public struct HandGroup: Sendable, Hashable {
    public var handle: String
    public var title: String?
    public var members: [OverrideSet.GroupMember]
    public init(handle: String, title: String?, members: [OverrideSet.GroupMember]) { self.handle = handle; self.title = title; self.members = members }
}

/// Group chats the user set by hand. An export can show every other member of a group as one anonymous, per-thread name (Facebook
/// writes "Facebook user" for each deactivated account), so the archive stores one placeholder handle for several people and the
/// thread can even look like a one-to-one chat. Marking that handle as a group chat (people.sqlite `group_chat`) makes it never a
/// person (`PeopleIndex.build` leaves it out), shows its threads as groups, and names its members as the user gave them. The
/// messages are never changed: who wrote which line stays unknown, so the two voices an export can tell apart are shown as
/// "Member A" (the labelled one) and "Member B" (the lines with no name), never as anyone's name.
public enum GroupChats {
    public static let memberA = "Member A"
    public static let memberB = "Member B"
    public static let byHandLabel = "Members (by hand)"

    /// Marks every conversation that has a hand-set group handle among its members as a group (`isGroup`, `handGroup`). Idempotent;
    /// conversations without one are returned unchanged.
    public static func apply(_ convs: [ConversationSummary], overrides: OverrideSet) -> [ConversationSummary] {
        guard !overrides.groups.isEmpty else { return convs }
        return convs.map { apply($0, overrides: overrides) }
    }

    public static func apply(_ c: ConversationSummary, overrides: OverrideSet) -> ConversationSummary {
        guard !overrides.groups.isEmpty, c.handGroup == nil,
              let m = c.members.first(where: { overrides.groups[$0.normalized] != nil }), let g = overrides.groups[m.normalized] else { return c }
        var out = c
        out.isGroup = true
        out.handGroup = HandGroup(handle: m.normalized, title: g.title, members: g.members)
        return out
    }

    /// The second anonymous voice of a group handle: the per-thread handle an importer gives the lines that carry no sender name
    /// (`fb:facebook user#<id>` -> `fb:no name#<id>`), or nil when the handle is not a per-thread placeholder.
    public static func noNameHandle(forGroupHandle h: String) -> String? {
        guard let hash = h.firstIndex(of: "#"), let colon = h.firstIndex(of: ":"), colon < hash else { return nil }
        return String(h[...colon]) + MetaPlaceholder.noNameFold + String(h[hash...])
    }

    /// The label a hand-set group shows for a line from someone other than the owner: "Member A" for the group handle, "Member B" for
    /// its no-name voice (the no-name handle, or a line stored with no sender), nil for anyone else (a named member keeps their name).
    public static func voice(senderNormalized: String?, isFromMe: Bool, in g: HandGroup) -> String? {
        if isFromMe { return nil }
        guard let n = senderNormalized else { return memberB }
        if n == g.handle { return memberA }
        if n == noNameHandle(forGroupHandle: g.handle) { return memberB }
        return nil
    }

    /// The members' names as shown: a member with a handle takes its person's current name (`name(handle)`), else the stored name.
    public static func memberNames(_ g: HandGroup, name: (String) -> String?) -> [String] {
        g.members.map { m in m.handle.flatMap(name) ?? m.name }.filter { !$0.isEmpty }
    }

    /// "Members (by hand): A, B and C" (nil when the group has no members).
    public static func membersLine(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        let list = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names.last!
        return byHandLabel + ": " + list
    }
}

/// The per-thread placeholder names Meta exports use for people they will not name.
public enum MetaPlaceholder {
    /// The handle name (folded) for the lines of a group that carry no sender at all. Kept apart from "Facebook user" / "Instagram
    /// user": in the exports seen they are a different member.
    public static let noNameFold = "no name"
    public static let noNameLabel = "No name"
    /// Folded names that stand for nobody in particular (scoped to the thread by the importer).
    public static let folds: Set<String> = ["facebook user", "instagram user", "unknown", noNameFold]
}

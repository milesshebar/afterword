import Testing
import Foundation
@testable import ArchiveCore

// Group titles: one rule (ConversationTitle) for the Mac app and the web app. All names and 555-01xx numbers are made up.

private func member(_ id: Int64, _ normalized: String, _ name: String?) -> ThreadMember {
    ThreadMember(handleID: id, normalized: normalized, raw: normalized, archiveName: name)
}

private func group(_ members: [ThreadMember], stored: String? = nil) -> ConversationSummary {
    ConversationSummary(id: 1, isGroup: true, storedTitle: stored, members: members, messageCount: 1, lastTsMs: 0, preview: nil, sourceKinds: [])
}

struct ConversationTitleTests {
    @Test func namesAreFullSortedAndCappedAtThree() {
        #expect(ConversationTitle.make(stored: nil, memberNames: []) == "Unknown")
        #expect(ConversationTitle.make(stored: nil, memberNames: ["Zed Example"]) == "Zed Example")
        #expect(ConversationTitle.make(stored: nil, memberNames: ["Zed Example", "ada sample"]) == "ada sample, Zed Example")
        #expect(ConversationTitle.make(stored: nil, memberNames: ["Mo Fixture", "Bea Testcase", "Cy Stub"]) == "Bea Testcase, Cy Stub, Mo Fixture")
        #expect(ConversationTitle.make(stored: nil, memberNames: ["Dee Four", "Al One", "Cal Three", "Bo Two"]) == "Al One, Bo Two & 2 others")
        let many = (1...12).map { "Member\(String(format: "%02d", $0)) Sample" }.reversed()
        #expect(ConversationTitle.make(stored: nil, memberNames: Array(many)) == "Member01 Sample, Member02 Sample & 10 others")
    }

    @Test func aNameThatStartsWithAParenthesizedNumberIsKeptWhole() {
        #expect(ConversationTitle.make(stored: nil, memberNames: ["(2) Placeholder Person", "Una Example"]) == "(2) Placeholder Person, Una Example")
        #expect(ConversationTitle.make(stored: nil, memberNames: ["Una Example", "(212) 555-0142", "uno@example.com"])
                == "(212) 555-0142, Una Example, uno@example.com")
    }

    @Test func storedTitleWinsUnlessBlankOrNull() {
        let names = ["Al One", "Bo Two"]
        #expect(ConversationTitle.make(stored: "Weekend Plans", memberNames: names) == "Weekend Plans")
        #expect(ConversationTitle.make(stored: "  Weekend Plans \n", memberNames: names) == "Weekend Plans")
        #expect(ConversationTitle.make(stored: "", memberNames: names) == "Al One, Bo Two")
        #expect(ConversationTitle.make(stored: "   ", memberNames: names) == "Al One, Bo Two")
        #expect(ConversationTitle.make(stored: "null", memberNames: names) == "Al One, Bo Two")
    }

    /// The web's names: the member's person, else its archive name, else its handle (a missing name shows the number or address).
    @Test func webGroupTitleUsesFullNamesAndTheSharedRule() {
        let alma = member(11, "+12125550111", "Alma Placeholder")
        let noName = member(12, "+12125550122", nil)
        let email = member(13, "nobody@example.com", nil)
        let renamed = member(14, "+12125550133", "Old Name")
        let person = Person(id: 14, handles: [], archiveName: "Old Name", renamedTo: "Quinn Renamed", hidden: false)
        let lookup: (Int64) -> Person? = { $0 == 14 ? person : nil }

        #expect(WebService.groupTitle(group([alma, noName]), person: lookup) == "(212) 555-0122, Alma Placeholder")
        #expect(WebService.groupTitle(group([alma, noName, email]), person: lookup) == "(212) 555-0122, Alma Placeholder, nobody@example.com")
        #expect(WebService.groupTitle(group([alma, noName, email, renamed]), person: lookup) == "(212) 555-0122, Alma Placeholder & 2 others")
        #expect(WebService.groupTitle(group([renamed, alma]), person: lookup) == "Alma Placeholder, Quinn Renamed")
        #expect(WebService.groupTitle(group([noName]), person: lookup) == "(212) 555-0122")
        #expect(WebService.groupTitle(group([]), person: lookup) == "Unknown")
        #expect(WebService.groupTitle(group([alma, noName], stored: "Book Club"), person: lookup) == "Book Club")
        // The member list beside the title uses the same names.
        #expect(WebService.memberName(noName, person: nil) == "(212) 555-0122" && WebService.memberName(renamed, person: person) == "Quinn Renamed")
    }

    /// Same rule through the served JSON, on the demo archive: no group title is cut to first names or ends in "+N".
    @Test func servedGroupTitlesFollowTheRule() throws {
        let dir = Fixtures.tempDir("title")
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = ArchiveRoot(url: dir.appendingPathComponent("archive"))
        try DemoSeed.seed(root: root, options: DemoSeed.Options(scale: 0.02))
        let service = try WebService(root: root)
        let stored = Dictionary(try ArchiveReader(root: root).conversations(includeHidden: true).map { ($0.id, $0.storedTitle) }, uniquingKeysWith: { a, _ in a })
        let groups = try service.people().groups
        #expect(groups.count >= 1)
        for g in groups {
            let t = try service.thread(g.id)
            #expect(t.title == g.title)
            #expect(g.title == ConversationTitle.make(stored: stored[g.id] ?? nil, memberNames: t.members))
            #expect(g.title.range(of: #" \+\d+$"#, options: .regularExpression) == nil)
        }
    }
}

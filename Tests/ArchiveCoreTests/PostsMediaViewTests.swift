import Testing
import Foundation
@testable import ArchiveCore

/// The views read `post_media`: each post carries its photos and videos in order (a stored file by its hash and path, a PhotoPrism photo
/// by its uid), `/media` and `/thumb` serve a post's stored file, and a PhotoPrism photo gets a link only when the viewer set the address.
@Suite struct PostsMediaViewTests {
    /// The media tests' three posts by Ann with their plan applied: post 0 links to PhotoPrism, post 1 has a stored file and a copied one
    /// (ordinals 0 and 1), post 2 has none.
    func seeded() throws -> PostsMediaTests.Setup {
        let m = PostsMediaTests()
        let s = try m.setup()
        let r = try PostsMedia.run(plan: try m.plan(m.rows(s), in: s), into: s.t.db, root: s.t.root, photoprismLive: s.live)
        #expect(r.status == .imported)
        return s
    }

    @Test func postsCarryTheirMediaInOrderAndCommentsNone() throws {
        let s = try seeded(); defer { s.cleanup() }
        let ann = try s.t.db.scalarInt("SELECT id FROM handle WHERE normalized = 'fb:ann example'")
        let items = try ArchiveReader(root: s.t.root).posts(handles: [ann])
        let byBody = Dictionary(items.filter { !$0.isComment }.map { ($0.body ?? "", $0) }, uniquingKeysWith: { a, _ in a })
        let link = try #require(byBody["one"]?.media)
        #expect(link.count == 1 && link[0].photoprismUID == "pqx1live" && link[0].sha256 == nil && link[0].mediaPath == nil)
        #expect(link[0].kind == "image" && link[0].filename == "1.jpg" && link[0].link == nil && link[0].attachment == nil)
        let two = try #require(byBody["two"]?.media)
        #expect(two.map(\.ordinal) == [0, 1] && two.map(\.sha256) == [s.storeSHA, s.copySHA])
        #expect(two[1].mediaPath == s.copyPath && two[1].bytes == Int64(s.copyBytes.count) && two[1].kind == "image")
        #expect(two[1].attachment?.mediaPath == s.copyPath && two[1].attachment?.isImage == true)
        #expect(byBody["three"]?.media.isEmpty == true)
        #expect(items.filter(\.isComment).allSatisfy { $0.media.isEmpty })     // the media posts have no comments yet
        // search carries them too
        let hit = try ArchiveReader(root: s.t.root).searchPosts("two")
        #expect(hit.count == 1 && hit[0].media.map(\.sha256) == [s.storeSHA, s.copySHA])
    }

    @Test func aCommentCarriesThePhotosOfThePostItIsOn() throws {
        let s = try seeded(); defer { s.cleanup() }
        let f = PostFixtures.self
        var mine = f.comment("x1", parent: nil, author: nil, ts: 1_400_000_300_000, body: "nice one", precision: "second", dkey: "m|x1", on: "Ann Example")
        mine["by_me"] = true
        _ = try PostsImporter.importRecords(at: f.write(f.head("fb-m2"), [mine, f.comment("x2", parent: nil, author: "Carl New", ts: 1_400_000_400_000, body: "cool", dkey: "m|x2", on: "Ann Example")],
                                                        in: s.t.dir, name: "m2.jsonl"), into: s.t.db)
        try s.t.db.exec("UPDATE post_comment SET post_id = \(s.posts[1]) WHERE body = 'nice one'")    // on "two"; Carl's names no post
        let ann = try s.t.db.scalarInt("SELECT id FROM handle WHERE normalized = 'fb:ann example'")
        let items = try ArchiveReader(root: s.t.root).posts(handles: [ann])
        let c = try #require(items.first { $0.body == "nice one" })
        #expect(c.isComment && c.postBody == "two" && c.media.map(\.sha256) == [s.storeSHA, s.copySHA])
        #expect(items.first { $0.body == "cool" }?.media.isEmpty == true)
    }

    @Test func aPagePastFiveHundredPostsStillGetsEveryPostsMedia() throws {
        let s = try seeded(); defer { s.cleanup() }
        let r = try ArchiveReader(root: s.t.root)
        var items = try r.posts(filter: PostsFilter(), limit: 100)
        let real = items
        // the same posts behind 600 that have no rows: the chunked lookup still reaches the real ones at the end
        items = (0..<600).map { i in var it = real[0]; it.rowID = 1_000_000 + Int64(i); it.media = []; return it } + real.map { var it = $0; it.media = []; return it }
        try r.locked { try r.attachPostMedia(&items) }
        #expect(items.suffix(real.count).map(\.media) == real.map(\.media))
        #expect(items.prefix(600).allSatisfy { $0.media.isEmpty })
    }

    @Test func theWebServesAPostsFileAndLinksPhotoPrismOnlyWhenSet() throws {
        let s = try seeded(); defer { s.cleanup() }
        _ = try PeopleStore.rematch(db: s.t.db)
        for (env, expectLink) in [([String: String](), nil as String?),
                                  ([PhotoPrismLink.environmentKey: "https://photos.example/"], "https://photos.example/library/browse?view=cards&q=uid:pqx1live")] {
            let service = try WebService(root: s.t.root, environment: env)
            let site = WebSite(service: service, gate: WebSite.Gate(), webRoot: s.t.dir, cacheRoot: s.t.dir.appendingPathComponent("cache"))
            func get(_ path: String, _ q: [String: String] = [:]) -> HTTPResponse {
                site.handle(HTTPRequest(method: "GET", path: path, query: q, headers: ["Host": "127.0.0.1", "X-Requested-With": WebSite.requestedWith], peer: "127.0.0.1"))
            }
            let pid = try #require(try service.people().people.first { $0.name.lowercased().contains("ann") }?.id)
            let page = try JSONSerialization.jsonObject(with: get("/api/posts", ["person": "\(pid)", "tz": "0"]).body) as? [String: Any]
            let items = (page?["entries"] as? [[String: Any]] ?? []).compactMap { ($0["items"] as? [[String: Any]])?.first }
            let media = items.flatMap { $0["media"] as? [[String: Any]] ?? [] }
            #expect(media.count == 3)
            let pp = try #require(media.first { $0["photoprismUID"] as? String == "pqx1live" })
            #expect(pp["link"] as? String == expectLink)
            #expect(media.contains { $0["sha256"] as? String == s.copySHA && $0["kind"] as? String == "image" })
            let hits = try JSONSerialization.jsonObject(with: get("/api/posts/search", ["q": "one"]).body) as? [[String: Any]]
            #expect(((hits?.first?["media"] as? [[String: Any]])?.first?["link"] as? String) == expectLink)
            // the copied file only a post uses: its bytes, typed, sandboxed
            let file = get("/media/\(s.copySHA)")
            #expect(file.status == 200 && file.headers["Content-Type"] == "image/jpeg" && file.headers["Content-Security-Policy"]?.contains("sandbox") == true)
            #expect(get("/media/\(String(repeating: "0", count: 64))").status == 404)
        }
    }

    /// A post that is one photo, brought by two exports (an old export's original linked to PhotoPrism at ordinal 0, a later export's
    /// re-encoded copy at ordinal 1), shows the photo once, the PhotoPrism original first, in the person page, search, a comment on it
    /// and the web; its rows are not touched. A post of several photos, or a one-item post whose rows are not one kind, shows them all.
    @Test func aOneItemPostFromTwoExportsShowsItsPhotoOncePreferringPhotoPrism() throws {
        let s = try seeded(); defer { s.cleanup() }
        let db = s.t.db
        try db.exec("UPDATE post SET kind = 'album-photo' WHERE body = 'two'")
        // without a link: two stored copies of one photo show as the first
        var items = try ArchiveReader(root: s.t.root).posts(filter: PostsFilter(), limit: 100)
        #expect(items.first { $0.body == "two" }?.media.map(\.sha256) == [s.storeSHA])
        // the 2011 shape: the original linked to PhotoPrism at 0, the later copy at 1
        try db.exec("DELETE FROM post_media WHERE post_id = \(s.posts[1]) AND ordinal = 0")
        try db.exec("INSERT INTO post_media(post_id, ordinal, photoprism_uid, filename, mime, bytes) VALUES (\(s.posts[1]), 0, 'pqx2orig', 'orig.jpg', 'image/jpeg', 500)")
        try db.exec("UPDATE post SET kind = 'video' WHERE body = 'three'")
        try db.exec("""
            INSERT INTO post_media(post_id, ordinal, sha256, mime) VALUES (\(s.posts[2]), 0, '\(s.storeSHA)', 'image/jpeg');
            INSERT INTO post_media(post_id, ordinal, photoprism_uid, filename, mime) VALUES (\(s.posts[2]), 1, 'pqx3clip', 'clip.mp4', 'video/mp4')
            """)
        var mine = PostFixtures.comment("x1", parent: nil, author: nil, ts: 1_400_000_300_000, body: "nice one", precision: "second", dkey: "m|x1", on: "Ann Example")
        mine["by_me"] = true
        _ = try PostsImporter.importRecords(at: PostFixtures.write(PostFixtures.head("fb-m2"), [mine], in: s.t.dir, name: "m2.jsonl"), into: db)
        try db.exec("UPDATE post_comment SET post_id = \(s.posts[1]) WHERE body = 'nice one'")
        let r = try ArchiveReader(root: s.t.root)
        items = try r.posts(filter: PostsFilter(), limit: 100)
        let two = try #require(items.first { $0.body == "two" })
        #expect(two.media.count == 1 && two.media[0].photoprismUID == "pqx2orig" && two.media[0].ordinal == 0 && two.media[0].attachment == nil)
        #expect(items.first { $0.body == "nice one" }?.media.map(\.photoprismUID) == ["pqx2orig"])
        #expect(items.first { $0.body == "three" }?.media.map(\.kind) == ["image", "video"])     // not one kind: both
        #expect(items.first { $0.body == "one" }?.media.map(\.photoprismUID) == ["pqx1live"])
        #expect(try r.searchPosts("two").first?.media.map(\.photoprismUID) == ["pqx2orig"])
        #expect(try db.scalarInt("SELECT count(*) FROM post_media WHERE post_id = \(s.posts[1])") == 2)    // the rows stay
        #expect(try r.postMediaFile(sha256: s.copySHA)?.mediaPath == s.copyPath)                      // and the copy is still served
        // a post of several photos keeps them all
        try db.exec("UPDATE post SET kind = 'wall-post' WHERE body = 'two'")
        #expect(try r.posts(filter: PostsFilter(), limit: 100).first { $0.body == "two" }?.media.map(\.ordinal) == [0, 1])
        // the web shows what the reader does
        try db.exec("UPDATE post SET kind = 'album-photo' WHERE body = 'two'")
        let site = WebSite(service: try WebService(root: s.t.root, environment: [:]), gate: WebSite.Gate(), webRoot: s.t.dir, cacheRoot: s.t.dir.appendingPathComponent("cache"))
        let res = site.handle(HTTPRequest(method: "GET", path: "/api/posts/search", query: ["q": "two"],
                                          headers: ["Host": "127.0.0.1", "X-Requested-With": WebSite.requestedWith], peer: "127.0.0.1"))
        let hits = try JSONSerialization.jsonObject(with: res.body) as? [[String: Any]]
        #expect((hits?.first?["media"] as? [[String: Any]])?.compactMap { $0["photoprismUID"] as? String } == ["pqx2orig"])
        #expect((hits?.first?["media"] as? [[String: Any]])?.count == 1)
    }

    @Test func oneCopyKeepsTheLinkOfAOneItemPostOfOneKind() {
        func m(_ o: Int, uid: String? = nil, mime: String) -> PostMedia {
            PostMedia(postID: 7, ordinal: o, sha256: uid == nil ? String(repeating: "\(o)", count: 64) : nil, mediaPath: uid == nil ? "media/x/\(o).jpg" : nil,
                      photoprismUID: uid, filename: nil, mime: mime, bytes: nil)
        }
        let pair = [m(0, mime: "video/mp4"), m(1, uid: "pq1", mime: "video/x-flv")]
        #expect(ArchiveReader.oneCopy(pair, postKind: "video").map(\.ordinal) == [1])
        #expect(ArchiveReader.oneCopy(pair, postKind: "album-photo").map(\.ordinal) == [1])
        #expect(ArchiveReader.oneCopy(pair, postKind: "post").map(\.ordinal) == [0, 1])
        #expect(ArchiveReader.oneCopy([m(0, mime: "image/jpeg"), m(1, mime: "image/jpeg")], postKind: "photo").map(\.ordinal) == [0])
        #expect(ArchiveReader.oneCopy([m(0, mime: "image/jpeg"), m(1, mime: "video/mp4")], postKind: "photo").map(\.ordinal) == [0, 1])
        #expect(ArchiveReader.oneCopy([m(0, mime: "image/jpeg")], postKind: "photo").map(\.ordinal) == [0])
    }

    @Test func thePhotoPrismAddressMustBeAPlainWebAddress() {
        #expect(PhotoPrismLink.base("https://photos.example/")?.absoluteString == "https://photos.example")
        #expect(PhotoPrismLink.base(" http://10.0.0.5:2342 ")?.absoluteString == "http://10.0.0.5:2342")
        #expect(PhotoPrismLink.base("https://host.example/pp//")?.absoluteString == "https://host.example/pp")
        for bad in [nil, "", "photos.example", "javascript:alert(1)", "file:///etc", "https://h.example/?q=1", "https://h.example/#x", "https://u:p@h.example", "ftp://h.example"] {
            #expect(PhotoPrismLink.base(bad) == nil, "\(bad ?? "nil")")
        }
        let base = URL(string: "https://photos.example")!
        #expect(PhotoPrismLink.photo(uid: "pq1abc9", base: base) == "https://photos.example/library/browse?view=cards&q=uid:pq1abc9")
        for bad in ["", "PQ1", "pq 1", "pq&x=1", "../x", String(repeating: "a", count: 65)] { #expect(PhotoPrismLink.photo(uid: bad, base: base) == nil) }
    }

    @Test func theKindComesFromTheTypeOrTheExtension() {
        #expect(PostMedia.kind(mime: "image/heic", name: nil) == "image")
        #expect(PostMedia.kind(mime: "video/x-flv", name: "a.flv") == "video")
        #expect(PostMedia.kind(mime: "application/pdf", name: "a.jpg") == "file")
        #expect(PostMedia.kind(mime: nil, name: "media/ab/x.MP4") == "video")
        #expect(PostMedia.kind(mime: nil, name: "x.jpeg") == "image")
        #expect(PostMedia.kind(mime: nil, name: nil) == "file")
    }

    @Test func anArchiveWithPostsButNoMediaTableShowsPostsWithoutMedia() throws {
        let (t, ann) = try PostsReaderTests().archive(); defer { t.cleanup() }
        try t.db.exec("DROP TABLE post_media")
        let r = try ArchiveReader(root: t.root)
        let items = try r.posts(handles: [ann])
        #expect(items.count == 4 && items.allSatisfy { $0.media.isEmpty })
        #expect(try r.postMediaFile(sha256: String(repeating: "a", count: 64)) == nil)
        #expect(try r.handlesByPostMedia().isEmpty)
    }

    @Test func theSelfCheckFindsThePersonWithTheMostPostMedia() throws {
        let s = try seeded(); defer { s.cleanup() }
        let ann = try s.t.db.scalarInt("SELECT id FROM handle WHERE normalized = 'fb:ann example'")
        #expect(try ArchiveReader(root: s.t.root).handlesByPostMedia() == [ann])
    }
}

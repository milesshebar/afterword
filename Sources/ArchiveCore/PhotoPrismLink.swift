import Foundation

/// Links to a PhotoPrism library for post photos the archive does not copy (a `post_media` row with a PhotoPrism uid and no file). The
/// address is the viewer's own setting: `<PREFIX>_PHOTOPRISM_URL` for the web app (and the Mac app, after its `photoprismURL` default).
/// Nothing is fetched from PhotoPrism; a view only shows a link to the photo's page there.
public enum PhotoPrismLink {
    public static var environmentKey: String { Product.environmentPrefix + "_PHOTOPRISM_URL" }

    /// The library's address from a setting: http or https with a host, no query or fragment, without a trailing slash; nil otherwise.
    public static func base(_ text: String?) -> URL? {
        let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, var c = URLComponents(string: t), let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty, c.query == nil, c.fragment == nil, c.user == nil, c.password == nil else { return nil }
        while c.path.hasSuffix("/") { c.path.removeLast() }
        return c.url
    }

    public static func base(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? { base(environment[environmentKey]) }

    /// The photo's page in the library (PhotoPrism's own search by uid), or nil for a uid that is not PhotoPrism's plain form.
    public static func photo(uid: String, base: URL) -> String? {
        guard (1...64).contains(uid.count), uid.allSatisfy({ ($0.isASCII && $0.isLetter && $0.isLowercase) || ($0.isASCII && $0.isNumber) }) else { return nil }
        return base.absoluteString + "/library/browse?view=cards&q=uid:" + uid
    }

    /// The items with each PhotoPrism photo's `link` set (none when `base` is nil).
    public static func fill(_ items: [PostItem], base: URL?) -> [PostItem] {
        guard let base else { return items }
        return items.map { it in
            guard it.media.contains(where: { $0.photoprismUID != nil }) else { return it }
            var it = it
            for i in it.media.indices { if let uid = it.media[i].photoprismUID { it.media[i].link = photo(uid: uid, base: base) } }
            return it
        }
    }

    public static func fill(_ entries: [PostEntry], base: URL?) -> [PostEntry] {
        guard base != nil else { return entries }
        return entries.map { PostEntry(album: $0.album, day: $0.day, items: fill($0.items, base: base)) }
    }
}

import SwiftUI
import ArchiveCore

/// One post or comment: who (the owner by by_me, never by a missing author), where, when (a tag time says so), the text.
struct PostRow: View {
    let item: PostItem
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(headline).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Text(Fmt.listDate(item.ts)).font(.caption).foregroundStyle(.secondary)
            }
            if let s = item.snippet { Text(Snippet.attributed(s)).font(.callout).lineLimit(4) }
            else if let b = item.body, !b.isEmpty { Text(b).font(.callout).lineLimit(6).textSelection(.enabled) }
            else { Text(item.context ?? item.link ?? "(\(item.kind))").font(.callout).foregroundStyle(.secondary).lineLimit(2) }
            if item.isComment, let pb = item.postBody, !pb.isEmpty {
                Text("on: " + pb).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if !item.media.isEmpty { PostMediaStrip(item: item).padding(.vertical, 2) }
            Text(footer).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
        }
        .padding(.vertical, 3)
    }

    static func who(_ it: PostItem) -> String {
        if it.byMe { return "You" }
        return it.author ?? "Someone (not named)"
    }

    private var headline: String {
        let who = Self.who(item)
        if item.isComment {
            if item.onMe { return "\(who) commented on your post" }
            return item.target.map { "\(who) commented on \($0)'s post" } ?? "\(who) commented"
        }
        if let t = item.target { return "\(who) → \(t)" }
        return who
    }

    private var footer: String {
        var parts = [item.platform == "instagram" ? "Instagram" : "Facebook", item.isComment ? "comment" : item.kind]
        if let g = item.targetText { parts.append(g) }
        parts.append(Fmt.fullDate(item.ts) + (item.basis == "tagged" ? " (when you were tagged)" : ""))
        return parts.joined(separator: " · ")
    }
}

/// A post's photos and videos, like a message's attachments: a stored photo as its thumbnail and a stored video (or other file) as a chip,
/// each opening in Quick Look over the post's files; a photo the archive links to in PhotoPrism (not copied) as a chip that opens its page
/// there when the PhotoPrism address is set. At most `shown` side by side, then "+N", which opens the rest in Quick Look.
struct PostMediaStrip: View {
    @Environment(AppModel.self) private var app
    let item: PostItem
    var shown = 4

    // a comment shows the photos of the post it is on, small, as that post's context
    private var thumbSize: CGSize {
        item.isComment ? CGSize(width: 64, height: 64) : item.media.count == 1 ? CGSize(width: 230, height: 172) : CGSize(width: 150, height: 112)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(item.media.prefix(shown)) { m in tile(m) }
            if item.media.count > shown {
                let rest = item.media.dropFirst(shown)
                Button { if let first = rest.first(where: { $0.attachment != nil }) { app.quickLook(first, in: item) } } label: {
                    Text("+\(rest.count)").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                        .frame(width: 56, height: thumbSize.height)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain).help("\(rest.count) more")
            }
        }
    }

    @ViewBuilder private func tile(_ m: PostMedia) -> some View {
        if let a = m.attachment {
            Button { app.quickLook(m, in: item) } label: {
                if m.kind == "image" { ThumbnailView(attachment: a, size: thumbSize, corner: item.isComment ? 8 : 12) } else { FileChip(attachment: a) }
            }
            .buttonStyle(.plain)
            .help(m.filename ?? m.mime ?? "Attachment")
        } else if m.photoprismUID != nil {
            let chip = PhotoPrismChip(media: m, compact: item.isComment)
            if let base = AppModel.photoprismBase, let uid = m.photoprismUID, let s = PhotoPrismLink.photo(uid: uid, base: base), let url = URL(string: s) {
                Link(destination: url) { chip }.buttonStyle(.plain).help("Open in PhotoPrism")
            } else {
                chip.help("In PhotoPrism, not copied into the archive (set photoprismURL to link it)")
            }
        }
    }
}

/// A post photo or video the archive links to in PhotoPrism rather than copies.
struct PhotoPrismChip: View {
    let media: PostMedia
    var compact = false                     // beside a comment's small thumbnails
    var body: some View {
        HStack(spacing: compact ? 6 : 10) {
            Image(systemName: media.kind == "video" ? "film" : "photo.on.rectangle.angled").font(compact ? .body : .title2).foregroundStyle(.secondary)
                .frame(width: compact ? 18 : 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(media.kind == "video" ? "Video in PhotoPrism" : "Photo in PhotoPrism").font(compact ? .caption : .body).lineLimit(1)
                if let f = media.filename { Text(f).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
        }
        .padding(.horizontal, compact ? 8 : 12).padding(.vertical, compact ? 5 : 9)
        .frame(maxWidth: compact ? 200 : 260, alignment: .leading)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// A list line: one post or comment, or an album's photos of one day folded into one line that expands.
struct PostEntryRow: View {
    let entry: PostEntry
    var body: some View {
        if let album = entry.album {
            DisclosureGroup {
                ForEach(entry.items) { PostRow(item: $0) }
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Image(systemName: "photo.on.rectangle").foregroundStyle(.secondary)
                        Text("\(album): \(entry.count) photos").font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Text(entry.day ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                    let previews = Self.previews(entry)
                    if !previews.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(previews, id: \.sha256) { ThumbnailView(attachment: $0, size: CGSize(width: 48, height: 48), corner: 6) }
                        }
                    }
                }
            }
        } else if let it = entry.items.first {
            PostRow(item: it)
        }
    }

    /// The first few stored photos of an album line's posts, for its folded line.
    static func previews(_ entry: PostEntry, max: Int = 8) -> [AttachmentInfo] {
        var seen = Set<String>()
        return Array(entry.items.lazy.flatMap(\.media).filter { $0.kind == "image" }.compactMap(\.attachment).filter { seen.insert($0.sha256).inserted }.prefix(max))
    }
}

/// A person's posts and comments, newest first (the person page's "Posts and comments").
struct PersonPostsView: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        if app.personPosts.isEmpty {
            Text(app.personPostCount == 0 ? "No posts or comments with this person" : "Loading posts…")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(app.personPosts) { PostEntryRow(entry: $0) }
                if app.postsState.canLoadMore {
                    Button("Show more (\(app.postsState.loaded.formatted()) of \((app.postsState.total ?? 0).formatted()))") { app.loadMorePersonPosts() }
                        .buttonStyle(.link).frame(maxWidth: .infinity)
                }
            }
            .listStyle(.inset)
            .quickLookPreview(Binding(get: { app.postQuickLookURL }, set: { app.postQuickLookURL = $0 }), in: app.postQuickLookItems)
        }
    }
}

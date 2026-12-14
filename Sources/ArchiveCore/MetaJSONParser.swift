import Foundation

// Reads one `message_N.json` of a Meta "Download your information" export made in JSON (Facebook Messenger or Instagram) into the
// same `MetaFile` the HTML parser gives, so the importer treats both alike. The page:
//
//   { "participants": [{"name"}], "messages": [ ... newest first ... ], "title", "thread_path", ... }
//   message  sender_name, timestamp_ms (Unix ms, exact: no zone question), content, share {link, share_text, original_content_owner},
//            photos / videos / audio_files / files / gifs [{uri}], sticker {uri}, reactions [{reaction, actor}], call_duration (s),
//            is_unsent
//
// Meta writes every string as UTF-8 bytes read as Latin-1 ("â\u0080\u0099" for "’"); `repair` undoes that. Media `uri`s are
// export-root relative, as the HTML page's are. A share's `share_text` (the shared post's caption, not the sender's words) is left
// out, as the HTML pages' link box is: only the link is kept, so a JSON and an HTML copy of one message read the same.
public enum MetaJSONParser {
    public static func parse(data: Data) throws -> MetaFile {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ArchiveError("a Meta message_N.json page is not a JSON object")
        }
        var file = MetaFile()
        file.isJSON = true
        file.title = repair(obj["title"] as? String ?? "")
        file.participants = (obj["participants"] as? [[String: Any]] ?? []).compactMap { ($0["name"] as? String).map(repair) }
        for m in obj["messages"] as? [[String: Any]] ?? [] {
            var b = MetaBlock()
            b.sender = (m["sender_name"] as? String).map(repair).flatMap { $0.isEmpty ? nil : $0 }
            b.tsMs = int64(m["timestamp_ms"])
            b.text = repair(m["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if (m["is_unsent"] as? Bool) == true, b.text.isEmpty { b.text = "This message was unsent." }
            if let share = m["share"] as? [String: Any], let link = share["link"] as? String, !link.isEmpty { b.shareLinks = [repair(link)] }
            func refs(_ key: String, _ kind: MetaMediaRef.Kind) {
                for x in m[key] as? [[String: Any]] ?? [] {
                    if let u = x["uri"] as? String { add(&b, repair(u), kind) }
                }
            }
            refs("photos", .image); refs("gifs", .image); refs("videos", .video); refs("audio_files", .audio); refs("files", .file)
            if let s = m["sticker"] as? [String: Any], let u = s["uri"] as? String { add(&b, repair(u), .image) }
            for r in m["reactions"] as? [[String: Any]] ?? [] {
                let emoji = repair(r["reaction"] as? String ?? "")
                b.reactions.append((emoji.isEmpty ? "?" : emoji, repair(r["actor"] as? String ?? "")))
            }
            if let d = int64(m["call_duration"]) { b.callDetail = "Duration: \(d / 60):\(String(format: "%02d", d % 60))" }
            file.blocks.append(b)
        }
        return file
    }

    /// A JSON number as Int64, however Foundation boxed it (Int on Linux, NSNumber on macOS).
    static func int64(_ v: Any?) -> Int64? {
        if let i = v as? Int64 { return i }
        if let i = v as? Int { return Int64(i) }
        if let d = v as? Double, d.isFinite { return Int64(d) }
        return nil
    }

    /// A remote link is never a file of the export; a local path is kept once.
    static func add(_ b: inout MetaBlock, _ uri: String, _ kind: MetaMediaRef.Kind) {
        if uri.isEmpty || MetaFileParser.isRemote(uri) || b.media.contains(where: { $0.path == uri }) { return }
        b.media.append(MetaMediaRef(path: uri, kind: kind))
    }

    /// Meta's JSON strings are UTF-8 bytes each written as one code point (U+0000-U+00FF). A string made only of such code points
    /// whose bytes are valid UTF-8 is decoded; anything else (already real text) is returned as it is.
    public static func repair(_ s: String) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(s.utf8.count)
        var high = false
        for u in s.unicodeScalars {
            guard u.value <= 0xFF else { return s }
            if u.value >= 0x80 { high = true }
            bytes.append(UInt8(u.value))
        }
        guard high else { return s }
        return String(bytes: bytes, encoding: .utf8) ?? s
    }
}

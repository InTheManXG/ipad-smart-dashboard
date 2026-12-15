import Foundation
import SQLite3
import Darwin

enum AppleMusicLyrics {
    static let cacheDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/com.apple.Music")
    private static let sizeLimit = 1_048_576

    // 同一首歌的系统播放标识可能是 Apple 曲库 ID，也可能是本地资料库的编号。
    // 只读最近的歌词响应，以当前曲目的完整版本和时长核对，不能直接采用最新一份缓存。
    static func lookup(_ track: JSONObject, directory: URL = cacheDirectory) -> [JSONObject]? {
        matchingSong(track, directory: directory, allowRemasterFallback: true) { song in
            guard let relationships = song["relationships"] as? JSONObject else { return nil }
            for kind in ["syllable-lyrics", "lyrics"] {
                guard let entries = (relationships[kind] as? JSONObject)?["data"] as? [JSONObject] else { continue }
                for entry in entries {
                    guard let fields = entry["attributes"] as? JSONObject,
                          let xml = fields["ttmlLocalizations"] as? String ?? fields["ttml"] as? String else { continue }
                    let lines = parse(xml)
                    if !lines.isEmpty { return lines }
                }
            }
            return nil
        }
    }

    // 封面与歌词共用曲目核验。部分曲目没有时间轴，但同一响应仍包含官方封面地址。
    static func artworkURL(_ track: JSONObject, directory: URL) -> String? {
        matchingSong(track, directory: directory) { song in
            let attributes = song["attributes"] as? JSONObject
            return (attributes?["artwork"] as? JSONObject)?["url"] as? String
        }
    }

    private static func matchingSong<T>(_ track: JSONObject, directory: URL, allowRemasterFallback: Bool = false,
                                        extract: (JSONObject) -> T?) -> T? {
        guard track["source"] as? String == "Apple Music",
              let seconds = number(track["duration"]), seconds > 0 else { return nil }
        let rawTitle = track["title"] as? String ?? "", rawAlbum = track["album"] as? String ?? ""
        let title = normalizeSong(rawTitle), album = normalizeSong(rawAlbum)
        let artist = normalizeSong(track["artist"] as? String ?? "")
        guard !title.isEmpty, !artist.isEmpty, !album.isEmpty else { return nil }
        let baseTitle = allowRemasterFallback ? normalizeSong(withoutRemasterSuffix(rawTitle)) : title
        let baseAlbum = allowRemasterFallback ? normalizeSong(withoutRemasterSuffix(rawAlbum)) : album
        func sameText(_ a: String, _ b: String) -> Bool {
            a == b || simplifiedMusicText(a) == simplifiedMusicText(b)
        }
        var localized: T?, fallback: T?

        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        let path = directory.appendingPathComponent("Cache.db").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 80)
        // 不读请求头、账户或其他接口的响应。系统可能把小响应直接存在库中，大响应只保留文件名。
        let query = """
            SELECT d.isDataOnFS, d.receiver_data
            FROM cfurl_cache_response r JOIN cfurl_cache_receiver_data d USING(entry_ID)
            WHERE r.request_key LIKE 'https://amp-api.music.apple.com/v1/catalog/%/songs?%lyrics%'
              AND length(d.receiver_data) BETWEEN 1 AND ?1
            ORDER BY r.entry_ID DESC LIMIT 24
            """
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_int(statement, 1, Int32(sizeLimit))
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(statement, 1) else { continue }
            let stored = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
            let data: Data
            if sqlite3_column_int(statement, 0) == 1 {
                guard let name = String(data: stored, encoding: .utf8), UUID(uuidString: name) != nil,
                      let file = readCacheFile(directory.appendingPathComponent("fsCachedData").appendingPathComponent(name)) else { continue }
                data = file
            } else { data = stored }
            guard let songs = (try? jsonObject(data))?["data"] as? [JSONObject] else { continue }
            for song in songs {
                guard song["type"] as? String == "songs", let attributes = song["attributes"] as? JSONObject,
                      let ms = number(attributes["durationInMillis"]), abs(ms / 1000 - seconds) <= 1 else { continue }
                let recordArtist = normalizeSong(attributes["artistName"] as? String ?? "")
                guard sameText(recordArtist, artist) else { continue }
                let name = normalizeSong(attributes["name"] as? String ?? "")
                let recordAlbum = normalizeSong(attributes["albumName"] as? String ?? "")
                // 多个繁体字可能折叠为同一简体字，优先选择三个字段原字形都匹配的完整版本。
                if name == title && recordAlbum == album && recordArtist == artist {
                    if let result = extract(song) { return result }
                    continue
                }
                guard localized == nil else { continue }
                let sameTitle = sameText(name, title), sameAlbum = sameText(recordAlbum, album)
                if sameTitle && sameAlbum {
                    localized = extract(song)
                } else if allowRemasterFallback, fallback == nil,
                          sameTitle || sameText(name, baseTitle), sameAlbum || sameText(recordAlbum, baseAlbum) {
                    // 只允许缓存省略播放信息里的重制标注。继续查完本批缓存，优先采用完整版本。
                    fallback = extract(song)
                }
            }
        }
        return localized ?? fallback
    }

    private static func readCacheFile(_ url: URL) -> Data? {
        // 缓存中的文件名不能用来跟随符号链接或打开管道，读取上限也适用于正在写入的文件。
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= sizeLimit,
              let data = try? file.read(upToCount: sizeLimit + 1), data.count <= sizeLimit else { return nil }
        return data
    }

    // Apple 的 TTML 省略为零的小时或分钟，例如 19.704、1:05.961 和 1:02:03.4。
    private static func timestamp(_ raw: String) -> Double? {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count), let last = parts.last, let seconds = Double(last),
              seconds.isFinite, seconds >= 0, parts.count == 1 || seconds < 60 else { return nil }
        var total = 0.0
        for part in parts.dropLast() {
            guard let unit = Int(part), unit >= 0, unit < 60 else { return nil }
            total = total * 60 + Double(unit)
        }
        let value = total * 60 + seconds
        return value <= 86400 ? value : nil
    }

    static func parse(_ xml: String) -> [JSONObject] {
        guard xml.utf8.count <= sizeLimit, !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { return [] }
        let parser = XMLParser(data: Data(xml.utf8)), reader = TTMLReader()
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        guard parser.parse() else { return [] }
        return reader.lines.sorted { number($0["time"])! < number($1["time"])! }
    }

    // XMLDocument 会丢失两个逐字 span 之间单独的空格。按字符事件拼接，保留英文分词和发音间距。
    private final class TTMLReader: NSObject, XMLParserDelegate {
        var lines = [JSONObject]()
        private var inBody = false, readingText = false
        private var key = "", content = "", begin: Double?
        private var group: String?, groups = [String: [String: String]]()
        private var prefersChinese = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes attrs: [String: String]) {
            switch name {
            case "body": inBody = true
            case "translation", "transliteration":
                guard !inBody else { return }
                let simplified = attrs["xml:lang"]?.hasPrefix("zh-Hans") == true
                // replacement 是原文的字形替换（如繁转简），只有 subtitle 才是额外译文。
                if name == "transliteration" {
                    group = groups["phonetic"] == nil ? "phonetic" : nil
                } else if attrs["type"] == "replacement" && simplified {
                    group = "replacement"
                } else if attrs["type"] == "subtitle" && (groups["translation"] == nil || (simplified && !prefersChinese)) {
                    group = "translation"
                    prefersChinese = simplified
                } else { group = nil }
                if let group { groups[group] = [:] }
            case "text" where group != nil && !inBody:
                key = attrs["for"] ?? ""
                content = ""; readingText = true
            case "p" where inBody:
                key = attrs["itunes:key"] ?? ""
                begin = attrs["begin"].flatMap(timestamp)
                content = ""; readingText = true
            case "br" where readingText: content.append(" ")
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if readingText && content.utf8.count < 4096 { content.append(string) }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch name {
            case "body": inBody = false
            case "translation", "transliteration": group = nil
            case "text" where !inBody && readingText:
                readingText = false
                let value = String(trimmed(content).prefix(300))
                if let group, !key.isEmpty, !value.isEmpty { groups[group]?[key] = value }
            case "p" where inBody:
                readingText = false
                guard let begin, lines.count < 1000 else { return }
                // 只按苹果的行标识关联。合唱、缺句和乱序时都不能按数组下标拼接。
                let original = groups["replacement"]?[key] ?? String(trimmed(content).prefix(300))
                guard !original.isEmpty else { return }
                var line: JSONObject = ["time": begin, "text": original]
                for field in ["translation", "phonetic"] {
                    if let text = groups[field]?[key], text != original { line[field] = text }
                }
                lines.append(line)
            default: break
            }
        }
    }
}

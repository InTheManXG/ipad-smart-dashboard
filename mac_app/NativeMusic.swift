import Foundation
import CryptoKit
import SQLite3
import ImageIO

func matches(_ pattern: String, _ value: String) -> [[String]] {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
    let string = value as NSString
    return regex.matches(in: value, range: NSRange(location: 0, length: string.length)).map { match in
        (0..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? "" : string.substring(with: match.range(at: $0)) }
    }
}
func normalizeSong(_ value: String) -> String {
    value.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
}
// Apple Music 的资料库与歌词来源可能使用不同字形，只转换检索用的文本。
func simplifiedMusicText(_ text: String) -> String {
    text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
}
// 苹果播放信息可能比歌词源多一个母带重制后缀。只处理独立的末尾标注，保留 Live、Remix 和重录等版本信息。
func withoutRemasterSuffix(_ value: String) -> String {
    let label = #"(?:(?:19|20)\d{2}\s*)?(?:remaster(?:ed|ing)?|重[制製]版)(?:\s+(?:19|20)\d{2})?"#
    let suffix = #"(?:[（(\[]\s*\#(label)\s*[）)\]]|\s+[-–—]\s+\#(label))\s*$"#
    guard let range = value.range(of: suffix, options: [.regularExpression, .caseInsensitive]) else { return value }
    let base = trimmed(String(value[..<range.lowerBound]))
    return normalizeSong(base).isEmpty ? value : base
}
func parseLyrics(_ text: String) -> [JSONObject] {
    let offset = (matches(#"\[offset:([+-]?\d+)\]"#, text).first.flatMap { Double($0[1]) } ?? 0) / 1000
    var groups = [Double: [String]]()
    for line in text.components(separatedBy: .newlines) {
        let tags = matches(#"\[(\d{1,3}):([0-5]\d)(?:[.:](\d{1,3}))?\]"#, line)
        let content = String(trimmed(line.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)).prefix(300))
        for tag in tags {
            let stamp = max(0, (Double(tag[1]) ?? 0) * 60 + (Double(tag[2]) ?? 0) + (Double("0." + tag[3]) ?? 0) - offset)
            if stamp > 86400 { continue }
            if groups[stamp] == nil { groups[stamp] = [] }
            if !content.isEmpty && !groups[stamp]!.contains(content) { groups[stamp]!.append(content) }
        }
    }
    return groups.keys.sorted().prefix(1000).map { ["time": $0, "text": String(groups[$0]!.joined(separator: " / ").prefix(300))] }
}
func parseLyricResponse(_ response: JSONObject) -> [JSONObject] {
    var lines = parseLyrics((response["lrc"] as? JSONObject)?["lyric"] as? String ?? "")
    guard !lines.isEmpty else { return [] }
    let times = lines.map { number($0["time"])! }
    for (field, source) in [("translation", "tlyric"), ("phonetic", "romalrc")] {
        let extra = parseLyrics((response[source] as? JSONObject)?["lyric"] as? String ?? "")
        var index = 0
        for line in extra {
            let time = number(line["time"])!
            while index + 1 < times.count && abs(times[index + 1] - time) < abs(times[index] - time) { index += 1 }
            // 各语言可能缺句或单独标注作者，只按相近时间戳对齐，不能按行号硬凑。
            guard abs(times[index] - time) <= 0.05, let text = line["text"] as? String, !text.isEmpty,
                  let original = lines[index]["text"] as? String, !original.isEmpty, text != original else { continue }
            lines[index][field] = text
        }
    }
    return lines
}
func lyricFetch(_ path: String, _ values: [String: String]) throws -> JSONObject {
    var url = URLComponents(string: "https://music.163.com/api/" + path)!
    url.queryItems = values.map { URLQueryItem(name: $0.key, value: $0.value) }
    guard let result = try HTTPFetch.request(url.url!, timeout: 6) as? JSONObject, result["code"] as? Int == 200 else { throw ControlError("歌词服务暂不可用") }
    return result
}
private let neteaseHistoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.netease.163music/Documents/storage/sqlite_storage.sqlite3")

func neteaseSongID(_ track: JSONObject, databaseURL: URL = neteaseHistoryURL) -> Int? {
    neteaseTrack(track, databaseURL: databaseURL)?.id
}

// 歌词和封面用同一套版本校验，不能直接取最近一条播放记录或同名专辑。
private func neteaseTrack(_ track: JSONObject, databaseURL: URL) -> (id: Int, album: JSONObject)? {
    guard track["source"] as? String == "网易云音乐" else { return nil }
    let title = normalizeSong(track["title"] as? String ?? ""), artist = normalizeSong(track["artist"] as? String ?? "")
    let album = normalizeSong(track["album"] as? String ?? "")
    guard !title.isEmpty, !artist.isEmpty, !album.isEmpty, let duration = number(track["duration"]), duration > 0 else { return nil }
    var database: OpaquePointer?, statement: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        if database != nil { sqlite3_close(database) }; return nil
    }
    defer { sqlite3_finalize(statement); sqlite3_close(database) }
    // 播放记录可能正在写入；短暂等锁后回退搜索，不占住音乐采集线程。
    sqlite3_busy_timeout(database, 200)
    // shortcut: 仅兼容当前网易云的最近 100 条播放记录；结构变化时回退搜索，再按新版结构适配。
    guard sqlite3_prepare_v2(database, "SELECT id, jsonStr FROM historyTracks ORDER BY playtime DESC LIMIT 100", -1, &statement, nil) == SQLITE_OK else { return nil }
    while sqlite3_step(statement) == SQLITE_ROW {
        guard let rawID = sqlite3_column_text(statement, 0), let id = Int(String(cString: rawID)), id > 0,
              let bytes = sqlite3_column_blob(statement, 1), (1...262144).contains(Int(sqlite3_column_bytes(statement, 1))),
              let song = try? jsonObject(Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))) else { continue }
        let embeddedID: Int?
        if let value = song["id"] as? String { embeddedID = Int(value) }
        else if number(song["id"]) != nil { embeddedID = song["id"] as? Int }
        else { embeddedID = nil }
        let artists = (song["artists"] as? [JSONObject] ?? []).map { normalizeSong($0["name"] as? String ?? "") }
        guard embeddedID == id, normalizeSong(song["name"] as? String ?? "") == title,
              artists.contains(artist) || artists.joined() == artist,
              let recordAlbum = song["album"] as? JSONObject, normalizeSong(recordAlbum["name"] as? String ?? "") == album,
              let milliseconds = number(song["duration"]), milliseconds > 0, abs(milliseconds / 1000 - duration) <= 1 else { continue }
        return (id, recordAlbum)
    }
    return nil
}

// 只在检索 Apple Music 歌曲时统一两边的署名，播放快照和歌词原文均保留原样。
private struct LyricCredits {
    let title: String
    let artists: [String]
    let album: String
    let hasFeaturedArtist: Bool

    init(title: String, artists: [String], album: String, appleMusic: Bool) {
        guard appleMusic else {
            self.title = title; self.artists = artists; self.album = album; hasFeaturedArtist = false
            return
        }
        var name = simplifiedMusicText(title), singers = artists.map(simplifiedMusicText)
        let originalTitle = name
        // Apple 常把客席歌手放在歌名里，歌词源则列在歌手栏。只移动明确的署名，保留 Live、Remix 等版本。
        for credit in matches(#"[\[(（]\s*(?:feat(?:uring)?|ft)\.?\s+([^\])）]+)[\])）]"#, name) {
            let guest = trimmed(credit[1])
            let guestKey = normalizeSong(guest)
            guard !guestKey.isEmpty else { continue }
            name = name.replacingOccurrences(of: credit[0], with: "")
            // 部分合唱已在歌手字段中列出客席歌手，不能再拼接一次。
            let listed = singers.flatMap { $0.components(separatedBy: CharacterSet(charactersIn: "&、,，/")) }
            if !listed.contains(where: { normalizeSong($0) == guestKey }) { singers.append(guest) }
        }
        hasFeaturedArtist = name != originalTitle
        self.title = trimmed(name)
        self.artists = singers
        self.album = simplifiedMusicText(album).replacingOccurrences(of: #"\s+-\s+(Single|EP)$"#, with: "", options: [.regularExpression, .caseInsensitive])
    }
}

func findNeteaseLyrics(_ track: JSONObject, fetch: (String, [String: String]) throws -> JSONObject = lyricFetch) throws -> [JSONObject] {
    let appleMusic = track["source"] as? String == "Apple Music"
    let rawArtist = track["artist"] as? String ?? "", duration = number(track["duration"]) ?? 0
    let credits = LyricCredits(title: track["title"] as? String ?? "", artists: [rawArtist], album: track["album"] as? String ?? "", appleMusic: appleMusic)
    let title = normalizeSong(credits.title), artist = credits.artists.map(normalizeSong).joined(), album = normalizeSong(credits.album)
    if appleMusic && (title.isEmpty || normalizeSong(rawArtist).isEmpty || duration <= 0) { return [] }
    var songID = neteaseSongID(track)
    // 保留已核实的旧版补录，不能用其他同名版本的时间轴代替。
    if songID == nil && title == "梦醒时分" && artist == "周冰倩" && album == "梦醒时分" && abs(duration - 244.333) <= 1 { songID = 334909 }
    // 先按完整版本查找。重制版去掉后缀后保留歌手，普通曲目仍按歌名重试以避开合唱连接符。
    let query = credits.title + " " + credits.artists[0]
    let base = appleMusic ? withoutRemasterSuffix(credits.title) : credits.title
    let retry = base == credits.title ? credits.title : base + " " + credits.artists[0]
    let baseTitle = normalizeSong(base), baseAlbum = normalizeSong(withoutRemasterSuffix(credits.album))
    for keyword in (appleMusic ? [query, retry] : [query]) where songID == nil {
        let result = try fetch("search/get", ["s": keyword, "type": "1", "limit": "30"])
        let songs = (result["result"] as? JSONObject)?["songs"] as? [JSONObject] ?? []
        var candidates = [(rank: Int, delta: Double, id: Int)]()
        for song in songs.prefix(30) {
            guard let milliseconds = number(song["duration"]), milliseconds > 0, abs(milliseconds / 1000 - duration) <= 4,
                  number(song["id"]) != nil, let id = song["id"] as? Int, id > 0 else { continue }
            let candidate = LyricCredits(title: song["name"] as? String ?? "",
                artists: (song["artists"] as? [JSONObject] ?? []).map { $0["name"] as? String ?? "" },
                album: (song["album"] as? JSONObject)?["name"] as? String ?? "", appleMusic: appleMusic)
            let artists = candidate.artists.map(normalizeSong)
            // 明确标了客席歌手时，要核对完整阵容，避免把同名的独唱版与合作版混用。
            let soloMatch = !credits.hasFeaturedArtist && !candidate.hasFeaturedArtist && artists.contains(artist)
            let sameArtists = artists.joined() == artist || (appleMusic && artists.joined(separator: "和") == artist)
            guard !artist.isEmpty, soloMatch || sameArtists else { continue }
            let name = normalizeSong(candidate.title), recordAlbum = normalizeSong(candidate.album)
            let delta = abs(milliseconds / 1000 - duration)
            if name == title {
                candidates.append((recordAlbum == album ? 0 : 1, delta, id))
            } else if name == baseTitle, sameArtists, delta <= 1, !baseAlbum.isEmpty,
                      recordAlbum == baseAlbum || recordAlbum == album {
                // 仅当完整阵容、专辑和时长都吻合时，才允许用未标重制的时间轴。
                candidates.append((2, delta, id))
            }
        }
        songID = candidates.min { ($0.rank, $0.delta, $0.id) < ($1.rank, $1.delta, $1.id) }?.id
    }
    guard let id = songID else { return [] }
    let data = try fetch("song/lyric", ["id": String(id), "lv": "-1", "kv": "-1", "tv": "-1", "rv": "-1"])
    return parseLyricResponse(data)
}

private func qqMusicFetch(_ url: URL) throws -> JSONObject {
    guard let result = try HTTPFetch.request(url, timeout: 6) as? JSONObject,
          number(result["code"]) == 0 else { throw ControlError("QQ 音乐歌词服务暂不可用") }
    return result
}

func parseQQLyricResponse(_ response: JSONObject) throws -> [JSONObject] {
    // 显式请求普通 LRC；不能把加密或逐字歌词当作普通文本解析。
    guard number(response["qrc"]) == 0, number(response["crypt"]) == 0 else {
        throw ControlError("QQ 音乐返回了不支持的歌词格式")
    }
    var translated = JSONObject()
    for (field, target) in [("lyric", "lrc"), ("trans", "tlyric"), ("roma", "romalrc")] {
        guard let encoded = response[field] as? String, !encoded.isEmpty else { continue }
        guard let data = Data(base64Encoded: encoded), let text = String(data: data, encoding: .utf8) else {
            throw ControlError("QQ 音乐歌词编码无效")
        }
        // QQ 用 // 表示没有翻译或注音，不能把占位符展示给用户。
        let lines = text.components(separatedBy: .newlines).filter {
            field == "lyric" || trimmed($0.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)) != "//"
        }
        translated[target] = ["lyric": lines.joined(separator: "\n")]
    }
    return parseLyricResponse(translated)
}

func findQQLyrics(_ track: JSONObject, fetch: (URL) throws -> JSONObject = qqMusicFetch) throws -> [JSONObject] {
    let appleMusic = track["source"] as? String == "Apple Music"
    let rawTitle = trimmed(track["title"] as? String ?? ""), rawArtist = trimmed(track["artist"] as? String ?? "")
    let credits = LyricCredits(title: rawTitle, artists: [rawArtist], album: track["album"] as? String ?? "", appleMusic: appleMusic)
    let title = normalizeSong(credits.title), artist = credits.artists.map(normalizeSong).joined(), album = normalizeSong(credits.album)
    guard !title.isEmpty, !normalizeSong(rawArtist).isEmpty, let duration = number(track["duration"]), duration > 0 else { return [] }
    // 联想搜索不识别括号中的版本；只放宽检索词，详情仍严格核对完整标题和时长。
    let stem = trimmed(credits.title.replacingOccurrences(of: #"\s*[（(][^）)]*[）)]"#, with: "", options: .regularExpression))
    let queryTitle = stem.isEmpty ? credits.title : stem
    let query = queryTitle + " " + credits.artists[0]
    var mids = [String]()
    // Apple Music 回退只用歌名和歌手联合检索，QQ 播放时保留原来的两次联想搜索。
    for keyword in (appleMusic ? [query] : [query, queryTitle]) {
        var url = URLComponents(string: "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg")!
        url.queryItems = [URLQueryItem(name: "key", value: keyword), URLQueryItem(name: "format", value: "json")]
        let result = try fetch(url.url!)
        guard let songs = (result["data"] as? JSONObject)?["song"] as? JSONObject else { continue }
        for song in (songs["itemlist"] as? [JSONObject] ?? []).prefix(4) {
            guard let mid = song["mid"] as? String, mid.range(of: #"^[A-Za-z0-9]{1,64}$"#, options: .regularExpression) != nil,
                  !mids.contains(mid) else { continue }
            mids.append(mid)
        }
    }
    guard !mids.isEmpty else { return [] }
    func musicURL(_ request: JSONObject) throws -> URL {
        var url = URLComponents(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!
        url.queryItems = [URLQueryItem(name: "data", value: String(decoding: try jsonData(request), as: UTF8.self))]
        return url.url!
    }
    var request: JSONObject = ["comm": ["ct": 24, "cv": 0]]
    for (index, mid) in mids.enumerated() {
        request["song\(index)"] = ["module": "music.pf_song_detail_svr", "method": "get_song_detail_yqq", "param": ["song_mid": mid]]
    }
    let details = try fetch(musicURL(request))
    var candidates = [(albumDiffers: Bool, delta: Double, id: Int, duration: Int)]()
    for (index, mid) in mids.enumerated() {
        guard let result = details["song\(index)"] as? JSONObject, number(result["code"]) == 0,
              let song = (result["data"] as? JSONObject)?["track_info"] as? JSONObject,
              song["mid"] as? String == mid, number(song["id"]) != nil, let id = song["id"] as? Int, id > 0,
              let seconds = number(song["interval"]), seconds > 0, seconds <= 86400, abs(seconds - duration) <= 4 else { continue }
        let songTitle = song["title"] as? String ?? song["name"] as? String ?? ""
        // 缺少歌手栏时，不能把标题中仅有的客席署名当成主唱。
        guard let singers = song["singer"] as? [JSONObject], !singers.isEmpty else { continue }
        let recordAlbum = song["album"] as? JSONObject ?? [:]
        let albumName = recordAlbum["name"] as? String ?? recordAlbum["title"] as? String ?? ""
        let names = singers.map { $0["name"] as? String ?? "" }
        let displayNames = singers.map { $0["title"] as? String ?? $0["name"] as? String ?? "" }
        let versions = [names, displayNames].lazy.map {
            LyricCredits(title: songTitle, artists: $0, album: albumName, appleMusic: appleMusic)
        }
        guard let match = versions.first(where: { candidate in
            guard normalizeSong(candidate.title) == title else { return false }
            let artists = candidate.artists.map(normalizeSong)
            // 跨曲库时必须核对完整署名，不能仅凭合唱中的一位歌手匹配独唱版。
            if appleMusic {
                return !artists.contains("") && (artists.joined() == artist || artists.joined(separator: "和") == artist)
            }
            return artists.contains(artist) || artists.joined() == artist
        }) else { continue }
        candidates.append((normalizeSong(match.album) != album, abs(seconds - duration), id, Int(seconds)))
    }
    guard let match = candidates.sorted(by: {
        $0.albumDiffers != $1.albumDiffers ? !$0.albumDiffers : ($0.delta != $1.delta ? $0.delta < $1.delta : $0.id < $1.id)
    }).first else { return [] }
    let lyrics = try fetch(musicURL(["comm": ["ct": 24, "cv": 0], "lyric": ["module": "music.musichallSong.PlayLyricInfo",
        "method": "GetPlayLyricInfo", "param": ["songID": match.id, "songType": 0, "crypt": 0, "qrc": 0, "trans": 1, "roma": 1, "interval": match.duration]]]))
    guard let result = lyrics["lyric"] as? JSONObject, number(result["code"]) == 0,
          let data = result["data"] as? JSONObject, number(data["songID"]) == Double(match.id) else {
        throw ControlError("QQ 音乐歌词响应无效")
    }
    return try parseQQLyricResponse(data)
}

func findLyrics(_ track: JSONObject,
                netease: (JSONObject) throws -> [JSONObject] = { try findNeteaseLyrics($0) },
                qq: (JSONObject) throws -> [JSONObject] = { try findQQLyrics($0) }) throws -> [JSONObject] {
    let source = track["source"] as? String
    // QQ 曲库与网易云不同，先按原平台匹配；未找到或平台暂不可用时保留原有检索。
    if source == "QQ 音乐", let lines = try? qq(track), !lines.isEmpty { return lines }
    guard source == "Apple Music" else { return try netease(track) }
    // 苹果缓存由调用方优先读取。网易云没有可用时间轴才查询 QQ，避免向多个平台同时发送歌曲信息。
    let primary = Result { try netease(track) }
    if case let .success(lines) = primary, !lines.isEmpty { return lines }
    let fallback = try qq(track)
    // 网易云请求失败且 QQ 没有匹配时，保留获取失败状态，不能断言两边都没有歌词。
    return fallback.isEmpty ? try primary.get() : fallback
}

func media(_ arguments: [String], limit: Int = 2_000_000) throws -> Data {
    let base = NativePaths.resources.appendingPathComponent("MediaAdapter")
    let result = try execute("/usr/bin/perl", [base.appendingPathComponent("mediaremote-adapter.pl").path,
        base.appendingPathComponent("MediaRemoteAdapter.framework").path,
        base.appendingPathComponent("MediaRemoteAdapterTestClient").path] + arguments, timeout: 4, limit: limit)
    guard result.0 == 0 else { throw ControlError("系统媒体接口不可用") }
    return result.1
}
func readPlayer() throws -> JSONObject {
    try playerSnapshot(media(["get", "--no-artwork", "--now"]))
}
func playerSnapshot(_ data: Data) throws -> JSONObject {
    guard let player = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? JSONObject else { return ["state": "idle"] }
    let sources = ["com.netease.163music": "网易云音乐", "com.apple.Music": "Apple Music", "com.spotify.client": "Spotify", "com.tencent.QQMusicMac": "QQ 音乐"]
    // 系统有时返回辅助进程。仅在父应用明确为「音乐」时回退，统一用主应用生成歌曲标识。
    var bundle = player["bundleIdentifier"] as? String ?? ""
    if sources[bundle] == nil && player["parentApplicationBundleIdentifier"] as? String == "com.apple.Music" { bundle = "com.apple.Music" }
    guard let source = sources[bundle] else { return ["state": "idle"] }
    let playing = player["playing"] as? Bool == true
    let elapsed = number(player["elapsedTime"]), estimated = number(player["elapsedTimeNow"])
    // QQ 音乐暂停后仍可能上报 1 倍速。保留原始进度用于识别拖动，暂停点由连续采样确定。
    let position = source == "QQ 音乐" && !playing ? elapsed ?? estimated : estimated ?? elapsed
    guard let duration = number(player["duration"]), let position else { return ["state": "unavailable"] }
    let title = player["title"] as? String ?? "", artist = player["artist"] as? String ?? "", album = player["album"] as? String ?? ""
    let identity = try jsonData([bundle, title, artist, album, duration])
    let hash = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
    return ["state": "ready", "title": String(title.prefix(300)), "artist": String(artist.prefix(300)), "album": String(album.prefix(300)), "source": source,
            "trackId": hash, "playing": playing, "duration": max(0, min(duration, 86400)),
            "position": max(0, min(position, duration)), "lyricsState": "loading", "lines": [JSONObject]()]
}

enum MusicArtwork {
    private static func neteaseURL(_ album: JSONObject) -> URL? {
        // 网易云历史里可能是明文 HTTP 地址。只提取已知的 CDN 分片和图片标识，重新构造 HTTPS 请求。
        guard let raw = album["picUrl"] as? String ?? album["cover"] as? String, raw.utf8.count <= 256,
              let parts = matches(#"\Ahttps?://p([0-9]{1,2})\.music\.126\.net/([A-Za-z0-9_-]{22}==)/([1-9][0-9]{0,19})\.jpg\z"#, raw).first else { return nil }
        if let id = album["picId"] {
            guard (id as? String ?? (id as? NSNumber)?.stringValue) == parts[3] else { return nil }
        }
        return URL(string: "https://p\(parts[1]).music.126.net/\(parts[2])/\(parts[3]).jpg?param=640y640")
    }

    static func neteaseCover(_ track: JSONObject, databaseURL: URL = neteaseHistoryURL,
                             fetch: (URL) throws -> Data = { try HTTPFetch.requestData($0, timeout: 4, limit: 2_000_000) }) -> String? {
        guard track["source"] as? String == "网易云音乐" else { return nil }
        var match = neteaseTrack(track, databaseURL: databaseURL)
        if match == nil {
            // 切歌时媒体通知可能早于历史写入。只在后台取图线程补查一次，避免小图被整首缓存。
            Thread.sleep(forTimeInterval: 0.5)
            match = neteaseTrack(track, databaseURL: databaseURL)
        }
        guard let album = match?.album, let url = neteaseURL(album), let image = try? fetch(url) else { return nil }
        return thumbnail(image)
    }

    // 系统原图可能有几 MB。只传重新编码的小图，移除原图元数据，也限制解码尺寸。
    static func thumbnail(_ data: Data) -> String? {
        guard data.count <= 6_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, (1...8192).contains(width),
              let height = props[kCGImagePropertyPixelHeight] as? Int, (1...8192).contains(height) else { return nil }
        for size in [640, 384] {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: size]
            let bytes = NSMutableData()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let output = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.81] as CFDictionary)
            if CGImageDestinationFinalize(output), bytes.length <= 147_456 { return bytes.base64EncodedString() }
        }
        return nil
    }

    static func appleURL(_ raw: String?) -> URL? {
        // 只访问苹果的 HTTPS 封面路径，不把本机缓存中的任意地址交给网页或下载器。
        guard let raw, raw.utf8.count <= 1024, let slash = raw.lastIndex(of: "/"),
              let url = URL(string: String(raw[...slash]) + "640x640bb.jpg"),
              url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, url.path.hasPrefix("/image/thumb/"),
              let host = url.host, host.range(of: #"^is[0-9]+(-ssl)?\.mzstatic\.com$"#, options: .regularExpression) != nil else { return nil }
        return url
    }

    static func matchingCover(_ track: JSONObject, results: [JSONObject]) -> URL? {
        // 苹果不同地区的曲库可能使用不同字形；同名曲、翻唱及不同专辑不能互借封面。
        func key(_ raw: Any?) -> String {
            let text = raw as? String ?? ""
            return normalizeSong((text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text)
                .replacingOccurrences(of: "祇", with: "只"))
        }
        let title = key(track["title"]), album = key(track["album"]), artist = key(track["artist"])
        guard !title.isEmpty, !album.isEmpty, !artist.isEmpty, let duration = number(track["duration"]), duration > 0 else { return nil }
        for result in results.prefix(25) {
            guard let ms = number(result["trackTimeMillis"]), abs(ms / 1000 - duration) <= 2,
                  key(result["trackName"]) == title, key(result["artistName"]) == artist,
                  key(result["collectionName"]) == album,
                  let url = appleURL(result["artworkUrl100"] as? String) else { continue }
            return url
        }
        return nil
    }

    static func lookup(_ track: JSONObject, directory: URL) -> String? {
        // 网易云交给系统的图通常只有 100 像素。先取匹配专辑的大图，失败时仍可使用系统封面。
        if let cover = neteaseCover(track) { return cover }
        // 额外取图时可能已经切歌，先用同一份播放信息重新计算标识。
        if let data = try? media(["get", "--now"], limit: 8_000_000),
           let current = try? playerSnapshot(data), current["trackId"] as? String == track["trackId"] as? String,
           let encoded = (try? jsonObject(data))?["artworkData"] as? String,
           let bytes = Data(base64Encoded: encoded), let result = thumbnail(bytes) { return result }
        guard track["source"] as? String == "Apple Music" else { return nil }
        var url = appleURL(AppleMusicLyrics.artworkURL(track, directory: directory))
        if url == nil, let title = track["title"] as? String, !title.isEmpty,
           let album = track["album"] as? String, !album.isEmpty, let artist = track["artist"] as? String, !artist.isEmpty {
            // 部分地区商店不提供歌曲搜索。仅在苹果未提供封面时用歌名检索公开音乐目录。
            var query = URLComponents(string: "https://itunes.apple.com/search")!
            let region = Locale.current.region?.identifier ?? "US"
            query.queryItems = [URLQueryItem(name: "term", value: title), URLQueryItem(name: "country", value: region == "CN" ? "hk" : region.lowercased()),
                                URLQueryItem(name: "entity", value: "song"), URLQueryItem(name: "limit", value: "25")]
            if let search = query.url, let response = try? HTTPFetch.request(search, timeout: 8, limit: 512_000) as? JSONObject,
               let results = response["results"] as? [JSONObject] { url = matchingCover(track, results: results) }
        }
        guard let url, let image = try? HTTPFetch.requestData(url, timeout: 6, limit: 2_000_000) else { return nil }
        return thumbnail(image)
    }
}

final class NativeMusic {
    private let lock = NSLock(), commandLock = NSLock()
    private let lookupLyrics: (JSONObject) throws -> [JSONObject]
    private let appleCache: URL
    private var value: JSONObject = ["state": "offline"], received = 0.0, enabled = true
    private var initialDuration: Double?
    private var incompleteSince: Date?
    private var qqPausePosition: Double?
    private var layout = "standard"
    private var appleStyle = false
    private var modernStyle = false
    private var backgroundEnabled: Bool?
    // 两种样式共用一张封面，进度定位和快进快退仍只在 Apple Music 样式下开放。
    private var showsArtwork: Bool { appleStyle || modernStyle }
    private var skipSeconds: Int?
    private let lookupArtwork: (JSONObject, URL) -> String?
    private var artworkID: String?, artwork: String?, artworkLoading = false
    private var retryArtworkAt = Date.distantPast
    private var translationEnabled = false, phoneticEnabled = false
    private struct CachedLyrics {
        let fetched: Date
        let state: String
        let lines: [JSONObject]
        var retryAppleAt: Date?
    }
    private var cache: [String: CachedLyrics] = [:], loading = Set<String>()
    private var completed = [String: Bool](), order = [String]()
    init(appleCache: URL = AppleMusicLyrics.cacheDirectory, lookupLyrics: @escaping (JSONObject) throws -> [JSONObject] = { try findLyrics($0) },
         lookupArtwork: @escaping (JSONObject, URL) -> String? = MusicArtwork.lookup) {
        self.appleCache = appleCache; self.lookupArtwork = lookupArtwork; self.lookupLyrics = lookupLyrics
    }
    func setEnabled(_ next: Bool) {
        lock.lock(); defer { lock.unlock() }
        enabled = next
        if !next { value = ["state": "offline"]; qqPausePosition = nil; artworkID = nil; artwork = nil }
    }
    func setLayout(_ next: String, appleStyle: Bool = false, modernStyle: Bool = false, backgroundEnabled: Bool = false, skipSeconds: Int? = nil) {
        lock.lock(); defer { lock.unlock() }
        layout = (try? validatedMusicLayout(next)) ?? "standard"
        self.appleStyle = appleMusicStyleKey(for: layout) != nil && appleStyle
        self.modernStyle = layout == "standard" && modernStyle
        // 背景开关不影响封面采集。全屏音乐及简洁样式的快照不携带该字段。
        self.backgroundEnabled = showsArtwork && layout != "full" ? backgroundEnabled : nil
        self.skipSeconds = skipSeconds
        if !showsArtwork { artworkID = nil; artwork = nil }
    }
    func setLyricOptions(translation: Bool, phonetic: Bool) { lock.lock(); translationEnabled = translation; phoneticEnabled = phonetic; lock.unlock() }
    func isEnabled() -> Bool { lock.lock(); defer { lock.unlock() }; return enabled }
    func snapshot(knownArtwork: String? = nil) -> JSONObject {
        lock.lock(); defer { lock.unlock() }
        // 停用与采集离线必须区分，网页用此开关决定是否为歌词保留布局空间。
        var result: JSONObject = enabled && ProcessInfo.processInfo.systemUptime - received <= 8 ? value : ["state": "offline"]
        result["enabled"] = enabled; result["layout"] = layout
        result["appleStyleEnabled"] = appleStyle
        result["modernStyleEnabled"] = modernStyle
        result["backgroundEnabled"] = backgroundEnabled
        // 旧版控制台不会上报此能力，网页仍可显示它的进度，但不能向它发送定位指令。
        if appleStyle && result["state"] as? String == "ready" {
            result["seekSupported"] = true
            // 缺省代表关闭，拖动进度和点击歌词仍然可用。
            if let skipSeconds { result["skipSeconds"] = skipSeconds }
        }
        if showsArtwork, let id = result["trackId"] as? String, id == artworkID, id != knownArtwork {
            result["artwork"] = artwork
        }
        result["translationEnabled"] = translationEnabled; result["phoneticEnabled"] = phoneticEnabled
        if result["state"] as? String == "ready" {
            if result["playing"] as? Bool == true {
                result["position"] = min(number(result["duration"]) ?? 0, (number(result["position"]) ?? 0) + ProcessInfo.processInfo.systemUptime - received)
            } else if let qqPausePosition {
                result["position"] = qqPausePosition
            }
        }
        return result
    }
    private func loadLyrics(_ track: JSONObject, previous: CachedLyrics?, now: Date) -> CachedLyrics {
        let apple = track["source"] as? String == "Apple Music"
        if apple, let lines = AppleMusicLyrics.lookup(track, directory: appleCache) {
            // 苹果的行号只对应本份时间轴，不把其发音或翻译拼到其他版本的歌词上。
            return CachedLyrics(fetched: now, state: "ready", lines: lines)
        }
        // 用户可能在播放后才展开苹果歌词。只补查本地缓存，不反复发起网络搜索。
        let retry = apple ? now.addingTimeInterval(5) : nil
        if var previous, previous.state == "ready" || now.timeIntervalSince(previous.fetched) < 60 {
            previous.retryAppleAt = retry
            return previous
        }
        do {
            let lines = try lookupLyrics(track)
            return CachedLyrics(fetched: now, state: lines.isEmpty ? "missing" : "ready", lines: lines, retryAppleAt: retry)
        } catch {
            return CachedLyrics(fetched: now, state: "error", lines: [], retryAppleAt: retry)
        }
    }
    // 持锁调度，取图在锁外执行。只保留当前歌曲一张封面，慢请求不能阻塞播放进度或覆盖新歌。
    private func updateArtwork(_ track: JSONObject, now: Date) {
        let id = showsArtwork ? track["trackId"] as? String : nil
        if id != artworkID { artworkID = id; artwork = nil; retryArtworkAt = .distantPast }
        guard let id, artwork == nil, !artworkLoading, now >= retryArtworkAt else { return }
        artworkLoading = true
        retryArtworkAt = now.addingTimeInterval(60)
        DispatchQueue.global(qos: .utility).async {
            let image = self.lookupArtwork(track, self.appleCache)
            self.lock.lock(); defer { self.lock.unlock() }
            self.artworkLoading = false
            if self.artworkID == id { self.artwork = image }
        }
    }
    // 持锁核对当前歌曲。Apple Music 会在毫秒和更高精度间切换，容差始终相对首次读数，
    // 只复用标识和短暂缺失的署名，不修改实际时长、进度和播放状态。
    private func resolveTrack(_ sample: JSONObject, now: Date) -> (track: JSONObject, incomplete: Bool) {
        guard let id = value["trackId"] as? String, sample["trackId"] as? String != id,
              sample["state"] as? String == "ready", ProcessInfo.processInfo.systemUptime - received <= 8,
              let source = sample["source"] as? String, source == value["source"] as? String,
              let title = sample["title"] as? String, !title.isEmpty, title == value["title"] as? String,
              let initialDuration, let duration = number(sample["duration"]),
              abs(duration - initialDuration) <= 0.010 + max(duration.ulp, initialDuration.ulp) else { return (sample, false) }
        var track = sample, incomplete = false
        for key in ["artist", "album"] {
            let current = sample[key] as? String ?? "", previous = value[key] as? String ?? ""
            if current == previous { continue }
            // 非空字段冲突或进度跳变可能是同名的另一首歌，不能套用上一首的歌词。
            guard current.isEmpty, now.timeIntervalSince(incompleteSince ?? now) < 1,
                  let position = number(sample["position"]), let last = number(value["position"]),
                  abs(position - last) <= 1 else { return (sample, false) }
            track[key] = previous
            incomplete = true
        }
        track["trackId"] = id
        return (track, incomplete)
    }
    // 控制前和回读时使用同一判定，只有采纳样本时才推进缺失计时。
    private func matchesTrack(_ sample: JSONObject, _ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return resolveTrack(sample, now: Date()).track["trackId"] as? String == id
    }
    func update(_ sample: JSONObject, now: Date = Date(), pollStarted: Double? = nil,
                pausePosition: Double? = nil, didSeek: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        // 控制回读和轮询可能并发，丢弃确认暂停或定位前就已发出的旧轮询。
        guard enabled else { return }
        if let pollStarted, pollStarted < received { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let (track, incomplete) = resolveTrack(sample, now: now)
        if track["trackId"] as? String != value["trackId"] as? String {
            initialDuration = number(track["duration"])
        }
        incompleteSince = incomplete ? (incompleteSince ?? now) : nil
        // QQ 音乐暂停时的原始进度可能仍是几秒前的值。仅覆盖对外显示，保留原值以识别后续拖动。
        if track["source"] as? String == "QQ 音乐", track["playing"] as? Bool == false,
           let id = track["trackId"] as? String, !didSeek {
            if let pausePosition {
                qqPausePosition = pausePosition
            } else if value["trackId"] as? String != id || uptime - received > 8 {
                qqPausePosition = nil
            } else if value["playing"] as? Bool == true, let previous = number(value["position"]) {
                // 直接在播放器暂停时，沿用最后一次播放采样推算到本轮的进度。
                qqPausePosition = min(number(track["duration"]) ?? previous, previous + (uptime - received))
            } else if number(track["position"]) != number(value["position"]) {
                qqPausePosition = nil
            }
        } else {
            qqPausePosition = nil
        }
        updateArtwork(track, now: now)
        var next = track
        if let id = track["trackId"] as? String {
            let cached = cache[id]
            if let cached { next["lyricsState"] = cached.state; next["lines"] = cached.lines }
            // 切歌时播放记录可能尚未落盘，未匹配与请求失败都须重试，不能永久缓存无歌词。
            let due = cached.map { ($0.state != "ready" && now.timeIntervalSince($0.fetched) >= 60) ||
                ($0.retryAppleAt.map { now >= $0 } ?? false) } ?? true
            if due && !loading.contains(id) {
                loading.insert(id)
                DispatchQueue.global().async {
                    let result = self.loadLyrics(track, previous: cached, now: now)
                    self.lock.lock(); defer { self.lock.unlock() }
                    self.cache[id] = result
                    self.loading.remove(id)
                    if self.cache.count > 32, let oldest = self.cache.min(by: { $0.value.fetched < $1.value.fetched })?.key { self.cache.removeValue(forKey: oldest) }
                }
            }
        }
        value = next; received = uptime
    }
    func control(_ command: JSONObject, started: Double = ProcessInfo.processInfo.systemUptime,
                 read: () throws -> JSONObject = readPlayer,
                 send: ([String]) throws -> Void = { _ = try media($0) }) -> JSONObject {
        commandLock.lock(); defer { commandLock.unlock() }
        let requestID = command["requestId"] as? String ?? UUID().uuidString.lowercased()
        if let success = completed[requestID] { return ["ok": success, "snapshot": snapshot()] }
        let action = command["action"] as? String ?? "", track = command["trackId"] as? String ?? ""
        let seconds = number(command["expiresIn"]) ?? 8, deadline = started + seconds
        let seek = action == "seek" || action == "seekPlay"
        guard seek || ["previous", "next", "play", "pause", "replay"].contains(action), track.count == 64,
              seconds > 0 && seconds <= 8, isEnabled(), ProcessInfo.processInfo.systemUptime < deadline,
              let before = try? read(), matchesTrack(before, track),
              ProcessInfo.processInfo.systemUptime < deadline else { return ["ok": false, "error": "unavailable"] }
        var success = false
        do {
            let args = ["previous": ["send", "5"], "next": ["send", "4"], "play": ["send", "0"], "pause": ["send", "1"], "replay": ["seek", "0"]]
            let target = number(command["position"])
            if seek {
                // 以播放器此刻的时长为准。网页和中继都使用秒，只有系统媒体适配器接收整数微秒。
                guard snapshot()["appleStyleEnabled"] as? Bool == true, let target,
                      let duration = number(before["duration"]), target >= 0, target < duration, target < 86400 else {
                    return ["ok": false, "error": "unavailable"]
                }
                try send(["seek", String(Int64((target * 1_000_000).rounded()))])
            } else if let arguments = args[action] {
                try send(arguments)
            }
            // 点歌词要从该句开始播放；单独拖进度不改变暂停状态。第二条媒体指令前重新核对曲目。
            if action == "replay" || (action == "seekPlay" && before["playing"] as? Bool != true) {
                guard matchesTrack(try read(), track), ProcessInfo.processInfo.systemUptime < deadline else { throw ControlError("歌曲已切换") }
                try send(["send", "0"])
            }
            let sent = ProcessInfo.processInfo.systemUptime
            // Apple Music 暂停时跨段定位可能要重新缓冲，系统进度比播放器界面更新得晚。
            // 只延长定位回读，命中就返回，不重发指令，也不超过中继的有效期。
            let until = min(deadline, sent + (seek ? 5 : 2))
            while ProcessInfo.processInfo.systemUptime < until {
                let current = try read(), same = matchesTrack(current, track)
                if seek, let target {
                    guard same else { break }
                    let playing = action == "seekPlay" || before["playing"] as? Bool == true
                    // 回读可能滞后一两轮。只确认目标附近且播放状态正确的快照，允许自然播放的时间增量。
                    let elapsed = playing ? ProcessInfo.processInfo.systemUptime - sent : 0
                    if current["playing"] as? Bool == playing, let actual = number(current["position"]),
                       actual >= target - 0.5, actual <= target + elapsed + 0.5 {
                        update(current, didSeek: true); success = true; break
                    }
                } else if current["state"] as? String == "ready" &&
                    ((["previous", "next"].contains(action) && !same) || (same &&
                    ((action == "play" && current["playing"] as? Bool == true) || (action == "pause" && current["playing"] as? Bool == false) ||
                    (action == "replay" && current["playing"] as? Bool == true && (number(current["position"]) ?? 100) < 3)))) {
                    let pausePosition = action == "pause" && before["playing"] as? Bool == true ? number(before["position"]) : nil
                    update(current, pausePosition: pausePosition); success = true; break
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        } catch { }
        completed[requestID] = success; order.append(requestID)
        if order.count > 64 { completed.removeValue(forKey: order.removeFirst()) }
        return ["ok": success, "error": success ? NSNull() : "unconfirmed", "snapshot": snapshot()]
    }
    func run() {
        while true {
            let start = ProcessInfo.processInfo.systemUptime
            // 常驻线程不会自动逐轮排空，媒体查询的临时对象必须在本轮结束时释放。
            autoreleasepool {
                if isEnabled() { update((try? readPlayer()) ?? ["state": "unavailable"], pollStarted: start) }
            }
            Thread.sleep(forTimeInterval: max(0, 0.25 - (ProcessInfo.processInfo.systemUptime - start)))
        }
    }
    func publication(requestedArtwork: String?) -> JSONObject {
        // 中继按歌曲标识索取一次封面。正常心跳及不支持新样式的旧中继都不重复上传图片。
        var song = snapshot()
        if requestedArtwork == nil || song["trackId"] as? String != requestedArtwork { song.removeValue(forKey: "artwork") }
        return song
    }
    func publish() {
        var requestedArtwork: String?
        while true {
            let started = ProcessInfo.processInfo.systemUptime
            autoreleasepool {
                do {
                    let response = try publishDevice("api/device/exchange", ["music": publication(requestedArtwork: requestedArtwork)])
                    requestedArtwork = response["requestArtwork"] as? String
                    if let command = (response["commands"] as? [JSONObject])?.first, let id = command["requestId"] as? String {
                        let result = cloudCommandAllowed(command) ? control(command, started: started) : ["ok": false, "error": "read_only"]
                        let next = publication(requestedArtwork: requestedArtwork)
                        _ = try publishDevice("api/device/exchange", ["music": next, "acks": [["requestId": id, "ok": result["ok"] as? Bool == true]]])
                    }
                } catch { }
            }
            // 停用后仍同步开关，避免公网保留最后一份启用状态。
            Thread.sleep(forTimeInterval: max(0, (isEnabled() ? 0.25 : 1) - (ProcessInfo.processInfo.systemUptime - started)))
        }
    }
}

import Foundation
import SQLite3
import AppKit
import Darwin

@main struct NativeTests {
    static var checks = 0
    static func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try value() else { throw ControlError("验证失败：" + message) }; checks += 1
    }
    static func rejects(_ message: String, _ action: () throws -> Void) throws {
        var rejected = false
        do { try action() } catch { rejected = true }
        try check(rejected, message)
    }
    static func main() throws {
        // 重复执行真实子进程，验证常驻线程不会每次遗留一个管道描述符。
        func openDescriptorCount() -> Int { (0..<4096).filter { fcntl(Int32($0), F_GETFD) >= 0 }.count }
        _ = try execute("/usr/bin/true", [])
        let descriptorsBefore = openDescriptorCount()
        for _ in 0..<100 { _ = try execute("/usr/bin/true", []) }
        try check(openDescriptorCount() <= descriptorsBefore + 2, "连续子进程调用不累积文件描述符")
        let echoed = try execute("/bin/cat", [], input: Data("pipe-test".utf8))
        try check(echoed.0 == 0 && echoed.1 == Data("pipe-test".utf8), "关闭管道仍保留标准输入输出")
        try rejects("启动失败正常返回错误") { _ = try execute("/nonexistent/ipad-pipe-test", []) }
        try rejects("输出超限正常返回错误") { _ = try execute("/usr/bin/printf", ["too-long"], limit: 1) }
        try check(try execute("/bin/sleep", ["1"], timeout: 0.05).0 != 0, "超时停止子进程")
        try check(openDescriptorCount() <= descriptorsBefore + 2, "成功和错误路径均释放管道")
        var consoleUpload = ConsoleSnapshotUpload()
        let consoleData = try jsonData([["id": "test", "name": "测试应用", "state": "idle", "icon": "test-icon"]])
        try check(consoleUpload.needsUpload(consoleData, now: 100), "首次连接上传完整控制台")
        try check(consoleUpload.needsUpload(consoleData, now: 100.1), "未确认成功的上传仍需重试")
        consoleUpload.didUpload(consoleData, now: 100)
        try check(!consoleUpload.needsUpload(consoleData, now: 100.8), "等待下一条指令不重复上传图标")
        try check(!consoleUpload.needsUpload(consoleData, now: 104.99), "未变化的列表在保活前复用")
        try check(consoleUpload.needsUpload(consoleData, now: 105), "五秒时补发列表避免中继过期")
        let changedConsole = try jsonData([["id": "test", "name": "测试应用", "state": "running", "icon": "test-icon"]])
        try check(consoleUpload.needsUpload(changedConsole, now: 101), "执行状态变化立即上传")
        try check(consoleUpload.needsUpload(try jsonData([]), now: 101), "清空控制台立即上传")
        consoleUpload = ConsoleSnapshotUpload()
        try check(consoleUpload.needsUpload(consoleData, now: 101), "连接失败后重新上传完整列表")
        do {
            var settings: JSONObject = ["musicEnabled": true, "dashboardEnabled": false]
            try check(configuredDashboardFeatures(settings) == (true, true), "旧配置默认保留控制台与中转站 Key")
            try updateDashboardFeatures(&settings, ["action": "dashboard-features", "consoleEnabled": false])
            try check(configuredDashboardFeatures(settings) == (false, true) && settings["relayKeysEnabled"] == nil, "独立关闭控制台")
            try updateDashboardFeatures(&settings, ["relayKeysEnabled": false])
            try check(configuredDashboardFeatures(settings) == (false, false), "关闭中转站不重置控制台")
            try updateDashboardFeatures(&settings, ["consoleEnabled": true, "relayKeysEnabled": true])
            try check(configuredDashboardFeatures(settings) == (true, true) && settings["musicEnabled"] as? Bool == true &&
                      settings["dashboardEnabled"] as? Bool == false, "同时恢复两个功能不改变音乐与局域网设置")
            let saved = try jsonData(settings)
            for invalid: Any in [0, 1, "true", NSNull(), [true]] {
                let mixed = try jsonObject(jsonData(["consoleEnabled": false, "relayKeysEnabled": invalid]))
                try rejects("拒绝非布尔开关") { try updateDashboardFeatures(&settings, mixed) }
                try check(try jsonData(settings) == saved && !configuredDashboardFeatures(mixed).relayKeys, "非法请求不部分写入，损坏偏好不开放查询")
            }
            try rejects("拒绝缺少开关的请求") { try updateDashboardFeatures(&settings, ["action": "dashboard-features"]) }
            try rejects("拒绝混入其他设置") { try updateDashboardFeatures(&settings, ["consoleEnabled": false, "musicEnabled": false]) }
        }
        // UA 只做展示，覆盖重叠标识、桌面模式与未知客户端，不能用作设备认证。
        for (ua, expected) in [
            ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/156.0.0.0 Safari/537.36 Edg/156.0.0.0", "Windows · Edge 156"),
            ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Version/18.7.6 Safari/605.1.15", "Mac / iPad（桌面模式） · Safari 18"),
            ("Mozilla/5.0 (iPad; CPU OS 18_0 like Mac OS X) Version/18.0 Safari/604.1", "iPad · iPadOS · Safari 18"),
            ("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0) CriOS/130.0 Safari/604.1", "iPhone · iOS · Chrome 130"),
            ("Mozilla/5.0 (Linux; Android 14) Chrome/130.0 Safari/537.36 EdgA/130.0", "Android · Edge 130"),
            ("Mozilla/5.0 (Linux) Firefox/132.0", "Linux · Firefox 132"),
            ("Mozilla/5.0 (Windows NT 10.0) Chrome/130.0 OPR/115.0", "Windows · Opera 115"),
            ("custom-agent", "未知设备 · 未知浏览器"),
            ("Chrome/", "未知设备 · Chrome"),
            (" \n", "尚未上报设备信息")
        ] { try check(userAgentSummary(ua) == expected, "UA 简介：" + expected) }
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/native-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // 安装隔离使用注入的硬件摘要和临时目录，不读取真实硬件或配对密钥。
        let machineA = String(repeating: "a", count: 64), machineB = String(repeating: "b", count: 64)
        let freshInstall = root.appendingPathComponent("fresh-install", isDirectory: true)
        try FileManager.default.createDirectory(at: freshInstall, withIntermediateDirectories: true)
        let freshSuffix = try InstallationBinding.prepare(directory: freshInstall, hardwareHash: machineA)
        try check(UUID(uuidString: freshSuffix) != nil, "新安装使用独立身份")
        try check(try InstallationBinding.prepare(directory: freshInstall, hardwareHash: machineA) == freshSuffix, "同机重启保持身份")
        let binding = try readJSON(freshInstall.appendingPathComponent("installation.json"))
        try check(Set(binding.keys) == Set(["schema", "hardwareHash", "keychainSuffix"]), "绑定文件仅保存摘要和账户后缀")
        let preservedNames = ["settings.json", "keys.json", "console.json", "station.json"]
        let isolatedNames = ["local-screens.json", "cloud-permissions.json", "runtime.json", "task-order.json"]
        for name in preservedNames + isolatedNames { try writeJSON(["test": name], freshInstall.appendingPathComponent(name)) }
        let clonedSuffix = try InstallationBinding.prepare(directory: freshInstall, hardwareHash: machineB)
        try check(UUID(uuidString: clonedSuffix) != nil && clonedSuffix != freshSuffix, "异机复制重新生成身份")
        try check(try InstallationBinding.prepare(directory: freshInstall, hardwareHash: machineB) == clonedSuffix, "克隆迁移仅执行一次")
        for name in preservedNames {
            try check(try readJSON(freshInstall.appendingPathComponent(name))["test"] as? String == name, "异机迁移保留用户配置：" + name)
        }
        let backups = try FileManager.default.contentsOfDirectory(at: freshInstall.appendingPathComponent("device-migrations"), includingPropertiesForKeys: nil)
        try check(backups.count == 1, "异机会话统一归档")
        for name in isolatedNames {
            try check(!FileManager.default.fileExists(atPath: freshInstall.appendingPathComponent(name).path), "异机不继承配对授权：" + name)
            try check(try readJSON(backups[0].appendingPathComponent(name))["test"] as? String == name, "原会话保留在备份：" + name)
        }
        try check(InstallationBinding.account("display-token", suffix: freshSuffix) != InstallationBinding.account("display-token", suffix: clonedSuffix), "不同安装使用不同本地签名账户")
        try check(InstallationBinding.account("device-token-site", suffix: freshSuffix) != InstallationBinding.account("device-token-site", suffix: clonedSuffix), "不同安装使用不同公网账户")
        let legacyInstall = root.appendingPathComponent("legacy-install", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyInstall, withIntermediateDirectories: true)
        try writeJSON(["publicURL": "https://display.example.com"], legacyInstall.appendingPathComponent("settings.json"))
        try writeJSON(["test": true], legacyInstall.appendingPathComponent("local-screens.json"))
        try check(try InstallationBinding.prepare(directory: legacyInstall, hardwareHash: machineA) == "", "旧安装首次升级保留账户")
        try check(InstallationBinding.account("display-token", suffix: "") == "display-token", "旧账户名兼容")
        try check(FileManager.default.fileExists(atPath: legacyInstall.appendingPathComponent("local-screens.json").path), "旧安装同机升级保留会话")
        try check(try InstallationBinding.prepare(directory: legacyInstall, hardwareHash: machineB) != "", "升级后的旧安装跨机也重置身份")
        let corruptInstall = root.appendingPathComponent("corrupt-install", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptInstall, withIntermediateDirectories: true)
        try writeJSON(["schema": 1, "hardwareHash": machineA, "keychainSuffix": "invalid"], corruptInstall.appendingPathComponent("installation.json"))
        try writeJSON(["test": true], corruptInstall.appendingPathComponent("local-screens.json"))
        try rejects("绑定损坏时拒绝复用旧身份") { _ = try InstallationBinding.prepare(directory: corruptInstall, hardwareHash: machineA) }
        try check(FileManager.default.fileExists(atPath: corruptInstall.appendingPathComponent("local-screens.json").path), "损坏绑定不删除会话数据")
        try rejects("拒绝无效硬件摘要") { _ = try InstallationBinding.prepare(directory: corruptInstall, hardwareHash: "invalid") }
        try check(secureEqual("abc", "abc") && !secureEqual("abc", "abcd"), "认证比较")
        for address in ["http://example.com", "https://user:pass@example.com", "https://example.com/x", "https://example.com?key=x", "file:///tmp", "https://example.com:65536"] {
            try rejects("拒绝不安全地址") { _ = try endpoint(address) }
        }
        try check(try endpoint("http://127.0.0.1:18088").port == 18088, "本机地址可用")
        let legacyTarget = try PairingConnection(config: ["publicURL": "https://ipad.iamxg.com"])
        let customTarget = try PairingConnection(config: ["publicURL": "https://display.example.com"])
        try check(legacyTarget.account("device-token") == "device-token", "升级保留旧站点凭据")
        try check(customTarget.url("api/pairing/register").absoluteString == "https://display.example.com/api/pairing/register", "公网注册使用配置地址")
        try check(customTarget.account("device-token") != legacyTarget.account("device-token"), "新服务器不能复用旧凭据")
        try check(try PairingConnection(config: ["publicURL": "https://display.example.com/"]).account("device-token") == customTarget.account("device-token"), "末尾斜杠不改变凭据归属")
        try rejects("未配置时不连接公网") { _ = try PairingConnection(config: ["publicURL": ""]) }
        try rejects("缺少配置也不默认连接公共服务") { _ = try PairingConnection(config: [:]) }

        try check(number(true) == nil && number(Double.infinity) == nil && number(1) == 1, "数字边界")
        try check(lanAddress("192.168.1.2", interface: "en0", type: "IEEE80211", active: true)?["label"] as? String == "Wi-Fi · en0", "Wi-Fi 地址标签")
        try check(lanAddress("10.0.0.2", interface: "en7", type: "Ethernet", active: true)?["url"] as? String == "http://10.0.0.2:18088", "网线地址与端口")
        try check(lanAddress("127.0.0.1", interface: "lo0", type: "Ethernet", active: true) == nil && lanAddress("169.254.1.2", interface: "en0", type: "Ethernet", active: true) == nil, "过滤回环与自分配地址")
        try check(lanAddress("10.0.0.2", interface: "utun0", type: "PPP", active: true) == nil && lanAddress("10.0.0.3", interface: "en0", type: "Ethernet", active: false) == nil, "过滤虚拟与离线接口")
        let lines = parseLyrics("[offset:1000]\n[00:02.50][00:04.000]你好\n[00:05.00]\n[00:04.0]世界")
        try check(lines.count == 3 && number(lines[0]["time"]) == 1.5 && lines[1]["text"] as? String == "你好 / 世界" && lines[2]["text"] as? String == "", "歌词多时间标签与间奏、偏移")
        try check(normalizeSong("Ａ B_Ｃ！") == "abc", "兼容字符规范化")
        do {
            let original = "[offset:1000]\n[00:02.000]First line\n[00:03.000]\n[00:04.000]Second line\n[00:06.000]Third line"
            let translated = "[offset:2000]\n[00:02.000]译者署名\n[00:03.020]第一句\n[00:04.000]不应填入间奏\n[00:05.000]Second line\n[00:07.000]第三句"
            let phonetic = "[offset:500]\n[00:01.500]first pronunciation\n[00:03.550]second pronunciation\n[00:05.551]too far away"
            let response: JSONObject = ["lrc": ["lyric": original], "tlyric": ["lyric": translated], "romalrc": ["lyric": phonetic]]
            let enriched = parseLyricResponse(response), plain = parseLyrics(original)
            try check(enriched.count == plain.count && enriched.map { number($0["time"]) } == plain.map { number($0["time"]) } && enriched.map { $0["text"] as? String } == plain.map { $0["text"] as? String }, "翻译注音不改变原歌词行、时间轴和间奏")
            try check(enriched[0]["translation"] as? String == "第一句" && enriched[0]["phonetic"] as? String == "first pronunciation", "不同 offset 分别校正后按时间对齐翻译和注音")
            try check(enriched[1]["translation"] == nil && enriched[1]["phonetic"] == nil, "原文间奏不混入翻译或注音")
            try check(enriched[2]["translation"] == nil && enriched[2]["phonetic"] as? String == "second pronunciation", "相同原文不重复，五十毫秒内注音仍可匹配")
            try check(enriched[3]["translation"] as? String == "第三句" && enriched[3]["phonetic"] == nil, "缺句或超出容差的注音不串到下一句")
            let blankResponse: JSONObject = ["lrc": ["lyric": "[00:01.000]原文"], "tlyric": ["lyric": "[00:01.000]   "], "romalrc": ["lyric": "[00:01.000]原文"]]
            let blankExtras = parseLyricResponse(blankResponse)
            try check(blankExtras[0]["translation"] == nil && blankExtras[0]["phonetic"] == nil, "空白或与原文相同的辅助歌词不输出")
            try check(parseLyricResponse(["tlyric": ["lyric": translated], "romalrc": ["lyric": phonetic]]).isEmpty, "没有原文时不单独拼接翻译和注音")
            try check(try jsonData(parseLyricResponse(["lrc": ["lyric": original]])) == jsonData(plain), "没有辅助歌词时保持原解析结果")
        }
        do {
            func encoded(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
            let qqLyrics: JSONObject = ["qrc": 0, "crypt": 0,
                "lyric": encoded("[offset:500]\n[00:01.500]First line\n[00:03.500]Second line"),
                "trans": encoded("[offset:500]\n[00:01.500]第一句\n[00:03.500]//"),
                "roma": encoded("[offset:500]\n[00:01.500]//\n[00:03.500]second pronunciation")]
            let parsed = try parseQQLyricResponse(qqLyrics)
            try check(parsed.count == 2 && number(parsed[0]["time"]) == 1 && number(parsed[1]["time"]) == 3,
                      "QQ 歌词解码并保留时间轴与偏移")
            try check(parsed[0]["translation"] as? String == "第一句" && parsed[1]["phonetic"] as? String == "second pronunciation",
                      "QQ 翻译和注音复用按时间对齐规则")
            try check(parsed[0]["phonetic"] == nil && parsed[1]["translation"] == nil,
                      "QQ 的双斜杠占位不显示为翻译或注音")
            try check(try parseQQLyricResponse(["qrc": 0, "crypt": 0, "trans": encoded("[00:01.00]仅翻译")]).isEmpty,
                      "QQ 没有原文时不单独显示翻译")
            for field in ["qrc", "crypt"] {
                for invalid in [1, true, "0", NSNull()] as [Any] {
                    var response = qqLyrics; response[field] = invalid
                    try rejects("拒绝 QQ 非普通未加密格式：" + field) { _ = try parseQQLyricResponse(response) }
                }
                var missing = qqLyrics; missing.removeValue(forKey: field)
                try rejects("拒绝 QQ 缺少格式字段：" + field) { _ = try parseQQLyricResponse(missing) }
            }
            for field in ["lyric", "trans", "roma"] {
                var response = qqLyrics; response[field] = "not base64!"
                try rejects("拒绝 QQ 损坏的 Base64：" + field) { _ = try parseQQLyricResponse(response) }
                response[field] = Data([0xff, 0xfe]).base64EncodedString()
                try rejects("拒绝 QQ 非 UTF-8 歌词：" + field) { _ = try parseQQLyricResponse(response) }
            }

            let qqTrack: JSONObject = ["source": "QQ 音乐", "title": "Example Song (Live 2024)",
                                      "artist": "Example Artist", "album": "Example Album", "duration": 100]
            func qqSong(_ mid: String, _ id: Int) -> JSONObject {
                ["mid": mid, "id": id, "title": "Example Song (Live 2024)", "name": "Example Song",
                 "interval": 100, "singer": [["name": "Example Artist", "title": "Example Artist（示例）"]],
                 "album": ["name": "Example Album"]]
            }
            func record(_ song: JSONObject) -> JSONObject { ["code": 0, "data": ["track_info": song]] }
            // 替身只接受固定 QQ 路由，核对歌曲身份和请求格式，不访问网络。
            func lookup(_ track: JSONObject = qqTrack, suggestions: [[String]], records: [String: JSONObject],
                        lyricID: Int? = nil, lyricCode: Int = 0) throws -> (lines: [JSONObject], queries: [String], mids: [String], ids: [Int]) {
                var queries = [String](), mids = [String](), ids = [Int]()
                let result = try findQQLyrics(track) { url in
                    let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
                    if url.host == "c.y.qq.com" {
                        try check(url.path == "/splcloud/fcgi-bin/smartbox_new.fcg", "QQ 使用固定联想搜索路由")
                        let query = parts.queryItems!.first { $0.name == "key" }!.value!
                        let index = queries.count; queries.append(query)
                        let values = index < suggestions.count ? suggestions[index] : []
                        return ["code": 0, "data": ["song": ["itemlist": values.map { ["mid": $0] }]]]
                    }
                    try check(url.host == "u.y.qq.com" && url.path == "/cgi-bin/musicu.fcg", "QQ 详情和歌词使用固定 MusicU 路由")
                    let raw = parts.queryItems!.first { $0.name == "data" }!.value!
                    let request = try jsonObject(Data(raw.utf8))
                    if let lyric = request["lyric"] as? JSONObject {
                        try check(lyric["module"] as? String == "music.musichallSong.PlayLyricInfo" &&
                                  lyric["method"] as? String == "GetPlayLyricInfo", "QQ 请求普通歌词接口")
                        let params = lyric["param"] as! JSONObject, id = params["songID"] as! Int
                        ids.append(id)
                        try check(number(params["crypt"]) == 0 && number(params["qrc"]) == 0 &&
                                  number(params["trans"]) == 1 && number(params["roma"]) == 1,
                                  "QQ 请求原文、翻译、注音且关闭逐字和加密格式")
                        var data = qqLyrics; data["songID"] = lyricID ?? id
                        return ["code": 0, "lyric": ["code": lyricCode, "data": data]]
                    }
                    var response: JSONObject = ["code": 0]
                    for key in request.keys.filter({ $0.hasPrefix("song") }).sorted() {
                        let details = request[key] as! JSONObject
                        let params = details["param"] as! JSONObject, mid = params["song_mid"] as! String
                        mids.append(mid)
                        response[key] = records[mid] ?? ["code": 1]
                    }
                    return response
                }
                return (result, queries, mids, ids)
            }
            var otherAlbum = qqSong("OtherAlbum", 10); otherAlbum["album"] = ["name": "Another Album"]
            var preferred = qqSong("Preferred", 20); preferred["interval"] = 103
            let selected = try lookup(suggestions: [["OtherAlbum", "Preferred", "Preferred"], ["Preferred"]],
                                      records: ["OtherAlbum": record(otherAlbum), "Preferred": record(preferred)])
            try check(selected.queries == ["Example Song Example Artist", "Example Song"],
                      "QQ 仅在检索词中移除版本括号，并提供带歌手及仅歌名两次查询")
            try check(selected.mids == ["OtherAlbum", "Preferred"], "QQ 候选跨搜索去重后批量查询详情")
            try check(selected.ids == [20] && selected.lines.count == 2, "QQ 优先同专辑并返回原文、翻译与注音")
            let bounded = try lookup(suggestions: [["A1", "A2", "A3", "A4", "IgnoredA"], ["B1", "B2", "B3", "B4", "IgnoredB"]], records: [:])
            try check(bounded.mids.count == 8 && !bounded.mids.contains("IgnoredA") && !bounded.mids.contains("IgnoredB"),
                      "QQ 每次搜索只取四个候选，最多批量查询八首")
            try check(bounded.lines.isEmpty && bounded.ids.isEmpty, "QQ 无匹配时不请求歌词")
            let invalidMID = try lookup(suggestions: [["../song", "a?b", String(repeating: "a", count: 65)], []], records: [:])
            try check(invalidMID.mids.isEmpty && invalidMID.ids.isEmpty, "QQ 拒绝不合法歌曲标识")
            for (field, wrong) in [("title", "Example Song"), ("mid", "DifferentMID"), ("interval", 104.1),
                                   ("interval", 0), ("interval", true), ("singer", [["name": "Someone Else"]]),
                                   ("id", 0), ("id", true), ("id", 1.5)] as [(String, Any)] {
                var song = qqSong("Candidate", 30); song[field] = wrong
                let rejected = try lookup(suggestions: [["Candidate"], []], records: ["Candidate": record(song)])
                try check(rejected.lines.isEmpty && rejected.ids.isEmpty, "QQ 拒绝错配或无效歌曲字段：" + field)
            }
            var failed = record(qqSong("Candidate", 30)); failed["code"] = 1
            let failedDetail = try lookup(suggestions: [["Candidate"], []], records: ["Candidate": failed])
            try check(failedDetail.lines.isEmpty && failedDetail.ids.isEmpty, "QQ 详情失败时不请求歌词")
            var boundarySong = qqSong("Candidate", 30); boundarySong["interval"] = 104
            let boundary = try lookup(suggestions: [["Candidate"], []], records: ["Candidate": record(boundarySong)])
            try check(boundary.ids == [30], "QQ 接受四秒内的媒体时长精度差")
            var duet = qqSong("Candidate", 30)
            duet["singer"] = [["name": "First Artist"], ["name": "Second Artist"]]
            var duetTrack = qqTrack; duetTrack["artist"] = "First Artist / Second Artist"
            let duetResult = try lookup(duetTrack, suggestions: [["Candidate"], []], records: ["Candidate": record(duet)])
            try check(duetResult.ids == [30], "QQ 按顺序合并多位歌手匹配")
            for field in ["title", "artist", "duration"] {
                var invalidTrack = qqTrack; invalidTrack.removeValue(forKey: field)
                let missingTrack = try lookup(invalidTrack, suggestions: [], records: [:])
                try check(missingTrack.queries.isEmpty && missingTrack.lines.isEmpty, "QQ 缺少当前歌曲必要字段时不查询：" + field)
            }
            try rejects("QQ 拒绝与所选歌曲不同的歌词 ID") {
                _ = try lookup(suggestions: [["Candidate"], []], records: ["Candidate": record(qqSong("Candidate", 30))], lyricID: 31)
            }
            try rejects("QQ 拒绝失败的歌词子请求") {
                _ = try lookup(suggestions: [["Candidate"], []], records: ["Candidate": record(qqSong("Candidate", 30))], lyricCode: 1)
            }

            let apple: JSONObject = ["source": "Apple Music", "title": "風景", "artist": "樂隊",
                                     "album": "風景 - Single", "duration": 100.5]
            let single: JSONObject = ["mid": "Single", "id": 41, "title": "风景", "interval": 102,
                                      "singer": [["name": "乐队"]], "album": ["name": "风景"]]
            var compilation = single
            compilation["mid"] = "Collection"; compilation["id"] = 42
            compilation["interval"] = 100; compilation["album"] = ["name": "精选"]
            let fallback = try lookup(apple, suggestions: [["Collection", "Single"]],
                                      records: ["Collection": record(compilation), "Single": record(single)])
            try check(fallback.queries == ["风景 乐队"] && fallback.ids == [41] && fallback.lines.count == 2,
                      "Apple Music 仅按简体歌名和歌手查 QQ，优先匹配同名单曲")
            for (field, wrong) in [("title", "风景 (Live)"), ("title", "风景 (feat. 小云)"), ("interval", 105),
                                   ("singer", [["name": "其他乐队"]]), ("singer", [["name": "乐队"], ["name": "小云"]])] as [(String, Any)] {
                var mismatch = single; mismatch[field] = wrong
                let rejected = try lookup(apple, suggestions: [["Single"]], records: ["Single": record(mismatch)])
                try check(rejected.ids.isEmpty, "Apple Music 回退 QQ 时排除不同版本、时长和歌手：" + field)
            }
            var noSinger = single; noSinger["title"] = "风景 (feat. 乐队)"; noSinger.removeValue(forKey: "singer")
            try check(try lookup(apple, suggestions: [["Single"]], records: ["Single": record(noSinger)]).ids.isEmpty,
                      "QQ 缺少主唱信息时不能仅凭客席署名匹配")
            var guest = apple; guest["title"] = "風景 (feat. 小雲)"
            var collaboration = single; collaboration["singer"] = [["name": "乐队"], ["name": "小雲"]]
            let duetFallback = try lookup(guest, suggestions: [["Single"]], records: ["Single": record(collaboration)])
            try check(duetFallback.ids == [41], "Apple Music 歌名中的客席与 QQ 繁体合唱署名可匹配")
            for field in ["title", "artist", "duration"] {
                var missing = guest; missing.removeValue(forKey: field)
                try check(try lookup(missing, suggestions: [], records: [:]).queries.isEmpty,
                          "Apple Music 缺少必要信息时不向 QQ 发送检索词：" + field)
            }
        }
        do {
            // 空数组代表没有时间轴，nil 模拟服务故障。记录顺序，避免无意向第二个平台发送已命中的曲目。
            let found: [JSONObject] = [["time": 1.0, "text": "示例"]]
            var calls = [String]()
            func route(_ source: String, netease: [JSONObject]?, qq: [JSONObject]?) throws -> [JSONObject] {
                calls = []
                return try findLyrics(["source": source], netease: { _ in
                    calls.append("网易云")
                    guard let netease else { throw ControlError("网易云不可用") }
                    return netease
                }, qq: { _ in
                    calls.append("QQ")
                    guard let qq else { throw ControlError("QQ 不可用") }
                    return qq
                })
            }
            try check(try route("Apple Music", netease: found, qq: nil).count == 1 && calls == ["网易云"],
                      "Apple Music 已从网易云取得时间轴时不访问 QQ")
            try check(try route("Apple Music", netease: [], qq: found).count == 1 && calls == ["网易云", "QQ"],
                      "Apple Music 缺少网易云时间轴时再查 QQ")
            try check(try route("Apple Music", netease: nil, qq: found).count == 1 && calls == ["网易云", "QQ"],
                      "网易云暂不可用时仍可从 QQ 取得歌词")
            try check(try route("Apple Music", netease: [], qq: []).isEmpty && calls == ["网易云", "QQ"],
                      "两边都没有时间轴时返回未匹配")
            try rejects("网易云失败且 QQ 无匹配时保留错误") { _ = try route("Apple Music", netease: nil, qq: []) }
            try rejects("网易云无匹配且 QQ 失败时保留错误") { _ = try route("Apple Music", netease: [], qq: nil) }
            try check(try route("QQ 音乐", netease: found, qq: []).count == 1 && calls == ["QQ", "网易云"],
                      "QQ 音乐播放时保留原检索顺序")
            for source in ["网易云音乐", "Spotify"] {
                try check(try route(source, netease: [], qq: found).isEmpty && calls == ["网易云"], "不扩展其他播放器的查询范围")
            }
        }
        do {
            // 媒体进程、播放时间和状态可能随轮询变化，同一首歌的控制标识必须保持稳定。
            var mediaInfo: JSONObject = ["bundleIdentifier": "com.apple.Music", "title": "風景 (feat. 小雲)",
                "artist": "樂隊", "album": "風景 - Single", "playing": true, "duration": 205.5,
                "elapsedTime": 0, "elapsedTimeNow": 31.25, "contentItemIdentifier": "仅播放器内部使用"]
            let apple = try playerSnapshot(jsonData(mediaInfo))
            try check(apple["source"] as? String == "Apple Music" && apple["state"] as? String == "ready" &&
                      apple["playing"] as? Bool == true && number(apple["position"]) == 31.25, "Apple Music 采用当前进度")
            try check(apple["title"] as? String == "風景 (feat. 小雲)" && apple["artist"] as? String == "樂隊" &&
                      apple["album"] as? String == "風景 - Single" && apple["contentItemIdentifier"] == nil, "保留原始署名且不透传内部标识")
            mediaInfo["bundleIdentifier"] = "example.helper"
            mediaInfo["parentApplicationBundleIdentifier"] = "com.apple.Music"
            mediaInfo["elapsedTimeNow"] = NSNull(); mediaInfo["elapsedTime"] = 32; mediaInfo["playing"] = false
            let paused = try playerSnapshot(jsonData(mediaInfo))
            try check(paused["trackId"] as? String == apple["trackId"] as? String && paused["source"] as? String == "Apple Music" &&
                      paused["playing"] as? Bool == false && number(paused["position"]) == 32, "Apple Music 辅助进程暂停时回退原始进度")
            mediaInfo["title"] = "另一首"
            try check(try playerSnapshot(jsonData(mediaInfo))["trackId"] as? String != apple["trackId"] as? String, "Apple Music 切歌后不复用旧标识")
            mediaInfo["bundleIdentifier"] = "com.tencent.QQMusicMac"
            try check(try playerSnapshot(jsonData(mediaInfo))["source"] as? String == "QQ 音乐", "已识别的播放器优先于父应用")
            // QQ 音乐暂停后仍可能上报 1 倍速，连续采样的估算进度会继续增长。
            mediaInfo["playbackRate"] = 1
            mediaInfo["elapsedTime"] = 13
            for estimate in [17.65, 20.76] {
                mediaInfo["elapsedTimeNow"] = estimate
                let snapshot = try playerSnapshot(jsonData(mediaInfo))
                try check(snapshot["playing"] as? Bool == false && number(snapshot["position"]) == 13,
                          "QQ 音乐暂停时歌词进度不随估算值前进")
            }
            mediaInfo["elapsedTime"] = 19
            try check(try number(playerSnapshot(jsonData(mediaInfo))["position"]) == 19, "QQ 音乐暂停拖动后采用新的实际进度")
            mediaInfo["playing"] = true
            try check(try number(playerSnapshot(jsonData(mediaInfo))["position"]) == 20.76, "QQ 音乐恢复播放后采用估算进度")
            mediaInfo["playing"] = false
            mediaInfo["elapsedTime"] = NSNull()
            try check(try number(playerSnapshot(jsonData(mediaInfo))["position"]) == 20.76, "QQ 音乐缺少原始进度时保留可用的估算值")
            mediaInfo["bundleIdentifier"] = "example.helper"; mediaInfo["parentApplicationBundleIdentifier"] = "example.other"
            try check(try playerSnapshot(jsonData(mediaInfo))["state"] as? String == "idle", "不通过歌名猜测未知播放器")

            func song(_ id: Int, _ name: String = "风景", _ singers: [String] = ["乐队", "小云"],
                      album: String = "风景", duration: Int = 205500) -> JSONObject {
                ["id": id, "name": name, "artists": singers.map { ["name": $0] }, "album": ["name": album], "duration": duration]
            }
            var queries = [String](), ids = [String]()
            func lookup(_ track: JSONObject, _ pages: [[JSONObject]]) throws -> [JSONObject] {
                queries = []; ids = []
                return try findNeteaseLyrics(track) { path, parameters in
                    if path == "search/get" {
                        let index = queries.count
                        queries.append(parameters["s"] ?? "")
                        return ["result": ["songs": index < pages.count ? pages[index] : []]]
                    }
                    try check(path == "song/lyric", "Apple Music 仅访问原有歌词接口")
                    ids.append(parameters["id"] ?? "")
                    return ["lrc": ["lyric": "[00:12.50]原文"], "tlyric": ["lyric": "[00:12.50]译文"],
                            "romalrc": ["lyric": "[00:12.50]注音"]]
                }
            }
            let result = try lookup(apple, [[song(1, album: "精选辑"), song(2, duration: 205900)]])
            try check(queries == ["风景 乐队"] && ids == ["2"], "繁简、客席署名及单曲专辑后缀不影响同专辑优先")
            try check(result.count == 1 && result[0]["translation"] as? String == "译文" &&
                      result[0]["phonetic"] as? String == "注音" && number(result[0]["time"]) == 12.5, "Apple Music 复用翻译和注音时间轴")
            var duet = apple; duet["title"] = "風景"; duet["artist"] = "樂隊 和 小雲"
            _ = try lookup(duet, [[], [song(3, "风景", ["乐队"]), song(4)]])
            try check(queries == ["风景 乐队 和 小云", "风景"] && ids == ["4"], "仅歌名重试仍校验合唱歌手")
            var repeated = apple; repeated["artist"] = "樂隊 & 小雲"
            _ = try lookup(repeated, [[song(11)]])
            try check(ids == ["11"], "歌名和歌手栏都列出客席时不重复拼接")
            var solo = apple; solo["title"] = "風景"
            _ = try lookup(solo, [[song(12, "风景 (feat. 小云)", ["乐队"])]])
            try check(ids.isEmpty, "不把候选歌名中的客席署名直接丢弃")
            var live = apple; live["title"] = "風景 [feat. 小雲] (Live)"
            _ = try lookup(live, [[song(5), song(6, "风景 (Live)", ["乐队", "其他歌手"]),
                                   song(7, "风景 (Live)", duration: 209501), song(8, "风景 (Remix)")]])
            try check(queries.count == 2 && ids.isEmpty, "Apple Music 拒绝错误版本、客席歌手和超过四秒的时长差")
            _ = try lookup(live, [[song(9, "风景 (Live)")]])
            try check(ids == ["9"], "移动客席署名后仍可匹配同一现场版")
            var remaster = solo
            remaster["title"] = "風景 (2018 Remastering)"
            remaster["album"] = "風景 (2018 Remastering)"
            let original = song(20, "风景", ["乐队"])
            let exact = song(21, "风景 (2018 Remastering)", ["乐队"], album: "风景 (2018 Remastering)")
            _ = try lookup(remaster, [[original, exact]])
            try check(ids == ["21"] && queries.count == 1, "网易云优先匹配完整重制版")
            _ = try lookup(remaster, [[song(22, "风景", ["乐队"], album: "精选")], [original]])
            try check(queries == ["风景 (2018 Remastering) 乐队", "风景 乐队"] && ids == ["20"], "重制版未命中时用原歌名和歌手检索同专辑")
            _ = try lookup(remaster, [[], [song(23, "风景 (Live)", ["乐队"]), song(24, "风景 (Remix)", ["乐队"]),
                song(25, "风景", ["乐队"], duration: 207000), song(26, "风景", ["其他歌手"]),
                song(27, "风景", ["乐队"], album: "精选"), song(28, "风景 (2022 Remastering)", ["乐队"])]])
            try check(ids.isEmpty, "重制版回退拒绝不同版本、时长、歌手和专辑")
            for key in ["title", "artist", "duration"] {
                var missing = apple; missing.removeValue(forKey: key)
                _ = try lookup(missing, [])
                try check(queries.isEmpty && ids.isEmpty, "Apple Music 缺少必要信息时不检索：" + key)
            }
            var other = apple; other["source"] = "Spotify"
            _ = try lookup(other, [[song(10)]])
            try check(queries == ["風景 (feat. 小雲) 樂隊"] && ids.isEmpty, "其他播放器保持原检索词和匹配规则")
        }
        for translation in [false, true] {
            for phonetic in [false, true] {
                let options = try validatedLyricOptions(["translationEnabled": translation, "phoneticEnabled": phonetic])
                try check(options.translation == translation && options.phonetic == phonetic, "独立验证四种歌词开关组合")
            }
        }
        for field in ["translationEnabled", "phoneticEnabled"] {
            for invalid in [0, 1, 1.0, "true", NSNull(), [true]] as [Any] {
                var options: JSONObject = ["translationEnabled": false, "phoneticEnabled": false]
                options[field] = invalid
                try rejects("歌词开关拒绝非布尔值：" + field) { _ = try validatedLyricOptions(options) }
            }
            var missing: JSONObject = ["translationEnabled": false, "phoneticEnabled": false]
            missing.removeValue(forKey: field)
            try rejects("歌词开关拒绝缺失字段：" + field) { _ = try validatedLyricOptions(missing) }
        }
        try rejects("歌词开关拒绝空参数") { _ = try validatedLyricOptions([:]) }
        do {
            // 播放历史只是候选来源，必须用当前媒体信息复核，不能把最近一首直接当作正在播放。
            let musicPath = root.appendingPathComponent("netease.sqlite")
            var musicDB: OpaquePointer?
            try check(sqlite3_open(musicPath.path, &musicDB) == SQLITE_OK, "创建隔离网易云数据库")
            defer { sqlite3_close(musicDB) }
            try check(sqlite3_exec(musicDB, "CREATE TABLE historyTracks (playtime INTEGER, id TEXT, jsonStr TEXT)", nil, nil, nil) == SQLITE_OK, "创建播放历史夹具")
            let musicTrack: JSONObject = ["source": "网易云音乐", "title": "You Are My Sunshine (Version 1)", "artist": "Elizabeth Mitchell", "album": "You Are My Sunshine", "duration": 168.833]
            let musicSong: JSONObject = ["id": "2533578", "name": "You Are My Sunshine (Version 1)", "artists": [["name": "Elizabeth Mitchell"]], "album": ["name": "You Are My Sunshine"], "duration": 168826]
            func songText(_ value: JSONObject) throws -> String { String(decoding: try jsonData(value), as: UTF8.self) }
            func musicRecords(_ records: [(Int, String, String)]) throws {
                try check(sqlite3_exec(musicDB, "DELETE FROM historyTracks", nil, nil, nil) == SQLITE_OK, "清理隔离播放历史")
                var statement: OpaquePointer?
                try check(sqlite3_prepare_v2(musicDB, "INSERT INTO historyTracks VALUES (?, ?, ?)", -1, &statement, nil) == SQLITE_OK, "准备播放历史夹具")
                defer { sqlite3_finalize(statement) }
                for (time, id, json) in records {
                    sqlite3_reset(statement); sqlite3_clear_bindings(statement)
                    sqlite3_bind_int64(statement, 1, Int64(time))
                    sqlite3_bind_text(statement, 2, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    sqlite3_bind_text(statement, 3, json, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    try check(sqlite3_step(statement) == SQLITE_DONE, "写入播放历史夹具")
                }
            }
            let validSongText = try songText(musicSong)
            var wrongVersion = musicSong
            wrongVersion["id"] = "573844205"; wrongVersion["name"] = "You Are My Sunshine (Version 2)"; wrongVersion["duration"] = 179866
            try musicRecords([(1, "2533578", validSongText), (2, "573844205", try songText(wrongVersion)), (3, "broken", "{")])
            let musicBefore = try Data(contentsOf: musicPath)
            try check(neteaseSongID(musicTrack, databaseURL: musicPath) == 2533578, "跳过坏记录和最近的其他版本，匹配真实歌曲 ID")
            try check(try Data(contentsOf: musicPath) == musicBefore, "歌曲查询不修改网易云数据库")
            for (field, mismatch) in [("title", "You Are My Sunshine (Version 2)"), ("artist", "其他歌手"), ("album", "其他专辑")] {
                var track = musicTrack; track[field] = mismatch
                try check(neteaseSongID(track, databaseURL: musicPath) == nil, "拒绝歌曲字段错配：" + field)
            }
            var roundedTrack = musicTrack; roundedTrack["duration"] = 169.826
            try check(neteaseSongID(roundedTrack, databaseURL: musicPath) == 2533578, "允许系统媒体时长的一秒精度差")
            for duration in [0.0, -1.0, 170.0, Double.infinity] {
                var track = musicTrack; track["duration"] = duration
                try check(neteaseSongID(track, databaseURL: musicPath) == nil, "拒绝无效或错配的播放时长")
            }
            for field in ["title", "artist", "album"] {
                var track = musicTrack; track[field] = " "
                try check(neteaseSongID(track, databaseURL: musicPath) == nil, "不使用缺少歌曲信息的本地记录：" + field)
            }
            var otherSource = musicTrack; otherSource["source"] = "Apple Music"
            try check(neteaseSongID(otherSource, databaseURL: musicPath) == nil, "其他播放器不读取网易云历史")
            // 使用离线图片和模拟 CDN，检查封面与歌词共用曲目校验，数据库里的地址不能直接发起请求。
            let imagePath = "/abcdefghijklmnopqrstuv==/123456789012345678.jpg"
            let rawImage = "http://p4.music.126.net" + imagePath
            let sample = try Data(contentsOf: URL(fileURLWithPath: "web/apple-music.png"))
            var requests = [URL]()
            func loadCover(_ track: JSONObject, _ album: JSONObject) throws -> String? {
                var song = musicSong
                song["album"] = album.merging(["name": "You Are My Sunshine"]) { current, _ in current }
                try musicRecords([(1, "2533578", try songText(song)), (2, "573844205", try songText(wrongVersion))])
                return MusicArtwork.neteaseCover(track, databaseURL: musicPath) { url in requests.append(url); return sample }
            }
            let albumArt: JSONObject = ["picUrl": rawImage, "picId": "123456789012345678"]
            let art = try loadCover(musicTrack, albumArt)
            try check(art != nil && art == MusicArtwork.thumbnail(sample), "匹配的网易云专辑图也必须重新编码")
            try check(requests.map(\.absoluteString) == ["https://p4.music.126.net" + imagePath + "?param=640y640"], "只请求 HTTPS 大图")
            try check(MusicArtwork.neteaseCover(musicTrack, databaseURL: musicPath) { _ in throw ControlError("不可用") } == nil, "大图下载失败允许回退系统封面")
            try check(MusicArtwork.neteaseCover(musicTrack, databaseURL: musicPath) { _ in Data("error".utf8) } == nil, "损坏的大图允许回退系统封面")
            try check(try loadCover(otherSource, albumArt) == nil, "其他播放器不取网易云大图")
            try check(try loadCover(musicTrack, ["name": "其他专辑", "picUrl": rawImage]) == nil, "同名歌曲不能借用其他专辑的图片")
            try check(try loadCover(musicTrack, ["picId": "987", "picUrl": rawImage]) == nil, "图片标识与记录不一致时拒绝使用")
            for raw in ["file:///tmp/a.jpg", "https://p4.music.126.net.invalid" + imagePath, "https://p4.music.126.net@invalid" + imagePath,
                        "https://p4.music.126.net:443" + imagePath, rawImage + "?token=test", rawImage + "#fragment", rawImage + "\n"] {
                try check(try loadCover(musicTrack, ["picUrl": raw]) == nil, "不能直接请求本地记录中的任意地址")
            }
            try check(requests.count == 1, "播放器、曲目或地址不匹配时不发起网络请求")
            try check(try loadCover(musicTrack, ["cover": "https://p3.music.126.net" + imagePath]) == art, "兼容仅记录 cover 的专辑")
            var numericID = musicSong; numericID["id"] = 2533578
            try musicRecords([(1, "2533578", try songText(numericID))])
            try check(neteaseSongID(musicTrack, databaseURL: musicPath) == 2533578, "兼容 JSON 中的数字歌曲 ID")
            numericID["id"] = 9007199254740992
            try musicRecords([(1, "9007199254740993", try songText(numericID))])
            try check(neteaseSongID(musicTrack, databaseURL: musicPath) == nil, "大整数 ID 不因浮点舍入而误匹配")
            var duet = musicSong; duet["artists"] = [["name": "Elizabeth Mitchell"], ["name": "Lisa Loeb"]]
            var duetTrack = musicTrack; duetTrack["artist"] = "Elizabeth Mitchell / Lisa Loeb"
            try musicRecords([(1, "2533578", try songText(duet))])
            try check(neteaseSongID(duetTrack, databaseURL: musicPath) == 2533578, "合唱歌手按媒体顺序匹配")
            for id in ["0", "-1", "invalid", "2533578x", "999999999999999999999999"] {
                var invalidSong = musicSong; invalidSong["id"] = id
                try musicRecords([(1, id, try songText(invalidSong))])
                try check(neteaseSongID(musicTrack, databaseURL: musicPath) == nil, "拒绝无效歌曲 ID：" + id)
            }
            try musicRecords([(1, "1", validSongText)])
            try check(neteaseSongID(musicTrack, databaseURL: musicPath) == nil, "数据库 ID 与歌曲 JSON 不一致时拒绝使用")
            for invalidID in [true, 2533578.5] as [Any] {
                var invalidSong = musicSong; invalidSong["id"] = invalidID
                try musicRecords([(1, "2533578", try songText(invalidSong))])
                try check(neteaseSongID(musicTrack, databaseURL: musicPath) == nil, "歌曲 JSON 不接受布尔值或小数 ID")
            }
            try musicRecords([(1, "2533578", validSongText)])
            try check(sqlite3_exec(musicDB, "WITH RECURSIVE n(x) AS (SELECT 2 UNION ALL SELECT x+1 FROM n WHERE x<101) INSERT INTO historyTracks SELECT x, 'other-' || x, '{}' FROM n", nil, nil, nil) == SQLITE_OK, "创建较长的隔离播放历史")
            try check(neteaseSongID(musicTrack, databaseURL: musicPath) == nil, "只查最近一百条，避免每首歌全量扫描历史")
            try check(sqlite3_exec(musicDB, "UPDATE historyTracks SET playtime=102 WHERE id='2533578'", nil, nil, nil) == SQLITE_OK, "将目标歌曲移到最新历史")
            try check(neteaseSongID(musicTrack, databaseURL: musicPath) == 2533578, "按播放时间而非存储顺序读取最近历史")
            try musicRecords([(1, "2533578", validSongText)])
            try check(sqlite3_exec(musicDB, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK, "锁定隔离网易云数据库")
            try check(neteaseSongID(musicTrack, databaseURL: musicPath) == nil, "数据库被独占时可回退搜索")
            try check(sqlite3_exec(musicDB, "ROLLBACK", nil, nil, nil) == SQLITE_OK, "释放隔离数据库锁")
            try check(neteaseSongID(musicTrack, databaseURL: musicPath) == 2533578, "数据库解锁后可再次读取")
            try check(sqlite3_exec(musicDB, "DROP TABLE historyTracks", nil, nil, nil) == SQLITE_OK, "模拟网易云结构变化")
            try check(neteaseSongID(musicTrack, databaseURL: musicPath) == nil, "缺少历史表时回退搜索")
            let missingMusicPath = root.appendingPathComponent("missing-netease.sqlite")
            try check(neteaseSongID(musicTrack, databaseURL: missingMusicPath) == nil && !FileManager.default.fileExists(atPath: missingMusicPath.path), "缺少网易云数据库时不创建文件")
            let corruptMusicPath = root.appendingPathComponent("corrupt-netease.sqlite")
            try Data("not a SQLite database".utf8).write(to: corruptMusicPath)
            try check(neteaseSongID(musicTrack, databaseURL: corruptMusicPath) == nil, "损坏数据库时回退搜索")
        }
        do {
            // 模拟苹果逐字歌词。附加文本的顺序与原文不同，且部分行没有翻译或发音。
            let xml = """
                <tt xmlns="http://www.w3.org/ns/ttml" xmlns:itunes="http://music.apple.com/lyric-ttml-internal" xml:lang="en">
                  <head><metadata><iTunesMetadata xmlns="http://music.apple.com/lyric-ttml-internal">
                    <translations>
                      <translation type="subtitle" xml:lang="ja"><text for="L2">別の言語</text></translation>
                      <translation type="subtitle" xml:lang="zh-Hans"><text for="L9">无对应行</text><text for="L2">第二句</text></translation>
                    </translations>
                    <transliterations><transliteration xml:lang="en-Latn">
                      <text for="L2">second</text><text for="L1"><span>one</span> <span>two</span></text>
                    </transliteration></transliterations>
                  </iTunesMetadata></metadata></head>
                  <body><div>
                    <p begin="2.500" itunes:key="L1"><span>First</span> <span>line</span></p>
                    <p begin="1:03.456" itunes:key="L2">Second line</p>
                    <p begin="00:01:12.1" itunes:key="L3">Third line</p>
                    <p begin="invalid" itunes:key="L9">无时间轴</p>
                  </div></body>
                </tt>
                """
            let lines = AppleMusicLyrics.parse(xml)
            try check(lines.count == 3 && lines.compactMap { number($0["time"]) } == [2.5, 63.456, 72.1], "苹果秒、分、小时格式及无效时间")
            try check(lines[0]["text"] as? String == "First line" && lines[0]["phonetic"] as? String == "one two" &&
                      lines[0]["translation"] == nil, "逐字原文及发音保留词间空格，缺译文不占行")
            try check(lines[1]["translation"] as? String == "第二句" && lines[1]["phonetic"] as? String == "second" &&
                      lines[2]["translation"] == nil && lines[2]["phonetic"] == nil, "按行号匹配中文翻译和发音，不能按位置硬拼")
            let replacement = xml.replacingOccurrences(of: "subtitle", with: "replacement")
            let replaced = AppleMusicLyrics.parse(replacement)
            try check(replaced[1]["text"] as? String == "第二句" && replaced[1]["translation"] == nil, "简体替换文本不作为额外译文")
            try check(AppleMusicLyrics.parse("<!DOCTYPE tt>" + xml).isEmpty &&
                      AppleMusicLyrics.parse("<tt><body><p>无时间轴</p></body></tt>").isEmpty, "拒绝外部文档定义与无时间轴歌词")

            let directory = root.appendingPathComponent("apple-music")
            let folder = directory.appendingPathComponent("fsCachedData"), database = directory.appendingPathComponent("Cache.db")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let track: JSONObject = ["state": "ready", "source": "Apple Music", "trackId": "apple-track",
                "title": "示例歌曲", "artist": "示例歌手", "album": "示例专辑", "duration": 100.0, "playing": false]
            try check(AppleMusicLyrics.lookup(track, directory: directory) == nil &&
                      !FileManager.default.fileExists(atPath: database.path), "缓存不存在时不创建 Apple Music 数据库")
            var db: OpaquePointer?
            try check(sqlite3_open(database.path, &db) == SQLITE_OK, "创建隔离苹果缓存")
            defer { sqlite3_close(db) }
            func sql(_ statement: String) throws {
                guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else { throw ControlError("苹果缓存夹具失败") }
            }
            try sql("""
                CREATE TABLE cfurl_cache_response (entry_ID INTEGER PRIMARY KEY, request_key TEXT);
                CREATE TABLE cfurl_cache_receiver_data (entry_ID INTEGER PRIMARY KEY, isDataOnFS INTEGER, receiver_data BLOB);
                INSERT INTO cfurl_cache_response VALUES (1, 'https://amp-api.music.apple.com/v1/catalog/cn/songs?include=syllable-lyrics');
                """)
            func cacheResponse(_ metadata: JSONObject) throws -> Data {
                let attributes: JSONObject = ["name": metadata["title"] ?? "", "artistName": metadata["artist"] ?? "",
                    "albumName": metadata["album"] ?? "", "durationInMillis": 100012,
                    "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/sample/{w}x{h}{c}.{f}"]]
                return try jsonData(["data": [["type": "songs", "attributes": attributes,
                    "relationships": ["syllable-lyrics": ["data": [["attributes": ["ttmlLocalizations": xml]]]]]]]])
            }
            let response = try cacheResponse(track)
            let name = UUID().uuidString, file = folder.appendingPathComponent(name)
            try sql("INSERT INTO cfurl_cache_receiver_data VALUES (1, 1, '\(name)')")
            try response.write(to: directory.appendingPathComponent("outside"))
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: directory.appendingPathComponent("outside"))
            try check(AppleMusicLyrics.lookup(track, directory: directory) == nil, "缓存文件不能跟随符号链接")
            try FileManager.default.removeItem(at: file)

            // 播放资料库和歌词缓存可能来自不同地区，三个字段的字形也可能各不相同。
            let traditional: JSONObject = ["source": "Apple Music", "title": "我們的記憶", "artist": "島嶼樂團",
                                           "album": "《夏日》電視原聲帶", "duration": 100.0]
            let simplified: JSONObject = ["source": "Apple Music", "title": "我们的记忆", "artist": "岛屿乐团",
                                         "album": "《夏日》电视原声带", "duration": 100.0]
            try cacheResponse(traditional).write(to: file)
            try check(try jsonData(AppleMusicLyrics.lookup(simplified, directory: directory) ?? []) == jsonData(lines),
                      "简体播放信息匹配繁体缓存，原文、发音和翻译保持不变")
            try cacheResponse(simplified).write(to: file)
            try check(try jsonData(AppleMusicLyrics.lookup(traditional, directory: directory) ?? []) == jsonData(lines),
                      "繁体播放信息匹配简体歌名、歌手和专辑")
            var localizedRemaster = traditional
            localizedRemaster["title"] = "我們的記憶（重製版）"
            localizedRemaster["album"] = "《夏日》電視原聲帶 (Remastered)"
            try check(AppleMusicLyrics.lookup(localizedRemaster, directory: directory)?.count == lines.count &&
                      AppleMusicLyrics.artworkURL(localizedRemaster, directory: directory) == nil,
                      "简繁匹配兼容歌词重制版回退，封面仍需版本一致")
            for (field, value) in [("title", "我們的記憶 (Live)"), ("title", "我們的記憶 (Remix)"),
                                   ("artist", "另一個樂團"), ("album", "其他電視原聲帶"), ("duration", 101.1)] as [(String, Any)] {
                var wrong = traditional; wrong[field] = value
                try check(AppleMusicLyrics.lookup(wrong, directory: directory) == nil, "简繁匹配仍须核对版本、署名和时长：" + field)
            }

            let counter = DispatchSemaphore(value: 0)
            let music = NativeMusic(appleCache: directory) { _ in
                counter.signal()
                return [["time": 0.0, "text": "在线回退"]]
            }
            func waitForLine(_ text: String, _ now: Date, player: NativeMusic = music) throws {
                let deadline = Date().addingTimeInterval(2)
                repeat {
                    player.update(track, now: now)
                    if (player.snapshot()["lines"] as? [JSONObject])?.first?["text"] as? String == text { return }
                    Thread.sleep(forTimeInterval: 0.002)
                } while Date() < deadline
                throw ControlError("等待苹果歌词超时")
            }
            let started = Date(timeIntervalSince1970: 0)
            try waitForLine("在线回退", started)
            try check(counter.wait(timeout: .now()) == .success, "苹果缓存缺失时复用在线检索")
            try response.write(to: file)
            try waitForLine("First line", started.addingTimeInterval(5))
            let coverURL = MusicArtwork.appleURL(AppleMusicLyrics.artworkURL(track, directory: directory))
            try check(coverURL?.absoluteString == "https://is1-ssl.mzstatic.com/image/thumb/sample/640x640bb.jpg", "封面使用已核对曲目的苹果资源")
            try check(counter.wait(timeout: .now()) == .timedOut, "苹果歌词晚到时替换整份时间轴且不重复联网")
            let cached = NativeMusic(appleCache: directory) { _ in counter.signal(); return [] }
            try waitForLine("First line", started, player: cached)
            try check(counter.wait(timeout: .now()) == .timedOut, "首次读取已命中苹果缓存时不查询任何在线歌词源")
            var remaster = track
            remaster["title"] = "示例歌曲 (2018 Remastering)"
            remaster["album"] = "示例专辑 (2018 Remastering)"
            try check(try jsonData(AppleMusicLyrics.lookup(remaster, directory: directory) ?? []) == jsonData(lines),
                      "苹果缓存省略重制标注时仍保留完整时间轴、翻译和发音")
            try check(AppleMusicLyrics.artworkURL(remaster, directory: directory) == nil, "歌词回退不放宽封面的版本校验")
            for (field, value) in [("title", "示例歌曲 (Live) [2018 Remaster]"), ("artist", "其他歌手"),
                                   ("album", "其他专辑 (2018 Remastering)"), ("duration", 101.1)] as [(String, Any)] {
                var wrong = remaster; wrong[field] = value
                try check(AppleMusicLyrics.lookup(wrong, directory: directory) == nil, "重制版不能借用其他苹果歌词：" + field)
            }
            // 无标注的缓存更新，仍应优先使用较早缓存的完整版本。
            let exact = String(decoding: response, as: UTF8.self)
                .replacingOccurrences(of: "示例歌曲", with: "示例歌曲 (2018 Remastering)")
                .replacingOccurrences(of: "示例专辑", with: "示例专辑 (2018 Remastering)")
                .replacingOccurrences(of: "First", with: "Remastered")
            let hex = exact.utf8.map { String(format: "%02x", $0) }.joined()
            try sql("INSERT INTO cfurl_cache_response SELECT 0, request_key FROM cfurl_cache_response WHERE entry_ID=1; INSERT INTO cfurl_cache_receiver_data VALUES (0, 0, X'\(hex)')")
            try check(AppleMusicLyrics.lookup(remaster, directory: directory)?.first?["text"] as? String == "Remastered line",
                      "苹果缓存中完整重制版优先于更近的无标注版本")
            var mixed = remaster
            mixed["album"] = "示例專輯 (2018 Remastering)"
            try check(AppleMusicLyrics.lookup(mixed, directory: directory)?.first?["text"] as? String == "Remastered line",
                      "简繁写法不同的完整版本仍优先于省略重制标注的缓存")
            try cacheResponse(mixed).write(to: file)
            try check(AppleMusicLyrics.lookup(remaster, directory: directory)?.first?["text"] as? String == "Remastered line",
                      "多个完整版本同时命中时优先选择原字形")
            try response.write(to: file)
            try sql("DELETE FROM cfurl_cache_receiver_data WHERE entry_ID=0; DELETE FROM cfurl_cache_response WHERE entry_ID=0")
            for (field, value) in [("source", "Spotify"), ("title", "示例歌曲 (Live)"), ("artist", "翻唱"),
                                   ("album", "重新录制"), ("duration", 102.0)] as [(String, Any)] {
                var wrong = track; wrong[field] = value
                try check(AppleMusicLyrics.lookup(wrong, directory: directory) == nil, "拒绝苹果歌曲信息不一致：" + field)
                try check(AppleMusicLyrics.artworkURL(wrong, directory: directory) == nil, "封面也拒绝不一致的歌曲：" + field)
            }
            let inline = response.map { String(format: "%02x", $0) }.joined()
            try sql("UPDATE cfurl_cache_receiver_data SET isDataOnFS=0, receiver_data=X'\(inline)'")
            let before = try Data(contentsOf: database)
            try check(try jsonData(AppleMusicLyrics.lookup(track, directory: directory) ?? []) == jsonData(lines) &&
                      Data(contentsOf: database) == before, "苹果内联和文件缓存解析相同且数据库只读")
            try sql("UPDATE cfurl_cache_response SET request_key='https://example.org/v1/catalog/cn/songs?include=syllable-lyrics'")
            try check(AppleMusicLyrics.lookup(track, directory: directory) == nil, "忽略其他来源的缓存")
        }
        for initialState in ["missing", "error", "ready"] {
            let lookupLock = NSLock(), lookupFinished = DispatchSemaphore(value: 0)
            var lookupCalls = 0
            let expectedLines: [JSONObject] = [["time": 0.0, "text": "恢复歌词", "translation": "Recovered lyrics", "phonetic": "hui fu ge ci"]]
            let cachedMusic = NativeMusic { _ in
                lookupLock.lock(); lookupCalls += 1; let call = lookupCalls; lookupLock.unlock()
                defer { lookupFinished.signal() }
                if call == 1 && initialState == "error" { throw ControlError("隔离歌词请求失败") }
                return call == 1 && initialState == "missing" ? [] : expectedLines
            }
            func lyricCallCount() -> Int {
                lookupLock.lock(); defer { lookupLock.unlock() }; return lookupCalls
            }
            let track: JSONObject = ["state": "ready", "trackId": "isolated-lyrics", "playing": false, "duration": 100.0, "position": 0.0]
            let started = Date(timeIntervalSince1970: 1000)
            func waitForLyrics(_ state: String, now: Date) throws {
                let deadline = Date().addingTimeInterval(2)
                repeat {
                    // 查询回调之后还需一次采集更新，才能把缓存结果放进对外快照。
                    cachedMusic.update(track, now: now)
                    if cachedMusic.snapshot()["lyricsState"] as? String == state { return }
                    Thread.sleep(forTimeInterval: 0.001)
                } while Date() < deadline
                try check(false, "等待异步歌词缓存：" + state)
            }
            cachedMusic.update(track, now: started)
            try check(lookupFinished.wait(timeout: .now() + 2) == .success, "完成首次隔离歌词查询：" + initialState)
            try waitForLyrics(initialState, now: started)
            try check(lyricCallCount() == 1, "首次查询只调用一次：" + initialState)
            cachedMusic.update(track, now: started.addingTimeInterval(59))
            try check(lookupFinished.wait(timeout: .now() + 0.05) == .timedOut && lyricCallCount() == 1, "满六十秒之前不重复查询：" + initialState)
            try check(cachedMusic.snapshot()["lyricsState"] as? String == initialState, "未过期时保留原歌词状态：" + initialState)
            let recoveredAt = started.addingTimeInterval(60)
            cachedMusic.update(track, now: recoveredAt)
            if initialState == "ready" {
                try check(lookupFinished.wait(timeout: .now() + 0.05) == .timedOut && lyricCallCount() == 1, "已有歌词满六十秒仍复用缓存")
            } else {
                try check(lookupFinished.wait(timeout: .now() + 2) == .success, "失败或未找到歌词满六十秒后重试：" + initialState)
                try waitForLyrics("ready", now: recoveredAt)
                try check(lyricCallCount() == 2, "恢复歌词只补查一次：" + initialState)
            }
            cachedMusic.update(track, now: started.addingTimeInterval(3600))
            try check(lookupFinished.wait(timeout: .now() + 0.05) == .timedOut, "成功缓存长期保留：" + initialState)
            try check(cachedMusic.snapshot()["lyricsState"] as? String == "ready" && (cachedMusic.snapshot()["lines"] as? [JSONObject])?.first?["text"] as? String == "恢复歌词", "查询成功后快照使用恢复的歌词：" + initialState)
            if initialState == "ready" {
                for translation in [false, true] {
                    for phonetic in [false, true] {
                        cachedMusic.setLyricOptions(translation: translation, phonetic: phonetic)
                        let snapshot = cachedMusic.snapshot()
                        try check(snapshot["translationEnabled"] as? Bool == translation && snapshot["phoneticEnabled"] as? Bool == phonetic, "切换开关立即更新播放快照")
                        try check(try jsonData(snapshot["lines"] as! [JSONObject]) == jsonData(expectedLines), "显示开关不删除已缓存翻译和注音")
                    }
                }
                cachedMusic.update(track, now: started.addingTimeInterval(7200))
                try check(lookupFinished.wait(timeout: .now() + 0.05) == .timedOut && lyricCallCount() == 1, "切换歌词显示不重新查询")
                cachedMusic.update(["state": "idle"])
                try check(cachedMusic.snapshot()["lines"] == nil, "没有当前歌曲时不残留旧歌词")
                cachedMusic.setEnabled(false)
                try check(cachedMusic.snapshot()["state"] as? String == "offline" && cachedMusic.snapshot()["lines"] == nil, "停用音乐不残留旧歌词")
                cachedMusic.setEnabled(true); cachedMusic.update(track)
                try check(cachedMusic.snapshot()["lyricsState"] as? String == "ready" && lookupFinished.wait(timeout: .now() + 0.05) == .timedOut && lyricCallCount() == 1, "再次启用仍复用原歌词缓存")
            }
        }
        for text in ["GET / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx", "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", "POST / HTTP/1.1\r\nContent-Length: 999999\r\n\r\n", "GET / HTTP/1.1\r\n\r\nGET / HTTP/1.1\r\n\r\n"] {
            try rejects("拒绝歧义 HTTP 请求") { _ = try HTTPMessage.parse(Data(text.utf8)) }
        }
        try check(try HTTPMessage.parse(Data("POST / HTTP/1.1\r\nContent-Length: 2\r\n\r\nx".utf8)) == nil, "等待完整请求体")
        let parsed = try HTTPMessage.parse(Data("POST /api/test HTTP/1.1\r\nContent-Length: 2\r\nX-Display-Token: test\r\n\r\n{}".utf8))!
        try check(parsed.headers["x-display-token"] == "test" && parsed.body == Data("{}".utf8), "HTTP 字段规范化")

        let path = root.appendingPathComponent("turn.jsonl"), reader = TurnReader()
        FileManager.default.createFile(atPath: path.path, contents: Data())
        func append(_ type: String, _ payload: JSONObject, stamp: String = "2026-11-03T00:00:00.000Z") throws {
            let file = try FileHandle(forWritingTo: path); defer { try? file.close() }; try file.seekToEnd()
            var data = try jsonData(["type": type, "payload": payload, "timestamp": stamp]); data.append(10); try file.write(contentsOf: data)
        }
        try append("event_msg", ["type": "task_started"])
        try check(try reader.read(path.path) == "running" && reader.active && reader.started != nil, "真实开始与计时")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -180)], ofItemAtPath: path.path)
        try check(try reader.read(path.path) == "running", "静默超过三分钟仍运行")
        try append("response_item", ["type": "function_call", "name": "functions.request_user_input_async", "call_id": "ask"])
        try check(try reader.read(path.path) == "waiting", "等待用户回答")
        try append("response_item", ["type": "function_call_output", "call_id": "ask", "output": "accepted"])
        try check(try reader.read(path.path) == "waiting", "异步提问受理不是回答")
        try append("response_item", ["type": "message", "role": "user"])
        try check(try reader.read(path.path) == "running", "回答后恢复运行")
        try append("event_msg", ["type": "task_complete"])
        try check(try reader.read(path.path) == "done", "完成状态")
        try append("event_msg", ["type": "error"])
        try check(try reader.read(path.path) == "error", "显式错误")
        try append("event_msg", ["type": "turn_aborted"])
        try check(try reader.read(path.path) == "unknown" && reader.pending.isEmpty, "取消清除待处理")
        // 异步提问可能未收到回答就结束回合，终态必须清除等待标记。
        for (ending, expected) in [
            (["type": "task_complete"] as JSONObject, "done"),
            (["type": "task_complete", "is_error": true], "error"),
            (["type": "task_complete", "error": "test failure"], "error"),
            (["type": "error"], "error")
        ] {
            try append("event_msg", ["type": "task_started"])
            try append("response_item", ["type": "function_call", "name": "request_user_input_async", "call_id": "unanswered"])
            try append("response_item", ["type": "function_call_output", "call_id": "unanswered", "output": "accepted"])
            try check(try reader.read(path.path) == "waiting", "尚未回答且未结束时继续等待")
            try append("event_msg", ending)
            try check(try reader.read(path.path) == expected && reader.pending.isEmpty && !reader.active, "终态清除旧提问：" + expected)
            let replay = TurnReader()
            try check(try replay.read(path.path) == expected && replay.pending.isEmpty, "完整回放与增量终态一致")
        }
        try Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}".utf8).write(to: path)
        try check(try reader.read(path.path) == "unknown", "半行不提前消费")
        let tail = try FileHandle(forWritingTo: path); try tail.seekToEnd(); try tail.write(contentsOf: Data([10])); try tail.close()
        try check(try reader.read(path.path) == "running", "半行补齐后消费")

        let id = UUID().uuidString.lowercased()
        var database: OpaquePointer?
        try check(sqlite3_open(root.appendingPathComponent("state_5.sqlite").path, &database) == SQLITE_OK, "创建隔离数据库")
        defer { sqlite3_close(database) }
        let sql = "CREATE TABLE threads (id TEXT, rollout_path TEXT, name TEXT, title TEXT, archived INTEGER, source TEXT, updated_at INTEGER); INSERT INTO threads VALUES ('\(id)','\(path.path)','任务','旧标题',0,'appServer',\(Int(Date().timeIntervalSince1970)));"
        try check(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, "写入测试任务")
        func unread(_ ids: [String]) throws {
            try writeJSON(["electron-thread-read-state-v1": ["version": 1, "unreadByIdentity": ["account": ["local:test": ids]]]], root.appendingPathComponent(".codex-global-state.json"))
        }
        try unread([id])
        let collector = CodexCollector(home: root, orderFile: root.appendingPathComponent("task-order.json"))
        var items = collector.snapshot()["conversations"] as! [JSONObject]
        try check(items.count == 1 && items[0]["unread"] as? Bool == true && items[0]["state"] as? String == "running", "运行与未读并存")
        try unread([]); items = collector.snapshot()["conversations"] as! [JSONObject]
        try check(items.count == 1 && items[0]["unread"] == nil, "已读不终止运行")
        try append("response_item", ["type": "function_call", "name": "request_user_input_async", "call_id": "collector-unanswered"])
        try check(collector.snapshot()["attention"] is JSONObject, "未结束的提问触发待处理提醒")
        try check((collector.snapshot()["attention"] as? JSONObject)?["requestIds"] as? [String] == ["collector-unanswered"], "提醒携带真实问题标识以跨刷新去重")
        try append("response_item", ["type": "function_call", "name": "request_user_input_async", "call_id": "collector-second"])
        try check((collector.snapshot()["attention"] as? JSONObject)?["requestIds"] as? [String] == ["collector-second", "collector-unanswered"], "多个待处理问题按稳定顺序输出")
        try append("event_msg", ["type": "task_complete"])
        try check((collector.snapshot()["conversations"] as! [JSONObject]).isEmpty, "完成已读移出列表")
        try check(collector.snapshot()["attention"] is NSNull, "完成回合不残留待处理提醒")
        try unread([id]); items = collector.snapshot()["conversations"] as! [JSONObject]
        try check(items.count == 1 && items[0]["state"] as? String == "done", "完成未读保留但不再等待处理")

        let otherUnreadID = UUID().uuidString.lowercased(), remoteID = UUID().uuidString.lowercased()
        try writeJSON(["electron-thread-read-state-v1": ["version": 1, "unreadByIdentity": [
            "account-a": ["local:first": [id], "remote:server": [remoteID]],
            "account-b": ["local:second": [id, otherUnreadID]]
        ]]], root.appendingPathComponent(".codex-global-state.json"))
        try check(try collector.unread() == Set([id, otherUnreadID]), "合并多账号本地未读并去重，排除远程范围")
        let multiAccountSnapshot = collector.snapshot()
        try check(multiAccountSnapshot["conversationsAvailable"] as? Bool == true &&
                  (multiAccountSnapshot["conversations"] as? [JSONObject])?.count == 1, "多账号身份不阻塞本地任务读取")
        try writeJSON(["electron-thread-read-state-v1": ["version": 1, "unreadByIdentity": [
            "account-a": ["local:first": [id], "local:second": [otherUnreadID]]
        ]]], root.appendingPathComponent(".codex-global-state.json"))
        try check(try collector.unread() == Set([id, otherUnreadID]), "同一账号多个本地范围也可合并")
        try writeJSON(["electron-thread-read-state-v1": ["version": 1, "unreadByIdentity": [
            "account-a": ["local:first": [id]], "account-b": ["local:second": [""]]
        ]]], root.appendingPathComponent(".codex-global-state.json"))
        try rejects("多账号合并仍拒绝无效本地未读数据") { _ = try collector.unread() }
        try writeJSON(["electron-thread-read-state-v1": ["version": 1, "unreadByIdentity": ["invalid-account": []]]], root.appendingPathComponent(".codex-global-state.json"))
        try rejects("拒绝格式错误的账号范围") { _ = try collector.unread() }
        try writeJSON(["electron-thread-read-state-v1": ["version": 1, "unreadByIdentity": JSONObject()]], root.appendingPathComponent(".codex-global-state.json"))
        try check(try collector.unread().isEmpty, "空账号集合仍可正常读取")
        try unread([id])

        // 新版 Codex 改在 SQLite 保存未读；同一对话的已读记录必须覆盖旧 JSON 的残留标记。
        func receiptSQL(_ sql: String) throws {
            try check(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, "更新未读测试记录")
        }
        try receiptSQL("CREATE TABLE thread_read_receipts (thread_id TEXT PRIMARY KEY NOT NULL, first_unread_turn TEXT, revision TEXT NOT NULL, last_published_turn TEXT)")
        try receiptSQL("INSERT INTO thread_read_receipts VALUES ('\(id)','new-turn','revision',NULL)")
        try unread([])
        items = collector.snapshot()["conversations"] as! [JSONObject]
        try check(items.count == 1 && items[0]["state"] as? String == "done" && items[0]["unread"] as? Bool == true, "新数据库的完成未读任务不被旧 JSON 漏掉")
        try unread([id, otherUnreadID])
        try receiptSQL("UPDATE thread_read_receipts SET first_unread_turn=NULL WHERE thread_id='\(id)'")
        try check(try collector.unread() == Set([otherUnreadID]), "新版已读覆盖旧标记，尚未迁移的对话保留兼容")
        try check((collector.snapshot()["conversations"] as! [JSONObject]).isEmpty, "新版确认已读后完成任务移出列表")
        try receiptSQL("UPDATE thread_read_receipts SET first_unread_turn='next-turn' WHERE thread_id='\(id)'")
        try receiptSQL("UPDATE threads SET updated_at=0 WHERE id='\(id)'")
        let modernState = root.appendingPathComponent(".codex-global-state.json")
        try FileManager.default.removeItem(at: modernState)
        try check(try collector.unread() == Set([id]), "新版未读读取不依赖旧 JSON 文件存在")
        try check((collector.snapshot()["conversations"] as! [JSONObject]).count == 1, "超过二十四小时的完成未读任务仍进入列表")
        try Data("invalid-json".utf8).write(to: modernState)
        try check(try collector.unread() == Set([id]), "旧 JSON 损坏不阻断有效的新未读记录")

        // 桌面持久状态可能先于回执更新；读取必须随状态变化，不能永久忽略曾经已读的对话。
        do {
            let desktopPath = root.appendingPathComponent(".codex-global-state.sqlite")
            var desktopDB: OpaquePointer?
            try check(sqlite3_open(desktopPath.path, &desktopDB) == SQLITE_OK, "创建隔离桌面状态数据库")
            defer { sqlite3_close(desktopDB); try? FileManager.default.removeItem(at: desktopPath) }
            try check(sqlite3_exec(desktopDB, "CREATE TABLE settings (scope TEXT, key TEXT, value TEXT, PRIMARY KEY(scope,key)) WITHOUT ROWID", nil, nil, nil) == SQLITE_OK, "创建桌面状态表")
            func writeDesktop(_ value: String, scope: String = "global") throws {
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                try check(sqlite3_prepare_v2(desktopDB, "INSERT OR REPLACE INTO settings VALUES (?, 'electron-thread-read-state-v1', ?)", -1, &statement, nil) == SQLITE_OK, "准备桌面状态夹具")
                sqlite3_bind_text(statement, 1, scope, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(statement, 2, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                try check(sqlite3_step(statement) == SQLITE_DONE, "写入桌面状态夹具")
            }
            func desktopState(_ ids: [String], version: Int = 1) throws -> String {
                String(decoding: try jsonData(["version": version, "unreadByIdentity": ["account": ["local:test": ids]]]), as: UTF8.self)
            }
            try check(try collector.unread() == Set([id]), "桌面尚无状态行时回退回执")
            try writeDesktop(try desktopState([]), scope: "atom")
            try check(try collector.unread() == Set([id]), "其他作用域不能冒充桌面全局状态")
            try unread([id, otherUnreadID])
            try writeDesktop(try desktopState([]))
            let beforeRead = try Data(contentsOf: desktopPath)
            try check(try collector.unread().isEmpty, "桌面已读覆盖过期未读回执及旧 JSON")
            try check((collector.snapshot()["conversations"] as! [JSONObject]).isEmpty, "桌面确认已读后完成任务移出列表")
            try check(try Data(contentsOf: desktopPath) == beforeRead, "采集不改写桌面状态数据库")
            try receiptSQL("UPDATE thread_read_receipts SET first_unread_turn=NULL WHERE thread_id='\(id)'")
            try writeDesktop(try desktopState([id]))
            try check(try collector.unread() == Set([id]), "桌面新未读覆盖尚未更新的已读回执，不合并旧 JSON")
            let desktopItems = collector.snapshot()["conversations"] as! [JSONObject]
            try check(desktopItems.count == 1 && desktopItems[0]["unread"] as? Bool == true, "新完成未读重新显示")
            try writeDesktop(try desktopState([]))
            try check(try collector.unread().isEmpty, "同一对话再次已读会及时清除")
            try writeDesktop(String(decoding: try jsonData(["version": 1, "unreadByIdentity": [
                "first": ["local:first": [id], "remote:server": [remoteID]],
                "second": ["local:second": [id, otherUnreadID], "durable:remote": [remoteID]]
            ]]), as: UTF8.self))
            try check(try collector.unread() == Set([id, otherUnreadID]), "桌面多账号本地范围合并去重，排除远程范围")
            try unread([])
            try receiptSQL("UPDATE thread_read_receipts SET first_unread_turn='next-turn' WHERE thread_id='\(id)'")
            try writeDesktop(try desktopState([], version: 2))
            try check(try collector.unread() == Set([id]), "未知桌面状态版本回退回执")
            try writeDesktop(String(decoding: try jsonData(["version": 1, "unreadByIdentity": ["account": ["remote:server": [remoteID]]]]), as: UTF8.self))
            try check(try collector.unread() == Set([id]), "未建立本地范围时回退回执")
            try writeDesktop("not-json")
            try check(try collector.unread() == Set([id]), "桌面状态损坏时保留回执未读结果")
        }
        try receiptSQL("ALTER TABLE thread_read_receipts RENAME COLUMN first_unread_turn TO incompatible_column")
        try rejects("新版数据结构异常不能静默当作全部已读") { _ = try collector.unread() }
        try receiptSQL("DROP TABLE thread_read_receipts")
        try unread([id])
        try check(try collector.unread() == Set([id]), "没有新版表时仍按旧版未读格式读取")

        // 独立数据库覆盖队列、显示截取与重启，不读取或改写用户的真实排序缓存。
        do {
            let orderingRoot = root.appendingPathComponent("ordering", isDirectory: true)
            try FileManager.default.createDirectory(at: orderingRoot, withIntermediateDirectories: true)
            let orderPath = orderingRoot.appendingPathComponent("task-order.json")
            let unreadPath = orderingRoot.appendingPathComponent(".codex-global-state.json")
            func emptyUnread() throws {
                try writeJSON(["electron-thread-read-state-v1": ["version": 1, "unreadByIdentity": JSONObject()]], unreadPath)
            }
            try emptyUnread()
            var orderingDB: OpaquePointer?
            try check(sqlite3_open(orderingRoot.appendingPathComponent("state_5.sqlite").path, &orderingDB) == SQLITE_OK, "创建排序测试数据库")
            defer { sqlite3_close(orderingDB) }
            func query(_ sql: String) throws {
                try check(sqlite3_exec(orderingDB, sql, nil, nil, nil) == SQLITE_OK, "更新排序夹具")
            }
            try query("CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, name TEXT, title TEXT, archived INTEGER, source TEXT, updated_at INTEGER)")
            func taskID(_ index: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", index) }
            func event(_ index: Int, type: String, name: String) throws {
                let file = orderingRoot.appendingPathComponent("\(index).jsonl")
                if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
                let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
                try handle.seekToEnd()
                var data = try jsonData(["type": type, "payload": ["type": name, "name": "request_user_input_async", "call_id": "ask"]])
                data.append(10); try handle.write(contentsOf: data)
            }
            let now = Int(Date().timeIntervalSince1970)
            func addTask(_ index: Int) throws {
                try event(index, type: "event_msg", name: "task_started")
                try query("INSERT INTO threads VALUES ('\(taskID(index))','\(orderingRoot.appendingPathComponent("\(index).jsonl").path)','任务\(index)','',0,'appServer',\(now + index))")
            }
            func ids(_ snapshot: JSONObject) -> [String] { (snapshot["conversations"] as? [JSONObject] ?? []).compactMap { $0["threadId"] as? String } }
            let first = CodexCollector(home: orderingRoot, orderFile: orderPath)
            for index in 0..<10 { try addTask(index); _ = first.snapshot() }
            let firstEight = (2...9).reversed().map(taskID)
            try check(ids(first.snapshot()) == firstEight, "新任务置顶，已有任务保持相对顺序")
            try query("UPDATE threads SET updated_at=\(now + 100) WHERE id='\(taskID(0))'")
            try event(3, type: "response_item", name: "function_call")
            try event(1, type: "response_item", name: "function_call")
            try query("UPDATE threads SET updated_at=\(now + 101) WHERE id='\(taskID(1))'")
            let changed = first.snapshot()
            try check(ids(changed) == firstEight, "输出及状态变化不改变队位")
            try check((changed["attention"] as? JSONObject)?["threadId"] as? String == taskID(1), "八项之外的最新待处理任务仍保留提醒")
            try check(changed["conversationsTotal"] as? Int == 10, "显示截取不丢失任务总数")
            try check(changed["conversationCounts"] as? [String: Int] == ["running": 8, "waiting": 2, "done": 0, "error": 0], "灯的分类统计包含八项以外的任务")
            try event(8, type: "event_msg", name: "task_complete")
            try check(ids(first.snapshot()) == [9, 7, 6, 5, 4, 3, 2, 1].map(taskID), "任务退出后保持其余顺序并补位")
            try event(8, type: "event_msg", name: "task_started")
            try check(ids(first.snapshot()) == [8, 9, 7, 6, 5, 4, 3, 2].map(taskID), "退出后重新进入的任务置顶")
            // 同次发现的新任务按更新时间降序，时间相同时按 ID 排序，不能逐项插头导致倒序。
            for index in 10...12 { try addTask(index) }
            try query("UPDATE threads SET updated_at=\(now + 200) WHERE id IN ('\(taskID(10))','\(taskID(11))')")
            try query("UPDATE threads SET updated_at=\(now + 201) WHERE id='\(taskID(12))'")
            let remainingEight = [12, 10, 11, 8, 9, 7, 6, 5].map(taskID)
            try check(ids(first.snapshot()) == remainingEight, "批量新任务按稳定顺序置顶，已有任务不重排")
            let resumed = CodexCollector(home: orderingRoot, orderFile: orderPath)
            try check(ids(resumed.snapshot()) == remainingEight, "采集器重启后恢复已保存顺序")
            try Data("invalid-json".utf8).write(to: unreadPath)
            let savedOrder = try Data(contentsOf: orderPath)
            try check(resumed.snapshot()["conversationsAvailable"] as? Bool == false, "上游读取失败仍明确标为不可用")
            try check(try Data(contentsOf: orderPath) == savedOrder, "读取失败不清空持久队列")
            try emptyUnread()
            let missing = orderingRoot.appendingPathComponent("7.jsonl"), held = orderingRoot.appendingPathComponent("7-held.jsonl")
            try FileManager.default.moveItem(at: missing, to: held)
            _ = resumed.snapshot()
            try check(try Data(contentsOf: orderPath) == savedOrder, "单个日志暂时不可读仍保留队位")
            try FileManager.default.moveItem(at: held, to: missing)
            try check(ids(resumed.snapshot()) == remainingEight, "日志恢复后回到原队位")
            let originalLog = try Data(contentsOf: missing)
            var longLog = Data(repeating: 120, count: 4_194_305)
            longLog.append(10); longLog.append(originalLog)
            try longLog.write(to: missing)
            let replaying = CodexCollector(home: orderingRoot, orderFile: orderPath)
            _ = replaying.snapshot()
            try check(try Data(contentsOf: orderPath) == savedOrder, "重启后大日志未回放完不丢失队位")
            try check(ids(replaying.snapshot()) == remainingEight, "大日志回放完成后恢复原序")
            try originalLog.write(to: missing)
            try query("UPDATE threads SET updated_at=\(now - 172800) WHERE id='\(taskID(7))'")
            try check(ids(resumed.snapshot()) == remainingEight, "已有任务不因超过二十四小时而丢失队位")
            for index in 13..<80 { try addTask(index); _ = resumed.snapshot() }
            try check(ids(resumed.snapshot()) == (72...79).reversed().map(taskID), "超过六十四项后新任务仍可置顶")
            let retained = try readJSON(orderPath)["threadIds"] as! [String]
            try check(retained.count == 80 && retained.contains(taskID(7)), "仍活跃的旧任务保留队位，不被候选上限或时间窗口挤出")
            try addTask(80)
            let newestEight = (73...80).reversed().map(taskID)
            try check(ids(resumed.snapshot()) == newestEight, "已有队列超过六十四项时仍发现新任务")
            try check(ids(resumed.snapshot()) == newestEight && ids(resumed.snapshot()) == newestEight, "超过六十四项时连续刷新不把旧任务误判为新任务")
            try check(ids(CodexCollector(home: orderingRoot, orderFile: orderPath).snapshot()) == newestEight, "大队列重启后保持顺序")
            let delayedFolder = orderingRoot.appendingPathComponent("delayed")
            let delayedOrder = delayedFolder.appendingPathComponent("task-order.json")
            let retrying = CodexCollector(home: orderingRoot, orderFile: delayedOrder)
            _ = retrying.snapshot()
            try check(!FileManager.default.fileExists(atPath: delayedOrder.path), "排序保存失败不阻止任务采集")
            try FileManager.default.createDirectory(at: delayedFolder, withIntermediateDirectories: true)
            _ = retrying.snapshot()
            try check(FileManager.default.fileExists(atPath: delayedOrder.path), "保存失败后即使队列未变也会重试")
        }

        let local = LocalPairing(secret: "isolated-test")
        let code = local.current(now: 1000)
        let firstCode = local.currentCode(now: 1000.5)
        try check(firstCode.code == code && firstCode.expiresAt == 1600, "查看配对码不会续期")
        let paired = local.complete(code, now: 1001)
        try check(local.currentCode(now: 1002).expiresAt == 1601, "配对成功后新码倒计时重新开始")
        let session = paired.1["token"] as! String
        try check(paired.0 == 200 && local.authorized(session, now: 1002), "离线本地配对")
        try check(local.complete(code, now: 1002).0 == 401, "配对码只可使用一次")
        try check(!local.authorized(session + "x", now: 1002), "拒绝篡改会话")
        try check(!local.authorized(session, now: 1001 + 30 * 86400), "会话过期")
        try check(LocalPairing(secret: "isolated-test").authorized(session, now: 1002), "同机重启保留会话")
        try check(!LocalPairing(secret: "other-device").authorized(session, now: 1002), "其他 Mac 不接受会话")
        let expiring = LocalPairing(secret: "expiry")
        let oldCode = expiring.current(now: 1000)
        try check(expiring.complete(oldCode, now: 1600).0 == 401, "配对码过期")
        try check(expiring.currentCode(now: 1600).expiresAt == 2200, "到期后读取新一轮局域网配对码")
        for _ in 0..<9 { _ = expiring.complete("INVALID!", now: 1601) }
        try check(expiring.complete("INVALID!", now: 1601).0 == 429, "本地配对限流")
        let screensPath = root.appendingPathComponent("local-screens.json")
        let screens = LocalScreens(path: screensPath)
        let multi = LocalPairing(secret: "multi", screens: screens)
        let firstWeb = multi.complete(multi.current(now: 2000), userAgent: "iPad Safari", now: 2001).1["token"] as! String
        let secondWeb = multi.complete(multi.current(now: 2002), userAgent: "Chrome", now: 2003).1["token"] as! String
        try check(multi.authorized(firstWeb, now: 2004) && multi.authorized(secondWeb, now: 2004), "本地多个网页会话同时有效")
        let firstScreen = try screens.list(now: 2004).first { $0["ua"] as? String == "iPad Safari" }!
        let screenID = firstScreen["id"] as! String
        try check(!multi.allowsControl(firstWeb, now: 2004), "新配对默认只读")
        try screens.setControl(id: screenID, allowed: true, now: 2004)
        try check(multi.allowsControl(firstWeb, now: 2004) && !multi.allowsControl(secondWeb, now: 2004), "仅授权网页可以控制")
        try screens.setControl(id: screenID, allowed: false, now: 2004)
        try check(!multi.allowsControl(firstWeb, now: 2004), "撤销控制权限立即生效")
        try screens.remark(id: screenID, note: "办公室", now: 2005)
        let reopened = LocalScreens(path: screensPath)
        let restarted = LocalPairing(secret: "multi", screens: reopened)
        try check(restarted.authorized(firstWeb, userAgent: "Updated Safari", now: 2070), "重启后会话有效并更新 UA")
        let screen = try reopened.list(now: 2071).first { $0["id"] as? String == screenID }!
        try check(screen["remark"] as? String == "办公室" && screen["ua"] as? String == "Updated Safari", "跨进程备注与 UA 持久化互不覆盖")
        try check(!(try String(contentsOf: screensPath)).contains(firstWeb), "本地登记不保存会话令牌")
        let permissions = CloudPermissions(path: root.appendingPathComponent("cloud-permissions.json"))
        let testOrigin = "https://display.example.com"
        try check(!permissions.allows(origin: testOrigin, id: screenID), "公网默认只读")
        try permissions.set(origin: testOrigin, id: screenID, allowed: true)
        try check(CloudPermissions(path: permissions.path).allows(origin: testOrigin, id: screenID), "公网授权由本机持久保存")
        try check(!permissions.allows(origin: "https://other.example.com", id: screenID), "公网授权隔离服务地址")
        try permissions.set(origin: testOrigin, id: screenID, allowed: false)
        try check(!permissions.allows(origin: testOrigin, id: screenID), "公网撤权立即生效")
        try rejects("拒绝过长网页备注") { try reopened.remark(id: screenID, note: String(repeating: "字", count: 81), now: 2071) }
        try reopened.revoke(id: screenID, now: 2072)
        try check(!multi.authorized(firstWeb, userAgent: "尝试重新登记", now: 2073), "其他进程踢下线后旧令牌不能重新登记")
        let afterKick = LocalPairing(secret: "multi", screens: LocalScreens(path: screensPath))
        try check(!afterKick.authorized(firstWeb, now: 2074) && afterKick.authorized(secondWeb, now: 2074), "重启后仅被踢端失效，其他端保持连接")
        try check(try reopened.list(now: 2074).count == 1, "已撤销会话不在卡片列表显示")
        try rejects("不能修改已撤销网页") { try reopened.remark(id: screenID, note: "重新备注", now: 2074) }
        let repaired = afterKick.complete(afterKick.current(now: 2075), userAgent: "重新配对", now: 2076).1["token"] as! String
        try check(afterKick.authorized(repaired, now: 2077) && !afterKick.authorized(firstWeb, now: 2077), "重新配对只授予新令牌权限")
        try check(try reopened.list(now: 2001 + 31 * 86400).isEmpty, "列表清理过期网页")
        do {
            let path = root.appendingPathComponent("local-renewal.json")
            let records = LocalScreens(path: path)
            let pairing = LocalPairing(secret: "renewal", screens: records)
            let start: TimeInterval = 3000, lifetime: TimeInterval = 30 * 86400
            let originalExpiry = start + lifetime
            let active = pairing.complete(pairing.current(now: start), userAgent: "Safari", now: start).1["token"] as! String
            let idle = pairing.complete(pairing.current(now: start), userAgent: "Edge", now: start).1["token"] as! String
            let id = String(active.split(separator: ".")[0])
            try records.remark(id: id, note: "书房", now: start)
            try records.setControl(id: id, allowed: true, now: start)

            // 模拟升级前刚访问的旧网页，其签名与磁盘记录仍是最初的固定期限。
            let lastVisit = originalExpiry - 30
            var legacy = try records.list(now: lastVisit)
            let index = legacy.firstIndex { $0["id"] as? String == id }!
            legacy[index]["seen"] = lastVisit - 1
            try writeJSON(legacy, path)
            try check(pairing.authorized(active, userAgent: "Safari", now: lastVisit), "临近旧期限的活跃网页可续期")
            let saved = LocalScreens(path: path)
            let next = LocalPairing(secret: "renewal", screens: saved)
            try check(!next.authorized(idle, now: originalExpiry), "读取列表和同机其他网页续期不延长闲置网页期限")
            let live = try saved.list(now: originalExpiry)
            try check(live.count == 1 && live[0]["id"] as? String == id && live[0]["remark"] as? String == "书房" &&
                      number(live[0]["expires"]) == lastVisit + lifetime, "重启后保留续期时间、设备身份与备注")
            try check(next.allowsControl(active, now: originalExpiry), "跨过签名原期限后保留控制权限")
            try check(!LocalPairing(secret: "renewal").authorized(active, now: originalExpiry), "没有有效登记时过期签名不能重建会话")
            try check(!next.authorized(active + "x", now: originalExpiry), "续期后仍校验原签名")

            // 再次跨过已延长的期限，验证无 UA 的访问也续期，撤销后跨进程立即失效。
            let secondVisit = lastVisit + lifetime - 120
            try check(next.authorized(active, now: secondVisit), "无 UA 的网页访问可再次续期")
            let later = secondVisit + 180
            try check(pairing.allowsControl(active, now: later), "原令牌可跨多个续期周期")
            try saved.revoke(id: id, now: later)
            try check(!pairing.authorized(active, userAgent: "Safari", now: later + 1), "踢下线后续期过的令牌不可再次登记")
            try check(!next.authorized(active, now: later + lifetime), "清理撤销标记后旧签名仍失效")
        }
        do {
            // Apple Music 会在同一首歌内交替上报毫秒时长和更高精度的时长。
            let player = NativeMusic(appleCache: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                lookupLyrics: { _ in [["time": 0.0, "text": "当前歌词"]] }, lookupArtwork: { _, _ in nil })
            player.setLayout("full", appleStyle: true)
            var info: JSONObject = ["bundleIdentifier": "com.apple.Music", "title": "测试曲", "artist": "甲",
                "album": "专辑", "duration": 214.533, "playing": false, "elapsedTime": 183.25]
            func sample(_ changes: JSONObject = [:]) throws -> JSONObject {
                try playerSnapshot(jsonData(info.merging(changes) { _, new in new }))
            }
            let initial = try sample(), id = initial["trackId"] as! String, start = Date()
            let deadline = Date().addingTimeInterval(2)
            repeat {
                player.update(initial, now: start)
                if player.snapshot()["lyricsState"] as? String == "ready" { break }
                Thread.sleep(forTimeInterval: 0.002)
            } while Date() < deadline
            func hasLyrics() -> Bool {
                let view = player.snapshot()
                return view["trackId"] as? String == id && view["lyricsState"] as? String == "ready" &&
                    (view["lines"] as? [JSONObject])?.first?["text"] as? String == "当前歌词"
            }
            try check(hasLyrics(), "测试曲已显示歌词")
            for duration in [214.53333333333333, 214.533, 214.543] {
                player.update(try sample(["duration": duration]))
                try check(hasLyrics() && number(player.snapshot()["duration"]) == duration, "时长浮动不清空歌词，保留原始时长")
            }
            player.update(try sample(["duration": 214.544]))
            try check(!hasLyrics(), "时长容差以最初的读数为准，不能逐次累积")
            player.update(initial)
            let gap = try sample(["artist": "", "album": "", "duration": 214.53333333333333, "elapsedTime": 183.75])
            for offset in [0.0, 0.99] {
                player.update(gap, now: start.addingTimeInterval(offset))
                let view = player.snapshot()
                try check(hasLyrics() && view["artist"] as? String == "甲" && view["album"] as? String == "专辑" &&
                          number(view["position"]) == 183.75, "短暂缺失署名时保留歌词并更新进度")
            }
            player.update(gap, now: start.addingTimeInterval(1))
            try check(!hasLyrics(), "持续缺失满一秒后不再沿用旧署名")
            for change: JSONObject in [["artist": "乙"], ["album": "现场版"], ["title": "新曲", "artist": ""],
                                       ["bundleIdentifier": "com.spotify.client"], ["artist": "", "elapsedTime": 0.0]] {
                player.update(initial)
                player.update(try sample(change))
                try check(!hasLyrics(), "明确切歌或署名缺失且进度重置，立即移除原曲歌词")
            }
            player.update(initial)
            info["duration"] = 214.53333333333333
            let seek = player.control(["action": "seekPlay", "trackId": id, "position": 12.5], read: { try sample() }) { command in
                if command == ["seek", "12500000"] { info["elapsedTime"] = 12.5 }
                if command == ["send", "0"] { info["playing"] = true }
            }
            try check(seek["ok"] as? Bool == true && hasLyrics(), "控制前、定位后和恢复播放回读使用同一曲目标识")
        }
        do {
            // QQ 音乐在 33 秒暂停，系统仍保留 29 秒时的进度，估算值却在继续增长。
            let player = NativeMusic(lookupLyrics: { _ in [] }, lookupArtwork: { _, _ in nil })
            player.setLayout("full", appleStyle: true)
            var mediaInfo: JSONObject = ["bundleIdentifier": "com.tencent.QQMusicMac", "title": "测试曲",
                "duration": 210, "playing": true, "playbackRate": 1, "elapsedTime": 29, "elapsedTimeNow": 33]
            func read() throws -> JSONObject { try playerSnapshot(jsonData(mediaInfo)) }
            let song = try read(), id = song["trackId"] as! String
            player.update(song)
            let pollStarted = ProcessInfo.processInfo.systemUptime
            let paused = player.control(["action": "pause", "trackId": id], read: read) { args in
                try check(args == ["send", "1"], "暂停只发送暂停指令")
                mediaInfo["playing"] = false
                mediaInfo["elapsedTimeNow"] = 33.2
                // 常驻采集可能先于控制回读收到暂停。
                player.update(try read())
            }
            let reply = paused["snapshot"] as? JSONObject
            try check(paused["ok"] as? Bool == true && reply?["playing"] as? Bool == false &&
                      number(reply?["position"]) == 33, "QQ 音乐暂停回执保留发令前的进度，不回退到 29 秒")
            player.update(song, pollStarted: pollStarted)
            try check(player.snapshot()["playing"] as? Bool == false, "发令前在途的播放轮询不能覆盖已确认的暂停")
            for estimate in [35, 91, 244] {
                mediaInfo["elapsedTimeNow"] = estimate
                player.update(try read())
                try check(number(player.publication(requestedArtwork: nil)["position"]) == 33, "后续采集和中继心跳保持暂停点")
            }
            let seek = player.control(["action": "seek", "trackId": id, "position": 29], read: read) { args in
                try check(args == ["seek", "29000000"], "主动回拖到旧进度只发送一次定位")
            }
            player.update(try read())
            try check(seek["ok"] as? Bool == true && number(player.snapshot()["position"]) == 29, "主动定位到原始值也要解除暂停点锁定")
            mediaInfo["elapsedTime"] = 12
            player.update(try read())
            try check(number(player.snapshot()["position"]) == 12, "暂停期间跟随播放器拖动")
            mediaInfo["playing"] = true
            mediaInfo["elapsedTimeNow"] = 14.25
            player.update(try read())
            try check((14.25..<15).contains(number(player.snapshot()["position"]) ?? 0), "恢复播放跟随新进度")
            mediaInfo["playing"] = false
            player.update(try read())
            try check((14.25..<15).contains(number(player.snapshot()["position"]) ?? 0), "从播放器暂停也不回退")
            mediaInfo["elapsedTime"] = 8
            player.update(try read())
            try check(number(player.snapshot()["position"]) == 8, "直接在播放器回拖会解除暂停点锁定")
            player.update(song)
            mediaInfo["title"] = "另一首"
            mediaInfo["elapsedTime"] = 12
            player.update(try read())
            try check(number(player.snapshot()["position"]) == 12, "切歌后不沿用旧暂停点")
        }
        do {
            // 用可回读的媒体夹具验证定位命令，测试不能跳动用户正在听的歌曲。
            let player = NativeMusic(lookupLyrics: { _ in [] }, lookupArtwork: { _, _ in nil })
            let id = String(repeating: "a", count: 64)
            var song: JSONObject = ["state": "ready", "trackId": id, "duration": 120.0, "position": 1.0, "playing": false]
            var commands = [[String]]()
            func seek(_ action: String, _ position: Any, request: String = UUID().uuidString, switchSong: Bool = false) -> Bool {
                let result = player.control(["action": action, "trackId": id, "position": position, "requestId": request],
                    read: { song }, send: { args in
                        commands.append(args)
                        if args[0] == "seek" { song["position"] = Double(args[1])! / 1_000_000 }
                        if args == ["send", "0"] { song["playing"] = true }
                        if switchSong { song["trackId"] = String(repeating: "b", count: 64) }
                    })
                return result["ok"] as? Bool == true
            }
            player.update(song)
            try check(player.snapshot()["seekSupported"] == nil && !seek("seek", 1), "未启用苹果样式不发送进度命令")
            player.setLayout("priority", appleStyle: true)
            try check(player.snapshot()["seekSupported"] as? Bool == true, "音乐优先上报定位能力")
            try check(player.snapshot()["skipSeconds"] == nil, "默认关闭快退快进，不影响进度条")
            for layout in ["full", "priority", "standard"] {
                player.setLayout(layout, appleStyle: true, skipSeconds: 5)
                try check(player.snapshot()["skipSeconds"] as? Int == (layout == "standard" ? nil : 5), "仅两种苹果样式下发跳转时长")
            }
            player.setLayout("full", appleStyle: false, skipSeconds: 30)
            try check(player.snapshot()["skipSeconds"] == nil, "退出苹果样式时不显示快退快进")
            player.setLayout("priority", appleStyle: true, skipSeconds: 15)
            for position in [true, "2", -1, 120, 200, Double.nan, Double.infinity, NSNull()] as [Any] {
                try check(!seek("seek", position) && commands.isEmpty, "非法位置不能发送给播放器")
            }
            try check(seek("seek", 2.345678, request: "once") && commands == [["seek", "2345678"]] &&
                      player.snapshot()["playing"] as? Bool == false, "拖动保留暂停，秒数转换为微秒")
            try check(seek("seek", 2.345678, request: "once") && commands.count == 1, "定位回执重试不再次跳转")
            // 暂停拖动遇到缓冲时，系统媒体信息仍会短暂返回旧位置。
            var sentAt = 0.0
            let delayed = player.control(["action": "seek", "trackId": id, "position": 42.5], read: {
                if sentAt > 0 && ProcessInfo.processInfo.systemUptime - sentAt > 2.1 { song["position"] = 42.5 }
                return song
            }, send: { args in commands.append(args); sentAt = ProcessInfo.processInfo.systemUptime })
            try check(delayed["ok"] as? Bool == true && commands.count == 2, "暂停定位超过两秒仍能确认，期间只发送一次")
            player.setLayout("full", appleStyle: true)
            commands.removeAll()
            try check(seek("seekPlay", 16.877) && commands == [["seek", "16877000"], ["send", "0"]], "点歌词定位并开始播放")
            commands.removeAll()
            try check(seek("seekPlay", 0) && commands == [["seek", "0"]], "播放中点句只需一次定位")
            commands.removeAll()
            song["playing"] = false
            try check(!seek("seekPlay", 5, switchSong: true) && commands == [["seek", "5000000"]], "已切歌时不能继续启动播放")
            try check(!seek("seek", 4) && commands.count == 1, "旧曲目的定位不能操作新曲目")
        }
        let disabledMusic = NativeMusic()
        try check(disabledMusic.snapshot()["translationEnabled"] as? Bool == false && disabledMusic.snapshot()["phoneticEnabled"] as? Bool == false, "旧配置默认关闭翻译与注音")
        for translation in [false, true] {
            for phonetic in [false, true] {
                let optionMusic = NativeMusic()
                optionMusic.setLyricOptions(translation: translation, phonetic: phonetic)
                try check(optionMusic.snapshot()["state"] as? String == "offline" && optionMusic.snapshot()["translationEnabled"] as? Bool == translation && optionMusic.snapshot()["phoneticEnabled"] as? Bool == phonetic, "未采集时的离线快照保留两个歌词开关")
                optionMusic.update(["state": "ready", "playing": false, "lines": [["time": 0, "text": "旧歌词", "translation": "Old lyrics", "phonetic": "jiu ge ci"]]])
                try check(optionMusic.snapshot()["translationEnabled"] as? Bool == translation && optionMusic.snapshot()["phoneticEnabled"] as? Bool == phonetic, "播放时保留两个歌词开关")
                for state in ["idle", "offline", "unavailable"] {
                    optionMusic.update(["state": state])
                    let snapshot = optionMusic.snapshot()
                    try check(snapshot["state"] as? String == state && snapshot["translationEnabled"] as? Bool == translation && snapshot["phoneticEnabled"] as? Bool == phonetic && snapshot["lines"] == nil, "非播放状态保留开关并清除旧歌词：" + state)
                }
                optionMusic.setEnabled(false)
                optionMusic.update(["state": "ready", "lines": [["time": 0, "text": "晚到的歌词"]]])
                let stopped = optionMusic.snapshot()
                try check(stopped["enabled"] as? Bool == false && stopped["state"] as? String == "offline" && stopped["translationEnabled"] as? Bool == translation && stopped["phoneticEnabled"] as? Bool == phonetic && stopped["lines"] == nil, "停用时保持歌词开关并拒绝晚到歌词")
                optionMusic.setEnabled(true)
                try check(optionMusic.snapshot()["translationEnabled"] as? Bool == translation && optionMusic.snapshot()["phoneticEnabled"] as? Bool == phonetic && optionMusic.snapshot()["lines"] == nil, "再次启用保留歌词开关且不恢复旧快照")
            }
        }
        try check(configuredMusicLayout([:]) == "standard", "旧配置默认使用标准音乐布局")
        do {
            // 批量音乐设置必须按请求顺序作用于同一份临时配置，布局和各自偏好互不覆盖。
            var settings: JSONObject = [
                "publicURL": "https://display.example.com",
                "dashboardEnabled": true,
                "musicEnabled": false,
                "musicLayout": "full",
                "musicAppleStyleEnabled": false,
                "musicPriorityAppleStyleEnabled": false,
                "musicTranslationEnabled": false,
                "musicPhoneticEnabled": false,
                "musicSkipEnabled": false,
                "musicSkipSeconds": 15
            ]
            let changes: [JSONObject] = [
                ["action": "music-start"],
                ["action": "music-layout", "layout": "standard", "modernStyleEnabled": true],
                ["action": "music-layout", "layout": "priority", "appleStyleEnabled": true],
                ["action": "music-layout", "layout": "priority", "backgroundEnabled": true],
                ["action": "music-layout", "layout": "full", "appleStyleEnabled": true],
                ["action": "music-lyrics", "translationEnabled": true, "phoneticEnabled": true],
                ["action": "music-skip", "musicSkipEnabled": true, "musicSkipSeconds": 30],
                ["action": "music-stop"],
                ["action": "music-start"]
            ]
            try applyMusicChanges(&settings, changes)
            try check(settings["musicEnabled"] as? Bool == true && configuredMusicLayout(settings) == "full" &&
                      configuredModernMusicStyle(settings) && configuredAppleMusicStyle(settings, for: "full") &&
                      configuredAppleMusicStyle(settings, for: "priority") && configuredMusicBackground(settings, for: "priority") &&
                      settings["musicTranslationEnabled"] as? Bool == true && settings["musicPhoneticEnabled"] as? Bool == true &&
                      configuredMusicSkip(settings) == (true, 30), "批量音乐设置按顺序应用并保留独立偏好")
            try check(settings["publicURL"] as? String == "https://display.example.com" && settings["dashboardEnabled"] as? Bool == true,
                      "批量音乐设置不改动其他配置")

            let original = settings
            try rejects("批量中途遇到无效音乐设置时整体拒绝") {
                try applyMusicChanges(&settings, [
                    ["action": "music-layout", "layout": "standard", "modernStyleEnabled": false],
                    ["action": "music-skip", "musicSkipEnabled": true, "musicSkipSeconds": 10]
                ])
            }
            try check(NSDictionary(dictionary: settings).isEqual(to: original), "无效音乐设置不产生部分写入")
            try rejects("批量中途遇到非音乐操作时整体拒绝") {
                try applyMusicChanges(&settings, [
                    ["action": "music-layout", "layout": "standard"],
                    ["action": "dashboard-start"]
                ])
            }
            try check(NSDictionary(dictionary: settings).isEqual(to: original), "非音乐操作不产生部分写入")

            try rejects("批量音乐设置不能少于一条") { try applyMusicChanges(&settings, []) }
            let startChange: JSONObject = ["action": "music-start"]
            let tooMany = Array(repeating: startChange, count: 33)
            try rejects("批量音乐设置不能超过三十二条") { try applyMusicChanges(&settings, tooMany) }
            let stopChange: JSONObject = ["action": "music-stop"]
            let maxBatch = Array(repeating: stopChange, count: 32)
            try applyMusicChanges(&settings, maxBatch)
            try check(settings["musicEnabled"] as? Bool == false, "三十二条音乐设置可以完整应用")
        }
        do {
            try check(configuredMusicSkip([:]) == (false, 15), "升级默认关闭快退快进，首次选择 15 秒")
            for seconds in [5, 15, 30] {
                for enabled in [false, true] {
                    let settings: JSONObject = ["musicSkipEnabled": enabled, "musicSkipSeconds": seconds]
                    let saved = try jsonObject(jsonData(settings))
                    try check(configuredMusicSkip(saved) == (enabled, seconds), "开关和时长重启后仍保留")
                }
            }
            for invalid in [1, "true", NSNull()] as [Any] {
                try rejects("快退快进开关必须是布尔值") {
                    _ = try validatedMusicSkip(["musicSkipEnabled": invalid, "musicSkipSeconds": 5])
                }
            }
            for invalid in [true, 0, "15", 5.5, 10, 60, Double.nan, NSNull()] as [Any] {
                let settings: JSONObject = ["musicSkipEnabled": true, "musicSkipSeconds": invalid]
                try rejects("只能保存规定的三档秒数") { _ = try validatedMusicSkip(settings) }
                try check(!configuredMusicSkip(settings).enabled, "异常配置不能开启快退快进")
            }
        }
        do {
            var settings: JSONObject = ["musicLayout": "full", "musicAppleStyleEnabled": true]
            try check(!configuredSuppressFullMusicAttention(settings), "升级后全屏音乐仍应默认弹窗")
            for invalid in [1, "true", NSNull()] as [Any] {
                try check(!configuredSuppressFullMusicAttention(["suppressFullMusicAttention": invalid]), "损坏的开关值不能隐藏提醒")
                try rejects("隐藏开关严格校验布尔值") {
                    try updateMusicLayout(&settings, ["layout": "full", "appleStyleEnabled": false, "suppressFullMusicAttention": invalid])
                }
                try check(configuredAppleMusicStyle(settings), "提醒校验失败时不能部分保存样式")
            }
            try updateMusicLayout(&settings, ["layout": "full", "suppressFullMusicAttention": true])
            for layout in ["standard", "priority"] {
                try rejects("只有全屏音乐可修改提醒开关") {
                    try updateMusicLayout(&settings, ["layout": layout, "suppressFullMusicAttention": false])
                }
                try updateMusicLayout(&settings, ["layout": layout])
            }
            try updateMusicLayout(&settings, ["layout": "full"])
            let restored = try jsonObject(jsonData(settings))
            try check(configuredSuppressFullMusicAttention(restored) && configuredAppleMusicStyle(restored), "切换布局并重启后分别保留样式与提醒开关")
            try updateMusicLayout(&settings, ["layout": "full", "suppressFullMusicAttention": false])
            try check(!configuredSuppressFullMusicAttention(settings) && configuredAppleMusicStyle(settings), "恢复默认弹窗不影响音乐样式")
        }
        do {
            var settings: JSONObject = ["musicLayout": "full", "musicAppleStyleEnabled": true]
            try rejects("全屏音乐仍沿用原始背景") {
                try updateMusicLayout(&settings, ["layout": "full", "backgroundEnabled": false])
            }
            for (layout, style, key) in [("standard", "modernStyleEnabled", "musicModernBackgroundEnabled"),
                                         ("priority", "appleStyleEnabled", "musicPriorityBackgroundEnabled")] {
                try check(!configuredMusicBackground(settings, for: layout), "升级后各布局默认关闭背景色")
                try rejects("未开启对应样式时不写背景色") {
                    try updateMusicLayout(&settings, ["layout": layout, "backgroundEnabled": true])
                }
                let original = settings
                for invalid in [1, "true", NSNull()] as [Any] {
                    try check(!configuredMusicBackground([key: invalid], for: layout), "损坏的偏好不能启用背景色")
                    try rejects("背景色严格校验布尔值") {
                        try updateMusicLayout(&settings, ["layout": layout, style: true, "backgroundEnabled": invalid])
                    }
                    try check(NSDictionary(dictionary: settings).isEqual(to: original), "背景校验失败时布局和样式均不变")
                }
                try updateMusicLayout(&settings, ["layout": layout, style: true, "backgroundEnabled": true])
                try updateMusicLayout(&settings, ["layout": layout, style: false])
                try check(settings[key] as? Bool == true, "关闭样式仍保留该布局的背景色偏好")
                try updateMusicLayout(&settings, ["layout": layout, style: true])
            }
            try updateMusicLayout(&settings, ["layout": "standard", "backgroundEnabled": false])
            let restored = try jsonObject(jsonData(settings))
            try check(!configuredMusicBackground(restored, for: "standard") && configuredMusicBackground(restored, for: "priority"),
                      "切换布局并重启后，关闭现代背景不影响音乐优先")
        }
        do {
            var settings: JSONObject = ["musicLayout": "full"]
            try check(!configuredModernMusicStyle(settings) && !configuredModernMusicStyle(["musicModernStyleEnabled": 1]), "旧配置与数字开关沿用简洁")
            try updateMusicLayout(&settings, ["layout": "standard", "modernStyleEnabled": true])
            try check(!configuredAppleMusicStyle(settings) && !configuredAppleMusicStyle(["musicLayout": "full", "musicAppleStyleEnabled": NSNumber(value: 1)]), "旧配置和异常值均不启用新样式")
            try updateMusicLayout(&settings, ["layout": "full", "appleStyleEnabled": true])
            for layout in ["standard", "priority", "full"] {
                try updateMusicLayout(&settings, ["layout": layout])
                let restored = try jsonObject(jsonData(settings))
                try check(configuredAppleMusicStyle(restored) == (layout == "full"), "旧版全屏开关不能替音乐优先开启样式")
                try check(configuredModernMusicStyle(restored), "切换布局后仍记住标准布局的现代偏好")
                try check(configuredAppleMusicStyle(restored, for: "full"), "切换布局后仍能读回全屏偏好")
            }
            for invalid in [1, "true", NSNull()] as [Any] {
                try rejects("现代样式严格校验布尔值") { try updateMusicLayout(&settings, ["layout": "standard", "modernStyleEnabled": invalid]) }
                for layout in ["priority", "full"] {
                    try rejects("样式严格校验布尔值") { try updateMusicLayout(&settings, ["layout": layout, "appleStyleEnabled": invalid]) }
                }
            }
            try rejects("标准布局不能写 Apple Music 样式") { try updateMusicLayout(&settings, ["layout": "standard", "appleStyleEnabled": true]) }
            try rejects("只有标准布局可写现代样式") { try updateMusicLayout(&settings, ["layout": "priority", "modernStyleEnabled": false]) }
            try updateMusicLayout(&settings, ["layout": "standard", "modernStyleEnabled": false])
            try check(!configuredModernMusicStyle(settings) && configuredAppleMusicStyle(settings, for: "full"), "切回简洁不影响全屏样式")
            try updateMusicLayout(&settings, ["layout": "priority", "appleStyleEnabled": true])
            try check(configuredAppleMusicStyle(settings) && configuredAppleMusicStyle(settings, for: "full"), "两个样式可以同时记为开启")
            try updateMusicLayout(&settings, ["layout": "full", "appleStyleEnabled": false])
            try check(!configuredAppleMusicStyle(settings) && configuredAppleMusicStyle(settings, for: "priority"), "关闭全屏样式不影响音乐优先")
            try updateMusicLayout(&settings, ["layout": "priority"])
            try check(configuredAppleMusicStyle(try jsonObject(jsonData(settings))), "重启后使用当前布局的样式")
            try updateMusicLayout(&settings, ["layout": "priority", "appleStyleEnabled": false])
            try check(!configuredAppleMusicStyle(settings), "音乐优先样式可以独立关闭")
            let url = "https://is1-ssl.mzstatic.com/image/thumb/sample/100x100bb.jpg"
            let match: JSONObject = ["title":"测试","album":"原专辑","artist":"歌手","duration":100]
            var row: JSONObject = ["trackName":"測試","collectionName":"原專輯","artistName":"歌手","trackTimeMillis":100240,"artworkUrl100":url]
            try check(MusicArtwork.matchingCover(match, results:[row]) != nil, "苹果封面检索兼容繁简体")
            row["collectionName"] = "另一专辑"
            try check(MusicArtwork.matchingCover(match, results:[row]) == nil, "不能用同名歌曲的其他专辑封面")
            for raw in ["file:///image/thumb/file", "http://is1.mzstatic.com/image/thumb/a", "https://is1.mzstatic.com.invalid/image/thumb/a", "https://is1.mzstatic.com/not-art/a"] {
                try check(MusicArtwork.appleURL(raw) == nil, "封面不接受任意 URL")
            }
            let png = try Data(contentsOf: URL(fileURLWithPath: "web/apple-music.png"))
            let jpeg = MusicArtwork.thumbnail(png)
            try check(jpeg?.hasPrefix("/9j/") == true && jpeg!.count <= 196608 && MusicArtwork.thumbnail(Data("invalid".utf8)) == nil, "实际封面压缩为有界 JPEG，损坏图片不发送")
            let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let player = NativeMusic(lookupLyrics: { _ in [] }, lookupArtwork: { track, _ in
                started.signal()
                _ = release.wait(timeout: .now() + 2)
                return track["trackId"] as? String
            })
            let a: JSONObject = ["state":"ready", "trackId":"a"], b: JSONObject = ["state":"ready", "trackId":"b"]
            player.setLayout("full")
            player.update(a)
            player.setLayout("priority")
            player.update(a)
            player.setLayout("standard", appleStyle: true)
            player.update(a)
            try check(player.snapshot()["appleStyleEnabled"] as? Bool == false && started.wait(timeout: .now() + 0.02) == .timedOut, "简洁和未开启样式时不取图")
            player.setLayout("priority", appleStyle: true)
            player.update(a)
            try check(started.wait(timeout: .now() + 2) == .success, "仅主动启用后加载封面")
            player.update(b)
            release.signal()
            for _ in 0..<200 {
                player.update(b)
                if started.wait(timeout: .now() + 0.005) == .success { break }
            }
            try check(player.snapshot()["artwork"] == nil, "旧歌迟到的封面不能显示到新歌")
            release.signal()
            for _ in 0..<200 where player.snapshot()["artwork"] == nil { Thread.sleep(forTimeInterval: 0.005) }
            try check(player.snapshot()["artwork"] as? String == "b" && player.snapshot(knownArtwork:"b")["artwork"] == nil, "同一网页不重复下载封面")
            try check(player.publication(requestedArtwork:nil)["artwork"] == nil && player.publication(requestedArtwork:"a")["artwork"] == nil &&
                      player.publication(requestedArtwork:"b")["artwork"] as? String == "b", "中继只可索取当前曲目的封面")
            try check(player.snapshot()["backgroundEnabled"] as? Bool == false, "音乐优先默认只展示封面，不启用背景色")
            player.setLayout("priority", appleStyle: true, backgroundEnabled: true, skipSeconds: 15)
            let priority = player.publication(requestedArtwork: nil)
            try check(priority["backgroundEnabled"] as? Bool == true && priority["seekSupported"] as? Bool == true &&
                      priority["skipSeconds"] as? Int == 15, "背景随心跳同步，定位和快退快进保持可用")
            player.setLayout("full", appleStyle: true)
            try check(player.snapshot()["backgroundEnabled"] == nil, "全屏音乐不发送背景开关")
            try check(player.snapshot()["artwork"] as? String == "b", "两种样式切换复用同曲封面")
            player.setLayout("standard", modernStyle: true, skipSeconds: 15)
            let modern = player.snapshot()
            try check(modern["backgroundEnabled"] as? Bool == false, "现代样式默认关闭背景色")
            try check(modern["modernStyleEnabled"] as? Bool == true && modern["artwork"] as? String == "b" &&
                      modern["seekSupported"] == nil && modern["skipSeconds"] == nil, "现代样式保留封面和标准控制")
            player.setLayout("standard")
            try check(player.snapshot()["artwork"] == nil && player.snapshot()["modernStyleEnabled"] as? Bool == false, "简洁清除同曲封面")
            player.setLayout("standard", modernStyle: true)
            player.update(a)
            try check(started.wait(timeout: .now() + 2) == .success, "现代样式主动取图")
            player.setLayout("priority", modernStyle: true)
            release.signal()
            try check(player.snapshot()["modernStyleEnabled"] as? Bool == false, "现代样式不能套用到音乐优先")
            try check(player.snapshot()["artwork"] == nil && player.snapshot()["appleStyleEnabled"] as? Bool == false, "关闭样式立即清空图片")
        }
        try check(configuredMusicLayout(["musicLayout": "future"]) == "standard", "未知配置布局安全回退")
        for invalid in ["unknown", "", 1, true, NSNull()] as [Any] {
            try rejects("音乐布局写入拒绝无效值") { _ = try validatedMusicLayout(invalid) }
        }
        for layout in ["standard", "priority", "full"] {
            let layoutMusic = NativeMusic()
            try check(try validatedMusicLayout(layout) == layout, "音乐布局允许明确的三种模式")
            layoutMusic.setLayout(layout)
            try check(layoutMusic.snapshot()["layout"] as? String == layout, "离线快照保留布局")
            layoutMusic.update(["state": "idle"])
            try check(layoutMusic.snapshot()["layout"] as? String == layout, "空闲快照保留布局")
            layoutMusic.update(["state": "ready", "playing": false])
            try check(layoutMusic.snapshot()["layout"] as? String == layout, "播放快照保留布局")
        }
        disabledMusic.setLayout("full")
        disabledMusic.setEnabled(false)
        try check(disabledMusic.snapshot()["enabled"] as? Bool == false, "停用音乐明确通知网页隐藏歌词")
        try check(disabledMusic.snapshot()["layout"] as? String == "full", "停用音乐仍保留所选布局")
        disabledMusic.update(["state": "idle"])
        try check(disabledMusic.snapshot()["enabled"] as? Bool == false, "停用时晚到采集不能重新启用")
        disabledMusic.setEnabled(true)
        try check(disabledMusic.snapshot()["enabled"] as? Bool == true, "启用但离线仍保留音乐区域")
        try check(disabledMusic.snapshot()["layout"] as? String == "full", "再次启用不重置所选布局")
        let namesPath = root.appendingPathComponent("app-names.json")
        let nameCases = [("Legacy", "Legacy"), ("Custom", "我的常用工具"), ("Missing", "Missing"), ("Long", "Long")]
        let nameRecords: [JSONObject] = try nameCases.map { file, name in
            let target = root.appendingPathComponent(file + ".app")
            if file != "Missing" { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) }
            return ["id": UUID().uuidString.lowercased(), "kind": "app", "name": name, "target": target.path,
                    "shell": "/bin/zsh", "icon": "", "iconPixels": 96]
        }
        try writeJSON(nameRecords, namesPath)
        let namedApps = ConsoleActions(path: namesPath, appName: { path in
            URL(fileURLWithPath: path).lastPathComponent == "Long.app" ? String(repeating: "长", count: 61) : "系统应用 1.2"
        })
        let migratedNames = try namedApps.list()
        try check(migratedNames.map { $0["name"] as! String } == ["系统应用 1.2", "我的常用工具", "Missing", "Long"], "旧默认名跟随系统显示名，自定义、缺失和超长名称保持原值")
        try check(migratedNames.map { $0["id"] as! String } == nameRecords.map { $0["id"] as! String }, "名称迁移保留项目身份与顺序")
        try check(try namedApps.list().map { $0["name"] as! String } == migratedNames.map { $0["name"] as! String }, "名称迁移持久保存且可重复读取")
        try check(appDisplayName(root.appendingPathComponent("应用 1.2.app").path) == "应用 1.2", "仅去除应用包后缀，保留名称内版本号")

        let subscriptions = ConsoleActions(path: root.appendingPathComponent("subscriptions.json"))
        let subscriptionScript = root.appendingPathComponent("subscription test.sh")
        try "printf '%s\\n' \"$@\" > invocation.txt\nsleep 0.05\n".write(to: subscriptionScript, atomically: true, encoding: .utf8)
        let otherSubscriptionScript = root.appendingPathComponent("other-subscription.sh")
        try "exit 0\n".write(to: otherSubscriptionScript, atomically: true, encoding: .utf8)
        func subscriptionPayload(_ target: String, script: String? = nil) -> JSONObject {
            ["name": "订阅更新", "kind": "subscription", "target": target, "shell": "/bin/bash", "subscriptionScript": script ?? subscriptionScript.path]
        }
        for target in ["all", "alpha", "beta", "gamma"] { _ = try subscriptions.save(subscriptionPayload(target)) }
        try check(try subscriptions.snapshot().count == 4, "通用订阅配置持久化并纳入快捷快照")
        try check(try subscriptions.snapshot().allSatisfy { $0["lastUpdatedAt"] == nil && $0["subscriptionScript"] == nil && $0["shell"] == nil && $0["target"] == nil }, "网页快照不包含脚本、解释器、订阅参数或虚构时间")
        try subscriptions.recordSubscriptionSuccess(subscriptions.list()[1], at: 1000)
        let firstUpdates = try ConsoleActions(path: subscriptions.path).snapshot()
        try check(firstUpdates[1]["lastUpdatedAt"] as? Double == 1000 && firstUpdates[0]["lastUpdatedAt"] == nil && firstUpdates[2]["lastUpdatedAt"] == nil, "单项成功时间持久化且不改变其他订阅")
        let provider = try subscriptions.list()[1]
        var renamed = subscriptionPayload("alpha"); renamed["id"] = provider["id"]; renamed["name"] = "改名订阅"; renamed["lastUpdatedAt"] = 9999
        _ = try subscriptions.save(renamed)
        try check(try subscriptions.snapshot()[1]["lastUpdatedAt"] as? Double == 1000, "同范围改名保留真实时间且拒绝界面覆盖")
        let otherID = try subscriptions.save(subscriptionPayload("alpha", script: otherSubscriptionScript.path))["id"] as! String
        let commandID = try subscriptions.save(["name": "命令", "kind": "command", "target": "true"])["id"] as! String
        try subscriptions.recordSubscriptionSuccess(subscriptions.list()[0], at: 2000)
        try check(try subscriptions.snapshot().prefix(4).allSatisfy { $0["lastUpdatedAt"] as? Double == 2000 }, "全部成功同步刷新相同脚本各订阅的时间")
        try check(try subscriptions.snapshot().last?["lastUpdatedAt"] == nil && subscriptions.snapshot()[4]["lastUpdatedAt"] == nil, "更新时间不影响其他脚本或非订阅项目")
        try subscriptions.recordSubscriptionSuccess(subscriptions.list()[2], at: 3000)
        let latestUpdates = try subscriptions.snapshot()
        try check(latestUpdates[2]["lastUpdatedAt"] as? Double == 3000 && latestUpdates[0]["lastUpdatedAt"] as? Double == 2000 && latestUpdates[1]["lastUpdatedAt"] as? Double == 2000, "单项更新不覆盖全部更新及其他订阅的时间")
        for invalid in [0.0, -.infinity, .nan, 253402300800.0] {
            try rejects("无效成功时间不写入配置") { try subscriptions.recordSubscriptionSuccess(subscriptions.list()[2], at: invalid) }
        }
        for invalid in ["--all", "alpha beta", "alpha;echo", "alpha\n", "订阅", String(repeating: "a", count: 81)] {
            try rejects("订阅 ID 拒绝选项、空白、命令与过长值") { _ = try subscriptions.save(subscriptionPayload(invalid)) }
        }
        try rejects("订阅脚本必须可读取") { _ = try subscriptions.save(subscriptionPayload("alpha", script: "/missing.py")) }
        var invalidInterpreter = subscriptionPayload("alpha"); invalidInterpreter["shell"] = "/bin/bash -c"
        try rejects("订阅解释器不接受附加参数") { _ = try subscriptions.save(invalidInterpreter) }
        let oldID = UUID().uuidString.lowercased(), oldPath = root.appendingPathComponent("old-subscription.json")
        try writeJSON([["id": oldID, "name": "旧订阅", "kind": "subscription", "target": "custom-id", "shell": "/bin/zsh", "lastUpdatedAt": 700]], oldPath)
        let legacySubscriptions = ConsoleActions(path: oldPath)
        try check(try legacySubscriptions.list().count == 1, "缺少脚本的旧订阅记录仍可列出")
        try rejects("旧订阅未配置脚本时拒绝执行") { _ = try legacySubscriptions.start(["id": oldID]) }
        var migrated = subscriptionPayload("custom-id"); migrated["id"] = oldID
        _ = try legacySubscriptions.save(migrated)
        try check(try legacySubscriptions.snapshot()[0]["lastUpdatedAt"] as? Double == 700, "旧订阅补齐脚本保留成功时间")
        let subscriptionID = try subscriptions.list()[1]["id"] as! String
        try ConsoleActions.subscriptionLock.withLock {
            _ = try subscriptions.start(["id": subscriptionID])
            let blockedDeadline = Date().addingTimeInterval(3)
            while try subscriptions.snapshot()[1]["state"] as? String == "running", Date() < blockedDeadline { Thread.sleep(forTimeInterval: 0.01) }
            try check(try subscriptions.snapshot()[1]["state"] as? String == "failed" && subscriptions.snapshot()[1]["lastUpdatedAt"] as? Double == 2000, "跨实例订阅更新互斥且拒绝时不改成功时间")
        }
        _ = try subscriptions.start(["id": subscriptionID])
        var subscriptionDeadline = Date().addingTimeInterval(3)
        while try subscriptions.snapshot()[1]["state"] as? String == "running", Date() < subscriptionDeadline { Thread.sleep(forTimeInterval: 0.01) }
        try check(try subscriptions.snapshot()[1]["state"] as? String == "succeeded", "通用订阅脚本异步完成")
        try check(try String(contentsOf: root.appendingPathComponent("invocation.txt")) == "sync\n--id\nalpha\n", "订阅参数分离传递并使用脚本目录")
        _ = try subscriptions.start(["id": subscriptions.list()[0]["id"]!])
        subscriptionDeadline = Date().addingTimeInterval(3)
        while try subscriptions.snapshot()[0]["state"] as? String == "running", Date() < subscriptionDeadline { Thread.sleep(forTimeInterval: 0.01) }
        try check(try String(contentsOf: root.appendingPathComponent("invocation.txt")) == "sync\n", "全部订阅不传单项参数")
        let customInterpreter = root.appendingPathComponent("custom interpreter")
        try FileManager.default.createSymbolicLink(atPath: customInterpreter.path, withDestinationPath: "/bin/bash")
        var customRuntime = subscriptionPayload("alpha"); customRuntime["id"] = subscriptionID; customRuntime["shell"] = customInterpreter.path
        _ = try subscriptions.save(customRuntime)
        _ = try subscriptions.start(["id": subscriptionID])
        subscriptionDeadline = Date().addingTimeInterval(3)
        while try subscriptions.snapshot()[1]["state"] as? String == "running", Date() < subscriptionDeadline { Thread.sleep(forTimeInterval: 0.01) }
        try check(try subscriptions.snapshot()[1]["state"] as? String == "succeeded" && String(contentsOf: root.appendingPathComponent("invocation.txt")) == "sync\n--id\nalpha\n", "用户选择的解释器绝对路径支持空格")
        try "exit 9\n".write(to: subscriptionScript, atomically: true, encoding: .utf8)
        let successfulTime = try subscriptions.snapshot()[1]["lastUpdatedAt"] as? Double
        _ = try subscriptions.start(["id": subscriptionID])
        subscriptionDeadline = Date().addingTimeInterval(3)
        while try subscriptions.snapshot()[1]["state"] as? String == "running", Date() < subscriptionDeadline { Thread.sleep(forTimeInterval: 0.01) }
        try check(try subscriptions.snapshot()[1]["state"] as? String == "failed" && subscriptions.snapshot()[1]["lastUpdatedAt"] as? Double == successfulTime, "失败订阅保持上次成功时间")
        try subscriptions.delete(commandID); try subscriptions.delete(otherID)
        let console = ConsoleActions(path: root.appendingPathComponent("console.json"))
        let script = root.appendingPathComponent("test script.sh")
        try "sleep 0.2\nprintf done > result.txt\n".write(to: script, atomically: true, encoding: .utf8)
        let saved = try console.save(["name": "测试脚本", "kind": "script", "target": script.path, "shell": "/bin/bash"])
        let actionID = saved["id"] as! String
        try check(try ConsoleActions(path: console.path).list().count == 1, "快捷项目跨进程持久化")
        try check(try console.snapshot().first?["target"] == nil, "网页快照不包含脚本路径")
        try rejects("拒绝未知解释器") { _ = try console.save(["name": "测试", "kind": "command", "target": "true", "shell": "/usr/bin/env"]) }
        try rejects("拒绝不存在的应用") { _ = try console.save(["name": "测试", "kind": "app", "target": "/missing.app"]) }
        try rejects("拒绝网页传入额外命令") { _ = try console.start(["id": actionID, "target": "echo injected"]) }
        try rejects("拒绝未知快捷项目") { _ = try console.start(["id": UUID().uuidString]) }
        _ = try console.start(["id": actionID])
        try check(try console.snapshot().first?["state"] as? String == "running", "脚本异步运行")
        try rejects("重复执行保护") { _ = try console.start(["id": actionID]) }
        var actionDeadline = Date().addingTimeInterval(3)
        while try console.snapshot().first?["state"] as? String == "running", Date() < actionDeadline { Thread.sleep(forTimeInterval: 0.01) }
        try check(try console.snapshot().first?["state"] as? String == "succeeded", "脚本完成状态")
        try check(try String(contentsOf: root.appendingPathComponent("result.txt")) == "done", "带空格脚本路径及工作目录正确")
        _ = try console.save(["id": actionID, "name": "失败命令", "kind": "command", "target": "exit 7"])
        _ = try console.start(["id": actionID])
        actionDeadline = Date().addingTimeInterval(3)
        while try console.snapshot().first?["state"] as? String == "running", Date() < actionDeadline { Thread.sleep(forTimeInterval: 0.01) }
        try check(try console.snapshot().first?["state"] as? String == "failed", "非零退出显示失败")
        try check(try console.list().count == 1, "编辑保留原项目 ID")
        var dragFrames = [
            "a": CGRect(x: 0, y: 0, width: 100, height: 40),
            "b": CGRect(x: 0, y: 58, width: 100, height: 80),
            "c": CGRect(x: 0, y: 156, width: 100, height: 60),
            "other-group": CGRect(x: 0, y: 300, width: 100, height: 40)
        ]
        var dragDown = ConsoleReorderPlan(sourceID: "a", ids: ["a", "b", "c"], frames: dragFrames)!
        try check(dragDown.sourceID == "a" && dragDown.targetID == nil && dragDown.landingOffset == 0, "拖动初始位置不产生保存目标")
        dragDown.update(centerY: 186)
        try check(dragDown.destination == 2 && dragDown.targetID == "c" && dragDown.landingOffset == 176, "向下跨不同高度行时按目标底边落位")
        try check(dragDown.displacement(for: "b") == -58 && dragDown.displacement(for: "c") == -58, "下移时中间行按源高度与间距向上让位")
        try check(dragDown.displacement(for: "a") == 0 && dragDown.displacement(for: "other-group") == 0, "源行和其他分组不使用让位偏移")
        dragFrames["b"] = CGRect(x: 0, y: 2000, width: 100, height: 80)
        dragDown.update(centerY: 98)
        try check(dragDown.targetID == "b" && dragDown.frames[1].midY == 98, "后续布局变化不改变冻结槽位")
        let frozenFrames = ["a": dragDown.frames[0], "b": dragDown.frames[1], "c": dragDown.frames[2]]
        var dragUp = ConsoleReorderPlan(sourceID: "c", ids: ["a", "b", "c"], frames: frozenFrames)!
        dragUp.update(centerY: 20)
        try check(dragUp.targetID == "a" && dragUp.landingOffset == -156, "向上拖动按目标顶边落位")
        try check(dragUp.displacement(for: "a") == 78 && dragUp.displacement(for: "b") == 78, "上移时中间行向下让位")
        dragUp.update(centerY: 186)
        try check(dragUp.targetID == nil && dragUp.landingOffset == 0 && dragUp.displacement(for: "a") == 0, "回到原位恢复原顺序且无需保存")
        var dragMiddle = ConsoleReorderPlan(sourceID: "b", ids: ["a", "b", "c"], frames: frozenFrames)!
        dragMiddle.update(centerY: 186)
        try check(dragMiddle.landingOffset == 78 && dragMiddle.displacement(for: "c") == -98 && dragMiddle.displacement(for: "a") == 0, "中间行下移保留区间外项目位置")
        dragMiddle.update(centerY: 142)
        try check(dragMiddle.targetID == "c", "等距边界保留当前目标避免反复挤位")
        dragMiddle.update(centerY: .nan)
        try check(dragMiddle.targetID == "c", "忽略非有限拖动坐标")
        var singleDrag = ConsoleReorderPlan(sourceID: "a", ids: ["a"], frames: dragFrames)!
        singleDrag.update(centerY: 1000)
        try check(singleDrag.targetID == nil && singleDrag.displacement(for: "a") == 0, "单项目拖动保持原位")
        try check(ConsoleReorderPlan(sourceID: "missing", ids: ["a"], frames: dragFrames) == nil, "拒绝不存在的拖动源")
        try check(ConsoleReorderPlan(sourceID: "a", ids: ["a", "a"], frames: dragFrames) == nil, "拒绝重复拖动标识")
        try check(ConsoleReorderPlan(sourceID: "a", ids: ["a", "missing"], frames: dragFrames) == nil, "拒绝缺少槽位的分组")
        for invalid in [CGRect(x: 0, y: 0, width: 100, height: 0), CGRect(x: 0, y: 0, width: 100, height: -1), CGRect(x: 0, y: CGFloat.infinity, width: 100, height: 40), CGRect(x: 0, y: 0, width: 100, height: CGFloat.nan)] {
            try check(ConsoleReorderPlan(sourceID: "a", ids: ["a"], frames: ["a": invalid]) == nil, "拒绝无效行几何信息")
        }
        try check(ConsoleReorderPlan(sourceID: "a", ids: ["a"], frames: dragFrames, spacing: -1) == nil && ConsoleReorderPlan(sourceID: "a", ids: ["a"], frames: dragFrames, spacing: .infinity) == nil, "拒绝非法行间距")
        let horizontalFrames = [
            "a": CGRect(x: 10, y: 400, width: 40, height: 60),
            "b": CGRect(x: 68, y: 400, width: 80, height: 60),
            "c": CGRect(x: 166, y: 400, width: 60, height: 60)
        ]
        var dragRight = ConsoleReorderPlan(sourceID: "a", ids: ["a", "b", "c"], frames: horizontalFrames, horizontal: true)!
        dragRight.update(centerY: 196)
        try check(dragRight.horizontal && dragRight.targetID == "c" && dragRight.landingOffset == 176, "横排同高卡片按横坐标向右落位")
        try check(dragRight.displacement(for: "b") == -58 && dragRight.displacement(for: "c") == -58, "向右拖动时中间卡片按源宽度向左让位")
        var dragLeft = ConsoleReorderPlan(sourceID: "c", ids: ["a", "b", "c"], frames: horizontalFrames, horizontal: true)!
        dragLeft.update(centerY: 30)
        try check(dragLeft.targetID == "a" && dragLeft.landingOffset == -156 && dragLeft.displacement(for: "b") == 78, "横排不同宽度卡片向左落位并让位")
        dragLeft.update(centerY: 196)
        try check(dragLeft.targetID == nil && dragLeft.landingOffset == 0 && dragLeft.displacement(for: "a") == 0, "横排回原位不保存且恢复偏移")
        try check(ConsoleReorderPlan(sourceID: "a", ids: ["a"], frames: ["a": CGRect(x: 0, y: 0, width: 0, height: 40)], horizontal: true) == nil, "横排拒绝零宽卡片")
        try check(ConsoleReorderPlan(sourceID: "a", ids: ["a"], frames: ["a": CGRect(x: 0, y: 0, width: 40, height: 0)], horizontal: true) == nil, "横排仍拒绝原始零高卡片")
        let sortStore = ConsoleActions(path: root.appendingPathComponent("sort.json"))
        let firstSort = try sortStore.save(["name": "一", "kind": "command", "target": "true"])["id"] as! String
        let middleSort = try sortStore.save(["name": "脚本", "kind": "script", "target": script.path])["id"] as! String
        let secondSort = try sortStore.save(["name": "二", "kind": "command", "target": "true"])["id"] as! String
        let lastSort = try sortStore.save(["name": "三", "kind": "command", "target": "true"])["id"] as! String
        let originalSort = try sortStore.list()
        try sortStore.move(lastSort, to: firstSort)
        let movedSort = try ConsoleActions(path: sortStore.path).list()
        try check(movedSort.compactMap { $0["id"] as? String } == [lastSort, middleSort, firstSort, secondSort], "向上跨多项拖动持久化且保留其他类型槽位")
        try check(NSDictionary(dictionary: movedSort[1]).isEqual(to: originalSort[1]), "排序保留其他类型配置内容")
        try sortStore.move(lastSort, to: secondSort)
        try check(NSArray(array: sortStore.list()).isEqual(to: originalSort), "向下跨多项拖动保留中间项目顺序")
        try sortStore.move(firstSort, to: firstSort)
        try check(NSArray(array: sortStore.list()).isEqual(to: originalSort), "拖到自身保持不变")
        try rejects("拒绝跨类型拖动") { try sortStore.move(firstSort, to: middleSort) }
        try rejects("拒绝已删除的目标") { try sortStore.move(firstSort, to: UUID().uuidString) }
        try rejects("拒绝未知拖动源") { try sortStore.move(UUID().uuidString, to: firstSort) }
        try check(NSArray(array: sortStore.list()).isEqual(to: originalSort), "无效拖动不改变配置")
        let icon = ConsoleActions.icon("/System/Applications/Calculator.app")
        try check(icon.hasPrefix("data:image/png;base64,") && icon.count <= 53358, "系统应用图标缩略图可同步")
        let iconBitmap = NSBitmapImageRep(data: Data(base64Encoded: String(icon.dropFirst(22)))!)!
        try check(iconBitmap.pixelsWide == 96 && iconBitmap.pixelsHigh == 96, "图标具备 iPad 双倍像素")
        let iconStore = ConsoleActions(path: root.appendingPathComponent("icons.json"))
        let appID = try iconStore.save(["name": "计算器", "kind": "app", "target": "/System/Applications/Calculator.app"])["id"] as! String
        var oldRecords = try iconStore.list()
        oldRecords[0].removeValue(forKey: "iconPixels")
        oldRecords[0]["icon"] = "旧版缓存"
        oldRecords.append(["id": actionID, "name": "命令", "kind": "command", "target": "true"])
        try writeJSON(oldRecords, iconStore.path)
        let upgraded = try iconStore.list()
        try check(upgraded[0]["icon"] as? String == icon && upgraded[0]["iconPixels"] as? Int == 96, "旧图标自动升级")
        try check(upgraded[0]["id"] as? String == appID && upgraded[0]["target"] as? String == "/System/Applications/Calculator.app" && NSDictionary(dictionary: upgraded[1]).isEqual(to: oldRecords[1]), "升级保留 ID、路径和其他项目顺序")
        let cached = try Data(contentsOf: iconStore.path)
        _ = try iconStore.list()
        try check(try Data(contentsOf: iconStore.path) == cached, "高清缓存不重复改写")
        try check(try iconStore.snapshot()[0]["iconPixels"] == nil, "缓存元数据不上传")
        let httpScreens = LocalScreens()
        let keyStore = LocalKeys(path: root.appendingPathComponent("keys.json"))
        let backend = try NativeBackend(token: "test-only", console: console, keys: keyStore, screens: httpScreens)
        let visibleTask = UUID().uuidString.lowercased(), attentionTask = UUID().uuidString.lowercased()
        backend.conversations = ["conversations": [["threadId": visibleTask]], "attention": ["threadId": attentionTask]]
        for layout in ["full", "standard", "priority"] {
            for enabled in [true, false] {
                backend.applyMusicSettings(["musicEnabled": enabled, "musicLayout": layout, "suppressFullMusicAttention": true])
                try check(backend.status()["suppressFullMusicAttention"] as? Bool == (enabled && layout == "full"), "快照仅在启用全屏音乐时允许隐藏弹窗")
            }
        }
        try check(backend.canOpenConversation(visibleTask), "列表中的任务可打开")
        try check(backend.canOpenConversation(attentionTask), "可见八项之外的当前提醒也可打开")
        try check(!backend.canOpenConversation(UUID().uuidString.lowercased()), "不允许打开列表和提醒之外的任务")
        backend.conversations = ["conversationsAvailable": false, "conversations": [JSONObject]()]
        let server = try LocalHTTPServer(port: 0, handler: backend.handle); server.start(); defer { server.stop() }
        let deadline = Date().addingTimeInterval(5)
        while !server.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        guard let port = server.listener.port else { throw ControlError("测试监听失败") }
        let url = URL(string: "http://127.0.0.1:\(port.rawValue)/api/status")!
        try rejects("真实 HTTP 拒绝未认证") { _ = try HTTPFetch.request(url) }
        let localCode = backend.localPairing.current()
        let pairURL = url.deletingLastPathComponent().appendingPathComponent("pairing/complete")
        let pairResult = try HTTPFetch.request(pairURL, body: ["code": localCode]) as! JSONObject
        let webToken = pairResult["token"] as! String
        do {
            let musicURL = url.deletingLastPathComponent().appendingPathComponent("music")
            var options: JSONObject = ["musicEnabled": true, "musicModernStyleEnabled": true, "musicModernBackgroundEnabled": true,
                                       "musicPriorityAppleStyleEnabled": true, "musicAppleStyleEnabled": true]
            for (layout, expected) in [("standard", true), ("priority", false), ("full", nil)] as [(String, Bool?)] {
                options["musicLayout"] = layout
                backend.applyMusicSettings(options)
                let song = try HTTPFetch.request(musicURL, token: webToken, header: "X-Pairing-Token") as! JSONObject
                try check(song["backgroundEnabled"] as? Bool == expected, "局域网只同步当前布局的背景色开关")
            }
            for (layout, style) in [("standard", "musicModernStyleEnabled"), ("priority", "musicPriorityAppleStyleEnabled")] {
                options["musicLayout"] = layout
                options["musicPriorityBackgroundEnabled"] = true
                options[style] = false
                backend.applyMusicSettings(options)
                try check(backend.music.snapshot()["backgroundEnabled"] == nil, "关闭样式后不发送已记住的背景偏好")
            }
        }
        // 与公网共用同一任务快照。旧配置默认允许弹窗，单独开启后无需等待音乐快照。
        for flag in [false, true, false] {
            var options: JSONObject = ["musicEnabled": true, "musicLayout": "full"]
            if flag { options["suppressFullMusicAttention"] = true }
            backend.applyMusicSettings(options)
            let status = try HTTPFetch.request(url, token: webToken, header: "X-Pairing-Token") as? JSONObject
            try check(status?["suppressFullMusicAttention"] as? Bool == flag, "只读局域网任务接口同步全屏音乐提醒偏好")
        }
        let permissionsURL = url.deletingLastPathComponent().appendingPathComponent("permissions")
        try check((try HTTPFetch.request(permissionsURL, token: webToken, header: "X-Pairing-Token") as? JSONObject)?["controlAllowed"] as? Bool == false, "真实HTTP默认只读")
        try check(backend.handle(HTTPMessage(method: "POST", path: "/api/console/run", headers: ["x-pairing-token": webToken], body: try jsonData(["id": actionID]))).0 == 403, "只读网页不能执行已配置命令")
        let httpScreenID = try httpScreens.list()[0]["id"] as! String
        try httpScreens.setControl(id: httpScreenID, allowed: true)
        try check((try HTTPFetch.request(permissionsURL, token: webToken, header: "X-Pairing-Token") as? JSONObject)?["controlAllowed"] as? Bool == true, "本机授权后HTTP回读可控制")
        for path in ["/api/subscriptions", "/api/subscriptions/update"] {
            try check(backend.handle(HTTPMessage(method: path.hasSuffix("update") ? "POST" : "GET", path: path, headers: ["x-pairing-token": webToken], body: Data("{}".utf8))).0 == 404, "旧订阅入口已移除")
        }
        try check((try HTTPFetch.request(url, token: webToken, header: "X-Pairing-Token") as? JSONObject)?["schema"] as? Int == 1, "HTTP 网页配对读取本地看板")
        try rejects("网页会话不能管理 Key") {
            _ = try HTTPFetch.request(url.deletingLastPathComponent().appendingPathComponent("relay/keys"), token: webToken, body: ["action": "delete"], header: "X-Pairing-Token")
        }
        try check(backend.handle(HTTPMessage(method: "POST", path: "/api/relay/keys?x=1", headers: ["x-pairing-token": webToken], body: Data("{}".utf8))).0 == 403, "查询参数不能绕过管理权限")
        try check(backend.handle(HTTPMessage(method: "GET", path: "/api/console", headers: [:], body: Data())).0 == 401, "控制台拒绝未配对访问")
        let consoleURL = url.deletingLastPathComponent().appendingPathComponent("console")
        let remoteItems = try HTTPFetch.request(consoleURL, token: webToken, header: "X-Pairing-Token") as! [JSONObject]
        try check(remoteItems.count == 1 && remoteItems[0]["target"] == nil, "本地 HTTP 仅返回快捷项目展示信息")
        do {
            let consoleOff: JSONObject = ["consoleEnabled": false]
            let bothOff: JSONObject = ["consoleEnabled": false, "relayKeysEnabled": false]
            let tokenHeader = ["x-pairing-token": webToken]
            var upload = ConsoleSnapshotUpload()
            var published = JSONObject(), ack = JSONObject()
            try backend.exchange(&upload, publish: { body in
                if let reply = (body["acks"] as? [JSONObject])?.first { ack = reply; return [:] }
                published = body
                backend.applyDashboardFeatures(consoleOff)
                backend.applyDashboardFeatures([:])
                return ["commands": [["kind": "console", "requestId": "old", "id": actionID]]]
            }, allowed: { _ in true })
            try check((published["console"] as? [JSONObject])?.count == 1 && ack["ok"] as? Bool == false, "拒绝停用前长轮询收到的旧命令")
            backend.applyDashboardFeatures(consoleOff)
            let status = try HTTPFetch.request(url, token: webToken, header: "X-Pairing-Token") as! JSONObject
            try check(status["consoleEnabled"] as? Bool == false && status["relayKeysEnabled"] as? Bool == true, "局域网任务接口提供独立的功能开关")
            let hidden = try HTTPFetch.request(consoleURL, token: webToken, header: "X-Pairing-Token") as! [JSONObject]
            try check(hidden.isEmpty && (try console.list()).count == 1, "关闭后网页不读快捷项目，本机仍保留配置")
            let denied = backend.handle(HTTPMessage(method: "POST", path: "/api/console/run", headers: tokenHeader, body: try jsonData(["id": actionID])))
            try check(denied.0 == 403 && (try jsonObject(denied.2))["error"] as? String == "feature_disabled", "关闭后已授权网页也不能执行")
            backend.applyDashboardFeatures(bothOff)
            try backend.exchange(&upload, publish: { body in
                if let reply = (body["acks"] as? [JSONObject])?.first { ack = reply; return [:] }
                published = body
                return ["commands": [["kind": "usage", "requestId": "disabled", "id": "disabled"]]]
            })
            let cloud = published["status"] as? JSONObject
            try check(cloud?["consoleEnabled"] as? Bool == false && cloud?["relayKeysEnabled"] as? Bool == false &&
                      cloud?["quotaAvailable"] != nil && cloud?["conversations"] != nil, "公网关闭两页不移除任务和订阅额度")
            try check((published["console"] as? [JSONObject])?.isEmpty == true && (published["keys"] as? [JSONObject])?.isEmpty == true, "公网关闭时立即发送空列表")
            try check(ack["requestId"] as? String == "disabled" && ack["ok"] as? Bool == false && ack["usage"] == nil, "拒绝关闭后的公网额度查询")
            backend.applyDashboardFeatures(["relayKeysEnabled": false])
            try backend.exchange(&upload, publish: { published = $0; return [:] })
            try check((published["console"] as? [JSONObject])?.count == 1, "重新打开控制台后立即补发项目")
            backend.applyDashboardFeatures([:])
        }
        try check(backend.handle(HTTPMessage(method: "POST", path: "/api/console/save", headers: ["x-pairing-token": webToken], body: Data("{}".utf8))).0 == 404, "网页不能创建快捷项目")
        try console.delete(actionID)
        try rejects("删除立即阻止后续执行") { _ = try HTTPFetch.request(consoleURL.appendingPathComponent("run"), token: webToken, body: ["id": actionID], header: "X-Pairing-Token") }
        try check(try console.list().isEmpty, "删除不影响脚本文件")
        try check(FileManager.default.fileExists(atPath: script.path), "删除快捷入口保留源文件")
        let snapshot = try HTTPFetch.request(url, token: "test-only") as! JSONObject
        try check(snapshot["schema"] as? Int == 1, "真实 HTTP 鉴权与 JSON 回读")
        try rejects("真实 HTTP 拒绝非法对话 ID") { _ = try HTTPFetch.request(url.deletingLastPathComponent().appendingPathComponent("open"), token: "test-only", body: ["threadId": "file:///tmp"]) }
        try check(backend.handle(HTTPMessage(method: "GET", path: "/.display-token", headers: [:], body: Data())).0 == 404, "私有文件不可访问")
        try check(backend.music.control(["action": "shell", "trackId": "bad"])["ok"] as? Bool == false, "未知媒体命令不可执行")
        server.stop()
        let fixed = try LocalHTTPServer(port: port.rawValue, host: "0.0.0.0", handler: backend.handle); fixed.start(); defer { fixed.stop() }
        let fixedDeadline = Date().addingTimeInterval(5)
        while !fixed.isRunning && Date() < fixedDeadline { Thread.sleep(forTimeInterval: 0.01) }
        try check(fixed.isRunning && fixed.listener.port == port, "固定监听端口不能被改成随机端口")
        try check((try HTTPFetch.request(url, token: "test-only") as? JSONObject)?["schema"] as? Int == 1, "固定端口重新绑定回归")
        let publicServer = try LocalHTTPServer(port: 0) { request in
            let valid = request.path == "/api/mode" && request.headers["x-device-token"] == nil && request.headers["x-display-token"] == nil
            return (valid ? 200 : 400, "application/json", Data("{\"mode\":\"pairing\"}".utf8))
        }
        publicServer.start(); defer { publicServer.stop() }
        let publicDeadline = Date().addingTimeInterval(5)
        while !publicServer.isRunning && Date() < publicDeadline { Thread.sleep(forTimeInterval: 0.01) }
        guard let publicPort = publicServer.listener.port else { throw ControlError("公网配置测试监听失败") }
        try check(try validatePublicAddress("http://127.0.0.1:\(publicPort.rawValue)/") == "http://127.0.0.1:\(publicPort.rawValue)", "保存前实际探测配对能力且不携带凭据")
        let legacyServer = try LocalHTTPServer(port: 0) { _ in (200, "application/json", Data("{\"mode\":\"legacy\"}".utf8)) }
        legacyServer.start(); defer { legacyServer.stop() }
        let legacyDeadline = Date().addingTimeInterval(5)
        while !legacyServer.isRunning && Date() < legacyDeadline { Thread.sleep(forTimeInterval: 0.01) }
        guard let legacyPort = legacyServer.listener.port else { throw ControlError("旧模式测试监听失败") }
        try rejects("拒绝普通网站或旧版接口") { _ = try validatePublicAddress("http://127.0.0.1:\(legacyPort.rawValue)") }
        try check((try managedKeys(localStore: keyStore) as? [JSONObject])?.isEmpty == true, "无需启动看板即可读取空 Key 列表")
        try check(try keyStore.station() == nil, "新安装先添加站点")
        try rejects("没有站点时禁止添加 Key") { _ = try keyStore.change(["action": "save", "name": "测试", "key": "test-only-not-a-real-key"]) }
        for address in ["http://example.com", "https://user:pass@example.com", "https://example.com?key=x", "https://example.com/v1/usage"] {
            try rejects("拒绝不安全或歧义站点地址") { _ = try LocalKeys.stationURL(address) }
        }
        _ = try keyStore.saveStation(["type": "sub2api", "name": "测试站", "url": "https://example.com/v1/"])
        try check(try keyStore.usageURL().absoluteString == "https://example.com/v1/usage", "额度接口使用配置地址且不重复 v1")
        try rejects("暂不支持其他中转站类型") { _ = try keyStore.saveStation(["type": "other", "name": "测试", "url": "https://example.com"]) }
        defer { for item in (try? keyStore.records()) ?? [] { if let id = item["id"] as? String { try? Secrets.delete("company-" + id) } } }
        _ = try managedKeys(["action": "save", "name": "隔离测试", "key": "test-only-not-a-real-key"], localStore: keyStore)
        let first = try keyStore.list()[0], keyID = first["id"] as! String
        try check(first["maskedKey"] as? String == "te****-key" && !(try String(contentsOf: keyStore.path)).contains("test-only-not-a-real-key"), "本地 Key 只存钥匙串且回读遮罩")
        _ = try managedKeys(["action": "save", "id": keyID, "name": "改名", "key": ""], localStore: keyStore)
        try check(try Secrets.get("company-" + keyID) == "test-only-not-a-real-key", "空 Key 编辑保留原值")
        try rejects("已有 Key 时更换站点地址必须确认") { _ = try keyStore.saveStation(["type": "sub2api", "name": "新站", "url": "https://other.example.com"]) }
        _ = try keyStore.saveStation(["type": "sub2api", "name": "新站", "url": "https://other.example.com", "confirmAddressChange": true])
        try check(try keyStore.usageURL().host == "other.example.com", "确认后使用新站点地址")
        let usageServer = try LocalHTTPServer(port: 0) { request in
            let valid = request.path == "/v1/usage" && request.headers["authorization"] == "Bearer test-only-not-a-real-key"
            return (valid ? 200 : 400, "application/json", Data("{\"isValid\":true,\"remaining\":42,\"unit\":\"USD\"}".utf8))
        }
        usageServer.start(); defer { usageServer.stop() }
        let usageDeadline = Date().addingTimeInterval(5)
        while !usageServer.isRunning && Date() < usageDeadline { Thread.sleep(forTimeInterval: 0.01) }
        guard let usagePort = usageServer.listener.port else { throw ControlError("额度测试监听失败") }
        _ = try keyStore.saveStation(["type": "sub2api", "name": "本机测试", "url": "http://127.0.0.1:\(usagePort.rawValue)", "confirmAddressChange": true])
        try check(try number(keyStore.usage(keyID, force: true)["remaining"]) == 42, "实际额度请求使用所填地址、正确路径与鉴权")
        do {
            let request: JSONObject = ["action": "key-usage", "id": keyID]
            try rejects("中转站关闭时禁止从控制台查询额度") { _ = try keyStore.remainingBalance(request) { false } }
            try rejects("控制台额度查询不可提供地址或凭据") {
                _ = try keyStore.remainingBalance(["action": "key-usage", "id": keyID, "url": "https://example.com", "key": "ignored"]) { true }
            }
            try rejects("控制台额度查询要求已配置的 Key") {
                _ = try keyStore.remainingBalance(["action": "key-usage", "id": UUID().uuidString.lowercased()]) { true }
            }
            let balance = try keyStore.remainingBalance(request) { true }
            try check(Set(balance.keys) == ["remaining", "unit"] && number(balance["remaining"]) == 42 &&
                      balance["unit"] as? String == "USD", "控制台只收到余额和币种，不包含密钥和其他站点信息")
            let noAmount = try LocalHTTPServer(port: 0) { _ in
                (200, "application/json", Data("{\"isValid\":true,\"remaining\":null,\"unit\":\"CNY\"}".utf8))
            }
            noAmount.start(); defer { noAmount.stop() }
            let deadline = Date().addingTimeInterval(5)
            while !noAmount.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            guard let port = noAmount.listener.port else { throw ControlError("无余额测试监听失败") }
            _ = try keyStore.saveStation(["type": "sub2api", "name": "无余额", "url": "http://127.0.0.1:\(port.rawValue)", "confirmAddressChange": true])
            let unknown = try keyStore.remainingBalance(request) { true }
            try check(unknown["remaining"] is NSNull && unknown["unit"] as? String == "CNY", "未提供余额时保留未知状态")
            _ = try keyStore.saveStation(["type": "sub2api", "name": "本机测试", "url": "http://127.0.0.1:\(usagePort.rawValue)", "confirmAddressChange": true])
        }
        do {
            let off: JSONObject = ["relayKeysEnabled": false]
            let headers = ["x-pairing-token": webToken]
            let query = HTTPMessage(method: "GET", path: "/api/relay/usage?id=\(keyID)&refresh=1", headers: headers, body: Data())
            backend.applyDashboardFeatures(off)
            let list = backend.handle(HTTPMessage(method: "GET", path: "/api/relay/keys", headers: headers, body: Data()))
            try check(list.0 == 200 && list.2 == Data("[]".utf8) && keyStore.cache.isEmpty, "关闭中转站清空网页列表和临时额度缓存")
            try check(try keyStore.list().count == 1 && keyStore.station() != nil, "关闭中转站保留本地管理与站点")
            let result = backend.handle(query)
            try check(result.0 == 403 && (try jsonObject(result.2))["error"] as? String == "feature_disabled", "停用时局域网禁止强制查询")
            backend.applyDashboardFeatures([:])
            let delayed = try LocalHTTPServer(port: 0) { _ in
                backend.applyDashboardFeatures(off)
                backend.applyDashboardFeatures([:])
                return (200, "application/json", Data("{\"isValid\":true,\"remaining\":99}".utf8))
            }
            delayed.start(); defer { delayed.stop() }
            let deadline = Date().addingTimeInterval(5)
            while !delayed.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            guard let delayedPort = delayed.listener.port else { throw ControlError("迟到额度测试监听失败") }
            _ = try keyStore.saveStation(["type": "sub2api", "name": "延迟", "url": "http://127.0.0.1:\(delayedPort.rawValue)", "confirmAddressChange": true])
            let stale = backend.handle(query)
            try check(stale.0 == 403 && (try jsonObject(stale.2))["error"] as? String == "feature_disabled" && keyStore.cache.isEmpty, "关闭再开启后丢弃迟到的额度且不写缓存")
            var upload = ConsoleSnapshotUpload()
            func usageAck() throws -> JSONObject {
                var result = JSONObject()
                let done = DispatchSemaphore(value: 0)
                try backend.exchange(&upload, publish: { body in
                    if let ack = (body["acks"] as? [JSONObject])?.first {
                        result = ack
                        done.signal()
                        return [:]
                    }
                    return ["commands": [["kind": "usage", "requestId": "test", "id": keyID]]]
                })
                guard done.wait(timeout: .now() + 5) == .success else { throw ControlError("公网额度回执超时") }
                return result
            }
            let lateAck = try usageAck()
            try check(lateAck["ok"] as? Bool == false && lateAck["usage"] == nil, "关闭再开启后公网回执不携带迟到的额度")
            _ = try keyStore.saveStation(["type": "sub2api", "name": "本机测试", "url": "http://127.0.0.1:\(usagePort.rawValue)", "confirmAddressChange": true])
            try check(try number(jsonObject(backend.handle(query).2)["remaining"]) == 42, "重新开启后可正常查询新额度")
            let freshAck = try usageAck()
            try check(freshAck["ok"] as? Bool == true && number((freshAck["usage"] as? JSONObject)?["remaining"]) == 42, "重新开启后公网可正常查询新额度")
        }
        let otherStore = LocalKeys(path: keyStore.path)
        _ = try otherStore.saveStation(["type": "sub2api", "name": "另一地址", "url": "http://127.0.0.1:\(port.rawValue)", "confirmAddressChange": true])
        try check(try keyStore.usage(keyID, force: false)["error"] != nil, "其他进程改地址后不能复用旧额度缓存")
        try FileManager.default.removeItem(at: keyStore.stationPath)
        try rejects("缺少站点配置不能猜测Key归属") { _ = try keyStore.usageURL() }
        _ = try managedKeys(["action": "delete", "id": keyID], localStore: keyStore)
        try check(try keyStore.list().isEmpty && Secrets.get("company-" + keyID) == nil, "删除配置和钥匙串条目")
        print("原生 \(checks) 项断言通过：任务生命周期、未读、歌词、HTTP 边界与鉴权")
    }
}

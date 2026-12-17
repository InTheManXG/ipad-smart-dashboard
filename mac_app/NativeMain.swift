import Foundation
import Darwin

func migrate(_ root: URL) throws -> JSONObject {
    guard !FileManager.default.fileExists(atPath: NativePaths.config.path) else { throw ControlError("已存在原生配置，拒绝覆盖；原文件均保留") }
    let token = trimmed(try String(contentsOf: root.appendingPathComponent(".display-token"), encoding: .utf8))
    try Secrets.set(NativePaths.identityAccount("display-token"), token)
    var config = try configuration()
    let previous = root.appendingPathComponent(".mac-app.json")
    if FileManager.default.fileExists(atPath: previous.path) {
        let old = try readJSON(previous)
        if let url = old["url"] as? String { _ = try endpoint(url); config["url"] = url }
        if let token = old["token"] as? String, !token.isEmpty { try Secrets.set("management-token", token) }
    }
    let keys = root.appendingPathComponent(".relay-data/keys.json")
    if FileManager.default.fileExists(atPath: keys.path) {
        guard let records = try JSONSerialization.jsonObject(with: Data(contentsOf: keys)) as? [JSONObject] else { throw ControlError("原 Key 配置不可读") }
        var metadata = [JSONObject]()
        for item in records {
            guard let id = item["id"] as? String, let name = item["name"] as? String, let key = item["key"] as? String else { throw ControlError("原 Key 配置不完整") }
            try Secrets.set("company-" + id, key); metadata.append(["id": id, "name": name])
        }
        try writeJSON(metadata, NativePaths.data.appendingPathComponent("keys.json"))
    }
    let music = NativePaths.agents.appendingPathComponent("com.iamxg.ipad-music.plist")
    if let data = try? Data(contentsOf: music), let old = try PropertyListSerialization.propertyList(from: data, format: nil) as? JSONObject {
        config["musicLogin"] = old["RunAtLoad"] as? Bool ?? true
    }
    // 只读导入，不停止或删除旧服务；切换在新包验证后单独执行。
    try writeJSON(config, NativePaths.config)
    return ["ok": true, "message": "已迁移配置和钥匙串，原文件均保留"]
}

func nativeDispatch(_ value: JSONObject) throws -> JSONObject {
    var config = try configuration()
    let action = value["action"] as? String ?? ""
    if action == "service-start" { try installService(start: true); return ["ok": true] }
    if action == "service-stop" {
        try stopService()
        return ["ok": true]
    }
    if action == "status" {
        let skip = configuredMusicSkip(config)
        let features = configuredDashboardFeatures(config)
        var status: JSONObject = ["musicEnabled": config["musicEnabled"] as? Bool ?? true, "musicLayout": configuredMusicLayout(config), "publicURL": publicAddress(config), "dashboard": "已停止", "music": "已停止", "musicLogin": config["musicLogin"] as? Bool ?? true,
                                  "consoleEnabled": features.console, "relayKeysEnabled": features.relayKeys,
                                  "musicModernStyleEnabled": configuredModernMusicStyle(config),
                                  "musicModernBackgroundEnabled": configuredMusicBackground(config, for: "standard"),
                                  "musicAppleStyleEnabled": configuredAppleMusicStyle(config, for: "full"),
                                  "musicPriorityAppleStyleEnabled": configuredAppleMusicStyle(config, for: "priority"),
                                  "musicPriorityBackgroundEnabled": configuredMusicBackground(config, for: "priority"),
                                  "musicSkipEnabled": skip.enabled, "musicSkipSeconds": skip.seconds,
                                  "suppressFullMusicAttention": configuredSuppressFullMusicAttention(config),
                                  "musicTranslationEnabled": config["musicTranslationEnabled"] as? Bool ?? false, "musicPhoneticEnabled": config["musicPhoneticEnabled"] as? Bool ?? false,
                                  "appLogin": FileManager.default.fileExists(atPath: NativePaths.agents.appendingPathComponent("com.iamxg.ipad-control.plist").path)]
        status["dashboardEnabled"] = config["dashboardEnabled"] as? Bool ?? true
        if let runtime = try? readJSON(NativePaths.data.appendingPathComponent("runtime.json")), Date().timeIntervalSince1970 - (number(runtime["updatedAt"]) ?? 0) < 8, serviceLoaded() {
            status["dashboard"] = runtime["dashboard"]; status["music"] = runtime["music"]
            if config["dashboardEnabled"] as? Bool == false { status["dashboard"] = "已停止" }
            status["localPairingCode"] = runtime["localPairingCode"] ?? ""
            status["localPairingExpiresAt"] = runtime["localPairingExpiresAt"] ?? 0
            if (runtime["publicURL"] as? String ?? "") == publicAddress(config) {
                status["paired"] = runtime["paired"] as? Bool ?? false
            }
        }
        status["lanAddresses"] = lanAddresses()
        return status
    }
    if action == "pairing-code" { return try pairingNewCode() }
    if action == "screens" {
        var result: JSONObject = ["localScreens": try LocalScreens(path: NativePaths.data.appendingPathComponent("local-screens.json")).list(), "publicScreens": [JSONObject]()]
        if value["scope"] as? String == "local" { return result }
        if !publicAddress(config).isEmpty {
            do {
                let origin = publicAddress(config)
                result["publicScreens"] = (try pairingManage("api/pairing/screens")["screens"] as? [JSONObject] ?? []).map { item in
                    var screen = item
                    screen["controlAllowed"] = CloudPermissions().allows(origin: origin, id: screen["id"] as? String ?? "")
                    return screen
                }
            }
            catch { result["publicError"] = "公网网页列表读取失败，请确认服务已更新且连接正常。" }
        }
        return result
    }
    if action == "screen-permission" {
        guard let id = value["id"] as? String, UUID(uuidString: id) != nil,
              let scope = value["scope"] as? String, let allowed = value["controlAllowed"] as? Bool else { throw ControlError("网页权限参数不正确") }
        if scope == "local" {
            try LocalScreens(path: NativePaths.data.appendingPathComponent("local-screens.json")).setControl(id: id, allowed: allowed)
        } else if scope == "public" {
            // 先收回本机授权再撤销服务端，网络失败也不能继续执行。
            let store = CloudPermissions(), origin = publicAddress(config)
            try store.set(origin: origin, id: id, allowed: false)
            _ = try pairingManage("api/pairing/permission", body: ["id": id, "controlAllowed": allowed])
            if allowed { try store.set(origin: origin, id: id, allowed: true) }
        } else { throw ControlError("未知配对类型") }
        return ["ok": true]
    }
    if action == "screen-kick" {
        guard let id = value["id"] as? String, UUID(uuidString: id) != nil, let scope = value["scope"] as? String else { throw ControlError("网页标识不正确") }
        if scope == "local" { try LocalScreens(path: NativePaths.data.appendingPathComponent("local-screens.json")).revoke(id: id) }
        else if scope == "public" {
            try CloudPermissions().set(origin: publicAddress(config), id: id, allowed: false)
            _ = try pairingManage("api/pairing/kick", body: ["id": id])
        }
        else { throw ControlError("未知配对类型") }
        return ["ok": true]
    }
    if action == "screen-remark" {
        guard let id = value["id"] as? String, let note = value["remark"] as? String, let scope = value["scope"] as? String,
              UUID(uuidString: id) != nil, trimmed(note).count <= 80 else { throw ControlError("网页标识或备注不正确") }
        if scope == "local" { try LocalScreens(path: NativePaths.data.appendingPathComponent("local-screens.json")).remark(id: id, note: note) }
        else if scope == "public" { _ = try pairingManage("api/pairing/screen", body: ["id": id, "remark": trimmed(note)]) }
        else { throw ControlError("未知配对类型") }
        return ["ok": true]
    }
    if action == "public-save" {
        guard let address = value["url"] as? String else { throw ControlError("公网地址不正确") }
        let validated = try validatePublicAddress(address)
        let previous = config, loaded = serviceLoaded()
        config["publicURL"] = validated
        if validated == publicAddress(previous).trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            try writeJSON(config, NativePaths.config)
            return ["ok": true]
        }
        // 先停旧服务再切换地址，避免在途指令的回执和旧配对状态跨服务器串用。
        if loaded { try stopService() }
        do {
            try writeJSON(config, NativePaths.config)
            if loaded { try installService(start: true) }
        } catch {
            try writeJSON(previous, NativePaths.config)
            if loaded { try? installService(start: true) }
            throw error
        }
        return ["ok": true]
    }
    if action == "console-list" { return ["items": try ConsoleActions().list()] }
    if action == "console-move" {
        guard let id = value["id"] as? String, let target = value["targetID"] as? String else { throw ControlError("排序参数不正确") }
        try ConsoleActions().move(id, to: target); return ["ok": true]
    }
    if action == "console-save" { return try ConsoleActions().save(value) }
    if action == "console-delete" {
        guard let id = value["id"] as? String else { throw ControlError("项目标识不正确") }
        try ConsoleActions().delete(id); return ["ok": true]
    }
    if action == "keys" { return ["keys": try managedKeys(), "station": try LocalKeys().station() as Any? ?? NSNull()] }
    if action == "key-usage" {
        return try LocalKeys().remainingBalance(value) {
            guard let current = try? configuration() else { return false }
            return configuredDashboardFeatures(current).relayKeys
        }
    }
    if action == "station-save" { return try LocalKeys().saveStation(value) }
    if action == "verify" {
        let token = try displayToken(), base = URL(string: "http://127.0.0.1:18088")!
        guard let snapshot = try HTTPFetch.request(base.appendingPathComponent("api/status"), token: token) as? JSONObject,
              snapshot["conversationsAvailable"] as? Bool == true else { throw ControlError("原生任务采集尚不可用") }
        let localKeys = try HTTPFetch.request(base.appendingPathComponent("api/relay/keys"), token: token) as? [JSONObject] ?? []
        let managed = try managedKeys() as? [JSONObject] ?? []
        let music = try HTTPFetch.request(base.appendingPathComponent("api/music"), token: token) as? JSONObject ?? [:]
        let online = try pairingStatus()
        _ = try media(["test"])
        return ["ok": true, "quotaAvailable": snapshot["quotaAvailable"] as? Bool ?? false,
                "taskCount": snapshot["conversationsTotal"] ?? 0, "localKeyCount": localKeys.count, "managedKeyCount": managed.count,
                "musicState": music["state"] ?? "unknown", "onlinePaired": online["paired"] as? Bool ?? false]
    }
    if ["key-save", "key-delete"].contains(action) {
        var body = value; body["action"] = action == "key-save" ? "save" : "delete"
        _ = try managedKeys(body)
    } else if action == "dashboard-features" {
        try updateDashboardFeatures(&config, value)
        try writeJSON(config, NativePaths.config); try installService(start: true)
    } else if ["music-changes", "music-layout", "music-lyrics", "music-skip", "music-start", "music-stop"].contains(action) {
        // 保留单条音乐接口。连续点击只需写入一次配置、等待一次服务心跳。
        let changes = action == "music-changes" ? (value["changes"] as? [JSONObject] ?? []) : [value]
        try applyMusicChanges(&config, changes)
        try writeJSON(config, NativePaths.config); try installService(start: true)
    } else if ["dashboard-start", "dashboard-stop"].contains(action) {
        config["dashboardEnabled"] = action == "dashboard-start"
        try writeJSON(config, NativePaths.config); try installService(start: true)
        // 等待服务下一轮读回设置，避免界面立即刷新时显示旧状态。
        Thread.sleep(forTimeInterval: 1.2)
    } else if action == "music-login" {
        guard let enabled = value["enabled"] as? Bool else { throw ControlError("登录启动设置不正确") }
        let previous = config, loaded = serviceLoaded()
        config["musicLogin"] = enabled; try writeJSON(config, NativePaths.config)
        do {
            try stopService()
            try installService(start: loaded)
        } catch {
            try writeJSON(previous, NativePaths.config); try? installService(start: loaded); throw error
        }
    } else if action == "app-login" {
        guard let enabled = value["enabled"] as? Bool else { throw ControlError("登录启动设置不正确") }
        let path = NativePaths.agents.appendingPathComponent("com.iamxg.ipad-control.plist")
        if enabled {
            try FileManager.default.createDirectory(at: NativePaths.agents, withIntermediateDirectories: true)
            let plist: JSONObject = ["Label": "com.iamxg.ipad-control", "ProgramArguments": [NativePaths.app.appendingPathComponent("Contents/MacOS/iPadControl").path], "RunAtLoad": true, "ProcessType": "Interactive"]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: path, options: .atomic)
        } else if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
    } else { throw ControlError("不支持的操作") }
    return ["ok": true]
}

@main struct NativeMain {
    static func main() {
        umask(0o077)
        do {
            try NativePaths.prepare()
            if CommandLine.arguments.contains("--serve") {
                // 文件锁防止启动两个实例，避免重复接收和执行音乐指令。
                let fd = open(NativePaths.data.appendingPathComponent("service.lock").path, O_CREAT | O_RDWR, 0o600)
                guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ControlError("后台服务已在运行") }
                defer { close(fd) }
                // 后台登录项也必须带起可见的管理入口，不依赖另一个可选登录项。
                let opened = try execute("/usr/bin/open", ["-g", "-a", NativePaths.app.path, "--args", "--background"])
                guard opened.0 == 0 else { throw ControlError("无法打开控制台管理入口") }
                let backend = try NativeBackend()
                // macOS 网络与子进程回调需要主事件循环，采集循环不能占住主线程。
                Thread.detachNewThread {
                    do { try backend.run() }
                    catch { fputs("原生后台运行失败，请检查配置与文件权限\n", stderr); exit(1) }
                }
                dispatchMain()
            } else {
                let result: JSONObject
                if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--migrate" {
                    result = try migrate(URL(fileURLWithPath: CommandLine.arguments[2]))
                } else {
                    let data = FileHandle.standardInput.readDataToEndOfFile()
                    guard data.count <= 8192 else { throw ControlError("请求过大") }
                    result = try nativeDispatch(jsonObject(data))
                }
                FileHandle.standardOutput.write(try jsonData(result)); FileHandle.standardOutput.write(Data([10]))
            }
        } catch {
            let message = (error as? ControlError)?.message ?? "本地操作失败，请检查文件权限和配置"
            if let data = try? jsonData(["error": message]) { FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data([10])) }
            exit(1)
        }
    }
}

import Foundation
import Network
import Darwin

final class LocalKeys {
    let lock = NSLock()
    var cache: [String: (String, JSONObject)] = [:]
    let path: URL
    init(path: URL = NativePaths.data.appendingPathComponent("keys.json")) { self.path = path }
    var stationPath: URL { path.deletingLastPathComponent().appendingPathComponent("station.json") }
    static func stationURL(_ address: String) throws -> URL {
        var normalized = trimmed(address)
        while normalized.hasSuffix("/") { normalized.removeLast() }
        if normalized.hasSuffix("/v1") { normalized = String(normalized.dropLast(3)) }
        return try endpoint(normalized)
    }
    func station() throws -> JSONObject? {
        if FileManager.default.fileExists(atPath: stationPath.path) {
            let value = try readJSON(stationPath)
            guard value["type"] as? String == "sub2api", let address = value["url"] as? String else { throw ControlError("中转站配置不可读") }
            _ = try Self.stationURL(address)
            return value
        }
        return nil
    }
    func saveStation(_ value: JSONObject) throws -> JSONObject {
        lock.lock(); defer { lock.unlock() }
        let fd = open(path.appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw ControlError("无法锁定中转站配置") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw ControlError("无法锁定中转站配置") }
        defer { _ = flock(fd, LOCK_UN) }
        guard value["type"] as? String == "sub2api", let name = value["name"] as? String,
              !trimmed(name).isEmpty, trimmed(name).count <= 60, let address = value["url"] as? String else { throw ControlError("中转站名称、类型或地址不正确") }
        let url = try Self.stationURL(address).absoluteString
        if let old = try station(), old["url"] as? String != url, try !records().isEmpty {
            guard value["confirmAddressChange"] as? Bool == true else { throw ControlError("修改地址会将已有 Key 用于新站点，请先确认") }
        }
        try writeJSON(["type": "sub2api", "name": trimmed(name), "url": url], stationPath)
        cache.removeAll()
        return ["ok": true]
    }
    func usageURL() throws -> URL {
        guard let station = try station(), let address = station["url"] as? String else { throw ControlError("请先添加中转站") }
        return try Self.stationURL(address).appendingPathComponent("v1/usage")
    }
    func records() throws -> [JSONObject] {
        if !FileManager.default.fileExists(atPath: path.path) { return [] }
        guard let result = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [JSONObject] else { throw ControlError("Key 配置不可读，拒绝覆盖") }
        return result
    }
    func list() throws -> [JSONObject] {
        lock.lock(); defer { lock.unlock() }
        return try records().map { item in
            guard let id = item["id"] as? String, let name = item["name"] as? String, let key = try Secrets.get("company-" + id) else { throw ControlError("Key 配置不完整") }
            return ["id": id, "name": name, "maskedKey": key.count > 6 ? String(key.prefix(2)) + "****" + String(key.suffix(4)) : "****"]
        }
    }
    func change(_ value: JSONObject) throws -> JSONObject {
        lock.lock(); defer { lock.unlock() }
        // 控制台请求与 HTTP 服务分属不同进程，文件锁避免并发写入覆盖其他 Key。
        let fd = open(path.appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw ControlError("无法锁定 Key 配置") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw ControlError("无法锁定 Key 配置") }
        defer { _ = flock(fd, LOCK_UN) }
        var items = try records()
        let supplied = value["id"] as? String
        if value["id"] != nil && supplied == nil { throw ControlError("Key 标识不正确") }
        if let supplied, UUID(uuidString: supplied)?.uuidString.lowercased() != supplied { throw ControlError("Key 标识不正确") }
        let index = items.firstIndex { $0["id"] as? String == supplied }
        if let supplied, !supplied.isEmpty, index == nil { throw ControlError("Key 不存在") }
        if value["action"] as? String == "delete" {
            guard let index, let supplied else { throw ControlError("Key 不存在") }
            items.remove(at: index); try writeJSON(items, path)
            try Secrets.delete("company-" + supplied); cache.removeValue(forKey: supplied)
        } else if value["action"] as? String == "save" {
            guard try station() != nil else { throw ControlError("请先添加中转站，再配置 Key") }
            guard let rawName = value["name"] as? String, !trimmed(rawName).isEmpty, trimmed(rawName).count <= 60,
                  let key = value["key"] as? String, key.isEmpty || secretValid(key), index != nil || (!key.isEmpty && items.count < 50) else { throw ControlError("备注或 Key 不正确") }
            let id = supplied ?? UUID().uuidString.lowercased(), old = try Secrets.get("company-" + id)
            if !key.isEmpty { try Secrets.set("company-" + id, key) }
            let item: JSONObject = ["id": id, "name": trimmed(rawName)]
            if let index { items[index] = item } else { items.append(item) }
            do { try writeJSON(items, path) }
            catch { if let old { try? Secrets.set("company-" + id, old) } else { try? Secrets.delete("company-" + id) }; throw error }
            cache.removeValue(forKey: id)
        } else { throw ControlError("不支持的 Key 操作") }
        return ["ok": true]
    }
    func clearUsageCache() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll()
    }
    // 控制台只能通过已保存的 ID 查询。站点和凭据由后台读取，回包只携带余额与币种。
    func remainingBalance(_ request: JSONObject, stillEnabled: () -> Bool) throws -> JSONObject {
        guard Set(request.keys) == ["action", "id"], let id = request["id"] as? String,
              UUID(uuidString: id) != nil else { throw ControlError("Key 标识不正确") }
        guard stillEnabled() else { throw ControlError("中转站 Key 已停用") }
        let result = try usage(id, force: true, stillEnabled: stillEnabled)
        guard result["error"] == nil else { throw ControlError("额度查询失败") }
        return ["remaining": result["remaining"] ?? NSNull(), "unit": result["unit"] ?? ""]
    }
    func usage(_ id: String, force: Bool, stillEnabled: () -> Bool = { true }) throws -> JSONObject {
        let url = try usageURL()
        lock.lock()
        guard let items = try? records(), items.contains(where: { $0["id"] as? String == id }), let key = try? Secrets.get("company-" + id) else { lock.unlock(); throw ControlError("Key 不存在") }
        let cacheIdentity = url.absoluteString + "\n" + key
        if !force, let entry = cache[id], entry.0 == cacheIdentity, Date().timeIntervalSince1970 - (number(entry.1["updatedAt"]) ?? 0) < 60 { lock.unlock(); return entry.1 }
        lock.unlock()
        guard stillEnabled() else { throw ControlError("中转站 Key 已停用") }
        var result: JSONObject
        do {
            guard let data = try HTTPFetch.request(url, token: "Bearer " + key, timeout: 12, limit: 1_000_000, header: "Authorization") as? JSONObject,
                  data["isValid"] as? Bool == true else { throw ControlError("Key 无效") }
            let subscription = data["subscription"] as? JSONObject ?? [:]
            func amount(_ value: Any?) -> Any { if let value = number(value), abs(value) < 1e15 { return value }; return NSNull() }
            result = ["remaining": amount(data["remaining"]), "unit": ["USD", "CNY"].contains(data["unit"] as? String ?? "") ? data["unit"]! : "",
                      "dailyLimit": amount(subscription["daily_limit_usd"]), "dailyUsed": amount(subscription["daily_usage_usd"])]
        } catch { result = ["error": "查询失败，请检查 Key 或稍后重试"] }
        result["updatedAt"] = Date().timeIntervalSince1970
        lock.lock(); defer { lock.unlock() }
        // 旧查询在关停后才返回时，不能写回缓存供重新开启的页面使用。
        guard stillEnabled() else { throw ControlError("中转站 Key 已停用") }
        guard try usageURL() == url, (try Secrets.get("company-" + id)) == key, try records().contains(where: { $0["id"] as? String == id }) else { throw ControlError("Key 已变更") }
        cache[id] = (cacheIdentity, result); return result
    }
}

struct HTTPMessage {
    let method: String, path: String, headers: [String: String], body: Data
    static func parse(_ data: Data) throws -> HTTPMessage? {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else {
            if data.count > 16384 { throw ControlError("请求头过大") }; return nil
        }
        guard split.lowerBound <= 16384, let header = String(data: data[..<split.lowerBound], encoding: .utf8) else { throw ControlError("请求头无效") }
        let lines = header.components(separatedBy: "\r\n"), first = lines[0].split(separator: " ")
        guard first.count == 3, ["GET", "POST"].contains(String(first[0])), first[1].hasPrefix("/"), first[2] == "HTTP/1.1" || first[2] == "HTTP/1.0" else { throw ControlError("请求行无效") }
        var headers = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t") else { throw ControlError("请求头无效") }
            let key = String(line[..<colon]).lowercased(), value = trimmed(String(line[line.index(after: colon)...]))
            guard headers[key] == nil else { throw ControlError("不允许重复请求头") }; headers[key] = value
        }
        guard headers["transfer-encoding"] == nil else { throw ControlError("不支持分块请求") }
        let rawLength = headers["content-length"] ?? "0"
        guard !rawLength.isEmpty, rawLength.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int(rawLength), length <= 8192 else { throw ControlError("请求体过大") }
        let received = data.count - split.upperBound
        if received < length { return nil }
        guard received == length else { throw ControlError("不支持流水线请求") }
        return HTTPMessage(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(data[split.upperBound...]))
    }
}

final class LocalHTTPServer {
    let listener: NWListener, queue = DispatchQueue(label: "ipad.native.http")
    let handler: (HTTPMessage) -> (Int, String, Data)
    var peers = [ObjectIdentifier: NWConnection]()
    var running = false
    var failure: String?
    var isRunning: Bool { queue.sync { running } }
    var failed: Bool { queue.sync { failure != nil } }
    var errorDescription: String? { queue.sync { failure } }
    init(port: UInt16, host: String = "127.0.0.1", handler: @escaping (HTTPMessage) -> (Int, String, Data)) throws {
        self.handler = handler
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
        // 本地端点已同时限定地址和端口，不能再通过 on 重复指定，否则系统返回 EINVAL。
        listener = try NWListener(using: parameters)
    }
    func start() {
        listener.stateUpdateHandler = { state in
            self.running = { if case .ready = state { return true }; return false }()
            // 端口刚从旧服务释放时可能先进入 waiting，不能永远等一个不会到来的网络变化。
            switch state {
            case .failed(let error), .waiting(let error): self.failure = "监听失败：\(error)"
            case .ready: self.failure = nil
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            guard self.peers.count < 64 else { connection.cancel(); return }
            let identity = ObjectIdentifier(connection); self.peers[identity] = connection
            connection.stateUpdateHandler = { state in if case .cancelled = state { self.peers.removeValue(forKey: identity) } }
            connection.start(queue: self.queue)
            let timeout = DispatchWorkItem { connection.cancel() }
            self.queue.asyncAfter(deadline: .now() + 20, execute: timeout)
            self.receive(connection, Data(), timeout)
        }
        listener.start(queue: queue)
    }
    func stop() {
        let cancelled = DispatchSemaphore(value: 0)
        queue.sync {
            // 收到取消回调才表示端口真正释放，启停和测试均不能只等待 cancel 返回。
            self.listener.stateUpdateHandler = { state in
                if case .cancelled = state { cancelled.signal() }
            }
            self.listener.newConnectionHandler = nil
            self.listener.cancel()
            for peer in Array(self.peers.values) { peer.cancel() }
            self.running = false
        }
        _ = cancelled.wait(timeout: .now() + 2)
        queue.sync { self.listener.stateUpdateHandler = nil }
    }
    func receive(_ connection: NWConnection, _ previous: Data, _ timeout: DispatchWorkItem) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { bytes, _, done, error in
            var data = previous; if let bytes { data.append(bytes) }
            do {
                if let request = try HTTPMessage.parse(data) {
                    DispatchQueue.global().async {
                        let result = self.handler(request)
                        let headers = "HTTP/1.1 \(result.0) \(result.0 == 200 ? "OK" : "Error")\r\nContent-Type: \(result.1); charset=utf-8\r\nContent-Length: \(result.2.count)\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'self'; img-src 'self' data:; script-src 'self'; style-src 'self'; connect-src 'self'; frame-ancestors 'none'\r\n\r\n"
                        connection.send(content: Data(headers.utf8) + result.2, completion: .contentProcessed { _ in timeout.cancel(); connection.cancel() })
                    }
                } else if error == nil && !done { self.receive(connection, data, timeout) }
                else { timeout.cancel(); connection.cancel() }
            } catch {
                connection.send(content: Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in timeout.cancel(); connection.cancel() })
            }
        }
    }
}

struct ConsoleSnapshotUpload {
    private var previous: Data?
    private var uploadedAt = -Double.infinity

    func needsUpload(_ snapshot: Data, now: TimeInterval) -> Bool {
        // 图标随列表变化上传；五秒保活低于中继的十五秒过期时间。
        previous != snapshot || now - uploadedAt >= 5
    }
    mutating func didUpload(_ snapshot: Data, now: TimeInterval) {
        previous = snapshot; uploadedAt = now
    }
}

// 每次重新开启时换一份标识。旧网页请求、长轮询指令及查询结果不得跨越关闭再开启的边界。
private struct DashboardFeatures: Equatable {
    private(set) var console: UUID? = UUID()
    private(set) var relayKeys: UUID? = UUID()

    mutating func apply(_ config: JSONObject) {
        let enabled = configuredDashboardFeatures(config)
        if enabled.console != (console != nil) { console = enabled.console ? UUID() : nil }
        if enabled.relayKeys != (relayKeys != nil) { relayKeys = enabled.relayKeys ? UUID() : nil }
    }
}

final class NativeBackend {
    let lock = NSLock(), collector = CodexCollector(), music = NativeMusic()
    let keys: LocalKeys
    let console: ConsoleActions
    private let usageQueue = DispatchQueue(label: "ipad.native.cloud-usage")
    private var features = DashboardFeatures()
    var quota: JSONObject = ["plan": "未知", "primary": NSNull(), "secondary": NSNull(), "quotaAvailable": false]
    var conversations: JSONObject = ["conversationsAvailable": false, "conversations": [JSONObject]()]
    private var suppressFullMusicAttention = false
    var server: LocalHTTPServer?
    var cloudPairing: JSONObject = ["paired": false]
    let token: String
    let localPairing: LocalPairing
    init(token: String? = nil, console: ConsoleActions = ConsoleActions(), keys: LocalKeys = LocalKeys(), screens: LocalScreens = LocalScreens(path: NativePaths.data.appendingPathComponent("local-screens.json"))) throws {
        self.console = console
        self.keys = keys
        self.token = try token ?? displayToken()
        self.localPairing = LocalPairing(secret: self.token, screens: screens)
    }
    func applyDashboardFeatures(_ config: JSONObject) {
        let closed = lock.withLock {
            let wasEnabled = features.relayKeys != nil
            features.apply(config)
            return wasEnabled && features.relayKeys == nil
        }
        if closed { keys.clearUsageCache() }
    }
    private var currentFeatures: DashboardFeatures { lock.withLock { features } }

    private func startConsole(_ value: JSONObject, access: UUID?) throws -> JSONObject? {
        // 只串行化接收与停用，已交给后台执行的任务继续运行。
        try lock.withLock {
            guard let access, access == features.console else { return nil }
            return try console.start(value)
        }
    }
    private func queryUsage(_ id: String, force: Bool, access: UUID?) throws -> JSONObject? {
        guard let access, access == currentFeatures.relayKeys else { return nil }
        let result = Result { try keys.usage(id, force: force) { access == self.currentFeatures.relayKeys } }
        guard access == currentFeatures.relayKeys else { return nil }
        return try result.get()
    }
    func applyMusicSettings(_ config: JSONObject) {
        let enabled = config["musicEnabled"] as? Bool ?? true
        let layout = configuredMusicLayout(config)
        music.setEnabled(enabled)
        let skip = configuredMusicSkip(config)
        music.setLayout(layout, appleStyle: configuredAppleMusicStyle(config), modernStyle: configuredModernMusicStyle(config),
                        backgroundEnabled: configuredMusicBackground(config, for: layout),
                        skipSeconds: skip.enabled ? skip.seconds : nil)
        music.setLyricOptions(translation: config["musicTranslationEnabled"] as? Bool ?? false, phonetic: config["musicPhoneticEnabled"] as? Bool ?? false)
        // 只同步当前布局下生效的值，保留用户切回全屏音乐时的偏好。
        lock.lock(); defer { lock.unlock() }
        suppressFullMusicAttention = enabled && layout == "full" && configuredSuppressFullMusicAttention(config)
    }
    func status() -> JSONObject {
        lock.lock(); defer { lock.unlock() }
        var value = quota; value.merge(conversations) { _, new in new }
        value["consoleEnabled"] = features.console != nil
        value["relayKeysEnabled"] = features.relayKeys != nil
        // 弹窗开关跟随任务同一份快照，避免音乐加载较慢时先弹出再关闭。
        value["suppressFullMusicAttention"] = suppressFullMusicAttention
        value["state"] = "unknown"; value["schema"] = 1; value["servedAt"] = Date().timeIntervalSince1970
        return value
    }
    private func publicKeys() -> [JSONObject] {
        (try? keys.list())?.compactMap { item in
            guard let id = item["id"] as? String, let name = item["name"] as? String else { return nil }
            return ["id": id, "name": name, "usage": JSONObject()]
        } ?? []
    }
    func canOpenConversation(_ thread: String) -> Bool {
        let current = status(), items = current["conversations"] as? [JSONObject] ?? []
        // 提醒可能属于可见八项之外的任务，公网和局域网使用同一目标校验。
        return items.contains { $0["threadId"] as? String == thread } || (current["attention"] as? JSONObject)?["threadId"] as? String == thread
    }
    func executeOpen(_ thread: String) throws -> Bool {
        let result = try execute("/usr/bin/open", ["-b", "com.openai.codex", "codex://threads/\(thread)?hostId=local"], timeout: 5)
        return result.0 == 0
    }
    func handle(_ request: HTTPMessage) -> (Int, String, Data) {
        func json(_ value: Any, _ code: Int = 200) -> (Int, String, Data) { (code, "application/json", (try? jsonData(value)) ?? Data("{}".utf8)) }
        let files = ["/": ("index.html", "text/html"), "/app.js": ("app.js", "text/javascript"), "/relay.js": ("relay.js", "text/javascript"), "/music.js": ("music.js", "text/javascript"), "/console.js": ("console.js", "text/javascript"), "/style.css": ("style.css", "text/css"), "/manifest.json": ("manifest.json", "application/manifest+json"), "/icon.svg": ("icon.svg", "image/svg+xml"), "/app-icon.png": ("app-icon.png", "image/png"), "/music-note.svg": ("music-note.svg", "image/svg+xml"), "/qq-music.png": ("qq-music.png", "image/png"), "/apple-music.png": ("apple-music.png", "image/png")]
        if request.method == "GET", let file = files[request.path], let data = try? Data(contentsOf: NativePaths.resources.appendingPathComponent("web/" + file.0)) { return (200, file.1, data) }
        guard request.path.hasPrefix("/api/") else { return json([:], 404) }
        if request.method == "GET", request.path == "/api/mode" { return json(["mode": "pairing"]) }
        if request.method == "POST", request.path == "/api/pairing/complete" {
            guard request.body.count <= 1024, let value = try? jsonObject(request.body),
                  let code = value["code"] as? String, code.count == 8 else { return json([:], 400) }
            let result = localPairing.complete(code, userAgent: request.headers["user-agent"] ?? "")
            return json(result.1, result.0)
        }
        let manager = secureEqual(request.headers["x-display-token"] ?? "", token)
        guard manager || localPairing.authorized(request.headers["x-pairing-token"] ?? "", userAgent: request.headers["user-agent"] ?? "") else { return json([:], 401) }
        let access = currentFeatures
        func disabled() -> (Int, String, Data) { json(["error": "feature_disabled"], 403) }
        func readReply(_ value: Any) -> (Int, String, Data) {
            // 额度查询可能等待外部响应，回包前复核，避免被踢会话收到迟到数据。
            guard manager || localPairing.authorized(request.headers["x-pairing-token"] ?? "") else { return json([:], 401) }
            return json(value)
        }
        func listReply(_ feature: KeyPath<DashboardFeatures, UUID?>, _ load: () throws -> [JSONObject]) throws -> (Int, String, Data) {
            guard let id = access[keyPath: feature] else { return readReply([JSONObject]()) }
            let items = try load()
            return readReply(currentFeatures[keyPath: feature] == id ? items : [])
        }
        let canControl = manager || localPairing.allowsControl(request.headers["x-pairing-token"] ?? "")
        do {
            let parts = URLComponents(string: "http://localhost" + request.path)
            let path = parts?.path ?? ""
            if request.method == "GET" {
                switch path {
                case "/api/status": var data = status(); data["controlAllowed"] = canControl; return readReply(data)
                case "/api/permissions": return readReply(["controlAllowed": canControl])
                case "/api/console": return try listReply(\.console, console.snapshot)
                case "/api/music":
                    var data = music.snapshot(knownArtwork: request.headers["x-music-artwork"])
                    data["controlAllowed"] = canControl
                    return readReply(data)
                case "/api/relay/keys": return try listReply(\.relayKeys, keys.list)
                case "/api/relay/usage":
                    let id = parts?.queryItems?.first { $0.name == "id" }?.value ?? ""
                    let force = parts?.queryItems?.contains { $0.name == "refresh" && $0.value == "1" } == true
                    guard let usage = try queryUsage(id, force: force, access: access.relayKeys) else { return disabled() }
                    return readReply(usage)
                default: return json([:], 404)
                }
            }
            let value = try jsonObject(request.body)
            if ["/api/console/run", "/api/music/control", "/api/open"].contains(path), !canControl { return json(["error": "read_only"], 403) }
            switch path {
            case "/api/console/run":
                guard request.method == "POST" else { return json([:], 405) }
                do {
                    guard let result = try startConsole(value, access: access.console) else { return disabled() }
                    return json(result)
                }
                catch { return json(["error": "项目不可执行、已删除或已有任务运行"], 409) }
            case "/api/relay/keys":
                // 在规范化路径后鉴权，查询参数不能绕过管理写入限制。
                guard manager else { return json([:], 403) }
                return json(try keys.change(value))
            case "/api/music/control":
                let result = music.control(value)
                return json(result, result["ok"] as? Bool == true ? 200 : 409)
            case "/api/open":
                guard let id = value["threadId"] as? String, UUID(uuidString: id)?.uuidString.lowercased() == id else { return json([:], 400) }
                guard canOpenConversation(id) else { return json(["ok": false], 409) }
                let result = try execute("/usr/bin/open", ["-b", "com.openai.codex", "codex://threads/\(id)?hostId=local"], timeout: 5)
                return json(["ok": result.0 == 0], result.0 == 0 ? 200 : 503)
            default: return json([:], 404)
            }
        } catch { return json(["error": "操作失败，请检查输入或服务状态"], 400) }
    }
    func exchange(_ consoleUpload: inout ConsoleSnapshotUpload,
                  publish: @escaping (JSONObject) throws -> JSONObject = { try publishDevice("api/device/exchange", $0) },
                  allowed: (JSONObject) -> Bool = cloudCommandAllowed) throws {
        let access = currentFeatures
        let snapshot = access.console == nil ? [] : (try? console.snapshot()) ?? [JSONObject]()
        let snapshotData = try jsonData(snapshot)
        let publicList = access.relayKeys == nil ? [] : publicKeys()
        let started = ProcessInfo.processInfo.systemUptime
        let uploadConsole = consoleUpload.needsUpload(snapshotData, now: started)
        var body: JSONObject = ["waitForCommand": true, "status": status(), "keys": publicList]
        if uploadConsole { body["console"] = snapshot }
        // 采集图标或读取钥匙串期间开关发生变化，丢弃旧快照，下一轮重新构建。
        guard access == currentFeatures else { return }
        let response = try publish(body)
        if uploadConsole { consoleUpload.didUpload(snapshotData, now: started) }
        guard let command = (response["commands"] as? [JSONObject])?.first,
              let id = command["requestId"] as? String else { return }
        let expires = started + (number(command["expiresIn"]) ?? 8)
        let ok: Bool
        switch command["kind"] as? String {
        case "open":
            if allowed(command), let thread = command["threadId"] as? String, canOpenConversation(thread) {
                ok = (try? executeOpen(thread)) == true
            } else { ok = false }
        case "console":
            if allowed(command), let target = command["id"] as? String, ProcessInfo.processInfo.systemUptime < expires {
                ok = (try? startConsole(["id": target], access: access.console)) != nil
            } else { ok = false }
        case "usage":
            guard let key = command["id"] as? String, let token = access.relayKeys,
                  token == currentFeatures.relayKeys, ProcessInfo.processInfo.systemUptime < expires else {
                ok = false
                break
            }
            // 查询可能慢于公网轮询。保持任务和开关同步，关闭前发出的查询不得上传迟到的额度。
            usageQueue.async {
                guard ProcessInfo.processInfo.systemUptime < expires else { return }
                let usage = try? self.queryUsage(key, force: true, access: token)
                guard ProcessInfo.processInfo.systemUptime < expires else { return }
                var ack: JSONObject = ["requestId": id, "ok": false]
                if let usage, token == self.currentFeatures.relayKeys {
                    ack["ok"] = true
                    ack["usage"] = usage
                }
                _ = try? publish(["acks": [ack]])
            }
            return
        default: ok = false
        }
        _ = try publish(["acks": [["requestId": id, "ok": ok]]])
    }
    func run() throws {
        let initial = try configuration()
        applyDashboardFeatures(initial)
        applyMusicSettings(initial)
        var listenerError = ""
        // 公网不可用不能阻塞本地监听、采集和 App 状态刷新。
        Thread.detachNewThread {
            var pairing: JSONObject = ["paired": false]
            var registered = false
            while true {
                // 自建常驻线程按轮排空临时对象，避免 JSON、网络及管道对象累积到线程退出。
                autoreleasepool {
                    do {
                        if !publicAddress(try configuration()).isEmpty {
                            pairing = try registered ? pairingStatus() : pairingStart()
                            registered = true
                        }
                    } catch { registered = false }
                    self.lock.lock(); self.cloudPairing = pairing; self.lock.unlock()
                }
                Thread.sleep(forTimeInterval: 10)
            }
        }
        Thread.detachNewThread { self.music.run() }
        Thread.detachNewThread { self.music.publish() }
        Thread.detachNewThread {
            var consoleUpload = ConsoleSnapshotUpload()
            while true {
                let cycleStarted = ProcessInfo.processInfo.systemUptime
                autoreleasepool {
                    do {
                        try self.exchange(&consoleUpload)
                    } catch {
                        // 连接恢复后补发完整列表，不能沿用失败请求或旧连接的上传记录。
                        consoleUpload = ConsoleSnapshotUpload()
                        // 失败时退避，避免离线时空转；已下发的控制指令不自动重试。
                        Thread.sleep(forTimeInterval: 1)
                    }
                }
                // 网络等待计入轮询间隔，避免已等待指令后再额外停顿五十毫秒。
                Thread.sleep(forTimeInterval: max(0, 0.05 - (ProcessInfo.processInfo.systemUptime - cycleStarted)))
            }
        }
        Thread.detachNewThread {
            while true {
                autoreleasepool {
                    let result = Result { try readQuota() }
                    self.lock.lock()
                    switch result {
                    case .success(var value): value["quotaAvailable"] = true; value["cached"] = false; value["updatedAt"] = Date().timeIntervalSince1970; self.quota = value
                    case .failure: self.quota["cached"] = self.quota["quotaAvailable"] as? Bool == true
                    }
                    self.lock.unlock()
                }
                Thread.sleep(forTimeInterval: 60)
            }
        }
        // 历史日志首次回放可能较慢，不能阻塞端口就绪与 App 状态心跳。
        Thread.detachNewThread {
            while true {
                let snapshot = autoreleasepool { self.collector.snapshot() }
                self.lock.lock(); self.conversations = snapshot; self.lock.unlock()
                Thread.sleep(forTimeInterval: 1)
            }
        }
        while true {
            try autoreleasepool {
                let config = try configuration()
                applyDashboardFeatures(config)
                applyMusicSettings(config)
                if server?.failed == true { listenerError = server?.errorDescription ?? ""; server?.stop(); server = nil }
                if config["dashboardEnabled"] as? Bool != false && server == nil {
                    server = try LocalHTTPServer(port: 18088, host: "0.0.0.0", handler: handle); server?.start()
                } else if config["dashboardEnabled"] as? Bool == false && server != nil { server?.stop(); server = nil }
                if server?.isRunning == true { listenerError = "" }
                lock.lock(); let pairing = cloudPairing; lock.unlock()
                var runtime: JSONObject = ["dashboard": server?.isRunning == true ? "运行中" : "已停止或端口被占用", "listenerError": listenerError, "music": music.isEnabled() ? "运行中" : "已停止", "updatedAt": Date().timeIntervalSince1970]
                runtime["publicURL"] = publicAddress(config)
                let localCode = localPairing.currentCode()
                runtime["localPairingCode"] = localCode.code
                runtime["localPairingExpiresAt"] = localCode.expiresAt
                runtime["paired"] = pairing["paired"] as? Bool ?? false
                try writeJSON(runtime, NativePaths.data.appendingPathComponent("runtime.json"))
            }
            Thread.sleep(forTimeInterval: 1)
        }
    }
}

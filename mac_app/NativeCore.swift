import Foundation
import Security
import CryptoKit
import Darwin
import SystemConfiguration
import IOKit

typealias JSONObject = [String: Any]
struct ControlError: Error { let message: String; init(_ message: String) { self.message = message } }
func jsonData(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]) }
func jsonObject(_ data: Data) throws -> JSONObject {
    guard let value = try JSONSerialization.jsonObject(with: data) as? JSONObject else { throw ControlError("数据格式不正确") }
    return value
}
func number(_ value: Any?) -> Double? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
    return n.doubleValue
}
func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
func secretValid(_ value: String) -> Bool { !value.isEmpty && value.utf8.count <= 512 && value.utf8.allSatisfy { $0 >= 33 && $0 <= 126 } }
func secureEqual(_ left: String, _ right: String) -> Bool {
    let a = Array(SHA256.hash(data: Data(left.utf8))), b = Array(SHA256.hash(data: Data(right.utf8)))
    return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
}
func endpoint(_ string: String) throws -> URL {
    guard let parts = URLComponents(string: string), let host = parts.host, !host.isEmpty,
          parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
          parts.path.isEmpty || parts.path == "/", !string.contains(where: { $0.isWhitespace }),
          parts.scheme == "https" || (parts.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)),
          parts.port == nil || (1...65535).contains(parts.port!), let url = parts.url else {
        throw ControlError("仅支持 HTTPS 根地址或本机 HTTP，不含账号、路径和查询参数")
    }
    return url
}

enum NativePaths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let data = home.appendingPathComponent("Library/Application Support/iPadControl", isDirectory: true)
    static let config = data.appendingPathComponent("settings.json")
    static let app = Bundle.main.bundleURL
    static let resources = Bundle.main.resourceURL!
    static let service = app.appendingPathComponent("Contents/MacOS/iPadService")
    static let agents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    static let label = "com.iamxg.ipad-native"
    static private(set) var identitySuffix = ""
    static var domain: String { "gui/\(getuid())" }
    static func prepare() throws {
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        identitySuffix = try InstallationBinding.prepare(directory: data, hardwareHash: InstallationBinding.hardwareHash())
    }
    static func identityAccount(_ name: String) -> String { InstallationBinding.account(name, suffix: identitySuffix) }
}

// 安装身份与硬件绑定，防止迁移助理复制钥匙串后两台 Mac 共用配对和控制权限。
enum InstallationBinding {
    static func hardwareHash() throws -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { throw ControlError("无法确认本机身份，暂不启动配对服务") }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
              UUID(uuidString: value) != nil else { throw ControlError("无法确认本机身份，暂不启动配对服务") }
        return SHA256.hash(data: Data(value.lowercased().utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func account(_ name: String, suffix: String) -> String {
        suffix.isEmpty ? name : name + "-installation-" + suffix
    }
    static func prepare(directory: URL, hardwareHash: String) throws -> String {
        guard hardwareHash.count == 64, hardwareHash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw ControlError("本机身份格式不正确") }
        let fm = FileManager.default, path = directory.appendingPathComponent("installation.json")
        let fd = open(path.appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw ControlError("无法锁定安装身份") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw ControlError("无法锁定安装身份") }
        defer { _ = flock(fd, LOCK_UN) }
        var previous: JSONObject?
        if fm.fileExists(atPath: path.path) {
            previous = try readJSON(path)
            guard previous?["schema"] as? Int == 1, let hash = previous?["hardwareHash"] as? String,
                  hash.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let suffix = previous?["keychainSuffix"] as? String,
                  suffix.isEmpty || UUID(uuidString: suffix) != nil else { throw ControlError("安装身份配置不可读，拒绝复用旧配对") }
            if hash == hardwareHash { return suffix }
        }
        // 已安装的旧版首次升级保留原账户；新安装和异机副本获得独立的账户后缀。
        let legacy = previous == nil && fm.fileExists(atPath: directory.appendingPathComponent("settings.json").path)
        let suffix = legacy ? "" : UUID().uuidString.lowercased()
        var moved = [(URL, URL)](), archive: URL?
        do {
            if previous != nil {
                let destination = directory.appendingPathComponent("device-migrations", isDirectory: true).appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
                try fm.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                archive = destination
                // 只隔离配对会话和运行快照，站点、Key、控制台和设置继续由用户保留。
                for name in ["local-screens.json", "cloud-permissions.json", "runtime.json", "task-order.json"] {
                    let source = directory.appendingPathComponent(name), target = destination.appendingPathComponent(name)
                    if fm.fileExists(atPath: source.path) { try fm.moveItem(at: source, to: target); moved.append((source, target)) }
                }
            }
            try writeJSON(["schema": 1, "hardwareHash": hardwareHash, "keychainSuffix": suffix], path)
        } catch {
            for (source, target) in moved.reversed() { try? fm.moveItem(at: target, to: source) }
            if let archive, (try? fm.contentsOfDirectory(atPath: archive.path).isEmpty) == true { try? fm.removeItem(at: archive) }
            throw error
        }
        return suffix
    }
}

enum Secrets {
    static let service = "com.iamxg.ipad-control.native"
    static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    static func get(_ account: String) throws -> String? {
        var q = query(account); q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let code = SecItemCopyMatching(q as CFDictionary, &result)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw ControlError("无法读取钥匙串，请解锁登录钥匙串")
        }
        return value
    }
    static func set(_ account: String, _ value: String) throws {
        guard secretValid(value) else { throw ControlError("口令或 Key 格式不正确") }
        let attributes = [kSecValueData as String: Data(value.utf8)]
        var code = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if code == errSecItemNotFound {
            var q = query(account); q.merge(attributes) { _, new in new }
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            code = SecItemAdd(q as CFDictionary, nil)
        }
        guard code == errSecSuccess else { throw ControlError("无法保存到登录钥匙串") }
    }
    static func delete(_ account: String) throws {
        let code = SecItemDelete(query(account) as CFDictionary)
        guard [errSecSuccess, errSecItemNotFound].contains(code) else { throw ControlError("无法删除钥匙串条目") }
    }
}

func readJSON(_ url: URL) throws -> JSONObject { try jsonObject(Data(contentsOf: url)) }
func writeJSON(_ value: Any, _ url: URL) throws {
    try jsonData(value).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
}
func configuration() throws -> JSONObject {
    if !FileManager.default.fileExists(atPath: NativePaths.config.path) {
        return ["publicURL": "", "musicEnabled": false, "musicLayout": "standard", "musicAppleStyleEnabled": false, "musicPriorityAppleStyleEnabled": false, "suppressFullMusicAttention": false, "musicTranslationEnabled": false, "musicPhoneticEnabled": false, "dashboardEnabled": false, "musicLogin": false]
    }
    return try readJSON(NativePaths.config)
}

// 升级前没有功能开关，沿用原先的可用状态。已写入但损坏的开关不能意外开放网页操作。
func configuredDashboardFeatures(_ config: JSONObject) -> (console: Bool, relayKeys: Bool) {
    func enabled(_ key: String) -> Bool {
        guard let value = config[key] else { return true }
        guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
        return flag.boolValue
    }
    return (enabled("consoleEnabled"), enabled("relayKeysEnabled"))
}

func updateDashboardFeatures(_ config: inout JSONObject, _ value: JSONObject) throws {
    let fields = Set(value.keys).subtracting(["action"])
    guard !fields.isEmpty, fields.isSubset(of: ["consoleEnabled", "relayKeysEnabled"]) else {
        throw ControlError("看板功能设置项不正确")
    }
    var updated = config
    for key in fields {
        guard let flag = value[key] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
            throw ControlError("看板功能开关必须是布尔值")
        }
        updated[key] = flag.boolValue
    }
    config = updated
}

func validatedMusicLayout(_ value: Any?) throws -> String {
    guard let layout = value as? String, ["standard", "priority", "full"].contains(layout) else {
        throw ControlError("音乐布局不正确")
    }
    return layout
}
// 旧配置没有布局字段，损坏或未来版本的值也安全回退到原有标准布局。
func configuredMusicLayout(_ config: JSONObject) -> String {
    (try? validatedMusicLayout(config["musicLayout"])) ?? "standard"
}
// 原来的开关只属于全屏，升级时不能顺带开启音乐优先的封面采集。
func appleMusicStyleKey(for layout: String) -> String? {
    switch layout {
    case "full": return "musicAppleStyleEnabled"
    case "priority": return "musicPriorityAppleStyleEnabled"
    default: return nil
    }
}
func configuredAppleMusicStyle(_ config: JSONObject, for layout: String? = nil) -> Bool {
    guard let key = appleMusicStyleKey(for: layout ?? configuredMusicLayout(config)),
          let flag = config[key] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
    return flag.boolValue
}
// 标准布局单独记住样式。旧配置和非布尔值沿用简洁，不自动获取封面。
func configuredModernMusicStyle(_ config: JSONObject) -> Bool {
    guard let flag = config["musicModernStyleEnabled"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
    return flag.boolValue
}
// 背景色按布局独立保存。切回简洁样式时保留偏好，全屏音乐沿用原有背景。
private func musicBackgroundKey(for layout: String) -> String? {
    switch layout {
    case "standard": return "musicModernBackgroundEnabled"
    case "priority": return "musicPriorityBackgroundEnabled"
    default: return nil
    }
}
func configuredMusicBackground(_ config: JSONObject, for layout: String) -> Bool {
    guard let key = musicBackgroundKey(for: layout),
          let flag = config[key] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
    return flag.boolValue
}
func validatedMusicSkip(_ value: JSONObject) throws -> (enabled: Bool, seconds: Int) {
    guard let flag = value["musicSkipEnabled"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
          let seconds = number(value["musicSkipSeconds"]), [5, 15, 30].contains(seconds) else {
        throw ControlError("快退与快进设置不正确")
    }
    return (flag.boolValue, Int(seconds))
}
// 两种 Apple Music 布局共用一档时长。关闭时仍保留选择，旧配置或损坏的值一律不显示按钮。
func configuredMusicSkip(_ config: JSONObject) -> (enabled: Bool, seconds: Int) {
    (try? validatedMusicSkip(config)) ?? (false, 15)
}
// 旧配置和异常值一律保留提醒，只有明确的布尔真值才允许隐藏。
func configuredSuppressFullMusicAttention(_ config: JSONObject) -> Bool {
    guard let flag = config["suppressFullMusicAttention"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
    return flag.boolValue
}
func updateMusicLayout(_ config: inout JSONObject, _ value: JSONObject) throws {
    let layout = try validatedMusicLayout(value["layout"])
    // 只修改请求中指定的选项，全部校验通过再写回，切换布局保留各自的偏好。
    var updated = config
    if let flag = value["modernStyleEnabled"] {
        guard layout == "standard", let enabled = flag as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID() else {
            throw ControlError("标准音乐样式设置不正确")
        }
        updated["musicModernStyleEnabled"] = enabled.boolValue
    }
    if let flag = value["appleStyleEnabled"] {
        guard let key = appleMusicStyleKey(for: layout), let enabled = flag as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID() else {
            throw ControlError("音乐样式设置不正确")
        }
        updated[key] = enabled.boolValue
    }
    if let flag = value["backgroundEnabled"] {
        // 同一请求可同时开启样式和背景，按本次更新后的样式校验。
        let styled = layout == "standard" ? configuredModernMusicStyle(updated) : configuredAppleMusicStyle(updated, for: layout)
        guard let key = musicBackgroundKey(for: layout), styled,
              let enabled = flag as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID() else {
            throw ControlError("音乐背景色设置不正确")
        }
        updated[key] = enabled.boolValue
    }
    if let flag = value["suppressFullMusicAttention"] {
        guard layout == "full", let enabled = flag as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID() else {
            throw ControlError("全屏音乐提醒设置不正确")
        }
        updated["suppressFullMusicAttention"] = enabled.boolValue
    }
    updated["musicLayout"] = layout
    config = updated
}
func validatedLyricOptions(_ value: JSONObject) throws -> (translation: Bool, phonetic: Bool) {
    guard let translation = value["translationEnabled"] as? NSNumber, CFGetTypeID(translation) == CFBooleanGetTypeID(),
          let phonetic = value["phoneticEnabled"] as? NSNumber, CFGetTypeID(phonetic) == CFBooleanGetTypeID() else {
        throw ControlError("歌词显示开关不正确")
    }
    return (translation.boolValue, phonetic.boolValue)
}

private func applyMusicChange(_ config: inout JSONObject, _ value: JSONObject) throws {
    let action = value["action"] as? String ?? ""
    switch action {
    case "music-layout":
        try updateMusicLayout(&config, value)
    case "music-lyrics":
        let options = try validatedLyricOptions(value)
        config["musicTranslationEnabled"] = options.translation
        config["musicPhoneticEnabled"] = options.phonetic
    case "music-skip":
        let skip = try validatedMusicSkip(value)
        config["musicSkipEnabled"] = skip.enabled
        config["musicSkipSeconds"] = skip.seconds
    case "music-start", "music-stop":
        config["musicEnabled"] = action == "music-start"
    default:
        throw ControlError("只能批量修改音乐设置")
    }
}

// 在临时副本中按请求顺序应用，所有校验通过后才一次性替换调用方配置。
func applyMusicChanges(_ config: inout JSONObject, _ changes: [JSONObject]) throws {
    guard (1...32).contains(changes.count) else { throw ControlError("音乐批量设置数量必须在 1 到 32 条之间") }
    var updated = config
    for change in changes { try applyMusicChange(&updated, change) }
    config = updated
}

func displayToken() throws -> String {
    let account = NativePaths.identityAccount("display-token")
    if let token = try Secrets.get(account) { return token }
    // 全新安装自行生成本机凭据，无需从旧 Docker 项目迁入。
    let token = UUID().uuidString + UUID().uuidString
    try Secrets.set(account, token)
    return token
}

// 缺少字段代表升级前的安装；新安装显式保存空值，不自动连接公共服务器。
func publicAddress(_ config: JSONObject) -> String { config["publicURL"] as? String ?? "" }
struct PairingConnection {
    let base: URL
    init(config: JSONObject) throws {
        let address = publicAddress(config)
        guard !address.isEmpty else { throw ControlError("请先配置公网服务地址") }
        base = try endpoint(address)
    }
    func url(_ path: String) -> URL { base.appendingPathComponent(path) }
    func account(_ name: String) -> String {
        // 原站点沿用原凭据，其余地址隔离，切换地址不能泄露旧令牌。
        let origin = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if origin == "https://ipad.iamxg.com" { return NativePaths.identityAccount(name) }
        let suffix = SHA256.hash(data: Data(origin.utf8)).map { String(format: "%02x", $0) }.joined()
        return NativePaths.identityAccount(name + "-" + suffix)
    }
    func token() throws -> String? { try Secrets.get(account("device-token")) }
    func deviceID() throws -> String {
        if let value = try Secrets.get(account("device-id")), UUID(uuidString: value) != nil { return value }
        let value = UUID().uuidString.lowercased(); try Secrets.set(account("device-id"), value); return value
    }
}
func validatePublicAddress(_ address: String) throws -> String {
    let base = try endpoint(trimmed(address))
    guard let result = try HTTPFetch.request(base.appendingPathComponent("api/mode"), timeout: 8) as? JSONObject,
          result["mode"] as? String == "pairing" else { throw ControlError("该地址不是支持配对的看板服务") }
    return base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
}
func pairingStart() throws -> JSONObject {
    // 首次打开“添加设备”可能与后台注册同时发生，两者必须使用同一个设备身份。
    let fd = open(NativePaths.data.appendingPathComponent("registration.lock").path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { throw ControlError("无法读取设备注册状态") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { throw ControlError("无法锁定设备注册状态") }
    let target = try PairingConnection(config: configuration())
    let token = try target.token() ?? (UUID().uuidString.lowercased() + UUID().uuidString.lowercased())
    let body: JSONObject = ["deviceId": try target.deviceID(), "deviceToken": token, "name": Host.current().localizedName ?? "Mac App"]
    guard let result = try HTTPFetch.request(target.url("api/pairing/register"), token: token, body: body, header: "X-Device-Token") as? JSONObject else { throw ControlError("配对服务返回无效数据") }
    if try target.token() == nil { try Secrets.set(target.account("device-token"), token) }
    // 注册只维护设备身份。仅用户添加设备时签发新码，避免后台使弹窗内的码失效。
    return result
}
func pairingNewCode() throws -> JSONObject {
    if try PairingConnection(config: configuration()).token() == nil { _ = try pairingStart() }
    return try pairingManage("api/pairing/code", body: JSONObject())
}
func pairingManage(_ path: String, body: JSONObject? = nil) throws -> JSONObject {
    let target = try PairingConnection(config: configuration())
    guard let token = try target.token() else { throw ControlError("尚未连接公网配对服务") }
    guard let result = try HTTPFetch.request(target.url(path), token: token, body: body, timeout: 8, header: "X-Device-Token") as? JSONObject else { throw ControlError("配对服务返回无效数据") }
    return result
}
func pairingStatus() throws -> JSONObject {
    let target = try PairingConnection(config: configuration())
    guard let token = try target.token() else { return ["paired": false] }
    return try HTTPFetch.request(target.url("api/pairing/device"), token: token, header: "X-Device-Token") as? JSONObject ?? ["paired": false]
}
func publishDevice(_ path: String, _ body: JSONObject) throws -> JSONObject {
    let target = try PairingConnection(config: configuration())
    guard let token = try target.token() else { throw ControlError("本机尚未完成配对注册") }
    return try HTTPFetch.request(target.url(path), token: token, body: body, timeout: 5, limit: 600_000, header: "X-Device-Token") as? JSONObject ?? [:]
}
func cloudCommandAllowed(_ command: JSONObject) -> Bool {
    guard let id = command["screenId"] as? String, let config = try? configuration() else { return false }
    return CloudPermissions().allows(origin: publicAddress(config), id: id)
}

// 每个子进程都有超时和输出上限，退出异常不会把原始输出中的私人数据带到界面。
func execute(_ executable: String, _ args: [String], input: Data? = nil, timeout: Double = 10, limit: Int = 2_000_000) throws -> (Int32, Data) {
    let process = Process(), output = Pipe(), stdin = Pipe()
    // 音乐轮询会频繁启动子进程，管道必须在本次调用结束时关闭，不能等待 Foundation 释放。
    defer {
        try? stdin.fileHandleForReading.close(); try? stdin.fileHandleForWriting.close()
        try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
    }
    process.executableURL = URL(fileURLWithPath: executable); process.arguments = args
    process.standardOutput = output; process.standardError = FileHandle.nullDevice; process.standardInput = stdin
    try process.run()
    let timer = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
    defer {
        timer.cancel()
        // 管道读写异常也要回收子进程，不能只取消超时保护后留下后台进程。
        if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
    }
    if let input { try stdin.fileHandleForWriting.write(contentsOf: input) }
    try stdin.fileHandleForWriting.close()
    var bytes = Data()
    while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
        if bytes.count + chunk.count > limit {
            kill(process.processIdentifier, SIGKILL); process.waitUntilExit(); throw ControlError("子进程返回数据过大")
        }
        bytes.append(chunk)
    }
    process.waitUntilExit()
    return (process.terminationStatus, bytes)
}

final class SharedTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = SharedTransport()
    private let lock = NSLock()
    private var requests = [Int: HTTPFetch]()
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 30; config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()
    func start(_ request: URLRequest, _ result: HTTPFetch) -> URLSessionDataTask {
        lock.lock(); defer { lock.unlock() }
        let task = session.dataTask(with: request); requests[task.taskIdentifier] = result; task.resume(); return task
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); let result = requests[dataTask.taskIdentifier]; lock.unlock()
        guard let result else { dataTask.cancel(); return }
        if result.bytes.count + data.count > result.limit { result.failure = ControlError("响应超过限制"); dataTask.cancel() }
        else { result.bytes.append(data) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let result = requests.removeValue(forKey: task.taskIdentifier); lock.unlock()
        result?.response = task.response as? HTTPURLResponse; result?.failure = result?.failure ?? error; result?.finished.signal()
    }
}

final class HTTPFetch: @unchecked Sendable {
    var bytes = Data(); var response: HTTPURLResponse?; var failure: Error?
    let finished = DispatchSemaphore(value: 0); let limit: Int
    init(limit: Int) { self.limit = limit }
    static func request(_ url: URL, token: String? = nil, body: Any? = nil, timeout: Double = 15, limit: Int = 2_000_000, header: String = "X-Display-Token") throws -> Any {
        let bytes = try requestData(url, token: token, body: body, timeout: timeout, limit: limit, header: header)
        return try JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)
    }
    // 封面同样受传输超时和累计字节上限约束，不能先下载整张原图再检查大小。
    static func requestData(_ url: URL, token: String? = nil, body: Any? = nil, timeout: Double, limit: Int, header: String = "X-Display-Token") throws -> Data {
        var request = URLRequest(url: url); request.timeoutInterval = timeout
        if let token { request.setValue(token, forHTTPHeaderField: header) }
        if let body { request.httpMethod = "POST"; request.httpBody = try jsonData(body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        // 共用连接池保留 TLS 会话；超时取消，不自动重发播放指令。
        let delegate = HTTPFetch(limit: limit)
        let task = SharedTransport.shared.start(request, delegate)
        let timer = DispatchWorkItem { task.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        delegate.finished.wait()
        defer { timer.cancel() }
        guard delegate.failure == nil, let response = delegate.response else { throw ControlError("连接失败或超时") }
        guard response.statusCode == 200 else { throw ControlError(response.statusCode == 401 ? "访问口令无效" : "服务拒绝操作（\(response.statusCode)）") }
        return delegate.bytes
    }
}

func managedKeys(_ body: Any? = nil, localStore: LocalKeys = LocalKeys()) throws -> Any {
    // Key 归属配对的 Mac，旧管理地址不能再将写入路由到服务器。
    if let body {
        guard let change = body as? JSONObject else { throw ControlError("Key 操作格式不正确") }
        return try localStore.change(change)
    }
    return try localStore.list()
}

func serviceInfo(target: String) throws -> String? {
    let result = try execute("/bin/launchctl", ["print", target])
    if result.0 == 113 { return nil } // launchd 的“找不到服务”，其他错误不能当成已停止。
    guard result.0 == 0 else { throw ControlError("无法读取后台服务状态，请检查登录项权限") }
    return String(decoding: result.1, as: UTF8.self)
}
func serviceLoaded() -> Bool {
    (try? serviceInfo(target: NativePaths.domain + "/" + NativePaths.label)) != nil
}
func stopService(target: String = NativePaths.domain + "/" + NativePaths.label, timeout: TimeInterval = 30) throws {
    guard let info = try serviceInfo(target: target) else { return }
    if !info.components(separatedBy: .newlines).map(trimmed).contains("state = SIGTERMed") {
        let result = try execute("/bin/launchctl", ["bootout", target])
        if result.0 != 0, try serviceInfo(target: target) != nil { throw ControlError("后台服务停止失败，请稍后重试") }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    // bootout 返回只表示开始卸载；旧 App 必须等 job 消失，才能让更新后的 App 接管。
    while try serviceInfo(target: target) != nil {
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw ControlError("后台服务仍在退出，请稍后重试") }
        Thread.sleep(forTimeInterval: 0.1)
    }
}
func startService(target: String, plist: URL, runtime: URL, timeout: TimeInterval = 30) throws {
    var requestedAt = Date().timeIntervalSince1970
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while ProcessInfo.processInfo.systemUptime < deadline {
        if let info = try serviceInfo(target: target) {
            let lines = info.components(separatedBy: .newlines).map(trimmed)
            if lines.contains("state = running") {
                if let heartbeat = try? readJSON(runtime), (number(heartbeat["updatedAt"]) ?? 0) >= requestedAt { return }
            } else if !lines.contains("state = SIGTERMed") {
                // 不带 -k，已运行的服务不能因打开 App 或保存设置被强制重启。
                _ = try execute("/bin/launchctl", ["kickstart", target])
            }
        } else {
            // 兼容从旧版更新：新 App 可能先启动，须等正在卸载的旧 job 消失再注册。
            // 旧进程退出前还可能写心跳，注册新 job 后不能接受这份尾部快照。
            requestedAt = Date().timeIntervalSince1970
            _ = try execute("/bin/launchctl", ["bootstrap", NativePaths.domain, plist.path])
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    throw ControlError("后台服务未恢复运行心跳，请检查登录项或钥匙串授权后重试")
}
func installService(start: Bool) throws {
    let config = try configuration(), auto = config["musicLogin"] as? Bool ?? true
    try FileManager.default.createDirectory(at: NativePaths.agents, withIntermediateDirectories: true)
    let path = NativePaths.agents.appendingPathComponent(NativePaths.label + ".plist")
    // 看板须实时回应局域网请求；Background 会在系统繁忙时严重节流网络和文件操作。
    let plist: JSONObject = ["Label": NativePaths.label, "ProgramArguments": [NativePaths.service.path, "--serve"],
                             "RunAtLoad": auto, "KeepAlive": auto, "ThrottleInterval": 10, "ProcessType": "Interactive",
                             "StandardErrorPath": NativePaths.data.appendingPathComponent("service.log").path,
                             "StandardOutPath": NativePaths.data.appendingPathComponent("service.log").path]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: path, options: .atomic)
    if start {
        try startService(target: NativePaths.domain + "/" + NativePaths.label, plist: path,
                         runtime: NativePaths.data.appendingPathComponent("runtime.json"))
    }
}

// 只展示实际在线的 Wi-Fi/以太网 IPv4，过滤回环、VPN 与虚拟网桥。
func lanAddress(_ address: String, interface: String, type: String, active: Bool) -> JSONObject? {
    guard active, ["IEEE80211", "Ethernet"].contains(type) else { return nil }
    let parts = address.split(separator: ".").compactMap { Int($0) }
    guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }),
          parts[0] != 0, parts[0] != 127, parts[0] < 224,
          !(parts[0] == 169 && parts[1] == 254) else { return nil }
    return ["id": interface + ":" + address, "label": (type == "IEEE80211" ? "Wi-Fi" : "网线") + " · " + interface,
            "url": "http://\(address):18088"]
}
func lanAddresses() -> [JSONObject] {
    let hardware = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
    var types = [String: String]()
    for item in hardware {
        if let name = SCNetworkInterfaceGetBSDName(item), let type = SCNetworkInterfaceGetInterfaceType(item) {
            types[name as String] = type as String
        }
    }
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return [] }
    defer { freeifaddrs(head) }
    var cursor = head, result = [JSONObject]()
    while let item = cursor {
        defer { cursor = item.pointee.ifa_next }
        let entry = item.pointee
        guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
        let name = String(cString: entry.ifa_name)
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
        let active = entry.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING)
        if let value = lanAddress(String(cString: host), interface: name, type: types[name] ?? "", active: active) { result.append(value) }
    }
    return result.sorted { ($0["id"] as? String ?? "") < ($1["id"] as? String ?? "") }
}

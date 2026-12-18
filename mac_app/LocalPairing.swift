import Foundation
import CryptoKit
import Darwin

// 只保存网页标识和展示信息，不保存会话令牌；文件锁协调 GUI 与后台进程。
final class LocalScreens {
    static let sessionLifetime: TimeInterval = 30 * 86400
    private static let touchInterval: TimeInterval = 60
    private let lock = NSLock()
    private let path: URL?
    private var memory = [JSONObject]()
    init(path: URL? = nil) { self.path = path }
    private func access<T>(now: TimeInterval, _ action: (inout [JSONObject]) throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        var fd: Int32 = -1
        if let path {
            fd = open(path.appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else { throw ControlError("无法读取已配对网页") }
            guard flock(fd, LOCK_EX) == 0 else { close(fd); throw ControlError("无法锁定已配对网页") }
        }
        defer { if fd >= 0 { _ = flock(fd, LOCK_UN); close(fd) } }
        var records = memory
        if let path, FileManager.default.fileExists(atPath: path.path) {
            guard let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [JSONObject] else { throw ControlError("已配对网页记录损坏，拒绝覆盖") }
            records = saved
        }
        let before = records
        records.removeAll { (number($0["expires"]) ?? 0) <= now }
        let result = try action(&records)
        if !NSArray(array: before).isEqual(to: records) {
            if let path { try writeJSON(records, path) } else { memory = records }
        }
        return result
    }
    func list(now: TimeInterval = Date().timeIntervalSince1970) throws -> [JSONObject] {
        try access(now: now) { $0.filter { $0["revoked"] as? Bool != true }.sorted { (number($0["seen"]) ?? 0) > (number($1["seen"]) ?? 0) } }
    }
    func touch(id: String, expires: TimeInterval, ua: String?, now: TimeInterval) throws -> Bool {
        try access(now: now) { records in
            let agent = ua.map { String($0.prefix(1024)) }
            let nextExpiry = now + Self.sessionLifetime
            if let index = records.firstIndex(where: { $0["id"] as? String == id }) {
                guard records[index]["revoked"] as? Bool != true else { return false }
                // 旧版也会更新 seen，续期必须单独比较到期时间。高频轮询按分钟合并写入。
                if nextExpiry - (number(records[index]["expires"]) ?? 0) >= Self.touchInterval {
                    records[index]["expires"] = nextExpiry
                }
                if let agent, records[index]["ua"] as? String != agent || now - (number(records[index]["seen"]) ?? 0) >= Self.touchInterval {
                    records[index]["ua"] = agent; records[index]["seen"] = now
                }
            } else {
                // 兼容尚未登记的旧令牌。签发期限已过时，必须存在有效的续期记录才能继续使用。
                guard expires > now else { return false }
                records.append(["id": id, "remark": "", "ua": agent ?? "", "seen": now, "expires": nextExpiry])
            }
            return true
        }
    }
    func revoke(id: String, now: TimeInterval = Date().timeIntervalSince1970) throws {
        try access(now: now) { records in
            guard let index = records.firstIndex(where: { $0["id"] as? String == id && $0["revoked"] as? Bool != true }) else { throw ControlError("网页配对已过期或不存在") }
            // 签名令牌不能靠删登记失效；保留撤销标记至令牌过期，阻止旧令牌再次登记。
            records[index]["revoked"] = true
        }
    }
    func remark(id: String, note: String, now: TimeInterval = Date().timeIntervalSince1970) throws {
        guard UUID(uuidString: id) != nil, trimmed(note).count <= 80 else { throw ControlError("备注不能超过 80 个字符") }
        try access(now: now) { records in
            guard let index = records.firstIndex(where: { $0["id"] as? String == id && $0["revoked"] as? Bool != true }) else { throw ControlError("网页配对已过期或不存在") }
            records[index]["remark"] = trimmed(note)
        }
    }
    func setControl(id: String, allowed: Bool, now: TimeInterval = Date().timeIntervalSince1970) throws {
        try access(now: now) { records in
            guard let index = records.firstIndex(where: { $0["id"] as? String == id && $0["revoked"] as? Bool != true }) else { throw ControlError("网页配对已过期或不存在") }
            records[index]["controlAllowed"] = allowed
        }
    }
    func allowsControl(id: String, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        (try? access(now: now) { records in records.contains { $0["id"] as? String == id && $0["revoked"] as? Bool != true && $0["controlAllowed"] as? Bool == true } }) ?? false
    }
}

// 公网控制权限由本机保管；中继返回的允许字段不能授权执行本机命令。
struct CloudPermissions {
    let path: URL
    init(path: URL = NativePaths.data.appendingPathComponent("cloud-permissions.json")) { self.path = path }
    private func entries() throws -> [String: [String]] {
        guard FileManager.default.fileExists(atPath: path.path) else { return [:] }
        guard let result = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: [String]] else { throw ControlError("公网控制权限配置不可读") }
        return result
    }
    func allows(origin: String, id: String) -> Bool {
        guard UUID(uuidString: id) != nil else { return false }
        return (try? entries()[origin]?.contains(id)) ?? false
    }
    func set(origin: String, id: String, allowed: Bool) throws {
        guard UUID(uuidString: id) != nil else { throw ControlError("网页标识不正确") }
        let fd = open(path.appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw ControlError("无法锁定公网控制权限") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw ControlError("无法锁定公网控制权限") }
        defer { _ = flock(fd, LOCK_UN) }
        var values = try entries()
        var ids = Set(values[origin] ?? [])
        if allowed { ids.insert(id) } else { ids.remove(id) }
        values[origin] = ids.sorted()
        try writeJSON(values, path)
    }
}

// 本地配对完全由 App 完成；会话签名绑定本机钥匙串口令，不依赖公网或数据库。
final class LocalPairing {
    private let lock = NSLock()
    private let key: SymmetricKey
    private let screens: LocalScreens
    private var code = "", expires: TimeInterval = 0
    private var attempts = 0, window: TimeInterval = 0
    init(secret: String, screens: LocalScreens = LocalScreens()) { key = SymmetricKey(data: Data(secret.utf8)); self.screens = screens }
    private func rotate(_ now: TimeInterval) {
        let alphabet = Array("23456789ABCDEFGHJKMNPQRSTUVWXYZ")
        code = String((0..<8).map { _ in alphabet.randomElement()! })
        expires = now + 600
    }
    func current(now: TimeInterval = Date().timeIntervalSince1970) -> String {
        currentCode(now: now).code
    }
    // 配对完成会立即换码，弹窗的码和倒计时必须来自同一轮。
    func currentCode(now: TimeInterval = Date().timeIntervalSince1970) -> (code: String, expiresAt: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        if expires <= now { rotate(now) }
        return (code, expires)
    }
    private func signature(_ payload: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key).map { String(format: "%02x", $0) }.joined()
    }
    func complete(_ supplied: String, userAgent: String = "", now: TimeInterval = Date().timeIntervalSince1970) -> (Int, JSONObject) {
        lock.lock(); defer { lock.unlock() }
        // 按整个本地监听器限流，不能伪造转发 IP 绕过尝试次数。
        if now - window >= 60 { window = now; attempts = 0 }
        guard attempts < 10 else { return (429, ["error": "too_many_requests"]) }
        attempts += 1
        guard expires > now, secureEqual(supplied.uppercased(), code) else { return (401, ["error": "invalid_pairing_code"]) }
        let id = UUID().uuidString.lowercased(), expiry = now + LocalScreens.sessionLifetime
        do {
            guard try screens.list(now: now).count < 16 else { return (409, ["error": "screen_limit"]) }
            _ = try screens.touch(id: id, expires: expiry, ua: userAgent, now: now)
        } catch { return (503, ["error": "storage_unavailable"]) }
        let payload = id + "." + String(Int(expiry))
        rotate(now) // 同一码只能消费一次，其他屏幕须使用新码。
        return (200, ["token": payload + "." + signature(payload)])
    }
    func authorized(_ token: String, userAgent: String? = nil, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard token.utf8.count <= 200 else { return false }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, UUID(uuidString: String(parts[0])) != nil,
              let expiry = TimeInterval(parts[1]), expiry.isFinite else { return false }
        guard secureEqual(String(parts[2]), signature(String(parts[0]) + "." + String(parts[1]))) else { return false }
        // 令牌中的首次期限参与验签，滚动期限和撤销状态由同一把文件锁保护。
        return (try? screens.touch(id: String(parts[0]), expires: expiry, ua: userAgent, now: now)) ?? false
    }
    func allowsControl(_ token: String, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard authorized(token, now: now), let id = token.split(separator: ".").first else { return false }
        return screens.allowsControl(id: String(id), now: now)
    }
}

import SwiftUI
import AppKit

// SDK 同时导出同名宏；别名明确使用包装器，避免依赖 Xcode 的宏插件。
typealias ViewState<Value> = SwiftUI.State<Value>

struct LANAddress: Identifiable {
    let id: String
    let label: String
    let url: String
}

struct ManagedKey: Identifiable {
    let id: String
    let name: String
    let maskedKey: String
}

struct PairedScreen: Identifiable {
    let id: String
    let scope: String
    let remark: String
    let ua: String
    let controlAllowed: Bool
}

@MainActor final class ControlModel: ObservableObject {
    @Published var dashboard = "正在检查…"
    @Published private(set) var consoleEnabled = true
    @Published private(set) var relayKeysEnabled = true
    @Published var musicEnabled = false
    @Published var musicLayout = "standard"
    @Published var musicModernStyleEnabled = false
    @Published var musicModernBackgroundEnabled = false
    @Published var musicAppleStyleEnabled = false
    @Published var musicPriorityAppleStyleEnabled = false
    @Published var musicPriorityBackgroundEnabled = false
    @Published var musicSkipEnabled = false
    @Published var musicSkipSeconds = 15
    @Published var suppressFullMusicAttention = false
    @Published var musicTranslationEnabled = false
    @Published var musicPhoneticEnabled = false
    @Published var musicLogin = false
    @Published var appLogin = false
    @Published var publicURL = ""
    @Published var paired = false
    @Published var publicScreens: [PairedScreen] = []
    @Published var localScreens: [PairedScreen] = []
    @Published var consoleItems: [ConsoleItem] = []
    @Published var publicScreensError = ""
    @Published var dashboardEnabled = false
    @Published var lanAddresses: [LANAddress] = []
    @Published var station: [String: String]?
    @Published var keys: [ManagedKey] = []
    @Published var keysLoaded = false
    @Published private var requests = [String: UUID]()
    private var settingsRevision = 0
    @Published var message = ""
    @Published var failed = false
    private var pendingFeatures: [String: Bool] = [:]
    private var pendingMusicChanges: [[String: Any]] = []
    private(set) var settingsSaveTask: Task<Void, Never>?

    nonisolated static func request(_ payload: [String: Any]) throws -> [String: Any] {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/iPadService")
        process.arguments = ["--request"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // 口令和 Key 只经过标准输入，不进入进程参数、URL 或日志。
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: payload))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "控制服务未正常返回", code: 1)
        }
        if let error = result["error"] as? String { throw NSError(domain: error, code: 1) }
        guard process.terminationStatus == 0 else { throw NSError(domain: "原生服务未正常返回", code: 1) }
        return result
    }

    // 配置写入跨多个 iPadService 子进程，串行执行，避免后写的旧副本覆盖音乐或页面开关。
    private static let configQueue = DispatchQueue(label: "com.iamxg.ipad-control.settings")
    private func configRequest(_ payload: [String: Any]) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            Self.configQueue.async {
                continuation.resume(with: Result { try Self.request(payload) })
            }
        }
    }

    func isWorking(_ action: String) -> Bool { requests[action] != nil }

    @discardableResult
    func perform(_ payload: [String: Any], success: String = "", completion: (([String: Any]) -> Void)? = nil) async -> Bool {
        guard let action = payload["action"] as? String else { return false }
        let reading = ["screens", "keys", "console-list", "status"].contains(action)
        let id = UUID()
        let key = action == "screen-permission" || action == "screen-kick"
            ? [action, payload["scope"] as? String ?? "", payload["id"] as? String ?? ""].joined(separator: "/")
            : action
        // 独立列表可以并发刷新。相同列表只接纳最后一次结果，防止旧站点或旧权限回填。
        requests[key] = id
        defer { if requests[key] == id { requests[key] = nil } }
        if !reading { clearMessage() }
        do {
            let result: [String: Any]
            if ["public-save", "dashboard-start", "dashboard-stop", "music-login", "app-login"].contains(action) {
                result = try await configRequest(payload)
            } else {
                result = try await Task.detached { try Self.request(payload) }.value
            }
            guard requests[key] == id else { return false }
            completion?(result)
            if !success.isEmpty { failed = false; message = success }
            return true
        } catch {
            guard requests[key] == id else { return false }
            failed = true
            message = (error as NSError).domain
            return false
        }
    }

    func clearMessage() {
        failed = false
        message = ""
    }

    func finishSettingsWrites() async {
        await settingsSaveTask?.value
        // 退出时等待已提交的服务设置写入，避免在卸载之后重新注册后台。
        await withCheckedContinuation { continuation in
            Self.configQueue.async { continuation.resume() }
        }
    }

    private func applySettingsStatus(_ result: [String: Any]) {
        consoleEnabled = result["consoleEnabled"] as? Bool ?? true
        relayKeysEnabled = result["relayKeysEnabled"] as? Bool ?? true
        musicEnabled = result["musicEnabled"] as? Bool ?? false
        musicLayout = result["musicLayout"] as? String ?? "standard"
        musicModernStyleEnabled = result["musicModernStyleEnabled"] as? Bool ?? false
        musicModernBackgroundEnabled = result["musicModernBackgroundEnabled"] as? Bool ?? false
        musicAppleStyleEnabled = result["musicAppleStyleEnabled"] as? Bool ?? false
        musicPriorityAppleStyleEnabled = result["musicPriorityAppleStyleEnabled"] as? Bool ?? false
        musicPriorityBackgroundEnabled = result["musicPriorityBackgroundEnabled"] as? Bool ?? false
        musicSkipEnabled = result["musicSkipEnabled"] as? Bool ?? false
        musicSkipSeconds = result["musicSkipSeconds"] as? Int ?? 15
        suppressFullMusicAttention = result["suppressFullMusicAttention"] as? Bool ?? false
        musicTranslationEnabled = result["musicTranslationEnabled"] as? Bool ?? false
        musicPhoneticEnabled = result["musicPhoneticEnabled"] as? Bool ?? false
    }

    @discardableResult
    func refresh() async -> Bool {
        let generation = settingsRevision
        return await perform(["action": "status"]) { result in
            // 只接纳本次读取以后没有发生本地编辑的字段，迟到的服务心跳不能覆盖新点击。
            if generation == self.settingsRevision && self.settingsSaveTask == nil {
                self.applySettingsStatus(result)
            }
            if !self.changingDashboard {
                self.dashboard = result["dashboard"] as? String ?? "未知"
                self.dashboardEnabled = result["dashboardEnabled"] as? Bool ?? (self.dashboard == "运行中")
            }
            if !self.isWorking("music-login") { self.musicLogin = result["musicLogin"] as? Bool ?? false }
            if !self.isWorking("app-login") { self.appLogin = result["appLogin"] as? Bool ?? false }
            let address = result["publicURL"] as? String ?? ""
            if self.publicURL != address {
                self.requests["screens"] = nil
                self.publicScreens = []
                self.publicScreensError = ""
            }
            self.publicURL = address
            self.paired = result["paired"] as? Bool ?? false
            self.lanAddresses = (result["lanAddresses"] as? [[String: Any]] ?? []).compactMap {
                guard let id = $0["id"] as? String, let label = $0["label"] as? String, let url = $0["url"] as? String else { return nil }
                return LANAddress(id: id, label: label, url: url)
            }
        }
    }

    var changingDashboard: Bool { isWorking("dashboard-start") || isWorking("dashboard-stop") }

    func service(_ key: String, enabled: Bool) async {
        let action: String
        let old: Bool
        switch key {
        case "dashboard":
            guard !changingDashboard else { return }
            action = enabled ? "dashboard-start" : "dashboard-stop"
            old = dashboardEnabled
            dashboardEnabled = enabled
        case "music-login":
            guard !isWorking(key) else { return }
            action = key; old = musicLogin; musicLogin = enabled
        default:
            guard key == "app-login", !isWorking(key) else { return }
            action = key; old = appLogin; appLogin = enabled
        }
        if !(await perform(["action": action, "enabled": enabled])) {
            if key == "dashboard" { dashboardEnabled = old }
            else if key == "music-login" { musicLogin = old }
            else { appLogin = old }
        }
        // 服务可能已写入配置，只有心跳等待失败，须重新查询真实状态。
        await refresh()
    }

    func setConsoleEnabled(_ enabled: Bool) {
        consoleEnabled = enabled
        pendingFeatures["consoleEnabled"] = enabled
        saveSettings()
    }

    func setRelayKeysEnabled(_ enabled: Bool) {
        relayKeysEnabled = enabled
        pendingFeatures["relayKeysEnabled"] = enabled
        saveSettings()
    }

    private func saveMusicChange(_ change: [String: Any]) {
        pendingMusicChanges.append(change)
        saveSettings()
    }

    // 页面开关只需保存最终值。音乐样式与背景有关联，必须按点击顺序应用。
    private func nextSettingsRequest() -> [String: Any]? {
        if !pendingFeatures.isEmpty {
            var payload: [String: Any] = pendingFeatures
            pendingFeatures.removeAll()
            payload["action"] = "dashboard-features"
            return payload
        }
        guard !pendingMusicChanges.isEmpty else { return nil }
        let changes = Array(pendingMusicChanges.prefix(32))
        pendingMusicChanges.removeFirst(changes.count)
        return ["action": "music-changes", "changes": changes]
    }

    // 两类设置共用配置文件，串行写入，等待服务心跳时仍可操作开关。
    private func saveSettings() {
        settingsRevision += 1
        guard settingsSaveTask == nil else { return }
        clearMessage()
        settingsSaveTask = Task {
            defer { settingsSaveTask = nil }
            var failure: String?
            while let payload = nextSettingsRequest() {
                do {
                    _ = try await configRequest(payload)
                } catch {
                    failure = (error as NSError).domain
                }
                guard let failure, pendingFeatures.isEmpty, pendingMusicChanges.isEmpty else { continue }
                // 心跳失败时配置可能已写入。只在没有新点击时采用回读，避免旧结果覆盖新选择。
                let status = try? await Task.detached { try Self.request(["action": "status"]) }.value
                guard pendingFeatures.isEmpty, pendingMusicChanges.isEmpty else { continue }
                if let status { applySettingsStatus(status) }
                failed = true
                message = status == nil ? "无法确认设置，请刷新状态。" : failure
            }
        }
    }

    func setMusicEnabled(_ enabled: Bool) {
        musicEnabled = enabled
        saveMusicChange(["action": enabled ? "music-start" : "music-stop"])
    }

    func setMusicLayout(_ layout: String) {
        musicLayout = layout
        saveMusicChange(["action": "music-layout", "layout": layout])
    }

    func setMusicStyle(_ enabled: Bool, for layout: String) {
        guard musicLayout == layout else { return }
        switch layout {
        case "standard": musicModernStyleEnabled = enabled
        case "priority": musicPriorityAppleStyleEnabled = enabled
        case "full": musicAppleStyleEnabled = enabled
        default: return
        }
        let key = layout == "standard" ? "modernStyleEnabled" : "appleStyleEnabled"
        saveMusicChange(["action": "music-layout", "layout": layout, key: enabled])
    }

    func setMusicBackground(_ enabled: Bool, for layout: String) {
        guard layout == musicLayout, (layout == "standard" && musicModernStyleEnabled) ||
              (layout == "priority" && musicPriorityAppleStyleEnabled) else { return }
        if layout == "standard" { musicModernBackgroundEnabled = enabled }
        else { musicPriorityBackgroundEnabled = enabled }
        saveMusicChange(["action": "music-layout", "layout": layout, "backgroundEnabled": enabled])
    }

    func setMusicSkip(enabled: Bool, seconds: Int) {
        musicSkipEnabled = enabled
        musicSkipSeconds = seconds
        saveMusicChange(["action": "music-skip", "musicSkipEnabled": enabled, "musicSkipSeconds": seconds])
    }

    func setSuppressFullMusicAttention(_ enabled: Bool) {
        guard musicLayout == "full" else { return }
        suppressFullMusicAttention = enabled
        saveMusicChange(["action": "music-layout", "layout": "full", "suppressFullMusicAttention": enabled])
    }

    func setMusicLyrics(translation: Bool, phonetic: Bool) {
        musicTranslationEnabled = translation; musicPhoneticEnabled = phonetic
        saveMusicChange(["action": "music-lyrics", "translationEnabled": translation, "phoneticEnabled": phonetic])
    }

    func loadScreens() async {
        await perform(["action": "screens"]) { result in
            func screens(_ key: String, scope: String) -> [PairedScreen] {
                (result[key] as? [[String: Any]] ?? []).compactMap {
                    guard let id = $0["id"] as? String else { return nil }
                    return PairedScreen(id: id, scope: scope, remark: $0["remark"] as? String ?? "", ua: $0["ua"] as? String ?? "", controlAllowed: $0["controlAllowed"] as? Bool ?? false)
                }
            }
            self.publicScreens = screens("publicScreens", scope: "public")
            self.localScreens = screens("localScreens", scope: "local")
            self.publicScreensError = result["publicError"] as? String ?? ""
        }
    }
    func refreshConnections() async {
        // 服务开关的状态回读也可能并发刷新 status，设备列表需独立读取。
        await refresh()
        await loadScreens()
    }

    // 保存失败时回读可能重新展开列表，自动加载不能清除刚刚发生的开关错误。
    func loadFeatureList(_ load: () async -> Void) async {
        await settingsSaveTask?.value
        guard !Task.isCancelled else { return }
        await load()
    }

    func loadConsole() async {
        guard consoleEnabled, !isWorking("console-move") else { return }
        await perform(["action": "console-list"]) { result in
            self.consoleItems = (result["items"] as? [[String: Any]] ?? []).compactMap {
                guard let id = $0["id"] as? String, let name = $0["name"] as? String,
                      let kind = $0["kind"] as? String, let target = $0["target"] as? String else { return nil }
                return ConsoleItem(id: id, name: name, kind: kind, target: target, shell: $0["shell"] as? String ?? "/bin/zsh", subscriptionScript: $0["subscriptionScript"] as? String ?? "", lastUpdatedAt: $0["lastUpdatedAt"] as? Double)
            }
        }
    }

    func loadKeys() async {
        guard !isWorking("keys"), relayKeysEnabled else { return }
        keys = []; keysLoaded = false
        await perform(["action": "keys"]) { result in
            self.station = result["station"] as? [String: String]
            self.keysLoaded = true
            self.keys = (result["keys"] as? [[String: Any]] ?? []).compactMap {
                guard let id = $0["id"] as? String, let name = $0["name"] as? String,
                      let masked = $0["maskedKey"] as? String else { return nil }
                return ManagedKey(id: id, name: name, maskedKey: masked)
            }
        }
    }
}

struct ControlView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: ControlModel
    private enum Page: String, CaseIterable, Identifiable {
        case service = "服务管理", connection = "连接与配对", console = "快捷控制台"
        case music = "音乐同步", keys = "中转站 Key", about = "关于"
        var id: String { rawValue }
        var icon: SettingsIcon {
            switch self {
            case .service: return SettingsIcon("switch.2", color: .green)
            case .connection: return SettingsIcon("globe", color: .blue)
            case .console: return SettingsIcon("square.grid.2x2", color: .purple)
            case .music: return SettingsIcon("music.note", color: .pink)
            case .keys: return SettingsIcon("key", color: .orange)
            case .about: return SettingsIcon("info.circle", color: .gray)
            }
        }
    }

    @ViewState private var section: Page = .service
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme
    private var featureSwitch: Binding<Bool>? {
        switch section {
        case .console: return Binding(get: { model.consoleEnabled }, set: model.setConsoleEnabled)
        case .keys: return Binding(get: { model.relayKeysEnabled }, set: model.setRelayKeysEnabled)
        default: return nil
        }
    }
    private var inactiveFeature: some View {
        let console = section == .console
        return VStack(spacing: 10) {
            Image(systemName: console ? "square.grid.2x2" : "key.horizontal")
                .font(.system(size: 38)).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(console ? "快捷控制台已关闭" : "中转站 Key 已关闭").font(.title3.bold())
            Text(console ? "iPad 不显示此页，已添加的项目会保留。" : "iPad 不显示此页，已保存的中转站和 Key 会保留。")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("iPad 控制台").font(.system(size: 20, weight: .bold)).padding(.leading, 9).padding(.bottom, 10)
            ForEach(Page.allCases) { page in
                Button {
                    if section != page {
                        model.clearMessage()
                        section = page
                    }
                } label: {
                    HStack(spacing: 11) {
                        page.icon
                        Text(page.rawValue).font(.system(size: 15, weight: .medium))
                    }
                    .foregroundStyle(section == page ? Color.white : Color.primary)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 43, alignment: .leading)
                    .background(section == page ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(section == page ? .isSelected : [])
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.top, 14).frame(width: 202)
        .background(scheme == .dark ? Color(white: 0.14) : Color(red: 0.89, green: 0.91, blue: 0.95))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(section.rawValue).font(.system(size: 28, weight: .bold))
            Spacer()
            if let featureSwitch {
                Toggle("启用", isOn: featureSwitch)
                    .toggleStyle(.switch)
                    .accessibilityLabel(section == .console ? "启用快捷控制台" : "启用中转站 Key")
                    .help(section == .console ? "关闭后隐藏 iPad 快捷控制台，停止接收新的快捷操作。" : "关闭后隐藏 iPad 中转站额度页，停止查询 Key 用量。")
            } else if section != .about {
                let refreshing = model.isWorking("status") || (section == .connection && model.isWorking("screens"))
                Button {
                    let connection = section == .connection
                    model.clearMessage()
                    Task {
                        if connection { await model.refreshConnections() }
                        else { await model.refresh() }
                    }
                } label: {
                    Label("刷新" + section.rawValue, systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly).font(.system(size: 16, weight: .medium)).frame(width: 20, height: 23)
                }
                .disabled(refreshing).help("刷新" + section.rawValue)
            }
        }.frame(height: 38)
    }

    @ViewBuilder private var content: some View {
        if featureSwitch?.wrappedValue == false {
            inactiveFeature
        } else if section == .console {
            ConsoleSettings(model: model)
        } else if section == .music {
            musicSettings
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch section {
                    case .service: services
                    case .connection: ConnectionSettings(model: model)
                    case .about: AboutView()
                    case .keys: KeySettings(model: model)
                    default: EmptyView()
                    }
                }.padding(2)
            }.id(section)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(scheme == .dark ? Color(white: 0.24) : Color(red: 0.84, green: 0.86, blue: 0.90)).frame(width: 1)
            VStack(alignment: .leading, spacing: section == .music ? 12 : 23) {
                header
                content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(.horizontal, 28).padding(.top, 16).padding(.bottom, 12)
            .background(scheme == .dark ? Color(white: 0.105) : Color(red: 0.96, green: 0.965, blue: 0.977))
            .overlay(alignment: .bottom) {
                if section != .about && !model.message.isEmpty {
                    HStack(spacing: 10) {
                        Text(model.message).font(.callout).foregroundStyle(model.failed ? Color.red : Color.primary)
                        if model.failed {
                            Button { model.clearMessage() } label: { Label("关闭提示", systemImage: "xmark.circle.fill") }
                                .buttonStyle(.plain).labelStyle(.iconOnly)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.09), radius: 6, y: 2).padding(.bottom, 12)
                    .task(id: model.message) {
                        guard !model.failed else { return }
                        do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                        if !model.failed { model.message = "" }
                    }
                }
            }
        }
        .frame(minWidth: 820, minHeight: 610)
        .onAppear {
            let open = openWindow
            WindowDockState.shared.openMainWindow = { open(id: "main") }
        }
        .task(id: section) {
            if section == .connection { await model.refreshConnections() }
            else if section == .service || section == .music { await model.refresh() }
        }
        // 只在服务页位于前台时跟踪心跳，窗口切到后台不持续启动查询进程。
        .task(id: section == .service && scenePhase == .active) {
            guard section == .service, scenePhase == .active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
                if !model.isWorking("status") && !model.changingDashboard { await model.refresh() }
            }
        }
    }

    private func serviceToggle(_ key: String, _ title: String, _ value: Bool, pending: Bool) -> some View {
        HStack(spacing: 12) {
            if pending { ProgressView().controlSize(.small) }
            Toggle(title, isOn: Binding(get: { value }, set: { enabled in
                Task { await model.service(key, enabled: enabled) }
            }))
            .labelsHidden().toggleStyle(.switch).disabled(pending)
        }
    }

    private static let settingsTitle = Font.system(size: 16, weight: .semibold)
    private static let settingsLabel = Font.system(size: 15, weight: .medium)

    private var services: some View {
        VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 11) {
                Text("本地服务").font(.title3.bold())
                HStack(spacing: 14) {
                    SettingsIcon("wifi", color: .blue, large: true)
                    Text("局域网看板").font(Self.settingsTitle)
                    Spacer()
                    if !model.changingDashboard {
                        SettingsStatus(model.dashboard, active: model.dashboard == "运行中")
                    }
                    serviceToggle("dashboard", "局域网看板", model.dashboardEnabled, pending: model.changingDashboard)
                        .help("局域网内的设备可通过配对访问。关闭不影响公网看板。")
                }
                .padding(.horizontal, 16).frame(minHeight: 84).settingsCard()
            }
            VStack(alignment: .leading, spacing: 11) {
                Text("登录启动").font(.title3.bold())
                VStack(spacing: 0) {
                    HStack(spacing: 14) {
                        SettingsIcon("server.rack", color: .indigo)
                        Text("自动启动后台服务")
                        Spacer()
                        serviceToggle("music-login", "自动启动后台服务", model.musicLogin, pending: model.isWorking("music-login"))
                            .help("登录 Mac 后启动后台服务。更改时后台服务会短暂重连。")
                    }.frame(minHeight: 66)
                    Divider()
                    HStack(spacing: 14) {
                        SettingsIcon("laptopcomputer", color: .blue)
                        Text("自动打开控制台")
                        Spacer()
                        serviceToggle("app-login", "自动打开控制台", model.appLogin, pending: model.isWorking("app-login"))
                            .help("登录 Mac 后打开管理窗口。关闭窗口时后台继续运行。")
                    }.frame(minHeight: 66)
                }.font(Self.settingsLabel).padding(.horizontal, 16).settingsCard()
            }
        }
    }

    private func musicBackgroundSettings(for layout: String) -> some View {
        Toggle("背景跟随封面变色", isOn: Binding(get: {
            layout == "standard" ? model.musicModernBackgroundEnabled : model.musicPriorityBackgroundEnabled
        }, set: { enabled in
            model.setMusicBackground(enabled, for: layout)
        }))
        .help("标准和音乐优先分别保存背景设置。")
    }

    private var musicSkipSettings: some View {
        HStack(spacing: 12) {
            Text("显示快退和快进按钮")
            Spacer()
            if model.musicSkipEnabled {
                Picker("每次跳转", selection: Binding(get: { model.musicSkipSeconds }, set: { seconds in
                    model.setMusicSkip(enabled: true, seconds: seconds)
                })) {
                    ForEach([5, 15, 30], id: \.self) { seconds in
                        Text("\(seconds) 秒").tag(seconds)
                    }
                }
                .labelsHidden()
                .help("每次跳转的时长。暂停时跳转会保持暂停。")
            }
            Toggle("显示快退和快进按钮", isOn: Binding(get: { model.musicSkipEnabled }, set: { enabled in
                model.setMusicSkip(enabled: enabled, seconds: model.musicSkipSeconds)
            }))
            .labelsHidden()
        }
        .help("音乐优先和全屏音乐共用此设置。")
    }

    private var musicSettings: some View {
        Form {
            Section {
                Toggle("启用音乐同步", isOn: Binding(get: { model.musicEnabled }, set: { enabled in
                    model.setMusicEnabled(enabled)
                }))
                .font(Self.settingsTitle)
                .help("同步到公网和局域网看板。关闭后看板只显示任务，保留布局，不影响 Mac 播放。")
            }
            Section {
                MusicLayoutPicker(model: model)
                MusicStylePicker(model: model)
                if model.musicLayout == "standard" && model.musicModernStyleEnabled {
                    musicBackgroundSettings(for: "standard")
                }
                if (model.musicLayout == "priority" && model.musicPriorityAppleStyleEnabled) ||
                    (model.musicLayout == "full" && model.musicAppleStyleEnabled) {
                    if model.musicLayout == "priority" { musicBackgroundSettings(for: "priority") }
                    musicSkipSettings
                }
                if model.musicLayout == "full" {
                    Toggle("隐藏「需要我」弹窗", isOn: Binding(get: { model.suppressFullMusicAttention }, set: { enabled in
                        model.setSuppressFullMusicAttention(enabled)
                    }))
                    .help("全屏音乐页只亮蓝灯，返回工作看板时仍会弹出待处理的问题。")
                }
            } header: {
                Text("布局与样式").font(Self.settingsTitle)
            }
            Section {
                Toggle("显示翻译", isOn: Binding(get: { model.musicTranslationEnabled }, set: { enabled in
                    model.setMusicLyrics(translation: enabled, phonetic: model.musicPhoneticEnabled)
                }))
                .help("可与发音同时显示。使用 Apple Music 时，在“音乐”中打开歌词可加载译文。")
                Toggle("显示发音", isOn: Binding(get: { model.musicPhoneticEnabled }, set: { enabled in
                    model.setMusicLyrics(translation: model.musicTranslationEnabled, phonetic: enabled)
                }))
                .help("可与翻译同时显示。使用 Apple Music 时，在“音乐”中打开歌词可加载发音。")
            } header: {
                Text("歌词").font(Self.settingsTitle)
            }
        }
        .font(Self.settingsLabel)
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .toggleStyle(.switch)
        .pickerStyle(.segmented)
        // 分组表单自带边距，抵消与详情页重复的部分，让卡片对齐页标题。
        .padding([.horizontal, .top], -18)
    }

}

struct ScreenRemarkEditor: View {
    @ObservedObject var model: ControlModel
    let screen: PairedScreen
    @Environment(\.dismiss) private var dismiss
    @ViewState private var note: String
    init(model: ControlModel, screen: PairedScreen) {
        self.model = model; self.screen = screen; _note = ViewState(initialValue: screen.remark)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("编辑备注").font(.title2.bold())
            TextField("例如：办公室 iPad、客厅大屏", text: $note).textFieldStyle(.roundedBorder)
            if model.failed { Text(model.message).foregroundStyle(.red) }
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("保存") {
                    Task {
                        if await model.perform(["action": "screen-remark", "scope": screen.scope, "id": screen.id, "remark": note], success: "备注已保存") { dismiss(); await model.loadScreens() }
                    }
                }.buttonStyle(.borderedProminent).disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).count > 80)
            }
        }.padding(24).frame(width: 480).disabled(model.isWorking("screen-remark"))
    }
}

// 表单独立持有草稿，让首次弹出时的按钮校验与输入值保持同步。
struct PublicAddressEditor: View {
    @ObservedObject var model: ControlModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var address: String
    init(model: ControlModel) {
        self.model = model
        _address = ViewState(initialValue: model.publicURL)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("公网服务地址").font(.title2.bold())
            TextField("https://你的看板域名", text: $address).textFieldStyle(.roundedBorder)
            Text("填写已部署本项目配对服务的 HTTPS 根地址。保存后，任务、额度与音乐数据会同步到该服务；更换服务器需在对应网页重新配对。")
                .font(.callout).foregroundStyle(.secondary)
            if model.failed { Text(model.message).foregroundStyle(.red) }
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("验证并保存") {
                    Task {
                        if await model.perform(["action": "public-save", "url": address], success: "公网地址已保存") { dismiss(); await model.refreshConnections() }
                    }
                }.buttonStyle(.borderedProminent).disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 480).disabled(model.isWorking("public-save"))
    }
}

@MainActor final class ControlAppDelegate: NSObject, NSApplicationDelegate {
    let model = ControlModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        WindowDockState.shared.start(inBackground: CommandLine.arguments.contains("--background"))
        AppUpdater.shared.start()
        Task {
            do { _ = try await Task.detached { try ControlModel.request(["action": "service-start"]) }.value }
            catch { showFailure("后台服务启动失败", error) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        WindowDockState.shared.prepareToOpen()
        if !flag { WindowDockState.shared.reopenMainWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 等待最后的设置写入，再卸载 launchd 服务，避免保存操作在退出后重启后台。
        Task {
            await model.finishSettingsWrites()
            do {
                _ = try await Task.detached { try ControlModel.request(["action": "service-stop"]) }.value
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                showFailure("后台服务停止失败", error)
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }

    private func showFailure(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title; alert.informativeText = (error as NSError).domain
        alert.runModal()
    }
}

struct ControlMenu: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var updater = AppUpdater.shared
    var body: some View {
        Button("打开 iPad 控制台") {
            WindowDockState.shared.prepareToOpen()
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button(updater.availableVersion.map { "发现新版本 \($0)…" } ?? "关于与更新…") {
            WindowDockState.shared.prepareToOpen()
            openWindow(id: "about")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button("退出 iPad 控制台（停止后台服务）") { NSApp.terminate(nil) }
    }
}

@main struct IPadControlApp: App {
    @NSApplicationDelegateAdaptor(ControlAppDelegate.self) private var delegate
    init() { ControlAppInstance.acquireOrExit() }
    var body: some Scene {
        Window("iPad 控制台", id: "main") { ControlView(model: delegate.model) }
            .defaultSize(width: 940, height: 670)
            .windowStyle(.hiddenTitleBar)
            .commands { AboutCommands() }
        Window("关于 iPad 控制台", id: "about") { AboutView().padding(28).frame(width: 500) }
            .windowResizability(.contentSize)
        MenuBarExtra("iPad 控制台", systemImage: "ipad.landscape") { ControlMenu() }
    }
}

struct AboutCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("关于 iPad 控制台") {
                WindowDockState.shared.prepareToOpen()
                openWindow(id: "about")
                NSApp.activate(ignoringOtherApps: true)
            }
            Button("检查更新…") { AppUpdater.shared.install() }
        }
    }
}

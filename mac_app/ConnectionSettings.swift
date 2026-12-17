import AppKit
import CoreImage
import SwiftUI

private struct BoardAddress: Identifiable {
    let id: String
    let name: String
    let url: String
    var local: Bool { id != "public" }
}

private extension PairedScreen {
    var rowID: String { scope + ":" + id }
    var deviceName: String { remark.isEmpty ? userAgentSummary(ua) : remark }
    var scopeName: String { scope == "public" ? "公网" : "局域网" }
    var deviceSymbol: String {
        if ua.contains("iPad") { return "ipad" }
        if ua.contains("iPhone") || ua.contains("Mobile") { return "iphone" }
        return "display"
    }
}

struct ConnectionSettings: View {
    @ObservedObject var model: ControlModel
    @ViewState private var publicEditor = false
    @ViewState private var adding = false
    @ViewState private var showingQR: BoardAddress?
    @ViewState private var editing: PairedScreen?
    @ViewState private var details: PairedScreen?
    @ViewState private var kicking: PairedScreen?
    @ViewState private var pendingPermissions = [String: Bool]()

    private var running: Bool { model.dashboard == "运行中" }
    private var screens: [PairedScreen] { model.publicScreens + (running ? model.localScreens : []) }
    private var addresses: [BoardAddress] {
        var result = [BoardAddress]()
        if !model.publicURL.isEmpty {
            result.append(BoardAddress(id: "public", name: "公网", url: model.publicURL))
        }
        if running {
            for item in model.lanAddresses {
                let name = model.lanAddresses.count > 1 ? "局域网 · " + item.label : "局域网"
                result.append(BoardAddress(id: item.id, name: name, url: item.url))
            }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 10) {
                Text("看板地址").font(.system(size: 16, weight: .semibold))
                if let address = addresses.first(where: { !$0.local }) {
                    addressCard(address)
                    if !model.publicScreensError.isEmpty {
                        Text(model.publicScreensError).font(.callout).foregroundStyle(.red)
                    }
                } else {
                    HStack(spacing: 16) {
                        SettingsIcon("globe", color: .blue, large: true)
                        Text("公网").font(.headline)
                        SettingsStatus("未配置", active: false)
                        Spacer()
                        Button("配置地址", action: editAddress)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 14).settingsCard()
                }
                if running && !model.lanAddresses.isEmpty {
                    ForEach(addresses.filter(\.local)) { addressCard($0) }
                } else {
                    HStack(spacing: 16) {
                        SettingsIcon("wifi", color: .blue, large: true)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text("局域网").font(.headline)
                                SettingsStatus(model.dashboard, active: running)
                            }
                            Text(running ? "未检测到 Wi-Fi 或网线地址" : "可在“服务管理”中启动本地看板")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if running { Button("在本机打开") { open("http://127.0.0.1:18088") } }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 14).settingsCard()
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("已配对设备 (\(screens.count))").font(.system(size: 16, weight: .semibold))
                    if model.isWorking("screens") { ProgressView().controlSize(.small) }
                    Spacer()
                    Button { adding = true } label: { Label("添加设备", systemImage: "plus") }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(addresses.isEmpty)
                        .help("公网和局域网各可配对 16 个网页")
                }
                VStack(spacing: 0) {
                    if screens.isEmpty {
                        Text(model.isWorking("screens") ? "正在读取设备…" : model.publicScreensError.isEmpty ? "暂无已配对设备" : "设备列表暂不可用")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 22)
                    }
                    ForEach(screens, id: \.rowID) { screen in
                        if screen.rowID != screens.first?.rowID { Divider() }
                        screenRow(screen)
                    }
                }
                .padding(.horizontal, 16).settingsCard()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $publicEditor) { PublicAddressEditor(model: model) }
        .sheet(item: $editing) { ScreenRemarkEditor(model: model, screen: $0) }
        .sheet(item: $details) { screen in
            VStack(alignment: .leading, spacing: 14) {
                Text(screen.deviceName).font(.title2.bold()).textSelection(.enabled)
                Text("\(screen.scopeName) · \(screen.controlAllowed ? "允许控制" : "仅查看")")
                Text(userAgentSummary(screen.ua)).foregroundStyle(.secondary)
                if !screen.ua.isEmpty {
                    Text(screen.ua).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                Button("完成") { details = nil }.keyboardShortcut(.defaultAction).frame(maxWidth: .infinity, alignment: .trailing)
            }.padding(24).frame(width: 440)
        }
        .sheet(item: $showingQR) { address in
            VStack(spacing: 16) {
                Text(address.name + "看板").font(.title2.bold())
                BoardQRCode(address: address.url)
                Text(address.url).foregroundStyle(.secondary).textSelection(.enabled)
                Button("完成") { showingQR = nil }.keyboardShortcut(.defaultAction)
            }.padding(24).frame(width: 360)
        }
        .sheet(isPresented: $adding) {
            if let first = addresses.first {
                AddDeviceSheet(model: model, addresses: addresses, selectedID: first.id)
            }
        }
        .confirmationDialog("将此设备踢下线？", isPresented: Binding(
            get: { kicking != nil }, set: { if !$0 { kicking = nil } }
        ), titleVisibility: .visible, presenting: kicking) { screen in
            Button("踢下线", role: .destructive) {
                Task {
                    if await model.perform(["action": "screen-kick", "scope": screen.scope, "id": screen.id]) {
                        await model.refreshConnections()
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { screen in
            Text("“\(screen.deviceName)”将失去\(screen.scopeName)访问权限，需要重新配对。其他设备不受影响。")
        }
    }

    private func editAddress() {
        model.failed = false
        publicEditor = true
    }

    private func open(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }

    private func addressCard(_ address: BoardAddress) -> some View {
        let online = model.publicScreensError.isEmpty && (model.paired || !model.publicScreens.isEmpty)
        return HStack(spacing: 16) {
            SettingsIcon(address.local ? "wifi" : "globe", color: .blue, large: true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 12) {
                    if address.local {
                        Text(address.name).font(.headline)
                        SettingsStatus("运行中", active: true)
                    } else {
                        Menu {
                            Button("配置地址", action: editAddress)
                        } label: { Text("公网").font(.headline) }
                        .menuStyle(.borderlessButton).fixedSize().help("配置公网地址")
                        SettingsStatus(online ? "已连接" : model.publicScreensError.isEmpty ? "未配对" : "连接异常", active: online)
                    }
                }
                Text(address.url).foregroundStyle(.secondary).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle).help(address.url)
            }
            Spacer(minLength: 0)
            HStack(spacing: 14) {
                Button {
                    NSPasteboard.general.clearContents()
                    let copied = NSPasteboard.general.setString(address.url, forType: .string)
                    model.failed = !copied
                    model.message = copied ? "地址已复制" : "复制失败，请重试"
                } label: { Label("复制地址", systemImage: "doc.on.doc").frame(width: 26, height: 26) }
                .help("复制\(address.name)地址")
                Button { open(address.local ? "http://127.0.0.1:18088" : address.url) } label: {
                    Label("在本机打开", systemImage: "arrow.up.right.square").frame(width: 26, height: 26)
                }.help("在这台 Mac 上打开\(address.name)看板")
                Button { showingQR = address } label: {
                    Label("查看二维码", systemImage: "qrcode").frame(width: 26, height: 26)
                }.help("查看\(address.name)地址二维码")
            }
            .labelStyle(.iconOnly).font(.system(size: 17, weight: .medium)).foregroundStyle(.secondary)
            .buttonStyle(.plain).fixedSize()
        }
        .padding(.horizontal, 16).frame(minHeight: 84).settingsCard()
    }

    private func screenRow(_ screen: PairedScreen) -> some View {
        HStack(spacing: 12) {
            Image(systemName: screen.deviceSymbol).font(.system(size: 23)).frame(width: 30).accessibilityHidden(true)
            Text(screen.deviceName).font(.headline).lineLimit(1).help(screen.deviceName)
            Text(screen.scopeName).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 9).padding(.vertical, 3)
                .background(Color.primary.opacity(0.07), in: Capsule()).fixedSize()
            Spacer(minLength: 0)
            Toggle("允许控制", isOn: Binding(get: { pendingPermissions[screen.rowID] ?? screen.controlAllowed }, set: { allowed in
                guard pendingPermissions[screen.rowID] == nil else { return }
                pendingPermissions[screen.rowID] = allowed
                Task {
                    let saved = await model.perform(["action": "screen-permission", "scope": screen.scope, "id": screen.id, "controlAllowed": allowed])
                    // 公网权限先在本机撤销，再写入中继。即使中继请求失败，也要回读本机实际授权。
                    if !saved {
                        model.failed = true
                        model.message = "\(screen.deviceName)的控制权限未能同步，请刷新后重试。"
                    }
                    await model.loadScreens()
                    pendingPermissions[screen.rowID] = nil
                }
            }))
            .toggleStyle(.switch).fixedSize()
            .accessibilityLabel("允许\(screen.deviceName)控制此 Mac")
            .help("允许打开对话、控制音乐和执行已配置的快捷项目。关闭后仅可查看。")
            Menu {
                Button("编辑备注") { model.failed = false; editing = screen }
                Button("详细信息") { details = screen }
                Divider()
                Button("踢下线", role: .destructive) { kicking = screen }
            } label: {
                Image(systemName: "ellipsis").font(.title3.bold()).frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(screen.deviceName)的更多操作")
        }
        .frame(minHeight: 70)
        .disabled(pendingPermissions[screen.rowID] != nil)
    }
}

// 二维码只包含地址。配对码独立展示，避免凭据进入 URL、访问日志或浏览器历史。
private struct BoardQRCode: View {
    let address: String

    var body: some View {
        if let generator = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(address.utf8)]),
           let code = generator.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
           let image = CIContext().createCGImage(code, from: code.extent) {
            Image(decorative: image, scale: 1).resizable().interpolation(.none)
                .frame(width: 174, height: 174).padding(18)
                .background(.white, in: RoundedRectangle(cornerRadius: 12))
        } else {
            Text("二维码暂不可用，请直接打开看板地址。").foregroundStyle(.secondary)
        }
    }
}

private struct AddDeviceSheet: View {
    @ObservedObject var model: ControlModel
    let addresses: [BoardAddress]
    @ViewState var selectedID: String
    @Environment(\.dismiss) private var dismiss
    @ViewState private var retry = 0
    @ViewState private var code = ""
    @ViewState private var expiresAt: TimeInterval = 0
    @ViewState private var errorText = ""
    @ViewState private var copied = false
    @ViewState private var loading = false

    private var address: BoardAddress { addresses.first { $0.id == selectedID } ?? addresses[0] }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("添加设备").font(.title2.bold())
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if addresses.count > 1 {
                Picker("连接方式", selection: $selectedID) {
                    ForEach(addresses) { Text($0.name).tag($0.id) }
                }.labelsHidden().disabled(loading)
            }
            BoardQRCode(address: address.url)
            Text(address.url).textSelection(.enabled).foregroundStyle(.secondary)
            Text(address.local ? "在可信局域网内扫码，打开看板后输入配对码。" : "扫码打开公网看板，输入配对码。")
            if loading {
                ProgressView().controlSize(.small).frame(height: 60)
            } else if !code.isEmpty {
                TimelineView(.periodic(from: .now, by: 1)) { time in
                    let remaining = Int(max(0, expiresAt - time.date.timeIntervalSince1970).rounded(.up))
                    if remaining > 0 {
                        VStack(spacing: 6) {
                            Button {
                                NSPasteboard.general.clearContents()
                                copied = NSPasteboard.general.setString(code, forType: .string)
                                if !copied { errorText = "复制失败，请重试。" }
                            } label: {
                                HStack {
                                    Text(code).font(.system(size: 28, weight: .bold, design: .monospaced))
                                    Image(systemName: copied ? "checkmark" : "doc.on.doc").foregroundStyle(Color.accentColor)
                                }
                            }
                            .buttonStyle(.plain).help("复制配对码").accessibilityLabel("复制配对码 \(code)")
                            Text(String(format: "%02d:%02d 后失效，仅可使用一次", remaining / 60, remaining % 60))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                    } else {
                        Text("配对码已过期").foregroundStyle(.secondary)
                        Button("重新获取") { retry += 1 }
                    }
                }
            } else {
                Button("重试") { retry += 1 }
            }
            if !errorText.isEmpty { Text(errorText).font(.callout).foregroundStyle(.red) }
        }
        .padding(24).frame(width: 420).background(Color(nsColor: .windowBackgroundColor))
        .task(id: "\(address.local)-\(retry)") { await pair(local: address.local) }
    }

    private func request(_ parameters: [String: Any]) async throws -> [String: Any] {
        let result = try await Task.detached { try ControlModel.request(parameters) }.value
        try Task.checkCancellation()
        return result
    }

    private func screenIDs(local: Bool) async throws -> Set<String> {
        let result = try await request(["action": "screens", "scope": local ? "local" : "public"])
        if !local, let message = result["publicError"] as? String, !message.isEmpty {
            throw NSError(domain: message, code: 1)
        }
        let screens = result[local ? "localScreens" : "publicScreens"] as? [[String: Any]] ?? []
        return Set(screens.compactMap { $0["id"] as? String })
    }

    private func pair(local: Bool) async {
        loading = true
        copied = false
        errorText = ""
        code = ""
        do {
            // 首次使用公网时，签发配对码也会完成本机注册，须在读取该服务的列表之前执行。
            let result = try await request(["action": local ? "status" : "pairing-code"])
            let before = try await screenIDs(local: local)
            guard before.count < 16 else { throw NSError(domain: "已配对 16 个设备，请先移除一个设备。", code: 1) }
            guard let value = result[local ? "localPairingCode" : "code"] as? String, value.count == 8,
                  let expiry = result[local ? "localPairingExpiresAt" : "expiresAt"] as? Double,
                  expiry.isFinite, expiry > Date().timeIntervalSince1970, expiry <= 253402300799 else {
                throw NSError(domain: "未取得有效配对码，请检查连接后重试。", code: 1)
            }
            expiresAt = expiry
            code = value
            loading = false
            // 只在弹窗开启期间轮询对应范围。比较设备标识，避免原有设备被移除后数量不变而漏报。
            while Date().timeIntervalSince1970 < expiry {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                do {
                    let current = try await screenIDs(local: local)
                    if !current.isSubset(of: before) {
                        dismiss()
                        await model.refreshConnections()
                        return
                    }
                    errorText = ""
                } catch {
                    if Task.isCancelled { return }
                    errorText = "暂时无法获取配对状态，正在重试。"
                }
            }
        } catch {
            if Task.isCancelled { return }
            loading = false
            errorText = (error as NSError).domain
        }
    }
}

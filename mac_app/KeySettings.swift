import AppKit
import SwiftUI

private extension ControlModel {
    var savingKey: Bool { isWorking("key-save") || isWorking("key-delete") || isWorking("station-save") }
}

struct KeySettings: View {
    @ObservedObject var model: ControlModel
    @ViewState private var editor: KeyEditorTarget?
    @ViewState private var deleting: ManagedKey?
    @ViewState private var windowVisible = false
    @ViewState private var didLoad = false
    @ViewState private var balances = [String: KeyBalance]()

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("中转站").font(.system(size: 16, weight: .semibold))
                    Spacer()
                    if model.station == nil || !model.keysLoaded { refreshButton }
                }
                if !model.keysLoaded {
                    if model.failed {
                        Text("未能读取中转站，请刷新重试。").foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                } else {
                    stationCard
                }
            }
            if model.keysLoaded && model.station != nil {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Text("Key (\(model.keys.count))").font(.system(size: 16, weight: .semibold))
                        Spacer()
                        refreshButton
                        Button { editor = .key(nil) } label: {
                            Label("添加 Key", systemImage: "plus")
                        }.buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    VStack(spacing: 0) {
                        if model.keys.isEmpty {
                            Text("暂无 Key").foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 74)
                        }
                        ForEach(model.keys) { item in
                            if item.id != model.keys.first?.id { Divider() }
                            keyRow(item)
                        }
                    }.padding(.horizontal, 16).settingsCard()
                }
            }
        }
        .disabled(model.savingKey || !model.relayKeysEnabled)
        .sheet(item: $editor) { target in
            KeyEditor(model: model, target: target)
        }
        .alert("删除 Key？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { item in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                Task {
                    if await model.perform(["action": "key-delete", "id": item.id]) { await model.loadKeys() }
                }
            }
        } message: { item in
            Text("将从这台 Mac 删除“\(item.name)”，不会撤销服务商的 Key。")
        }
        .onAppear { checkWindow() }
        .task {
            // 先刷新已保存的站点和列表，再请求额度，避免切回页面时查询上一轮数据。
            await model.loadFeatureList(model.loadKeys)
            if !Task.isCancelled { didLoad = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in
            checkWindow()
        }
        .task(id: queryIDs) { await loadBalances() }
    }

    private var refreshButton: some View {
        Button { Task { await model.loadKeys() } } label: {
            Label("刷新列表和额度", systemImage: "arrow.clockwise")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("刷新列表和额度")
        .disabled(model.isWorking("keys"))
    }

    private var stationCard: some View {
        HStack(spacing: 14) {
            SettingsIcon("server.rack", color: .blue, large: true)
            if let station = model.station {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(station["name"] ?? "Sub2API").font(.headline).lineLimit(1)
                        if balances.values.contains(where: { $0.connected }) {
                            SettingsStatus("已连接", active: true)
                        } else if !model.keys.isEmpty && balances.count == model.keys.count {
                            SettingsStatus("查询失败", active: false)
                        }
                    }
                    Text(station["url"] ?? "").foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                Spacer()
                Button("编辑") { editor = .station }.accessibilityLabel("编辑中转站")
            } else {
                Text("尚未添加中转站").foregroundStyle(.secondary)
                Spacer()
                Button("添加中转站") { editor = .station }.buttonStyle(.borderedProminent)
            }
        }
        .padding(16).frame(minHeight: 82).settingsCard()
    }

    private func keyRow(_ item: ManagedKey) -> some View {
        HStack(spacing: 14) {
            SettingsIcon("key.fill", color: .orange)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.name).font(.headline).lineLimit(1).help(item.name)
                Text(item.maskedKey.count > 6 ? "•••• •••• " + item.maskedKey.suffix(4) : "•••• ••••")
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 12) {
                Text("剩余").foregroundStyle(.secondary)
                Text(balances[item.id]?.amount ?? "—").font(.headline).monospacedDigit()
            }
            .fixedSize()
            .help(balances[item.id]?.hint ?? "正在查询额度")
            Menu {
                Button("编辑") { editor = .key(item) }
                Button("删除", role: .destructive) { deleting = item }
            } label: {
                Image(systemName: "ellipsis").frame(width: 22, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(item.name) 的更多操作")
        }
        .frame(minHeight: 74)
    }

    private func checkWindow() {
        windowVisible = NSApp.windows.contains { WindowDockState.isMainWindow($0) && $0.isVisible && !$0.isMiniaturized }
    }

    private var queryIDs: [String] {
        guard didLoad, windowVisible, model.relayKeysEnabled, model.keysLoaded, model.station != nil,
              !model.isWorking("keys") else { return [] }
        return model.keys.map(\.id)
    }

    // 逐个读取，避免同时启动多个进程。切页、关闭功能或刷新后丢弃在途结果。
    private func loadBalances() async {
        balances.removeAll()
        for id in queryIDs {
            guard !Task.isCancelled, model.relayKeysEnabled else { return }
            let result = await Task.detached {
                try? ControlModel.request(["action": "key-usage", "id": id])
            }.value
            guard !Task.isCancelled, model.relayKeysEnabled else { return }
            balances[id] = KeyBalance(result)
        }
    }
}

private struct KeyBalance {
    let connected: Bool
    let amount: String
    let hint: String

    init(_ value: [String: Any]?) {
        guard let unit = value?["unit"] as? String, let raw = value?["remaining"] else {
            connected = false
            amount = "—"
            hint = "额度查询失败，请刷新重试"
            return
        }
        guard let remaining = raw as? Double, remaining.isFinite else {
            connected = raw is NSNull
            amount = "—"
            hint = connected ? "站点未提供剩余额度" : "额度格式不正确"
            return
        }
        connected = true
        let symbol = unit == "USD" ? "$ " : unit == "CNY" ? "¥ " : ""
        amount = symbol + remaining.formatted(.number.precision(.fractionLength(2)))
        hint = "剩余 " + amount
    }
}

private enum KeyEditorTarget: Identifiable {
    case station
    case key(ManagedKey?)

    var id: String {
        switch self {
        case .station: return "station"
        case .key(let item): return item?.id ?? "new"
        }
    }
}

private struct KeyEditor: View {
    @ObservedObject var model: ControlModel
    let target: KeyEditorTarget
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var address = ""
    @ViewState private var secret = ""
    @ViewState private var error = ""
    @ViewState private var confirmStationChange = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch target {
            case .station:
                Text(model.station == nil ? "添加中转站" : "编辑中转站").font(.title2.bold())
                TextField("中转站名称", text: $name)
                TextField("https://api.example.com", text: $address)
                Text("填写 Sub2API 的 HTTPS 根地址或以 /v1 结尾的地址。").font(.callout).foregroundStyle(.secondary)
            case .key(let item):
                Text(item == nil ? "添加 Key" : "编辑 Key").font(.title2.bold())
                TextField("备注名", text: $name)
                SecureField(item == nil ? "API Key" : "API Key（留空保留原值）", text: $secret)
                Text("Key 保存在这台 Mac 的钥匙串中。").font(.callout).foregroundStyle(.secondary)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存") {
                    if case .station = target, !model.keys.isEmpty, address != model.station?["url"] {
                        confirmStationChange = true
                    } else {
                        Task { await save(confirmed: false) }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
        }
        .textFieldStyle(.roundedBorder).padding(24).frame(width: 460).disabled(model.savingKey)
        .onAppear {
            switch target {
            case .station: name = model.station?["name"] ?? ""; address = model.station?["url"] ?? ""
            case .key(let item): name = item?.name ?? ""
            }
        }
        .confirmationDialog("更换中转站地址？", isPresented: $confirmStationChange, titleVisibility: .visible) {
            Button("确认更换地址") { Task { await save(confirmed: true) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已有 Key 将用于向新地址查询额度。请确认该地址属于这些 Key 的中转站。")
        }
    }

    private var valid: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch target {
        case .station: return !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .key(let item): return item != nil || !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func save(confirmed: Bool) async {
        guard !model.savingKey, model.relayKeysEnabled else { return }
        let saved: Bool
        switch target {
        case .station:
            saved = await model.perform(["action": "station-save", "type": "sub2api", "name": name, "url": address, "confirmAddressChange": confirmed])
        case .key(let item):
            var payload: [String: Any] = ["action": "key-save", "name": name, "key": secret.trimmingCharacters(in: .whitespacesAndNewlines)]
            if let item { payload["id"] = item.id }
            saved = await model.perform(payload)
        }
        guard saved else { error = model.message; return }
        secret = ""
        dismiss()
        await model.loadKeys()
    }
}

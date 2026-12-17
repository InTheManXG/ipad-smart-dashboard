import AppKit
import Sparkle
import SwiftUI

@MainActor final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = AppUpdater()
    @Published private(set) var status = "尚未检查更新"
    @Published private(set) var availableVersion: String?
    @Published private(set) var canCheck = false
    @Published private(set) var lastChecked: Date?
    @Published var automaticChecks = true {
        didSet { controller?.updater.automaticallyChecksForUpdates = automaticChecks }
    }
    private var controller: SPUStandardUpdaterController?
    private var observation: NSKeyValueObservation?

    var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleGetInfoString") as? String ?? "未知" }
    var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知" }

    func start() {
        guard controller == nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
            Task { @MainActor in self?.canCheck = change.newValue ?? false }
        }
        controller.startUpdater()
        automaticChecks = controller.updater.automaticallyChecksForUpdates
        lastChecked = controller.updater.lastUpdateCheckDate
        // 启动及定时检查只在发现新版时提示；没有更新时不打扰用户。
        if automaticChecks {
            status = "正在检查新版本…"
            controller.updater.checkForUpdatesInBackground()
        }
    }

    func check() {
        guard let updater = controller?.updater, updater.canCheckForUpdates else { return }
        status = "正在检查新版本…"
        // 手动检查允许重新显示被跳过的版本，也可唤回正在进行的更新窗口。
        updater.checkForUpdates()
    }

    func install() {
        // 下载、验签和原子替换均交给 Sparkle，沿用 App 退出时停止后台的流程。
        controller?.checkForUpdates(nil)
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        availableVersion = item.displayVersionString
        status = "发现新版本 \(item.displayVersionString)"
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        availableVersion = nil
        status = "当前已是最新版本"
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        status = "正在下载 \(item.displayVersionString)…"
    }

    func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) { status = "正在校验并解压更新…" }
    func updater(_ updater: SPUUpdater, didExtractUpdate item: SUAppcastItem) { status = "更新已准备好，等待安装并重启" }
    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) { status = "正在安装更新…" }
    func userDidCancelDownload(_ updater: SPUUpdater) { status = "下载已取消，可以稍后重试" }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        lastChecked = updater.lastUpdateCheckDate
        if let error = error as NSError?, error.code != SUError.noUpdateError.rawValue {
            status = "更新失败，请稍后重试（错误 \(error.code)）"
        }
    }
}

struct AboutView: View {
    @ObservedObject private var updater = AppUpdater.shared
    @ViewState private var copied = false
    @ViewState private var showingLicense = false
    private var release: String { "\(updater.version) (\(updater.build))" }

    var body: some View {
        VStack(spacing: 26) {
            VStack(spacing: 8) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 108, height: 108).accessibilityHidden(true)
                Text("iPad 控制台").font(.system(size: 22, weight: .bold))
                HStack(spacing: 10) {
                    Text("版本 \(release)").textSelection(.enabled)
                    Button {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString("iPad 控制台 " + release, forType: .string)
                    } label: {
                        Label("复制版本信息", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .labelStyle(.iconOnly).buttonStyle(.plain).help("复制版本信息")
                    .task(id: copied) {
                        guard copied else { return }
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        copied = false
                    }
                }.foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    SettingsIcon("arrow.triangle.2.circlepath", color: .blue)
                    Text(updater.status).font(.headline).textSelection(.enabled)
                        .help(updater.lastChecked.map { "上次检查 " + $0.formatted(date: .abbreviated, time: .shortened) } ?? updater.status)
                    Spacer()
                    if updater.availableVersion != nil {
                        Button("更新并重启…") { updater.install() }.buttonStyle(.borderedProminent).disabled(!updater.canCheck)
                    } else {
                        Button("检查更新") { updater.check() }.disabled(!updater.canCheck)
                    }
                }.frame(minHeight: 66)
                Divider()
                HStack(spacing: 12) {
                    SettingsIcon("clock", color: .gray)
                    Text("自动检查更新").font(.system(size: 15, weight: .medium))
                    Spacer()
                    Toggle("自动检查更新", isOn: $updater.automaticChecks)
                        .toggleStyle(.switch).labelsHidden().help("仅检查正式版，安装前会征求确认。")
                }.frame(minHeight: 66)
            }.padding(.horizontal, 16).settingsCard()
            HStack(spacing: 24) {
                Link("GitHub 项目", destination: URL(string: "https://github.com/InTheManXG/ipad-smart-dashboard")!)
                Link("更新日志", destination: URL(string: "https://github.com/InTheManXG/ipad-smart-dashboard/releases")!)
                Button("开源许可") { showingLicense = true }.buttonStyle(.link)
            }
        }
        .frame(maxWidth: .infinity)
        .task { updater.start() }
        .sheet(isPresented: $showingLicense) {
            VStack(alignment: .leading, spacing: 14) {
                Text("开源许可").font(.title2.bold())
                ScrollView {
                    Text(licenseText).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("完成") { showingLicense = false }.keyboardShortcut(.defaultAction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }.padding(24).frame(width: 510, height: 440)
        }
    }

    private var licenseText: String {
        ["LICENSE", "THIRD_PARTY_NOTICES.md", "MediaAdapter/LICENSE", "Sparkle-LICENSE"].compactMap { name -> String? in
            guard let file = Bundle.main.resourceURL?.appendingPathComponent(name) else { return nil }
            return try? String(contentsOf: file, encoding: .utf8)
        }.joined(separator: "\n\n")
    }
}

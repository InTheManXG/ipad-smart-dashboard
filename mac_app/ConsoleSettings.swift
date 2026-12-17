import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ConsoleItem: Identifiable, Equatable {
    let id: String
    let name: String
    let kind: String
    let target: String
    let shell: String
    var subscriptionScript: String = ""
    var lastUpdatedAt: TimeInterval? = nil
    var typeName: String { kind == "subscription" ? "订阅更新" : kind == "app" ? "应用" : kind == "script" ? "Shell 脚本" : "Shell 命令" }
    private static func dateFormat(_ pattern: String) -> DateFormatter {
        let format = DateFormatter()
        format.locale = Locale(identifier: "zh_CN")
        format.dateFormat = pattern
        return format
    }
    private static let today = dateFormat("'今天' HH:mm")
    private static let previous = dateFormat("yyyy/MM/dd HH:mm")
    var updateTime: String? {
        guard let value = lastUpdatedAt, value.isFinite, value > 0, value <= 253402300799 else { return nil }
        let date = Date(timeIntervalSince1970: value)
        let format = Calendar.current.isDateInToday(date) ? Self.today : Self.previous
        return format.string(from: date)
    }
}

private struct ConsoleDragSession {
    var plan: ConsoleReorderPlan
    let isGrid: Bool
    let grabOffset: CGSize
    var pointer: CGPoint
    var offset = CGSize.zero

    // 应用可以跨行换位。冻结每个格子的实际位置，换行时直接移到相邻格，避免按单一轴推算。
    private func delta(_ from: Int, _ to: Int) -> CGSize {
        CGSize(width: plan.frames[to].midX - plan.frames[from].midX,
               height: plan.frames[to].midY - plan.frames[from].midY)
    }

    func displacement(for id: String) -> CGSize {
        if id == plan.sourceID { return offset }
        guard isGrid else { return CGSize(width: 0, height: plan.displacement(for: id)) }
        guard let index = plan.ids.firstIndex(of: id) else { return .zero }
        if plan.source < index && index <= plan.destination { return delta(index, index - 1) }
        if plan.destination <= index && index < plan.source { return delta(index, index + 1) }
        return .zero
    }

    mutating func update(_ point: CGPoint, origin: CGPoint) {
        pointer = point
        let source = plan.frames[plan.source]
        let x = point.x - origin.x + grabOffset.width
        let y = point.y - origin.y + grabOffset.height
        offset = CGSize(width: isGrid ? x - source.midX : 0, height: y - source.midY)
        if isGrid {
            // 先按行、再按列取最近项。末行未填满时，拖到空白列也能排在最后。
            func distance(_ frame: CGRect) -> (CGFloat, CGFloat) { (abs(y - frame.midY), abs(x - frame.midX)) }
            for index in plan.frames.indices where distance(plan.frames[index]) < distance(plan.frames[plan.destination]) {
                plan.destination = index
            }
        } else {
            plan.update(centerY: y)
        }
    }

    mutating func land(save: Bool) {
        if !save { plan.destination = plan.source }
        offset = delta(plan.source, plan.destination)
    }
}

// 拖动排序需要屏幕外的完整槽位，因此管理页也为不可见卡片计算布局。
private struct ConsoleAppGrid: Layout {
    let height: CGFloat
    let gap: CGFloat
    private let columns = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = CGFloat((subviews.count + columns - 1) / columns)
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 600
        return CGSize(width: width, height: max(0, rows * (height + gap) - gap))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = max(0, (bounds.width + gap) / CGFloat(columns) - gap)
        for (index, view) in subviews.enumerated() {
            let x = bounds.minX + CGFloat(index % columns) * (width + gap)
            let y = bounds.minY + CGFloat(index / columns) * (height + gap)
            view.place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                       proposal: ProposedViewSize(width: width, height: height))
        }
    }
}

private struct ConsoleFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

@MainActor struct ConsoleSettings: View {
    @ObservedObject var model: ControlModel
    @ViewState private var preview = false
    @ViewState private var editor = false
    @ViewState private var editing: ConsoleItem?
    @ViewState private var deleting: ConsoleItem?
    @ViewState private var geometry: [String: CGRect] = [:]
    @ViewState private var drag: ConsoleDragSession?
    @ViewState private var settling = false
    @ViewState private var cancelledUntilRelease = false
    @ViewState private var icons: [String: NSImage] = [:]
    @GestureState private var gestureActive = false
    private let spring = Animation.interactiveSpring(response: 0.26, dampingFraction: 0.88)
    private var listBusy: Bool {
        model.isWorking("console-list") || model.isWorking("console-move") ||
        model.isWorking("console-delete") || model.isWorking("console-save")
    }

    private func cacheIcons() {
        let paths = Set(model.consoleItems.filter { $0.kind == "app" }.map(\.target))
        guard paths != Set(icons.keys) else { return }
        // 拖动逐帧重算布局时复用图标，避免同步读取应用资源。
        icons = Dictionary(uniqueKeysWithValues: paths.map { ($0, icons[$0] ?? NSWorkspace.shared.icon(forFile: $0)) })
    }
    private func move(_ id: String, to target: ConsoleItem) {
        guard !listBusy, id != target.id else { return }
        let original = model.consoleItems
        let slots = original.indices.filter { original[$0].kind == target.kind }
        var items = slots.map { original[$0] }
        guard let source = items.firstIndex(where: { $0.id == id }),
              let destination = items.firstIndex(where: { $0.id == target.id }) else { return }
        items.insert(items.remove(at: source), at: destination)
        var preview = original
        for (slot, item) in zip(slots, items) { preview[slot] = item }
        model.consoleItems = preview
        Task {
            let saved = await model.perform(["action": "console-move", "id": id, "targetID": target.id], success: "顺序已保存")
            if !saved && model.consoleItems == preview {
                withAnimation(spring) { model.consoleItems = original }
            }
        }
    }
    private func updateDrag(_ pointer: CGPoint) {
        guard var session = drag, !settling else { return }
        session.update(pointer, origin: geometry["content"]?.origin ?? .zero)
        drag = session
    }
    private func finishDrag(save: Bool) {
        guard var session = drag, !settling else { return }
        session.land(save: save)
        settling = true
        drag = session
        Task {
            // shortcut: macOS 13 缺少动画完成回调，按落位时长延迟交接；提高最低系统版本后改用完成回调。
            try? await Task.sleep(nanoseconds: 260_000_000)
            // 卡片落稳后再交换真实布局与位移，两个位置完全重合，避免松手时重建拖放快照。
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if save, let targetID = session.plan.targetID,
                   let target = model.consoleItems.first(where: { $0.id == targetID }) {
                    move(session.plan.sourceID, to: target)
                }
                drag = nil; settling = false
            }
        }
    }
    private func reorderGesture(_ item: ConsoleItem, items: [ConsoleItem]) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("consoleViewport"))
            .updating($gestureActive) { _, active, _ in active = true }
            .onChanged { value in
                guard !listBusy, !settling, !cancelledUntilRelease else { return }
                if drag == nil {
                    guard let plan = ConsoleReorderPlan(sourceID: item.id, ids: items.map(\.id), frames: geometry, spacing: 0) else { return }
                    let origin = geometry["content"]?.origin ?? .zero
                    let frame = plan.frames[plan.source]
                    let grab = CGSize(width: frame.midX + origin.x - value.startLocation.x,
                                      height: frame.midY + origin.y - value.startLocation.y)
                    drag = ConsoleDragSession(plan: plan, isGrid: item.kind == "app", grabOffset: grab, pointer: value.location)
                }
                guard drag?.plan.sourceID == item.id else { return }
                updateDrag(value.location)
            }
            .onEnded { value in
                guard let session = drag, session.plan.sourceID == item.id, !settling else { return }
                updateDrag(value.location)
                let center = value.location.y - (geometry["content"]?.minY ?? 0) + session.grabOffset.height
                let inside = (geometry["viewport"]?.contains(value.location) ?? false) &&
                    center >= session.plan.frames.first!.minY && center <= session.plan.frames.last!.maxY
                finishDrag(save: inside && !cancelledUntilRelease)
            }
    }
    private var scrollDirection: Int {
        guard let session = drag, !settling, let viewport = geometry["viewport"] else { return 0 }
        let top = geometry["content"]?.minY ?? 0
        if session.pointer.y < 36, session.plan.frames.first!.minY + top < 0 { return -1 }
        if session.pointer.y > viewport.height - 36, session.plan.frames.last!.maxY + top > viewport.height { return 1 }
        return 0
    }
    private func autoscroll(_ proxy: ScrollViewProxy, direction: Int) async {
        while !Task.isCancelled, direction != 0, scrollDirection == direction, let session = drag {
            let top = geometry["content"]?.minY ?? 0, height = geometry["viewport"]?.height ?? 0
            let indices = Array(session.plan.frames.indices)
            let next = direction > 0
                ? indices.first { session.plan.frames[$0].maxY + top > height + 1 }
                : indices.reversed().first { session.plan.frames[$0].minY + top < -1 }
            guard let next else { return }
            withAnimation(.linear(duration: 0.15)) {
                proxy.scrollTo(session.plan.ids[next], anchor: direction > 0 ? .bottom : .top)
            }
            do { try await Task.sleep(nanoseconds: 160_000_000) } catch { return }
        }
    }
    private func dragHandle(_ item: ConsoleItem, items: [ConsoleItem]) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 12, weight: .medium)).foregroundStyle(.tertiary)
            .frame(width: 24, height: item.kind == "app" ? 24 : 40)
            .contentShape(Rectangle()).help("拖动以调整同组顺序")
            .accessibilityLabel("拖动排序 " + item.name)
            .accessibilityAction(named: Text("移到前一位")) {
                if let index = items.firstIndex(where: { $0.id == item.id }), index > 0 {
                    withAnimation(spring) { move(item.id, to: items[index - 1]) }
                }
            }
            .accessibilityAction(named: Text("移到后一位")) {
                if let index = items.firstIndex(where: { $0.id == item.id }), index + 1 < items.count {
                    withAnimation(spring) { move(item.id, to: items[index + 1]) }
                }
            }
            .highPriorityGesture(reorderGesture(item, items: items))
    }

    private func itemMenu(_ item: ConsoleItem) -> some View {
        Menu {
            Button("编辑…") { editing = item }
            Button(item.kind == "command" ? "复制命令" : item.kind == "subscription" ? "复制脚本路径" : "复制路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.kind == "subscription" ? item.subscriptionScript : item.target, forType: .string)
            }
            Divider()
            Button("删除…", role: .destructive) { deleting = item }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 15, weight: .bold))
                .foregroundStyle(.secondary).frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(item.name + "的更多操作").help("更多操作")
        .disabled(listBusy || drag != nil)
    }

    private var panel: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(.secondary.opacity(0.22)))
    }

    @ViewBuilder private func card(_ item: ConsoleItem, items: [ConsoleItem]) -> some View {
        if item.kind == "app" {
            VStack(spacing: 3) {
                appIcon(item, size: 59)
                Text(item.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(panel)
            .overlay(alignment: .top) {
                HStack {
                    dragHandle(item, items: items)
                    Spacer()
                    itemMenu(item)
                }.padding(7)
            }
            .help(item.name + "\n" + item.target)
        } else {
            HStack(spacing: 9) {
                dragHandle(item, items: items)
                actionIcon(item, size: 28)
                Text(item.name).font(.system(size: 14, weight: .medium))
                    .lineLimit(1).help(item.name + "\n" + item.target)
                Spacer(minLength: 0)
                if item.kind == "subscription", let time = item.updateTime {
                    Text(time + " 更新").font(.callout).foregroundStyle(.secondary).fixedSize()
                }
                itemMenu(item)
            }
            .padding(.horizontal, 13).frame(height: 50)
            .background(Color(nsColor: .controlBackgroundColor).opacity(drag == nil ? 0 : 1), in: RoundedRectangle(cornerRadius: 12))
            .overlay(alignment: .bottom) {
                if item.id != items.last?.id { Divider().padding(.horizontal, 17) }
            }
        }
    }

    private func row(_ item: ConsoleItem, items: [ConsoleItem]) -> some View {
        let source = drag?.plan.sourceID == item.id
        let lifted = source && !settling
        let offset = drag?.displacement(for: item.id) ?? .zero
        return ZStack {
            card(item, items: items)
                .scaleEffect(lifted ? 1.01 : 1)
                .shadow(color: .black.opacity(lifted ? 0.16 : 0), radius: lifted ? 10 : 0, y: lifted ? 4 : 0)
                .offset(offset)
                .animation(source ? (settling ? .easeOut(duration: 0.18) : nil) : spring, value: offset)
                .animation(.easeOut(duration: 0.14), value: lifted)
        }
        .background(GeometryReader { proxy in
            Color.clear.preference(key: ConsoleFrames.self, value: [item.id: proxy.frame(in: .named("consoleRows"))])
        })
        .frame(maxWidth: .infinity).zIndex(source ? 1 : 0).id(item.id)
    }

    private var groups: [[ConsoleItem]] {
        ["app", "script", "command", "subscription"].map { kind in
            model.consoleItems.filter { $0.kind == kind }
        }.filter { !$0.isEmpty }
    }

    private var management: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if model.consoleItems.isEmpty && !model.isWorking("console-list") {
                        Text("暂无快捷项目").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 40)
                    }
                    ForEach(groups, id: \.first?.kind) { items in
                        if let first = items.first {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(first.typeName).font(.system(size: 16, weight: .semibold)).padding(.leading, 2)
                                if first.kind == "app" {
                                    ConsoleAppGrid(height: 106, gap: 12) {
                                        ForEach(items) { item in row(item, items: items) }
                                    }
                                } else {
                                    VStack(spacing: 0) {
                                        ForEach(items) { item in row(item, items: items) }
                                    }
                                    .background(panel)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 3).padding(.horizontal, 1)
                .coordinateSpace(name: "consoleRows")
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: ConsoleFrames.self, value: ["content": geometry.frame(in: .named("consoleViewport"))])
                })
            }
            .coordinateSpace(name: "consoleViewport")
            .background(GeometryReader { geometry in
                Color.clear.preference(key: ConsoleFrames.self, value: ["viewport": CGRect(origin: .zero, size: geometry.size)])
            })
            .onPreferenceChange(ConsoleFrames.self) { frames in
                geometry = frames
                if let session = drag, !settling { updateDrag(session.pointer) }
            }
            .task(id: scrollDirection) { await autoscroll(proxy, direction: scrollDirection) }
        }
    }

    @ViewBuilder private func appIcon(_ item: ConsoleItem, size: CGFloat) -> some View {
        if let image = icons[item.target] {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                .frame(width: size, height: size).accessibilityHidden(true)
        } else {
            Image(systemName: "app").font(.system(size: size * 0.7))
                .frame(width: size, height: size).foregroundStyle(.secondary)
        }
    }

    private func actionIcon(_ item: ConsoleItem, size: CGFloat, tint: Color = .white) -> some View {
        let subscription = item.kind == "subscription"
        let colors = subscription
            ? [Color(red: 0.54, green: 0.48, blue: 1), Color(red: 0.37, green: 0.29, blue: 0.93)]
            : [Color(red: 0.29, green: 0.32, blue: 0.38), Color(red: 0.13, green: 0.15, blue: 0.20)]
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        return Image(systemName: subscription ? "arrow.triangle.2.circlepath" : item.kind == "command" ? "chevron.right.2" : "terminal")
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(tint).frame(width: size, height: size)
            .background(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.15))).accessibilityHidden(true)
    }

    private func previewBadge(_ title: String, refresh: Bool = false) -> some View {
        HStack(spacing: 4) {
            if refresh { Image(systemName: "arrow.clockwise") }
            Text(title)
        }
        .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(red: 0.73, green: 0.71, blue: 1))
        .frame(width: 60, height: 24)
        .background(Color.indigo.opacity(0.22), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }

    private func previewTile(_ item: ConsoleItem, index: Int, scale: CGFloat) -> some View {
        let app = item.kind == "app"
        let name = Text(item.name).lineLimit(1).help(item.name)
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return Group {
            if app {
                VStack(spacing: 2) {
                    appIcon(item, size: 63 * scale)
                    name
                }
            } else {
                HStack(spacing: 10) {
                    actionIcon(item, size: 36 * scale, tint: item.kind == "subscription" ? .white : index.isMultiple(of: 2) ? .mint : .cyan)
                    name
                    Spacer(minLength: 0)
                    if item.kind == "subscription" {
                        if let time = item.updateTime {
                            Text("上次更新　" + time).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                        }
                        previewBadge("更新")
                    } else {
                        Text("执行").font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                    }
                }
            }
        }
        .font(.system(size: 12, weight: .medium)).padding(.horizontal, 14 * scale)
        .frame(maxWidth: .infinity).frame(height: (app ? 99 : 63) * scale)
        .background(Color(white: 0.16), in: shape)
        .overlay(shape.strokeBorder(.white.opacity(0.07)))
    }

    // 预览只复用当前内存中的展示数据和图标，不绑定实际刷新、运行或更新动作。
    private func previewContent(scale: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15 * scale) {
                HStack {
                    Text("快捷控制台").font(.system(size: 20 * scale, weight: .bold))
                    Spacer()
                    previewBadge("刷新", refresh: true)
                }
                if model.consoleItems.isEmpty {
                    Text("暂无快捷项目").foregroundStyle(.secondary)
                }
                ForEach(groups, id: \.first?.kind) { items in
                    if let first = items.first {
                        let count = first.kind == "app" ? 4 : first.kind == "subscription" ? 1 : 2
                        VStack(alignment: .leading, spacing: 9 * scale) {
                            Text(first.typeName).font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.85))
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10 * scale), count: count), spacing: 10 * scale) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                    previewTile(item, index: index, scale: scale)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 24 * scale).padding(.vertical, 19 * scale)
        }
        .scrollIndicators(.automatic)
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
    }

    private var tablet: some View {
        GeometryReader { proxy in
            let width = max(1, min(proxy.size.width - 10, proxy.size.height * 1.55 - 18, 760))
            let shape = RoundedRectangle(cornerRadius: width * 0.039, style: .continuous)
            previewContent(scale: width / 664)
                .padding(.top, 4).padding(.bottom, 15)
                .frame(width: width, height: width / 1.55)
                .background(LinearGradient(colors: [Color(white: 0.11), Color(white: 0.075)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .clipShape(shape)
                .overlay(shape.strokeBorder(.black, lineWidth: 4))
                .overlay(alignment: .bottom) {
                    Capsule().fill(.white.opacity(0.75)).frame(width: width * 0.225, height: 3).padding(.bottom, 11)
                }
                .shadow(color: .black.opacity(0.20), radius: 12, y: 9)
                .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            Picker("视图", selection: $preview) {
                Text("项目管理").tag(false)
                Text("iPad 预览").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(.large).fixedSize()
            Spacer()
            if !preview {
                Button { Task { await model.loadConsole() } } label: {
                    Label("刷新列表", systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly).buttonStyle(.borderless).help("刷新列表")
                Button { editor = true } label: {
                    Label("添加项目", systemImage: "plus")
                }.buttonStyle(.borderedProminent).controlSize(.large)
            }
        }
        .frame(height: 34).disabled(listBusy || drag != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            toolbar
            if preview { tablet }
            else { management }
        }
        .task {
            await model.loadFeatureList(model.loadConsole)
            cacheIcons()
        }
        .onChange(of: model.consoleItems) { _ in cacheIcons() }
        .onChange(of: gestureActive) { active in
            if !active {
                cancelledUntilRelease = false
                if drag != nil && !settling { finishDrag(save: false) }
            }
        }
        .onExitCommand {
            if drag != nil && !settling { cancelledUntilRelease = true; finishDrag(save: false) }
        }
        .onDisappear { if !settling { drag = nil } }
        .sheet(isPresented: $editor) { ConsoleItemEditor(model: model, item: nil) }
        .sheet(item: $editing) { item in ConsoleItemEditor(model: model, item: item) }
        .alert("删除快捷项目？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("取消", role: .cancel) { deleting = nil }
            Button("删除", role: .destructive) {
                guard let item = deleting else { return }; deleting = nil
                Task {
                    if await model.perform(["action": "console-delete", "id": item.id], success: "快捷项目已删除") {
                        await model.loadConsole()
                    }
                }
            }
        } message: { Text("只移除控制台入口，不删除应用或脚本文件；已经启动的任务会继续运行。") }
    }
}

struct ConsoleItemEditor: View {
    @ObservedObject var model: ControlModel
    let item: ConsoleItem?
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name: String
    @ViewState private var kind: String
    @ViewState private var target: String
    @ViewState private var shell: String
    @ViewState private var subscriptionScript: String
    @ViewState private var allSubscriptions: Bool
    init(model: ControlModel, item: ConsoleItem?) {
        self.model = model; self.item = item
        _name = ViewState(initialValue: item?.name ?? "")
        _kind = ViewState(initialValue: item?.kind ?? "app")
        _target = ViewState(initialValue: item?.target ?? "")
        _shell = ViewState(initialValue: item?.shell ?? "/bin/zsh")
        _subscriptionScript = ViewState(initialValue: item?.subscriptionScript ?? "")
        _allSubscriptions = ViewState(initialValue: item?.target == "all" || item == nil)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(item == nil ? "添加快捷项目" : "编辑快捷项目").font(.title2.bold())
            TextField("显示名称", text: $name).textFieldStyle(.roundedBorder)
            Picker("类型", selection: $kind) {
                Text("应用").tag("app")
                Text("脚本文件").tag("script")
                Text("Shell 命令").tag("command")
                Text("订阅更新").tag("subscription")
            }.pickerStyle(.segmented).onChange(of: kind) { _ in
                target = kind == "subscription" ? "all" : ""
                if kind == "subscription" { allSubscriptions = true; shell = "/usr/bin/python3" }
                else { shell = "/bin/zsh" }
            }
            if kind == "subscription" {
                HStack {
                    TextField("订阅脚本绝对路径", text: $subscriptionScript).textFieldStyle(.roundedBorder)
                    Button("选择脚本…") { chooseFile(subscription: true) }
                }
                HStack {
                    TextField("解释器绝对路径，例如 /usr/bin/python3", text: $shell).textFieldStyle(.roundedBorder)
                    Button("选择解释器…") { chooseInterpreter() }
                }
                Toggle("更新全部订阅", isOn: $allSubscriptions).onChange(of: allSubscriptions) { all in target = all ? "all" : "" }
                if !allSubscriptions { TextField("订阅 ID", text: $target).textFieldStyle(.roundedBorder) }
                Text("脚本需支持 sync（全部）或 sync --id 订阅ID（单项）。以脚本目录为工作目录，校验与失败回滚由所选脚本负责；路径和参数仅存本机。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if kind == "command" {
                Text("Shell 命令").font(.headline)
                TextEditor(text: $target).font(.system(.body, design: .monospaced)).frame(height: 130)
                    .border(Color.secondary.opacity(0.3)).accessibilityLabel("Shell 命令内容")
            } else {
                HStack {
                    TextField(kind == "app" ? "应用路径（.app）" : "Shell 脚本路径", text: $target).textFieldStyle(.roundedBorder)
                    Button("选择文件…") { chooseFile() }
                }
            }
            if kind == "script" || kind == "command" {
                Picker("解释器", selection: $shell) {
                    Text("zsh").tag("/bin/zsh"); Text("bash").tag("/bin/bash")
                }
                Text("点击网页项目后，会以当前 Mac 用户身份执行。请使用无需交互输入的 Shell 脚本或命令；路径和命令内容只保存在本机。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.failed { Text(model.message).foregroundStyle(.red) }
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("保存") {
                    var body: [String: Any] = ["action": "console-save", "name": name, "kind": kind, "target": target, "shell": shell]
                    if kind == "subscription" { body["subscriptionScript"] = subscriptionScript }
                    if let item { body["id"] = item.id }
                    Task {
                        if await model.perform(body, success: "快捷项目已保存") {
                            await model.loadConsole()
                            dismiss()
                        }
                    }
                }.buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (kind == "subscription" && (subscriptionScript.isEmpty || shell.isEmpty)))
            }
        }.padding(24).frame(width: 540).disabled(model.isWorking("console-save") || model.isWorking("console-list"))
    }
    private func chooseFile(subscription: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        if kind == "app" && !subscription { panel.allowedContentTypes = [.applicationBundle]; panel.directoryURL = URL(fileURLWithPath: "/Applications") }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if subscription { subscriptionScript = url.path } else { target = url.path }
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            name = kind == "app" ? appDisplayName(url.path) : url.deletingPathExtension().lastPathComponent
        }
    }
    private func chooseInterpreter() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/usr/bin")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        shell = url.path
    }
}

import SwiftUI

private extension ControlModel {
    // 两组预览都要读取目标布局的偏好，即使当前选中的是其他布局或简洁样式。
    func previewStyle(for layout: String) -> (cover: Bool, background: Bool) {
        switch layout {
        case "priority": return (musicPriorityAppleStyleEnabled, musicPriorityBackgroundEnabled)
        case "full": return (musicAppleStyleEnabled, true)
        default: return (musicModernStyleEnabled, musicModernBackgroundEnabled)
        }
    }
}

struct MusicLayoutPicker: View {
    @ObservedObject var model: ControlModel

    var body: some View {
        HStack(spacing: 14) {
            option("standard", "标准", "任务在上，音乐在下")
            option("priority", "音乐优先", "音乐在上，任务在下")
            option("full", "全屏音乐", "左右滑动切换任务页和音乐页")
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("看板布局")
    }

    private func option(_ layout: String, _ title: String, _ hint: String) -> some View {
        let style = model.previewStyle(for: layout)
        return MusicPreviewButton(title: title, hint: hint, selected: model.musicLayout == layout) {
            model.setMusicLayout(layout)
        } preview: {
            MusicLayoutPreview(layout: layout, cover: style.cover, colored: style.cover && style.background,
                               skip: model.musicSkipEnabled, translation: model.musicTranslationEnabled,
                               phonetic: model.musicPhoneticEnabled)
        }
    }
}

struct MusicStylePicker: View {
    @ObservedObject var model: ControlModel

    var body: some View {
        HStack(spacing: 14) {
            Text("音乐样式").fixedSize()
            Spacer(minLength: 0)
            option("简洁", "歌词居中，播放控制分列两侧", cover: false)
            if model.musicLayout == "standard" {
                option("现代", "左侧显示封面和播放控制，右侧显示歌词", cover: true)
            } else {
                option("Apple Music", "适用于所有播放器。音乐优先和全屏音乐分别保存样式。", cover: true)
            }
        }
        .buttonStyle(.plain)
    }

    private func option(_ title: String, _ hint: String, cover: Bool) -> some View {
        let layout = model.musicLayout
        let style = model.previewStyle(for: layout)
        return MusicPreviewButton(title: title, hint: hint, selected: style.cover == cover) {
            model.setMusicStyle(cover, for: layout)
        } preview: {
            MusicLayoutPreview(layout: layout, cover: cover, colored: cover && style.background,
                               skip: model.musicSkipEnabled, translation: model.musicTranslationEnabled,
                               phonetic: model.musicPhoneticEnabled, playerOnly: true)
        }
        // 全屏预览保留横屏比例，宽度与小窗口上方的布局卡片对齐。
        .frame(maxWidth: layout == "full" ? 180 : 240)
    }
}

private struct MusicPreviewButton<Preview: View>: View {
    let title: String
    let hint: String
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let preview: () -> Preview

    var body: some View {
        let outline = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button {
            guard !selected else { return }
            action()
        } label: {
            VStack(spacing: 7) {
                preview()
                    .frame(maxWidth: 240)
                    .clipShape(outline)
                    .overlay(outline.strokeBorder(selected ? Color.accentColor : .primary.opacity(0.16),
                                                  lineWidth: selected ? 2 : 1))
                HStack(spacing: 4) {
                    if selected { Image(systemName: "checkmark.circle.fill") }
                    Text(title).fontWeight(selected ? .semibold : .regular)
                }
                .foregroundStyle(selected ? Color.accentColor : .primary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(hint)
    }
}

// 仅用示例内容绘制横屏看板。关闭同步时也能预设布局，无需加载网页、任务或播放器数据。
private struct MusicLayoutPreview: View {
    let layout: String
    let cover: Bool
    let colored: Bool
    let skip: Bool
    let translation: Bool
    let phonetic: Bool
    var playerOnly = false

    var body: some View {
        let standard = layout == "standard", full = layout == "full"
        let dashboard = CGRect(x: 0, y: 0, width: 240, height: 150)
        // 两组预览共用同一套坐标。样式选择仅截取播放器，全屏页保留任务灯。
        let panel = full ? dashboard : standard ? CGRect(x: 6, y: 98, width: 228, height: 46)
            : CGRect(x: 6, y: 22, width: 228, height: 81)
        let viewport = playerOnly ? panel : dashboard
        Canvas { context, size in
            context.scaleBy(x: size.width / viewport.width, y: size.height / viewport.height)
            context.translateBy(x: -viewport.minX, y: -viewport.minY)
            let dark = Color(white: 0.16)
            let ink = colored ? Color.white : dark
            let paper = Color(red: 0.93, green: 0.94, blue: 0.96)
            let status: [Color] = [.orange, .blue, .green]

            func block(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color, radius: CGFloat = 2) {
                context.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: radius), with: .color(color))
            }
            func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ font: CGFloat, _ color: Color, anchor: UnitPoint = .center) {
                context.draw(Text(text).font(.system(size: font, weight: .semibold)).foregroundColor(color),
                             at: CGPoint(x: x, y: y), anchor: anchor)
            }
            func symbol(_ name: String, _ x: CGFloat, _ y: CGFloat, _ side: CGFloat, _ color: Color) {
                var image = context.resolve(Image(systemName: name))
                image.shading = .color(color)
                let scale = side / max(image.size.width, image.size.height)
                let w = image.size.width * scale, h = image.size.height * scale
                context.draw(image, in: CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h))
            }
            func progress(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat) {
                block(x, y, width, 2, ink.opacity(0.2))
                block(x, y, width * 0.43, 2, ink.opacity(0.85))
            }

            if !full && !playerOnly {
                block(0, 0, 240, 150, paper)
                block(9, 5, 12, 12, .blue, radius: 3)
                symbol("display", 15, 11, 9, .white)
                label("iPad 控制台", 25, 11, 8, dark, anchor: .leading)
                for y: CGFloat in [7, 13] {
                    block(104, y, 43, 2.5, dark.opacity(0.12))
                    block(104, y, y == 7 ? 31 : 24, 2.5, .indigo)
                }
                block(194, 9, 4, 4, .green)
                label("10:24", 216, 11, 8, dark)
                let top: CGFloat = standard ? 22 : 108
                block(6, top, 228, standard ? 71 : 36, .white, radius: 5)
                label("任务现场", 14, top + 10, 8, dark, anchor: .leading)
                for index in 0..<(standard ? 3 : 1) {
                    let y = top + 22 + CGFloat(index) * 16
                    block(15, y, 5, 5, status[index], radius: 2.5)
                    block(26, y, [86, 65, 100][index], 5, dark.opacity(0.23))
                    block(200, y, 24, 5, status[index].opacity(0.45))
                }
            }

            let tint = Gradient(colors: [Color(red: 0.52, green: 0.27, blue: 0.39), .indigo, Color(red: 0.09, green: 0.14, blue: 0.32)])
            context.fill(Path(roundedRect: panel, cornerRadius: full ? 0 : 5), with: colored
                         ? .linearGradient(tint, startPoint: panel.origin, endPoint: CGPoint(x: 240, y: panel.maxY)) : .color(.white))

            let mid = panel.midY
            if cover {
                let side: CGFloat = standard ? 33 : full ? 69 : 42
                let x: CGFloat = standard ? 13 : 57 - side / 2
                let y = standard ? mid - side / 2 : panel.minY + (full ? 16 : 6)
                let art = CGRect(x: x, y: y, width: side, height: side)
                let sunset = Gradient(colors: [.orange, .pink, .indigo])
                context.fill(Path(roundedRect: art, cornerRadius: 4), with: .linearGradient(sunset, startPoint: art.origin, endPoint: CGPoint(x: art.maxX, y: art.maxY)))
                symbol("music.note", art.midX, art.midY, side * 0.53, .white)
                let left = standard ? art.maxX + 6 : x
                let titleY = standard ? mid - 10 : art.maxY + (full ? 9 : 6)
                label("夏日海岸", left, titleY, full ? 10 : 7, ink, anchor: .leading)
                progress(left, titleY + (full ? 10 : 6), standard ? 44 : side)
                let controls = standard ? ["arrow.counterclockwise", "backward.end.fill", "play.fill", "forward.end.fill"]
                    : (skip ? ["gobackward"] : []) + ["backward.end.fill", "play.fill", "forward.end.fill"] + (skip ? ["goforward"] : [])
                let step = (standard ? 44 : side) / CGFloat(controls.count)
                for (i, name) in controls.enumerated() {
                    symbol(name, left + (CGFloat(i) + 0.5) * step, titleY + (full ? 24 : 16), full ? 10 : 7, ink)
                }
            } else {
                label("夏日海岸", 120, panel.minY + (full ? 18 : 8), full ? 11 : 8, ink)
                progress(85, panel.minY + (full ? 29 : 14), 70)
                for (name, x) in [("backward.end.fill", 21), ("arrow.counterclockwise", 37), ("play.fill", 203), ("forward.end.fill", 219)] {
                    symbol(name, CGFloat(x), mid, standard ? 8 : 11, ink)
                }
            }
            if full {
                for i in 0..<3 { block((cover ? 45 : 108) + CGFloat(i) * 10, 135, 4, 4, [Color.yellow, .green, .blue][i]) }
            }

            // 紧凑播放栏优先保留当前句，附加行只占用歌词区域，不覆盖进度条。
            let compact = standard && !cover
            let center: CGFloat = cover ? (standard ? 168 : 175) : 120
            let font: CGFloat = full ? 14 : standard ? 9 : 11
            let line = mid + (cover ? -3 : 2)
            let gap: CGFloat = full ? 23 : standard ? 10 : 14
            if !compact { label("晚霞落在海面", center, line - gap, font * 0.75, ink.opacity(0.42)) }
            label("海风吹过长街", center, line, font, ink)
            var detailY = line + font
            if translation {
                label("A breeze down the street", center, detailY, font * 0.53, ink.opacity(0.85))
                detailY += font * 0.7
            }
            if phonetic {
                label("hǎi fēng chuī guò cháng jiē", center, detailY, font * 0.53, ink.opacity(0.85))
                detailY += font * 0.7
            }
            let next = max(line + gap, detailY + font * 0.24)
            if next < panel.maxY - 5 { label("听见夏天的声音", center, next, font * 0.75, ink.opacity(0.42)) }
        }
        .aspectRatio(viewport.width / viewport.height, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

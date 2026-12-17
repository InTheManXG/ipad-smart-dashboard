import SwiftUI

extension View {
    func settingsCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 1).allowsHitTesting(false))
    }
}

struct SettingsIcon: View {
    let symbol: String
    let color: Color
    let large: Bool

    init(_ symbol: String, color: Color, large: Bool = false) {
        self.symbol = symbol
        self.color = color
        self.large = large
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: large ? 24 : 16, weight: .medium))
            .foregroundStyle(large ? color : .white)
            .frame(width: large ? 44 : 28, height: large ? 44 : 28)
            .background(large ? color.opacity(0.12) : color, in: RoundedRectangle(cornerRadius: large ? 12 : 7, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct SettingsStatus: View {
    let text: String
    let active: Bool
    init(_ text: String, active: Bool) {
        self.text = text
        self.active = active
    }
    var body: some View {
        HStack(spacing: 6) {
            Circle().frame(width: 8, height: 8)
            Text(text).font(.callout.weight(.medium))
        }
        .foregroundStyle(active ? Color.green : Color.secondary)
        .fixedSize()
    }
}

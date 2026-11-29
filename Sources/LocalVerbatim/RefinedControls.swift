import SwiftUI

extension View {
    func refinedSurface(_ fill: Color, radius: CGFloat, border: Color = AppPalette.hairline) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: radius))
            .overlay {
                RoundedRectangle(cornerRadius: radius).strokeBorder(border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

struct RefinedBadge: View {
    let title: String
    var icon: String? = nil
    var foreground = Color.secondary
    var fill = AppPalette.cardSubtle

    var body: some View {
        HStack(spacing: 5) {
            if let icon { Image(systemName: icon).accessibilityHidden(true) }
            Text(title)
        }
        .uiFont(10, weight: .medium)
        .foregroundStyle(foreground)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(fill, in: Capsule())
    }
}

struct RefinedCapsuleButtonStyle: ButtonStyle {
    var fill = AppPalette.cardSubtle
    var foreground = Color.primary
    var hoverFill = AppPalette.card
    var hoverForeground: Color? = nil
    var border = Color.clear
    var horizontal: CGFloat = 11
    var vertical: CGFloat = 6

    func makeBody(configuration: Configuration) -> some View {
        Control(configuration: configuration, style: self)
    }

    private struct Control: View {
        let configuration: Configuration
        let style: RefinedCapsuleButtonStyle
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, style.horizontal)
                .padding(.vertical, style.vertical)
                .foregroundStyle(enabled && hovered ? style.hoverForeground ?? style.foreground : style.foreground)
                .background(enabled && hovered ? style.hoverFill : style.fill, in: Capsule())
                .overlay { Capsule().strokeBorder(style.border, lineWidth: 1).allowsHitTesting(false) }
                .contentShape(Capsule())
                .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.48)
                .onHover { hovered = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: hovered)
        }
    }
}

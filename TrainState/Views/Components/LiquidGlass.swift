import SwiftUI

// MARK: - GlassEffectContainer Wrapper

/// Wraps content in GlassEffectContainer on iOS 26+ for improved glass rendering performance.
/// Use when multiple glass cards coexist (e.g. in a ScrollView) to avoid staggered "load in" appearance.
struct GlassEffectContainerWrapper<Content: View>: View {
    var spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

// MARK: - Defer Until Active Modifier

// MARK: - Glass Card Modifier

/// Reusable modifier for Liquid Glass cards with iOS 26+ fallback.
/// Use on any card-style view for consistent glass appearance.
enum GlassCardProminence {
    case elevated
    case regular
}

struct GlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat
    var isInteractive: Bool
    var prominence: GlassCardProminence
    var showsShadow: Bool

    init(
        cornerRadius: CGFloat = ViewConstants.cardCornerRadius,
        isInteractive: Bool = false,
        prominence: GlassCardProminence = .elevated,
        showsShadow: Bool = true
    ) {
        self.cornerRadius = cornerRadius
        self.isInteractive = isInteractive
        self.prominence = prominence
        self.showsShadow = showsShadow
    }

    func body(content: Content) -> some View {
        // Native iOS inset-grouped card: solid grouped fill, continuous corners,
        // no heavy border. A faint hairline keeps it visible on plain backgrounds.
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
                    .shadow(
                        color: .black.opacity(showsShadow && prominence == .elevated && colorScheme != .dark ? 0.04 : 0),
                        radius: 8,
                        x: 0,
                        y: 2
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04), lineWidth: 0.5)
            )
    }
}

extension View {
    /// Applies Liquid Glass styling on iOS 26+, material fallback on earlier versions.
    func glassCard(
        cornerRadius: CGFloat = ViewConstants.cardCornerRadius,
        isInteractive: Bool = false,
        prominence: GlassCardProminence = .elevated,
        showsShadow: Bool = true
    ) -> some View {
        modifier(
            GlassCardModifier(
                cornerRadius: cornerRadius,
                isInteractive: isInteractive,
                prominence: prominence,
                showsShadow: showsShadow
            )
        )
    }

    /// Wraps content in GlassEffectContainer on iOS 26+ to improve glass rendering performance
    /// and avoid staggered "load in" when multiple glass elements appear together.
    func glassEffectContainer(spacing: CGFloat = 16) -> some View {
        GlassEffectContainerWrapper(spacing: spacing) { self }
    }

}

#Preview {
    VStack(spacing: 16) {
        Text("Glass Preview")
            .font(.headline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .glassCard()

        Text("Secondary card")
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .glassCard(isInteractive: false)
    }
    .padding()
    .glassEffectContainer(spacing: 16)
}

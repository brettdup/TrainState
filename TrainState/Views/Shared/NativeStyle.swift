import SwiftUI

// MARK: - Native iOS building blocks
//
// Small, shared pieces for the "Native iOS" look: solid type badges,
// a segmented capsule filter bar, and prominent round toolbar buttons
// that use Liquid Glass on iOS 26 and fall back to bordered styles before it.

/// A solid, type-coloured rounded square with a white SF Symbol, like the icons in Settings.
struct WorkoutTypeBadge: View {
    let systemImage: String
    let tint: Color
    var size: CGFloat = 40

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(tint.gradient)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: systemImage)
                    .font(.system(size: size * 0.45, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

/// A grouped-style stat: small caption label above a large rounded value.
struct NativeStat: View {
    let label: String
    let value: String
    var tint: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.title3, design: .rounded, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// One option in a segmented capsule bar.
struct NativeSegmentChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background {
                    if isSelected {
                        Capsule()
                            .fill(Color(.systemBackground))
                            .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.borderless)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The capsule track that holds `NativeSegmentChip`s.
struct NativeSegmentTrack<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                content()
            }
            .padding(3)
            .background(Color(.tertiarySystemFill), in: Capsule())
        }
    }
}

extension View {
    /// Round, filled toolbar button: Liquid Glass prominent on iOS 26, bordered prominent before.
    @ViewBuilder
    func nativeProminentCircleButton() -> some View {
        if #available(iOS 26, *) {
            self
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
        } else {
            self
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
        }
    }

    /// Large, full-width primary action: Liquid Glass prominent on iOS 26, bordered prominent before.
    @ViewBuilder
    func nativePrimaryActionButton() -> some View {
        if #available(iOS 26, *) {
            self
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
        } else {
            self
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
        }
    }

    /// Secondary action: Liquid Glass on iOS 26, bordered before.
    @ViewBuilder
    func nativeSecondaryActionButton() -> some View {
        if #available(iOS 26, *) {
            self
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
        } else {
            self
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
        }
    }
}

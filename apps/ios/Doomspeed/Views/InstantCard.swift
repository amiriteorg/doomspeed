import DoomCore
import SwiftUI

/// An answer that was worked out on the phone. It has a picture only if the picture says something that the words don't.
struct InstantCard: View {
    /// Leaves room for the prompt while the keyboard is up, also on the smallest iPhone.
    private var picture: CGFloat { type.isAccessibilitySize ? 120 : 190 }

    let instant: Instant

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @ScaledMetric(relativeTo: .largeTitle) private var headline: CGFloat = 56

    var body: some View {
        let isDark = scheme == .dark, look = CardStyle(instant.scene, isDark: isDark)
        VStack(alignment: .leading, spacing: 2) {
            if instant.scene.hasPicture {
                ParticleField(scene: instant.scene, isDark: isDark, reducesMotion: reducesMotion).frame(height: picture).padding(.bottom, instant.headline.isEmpty ? 0 : 8)
            }
            if case .emoji(let emoji) = instant.scene { Text(emoji).font(.system(size: picture * 0.8)) }
            if !instant.headline.isEmpty { Text(instant.headline).font(.system(size: headline, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.4) }
            if !instant.detail.isEmpty { Text(instant.detail).font(.subheadline).foregroundStyle(look.secondaryText) }
        }
        .foregroundStyle(look.text)
        .padding(look.isGround ? 20 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(look.isGround ? Color(look.background) : .clear, in: .rect(cornerRadius: Theme.panel, style: .continuous))
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.describe(instant))
        .accessibilityIdentifier("instant")
    }

    private static func describe(_ instant: Instant) -> String {
        switch instant.scene {
        case .surface(let expression): "Plot of \(expression)"
        case .emoji(let emoji): "Drawing of \(emoji)"
        default: instant.plainText
        }
    }
}

extension Instant.Scene {
    /// A number is its own picture, and so is an emoji. A colour fills the card.
    var hasPicture: Bool { switch self { case .globe, .clock, .surface: true; default: false } }
}

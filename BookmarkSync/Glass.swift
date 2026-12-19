import SwiftUI

/// Liquid Glass where the system has it (macOS 26), plain materials and buttons before that.
extension View {
    @ViewBuilder func glass(in shape: some InsettableShape) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape).overlay { shape.strokeBorder(.separator) }
        }
    }

    @ViewBuilder func glassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26, *) {
            if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        }
    }

    /// Turns a symbol round and round.
    @ViewBuilder func spins() -> some View {
        if #available(macOS 15, *) { symbolEffect(.rotate, options: .repeat(.continuous)) } else { symbolEffect(.pulse) }
    }

    /// A bar that content scrolls under, with the system's scroll edge effect where there is one.
    @ViewBuilder func topBar(@ViewBuilder _ bar: () -> some View) -> some View {
        if #available(macOS 26, *) {
            safeAreaBar(edge: .top, spacing: 0, content: bar)
        } else {
            safeAreaInset(edge: .top, spacing: 0) { bar().background(.bar) }
        }
    }
}

/// Glass shapes inside that are closer together than `spacing` flow into one.
struct GlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        if #available(macOS 26, *) { GlassEffectContainer(spacing: spacing) { content } } else { content }
    }
}

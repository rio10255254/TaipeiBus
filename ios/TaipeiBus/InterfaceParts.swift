import SwiftUI
import TransitCore

// What every screen is built from: glass, sizes, and how a button answers a finger.

// Native Liquid Glass follows system appearance and accessibility preferences on iOS 26.
// Earlier systems keep the same control shapes with the system material.
private struct PhoneGlassBackground<S: Shape>: ViewModifier {
    @Environment(\.liveSettings) private var live
    let shape: S
    /// Interactive glass reacts to touches itself, so it is only used on a single
    /// control. Groups of buttons keep plain glass and let each button take its tap.
    private let reactsToTouch: Bool
    /// Glass with an id flows out of, and back into, its neighbours in the same glass
    /// container as controls appear, leave or change size, instead of fading on its own.
    private let glassID: String?
    private let namespace: Namespace.ID?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var interactive: Bool {
#if DEBUG
        // Tap checks compare the same control with and without glass that answers touches itself.
        if ProcessInfo.processInfo.arguments.contains("--test-static-glass") { return false }
#endif
        return reactsToTouch
    }
    init(shape: S, interactive: Bool = true, glassID: String? = nil, namespace: Namespace.ID? = nil) {
        self.shape = shape; reactsToTouch = interactive; self.glassID = glassID; self.namespace = namespace
    }
    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency || live.appearance.solidSurfaces {
            content.background(Color(uiColor: .systemBackground), in: shape)
        } else if #available(iOS 26.0, *) {
            if let glassID, let namespace {
                content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
                    .glassEffectID(glassID, in: namespace)
            } else {
                content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            }
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }

}

extension View {
    func phoneGlass<S: Shape>(in shape: S, interactive: Bool = true) -> some View { modifier(PhoneGlassBackground(shape: shape, interactive: interactive)) }
    /// Glass that morphs with the other glass of its container (iOS 26) when controls come and go.
    func phoneGlass<S: Shape>(in shape: S, id: String, namespace: Namespace.ID) -> some View {
        modifier(PhoneGlassBackground(shape: shape, glassID: id, namespace: namespace))
    }
}

struct PhoneGlassGroup<Content: View>: View {
    @Environment(\.liveSettings) private var live
    private let content: Content
    private let spacing: CGFloat
    /// Glass shapes closer than `spacing` blend into one Liquid Glass surface.
    init(spacing: CGFloat = 3, @ViewBuilder content: () -> Content) { self.spacing = spacing; self.content = content() }
    @ViewBuilder var body: some View {
        if #available(iOS 26.0, *) { GlassEffectContainer(spacing: spacing) { content } }
        else { content }
    }
}

/// One spacing system for every screen, so fields, cards, chips and rows line up and breathe the
/// same way. Values are points before the live spacing scale.
enum Metrics {
    /// Side margin of a page or panel.
    static let margin: CGFloat = 16
    /// Between related controls in a group (a field and the card under it).
    static let gap: CGFloat = 12
    /// Between items inside a control (chips in a row, icon and text).
    static let tight: CGFloat = 8
    /// Before a new titled section.
    static let section: CGFloat = 24
    /// Inside a field or row, from its edge to its icon; list rows use it too so icons line up.
    static let inset: CGFloat = 14
    /// Width of the leading icon column in fields and rows.
    static let icon: CGFloat = 24
    /// Text fields and single-line controls.
    static let field: CGFloat = 52
    /// List rows with a title and a subtitle.
    static let row: CGFloat = 56
    /// Chips and small capsules; still a comfortable tap with their padding.
    static let chip: CGFloat = 36
    static let fieldRadius = MapChrome.Corner.row.rawValue
    static let cardRadius = MapChrome.Corner.panel.rawValue
}

struct PhonePressStyle: ButtonStyle {
    @Environment(\.liveSettings) private var live
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { InterfaceMotion.reduced(systemReduceMotion) }
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle()).scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(reduceMotion ? nil : InterfaceMotion.press, value: configuration.isPressed)
    }
}

func distanceLabel(_ meters: Double) -> String {
    meters >= 1_000 ? String(format: "%.1f km", meters / 1_000) : "\(Int(meters.rounded())) m"
}

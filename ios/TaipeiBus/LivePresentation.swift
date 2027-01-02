import SwiftUI
import UIKit
import TransitCore

private struct LiveSettingsEnvironmentKey: EnvironmentKey {
    static let defaultValue = LiveSettings.defaults
}
extension EnvironmentValues {
    var liveSettings: LiveSettings {
        get { self[LiveSettingsEnvironmentKey.self] }
        set { self[LiveSettingsEnvironmentKey.self] = newValue }
    }
}
extension UIColor {
    convenience init(liveHex: String) {
        let value = UInt32(liveHex.dropFirst(), radix: 16) ?? 0x007AFF
        self.init(red: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
                  blue: CGFloat(value & 255) / 255, alpha: 1)
    }
    /// Contrast with white, as WCAG measures it.
    private var contrastWithWhite: CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: nil)
        func linear(_ value: CGFloat) -> CGFloat { value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
        return 1.05 / (0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b) + 0.05)
    }
    /// The same colour deep enough to reach `contrast` with white. Orange turns towards red on the
    /// way down, as the system's own high-contrast orange does, rather than into brown.
    func deepened(toContrast contrast: CGFloat) -> UIColor {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
        guard getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil) else { return self }
        var color = self
        for _ in 0..<80 where color.contrastWithWhite < contrast {
            if (0.066...0.14).contains(hue) { hue = max(0.066, hue - 0.0035) }
            brightness *= 0.985
            color = UIColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1)
        }
        return color
    }
}
extension Color {
    /// One colour per hex value: a fresh dynamic UIColor never equals the last one, so tints and
    /// accents made anew on every update read to SwiftUI and UIKit as a change each time.
    private static let liveHexLock = NSLock()
    nonisolated(unsafe) private static var liveHexColors: [String: Color] = [:]
    init(liveHex: String) {
        Color.liveHexLock.lock(); defer { Color.liveHexLock.unlock() }
        if let known = Color.liveHexColors[liveHex] { self = known; return }
        let made = Color.dynamic(liveHex: liveHex)
        Color.liveHexColors[liveHex] = made
        self = made
    }
    /// The theme colour for letters and symbols. Bright orange on the light sheets measured under 2:1,
    /// lost in daylight; in light mode it deepens until it reads, in dark mode it stays as it is.
    init(accentInk hex: String) {
        self = Color.toned("ink:" + hex) { dark in dark ? nil : UIColor(liveHex: hex).deepened(toContrast: 5.2) }
    }
    /// The theme colour under white letters, in both modes.
    init(accentFill hex: String) {
        self = Color.toned("fill:" + hex) { _ in UIColor(liveHex: hex).deepened(toContrast: 3.2) }
    }
    /// The brand's own fill, for screens outside the remote appearance settings (the assistant).
    static let accentFill = Color(accentFill: "#FF9500")
    fileprivate static func toned(_ key: String, _ tone: @escaping (_ dark: Bool) -> UIColor?) -> Color {
        liveHexLock.lock()
        if let known = liveHexColors[key] { liveHexLock.unlock(); return known }
        liveHexLock.unlock()
        let bright = adaptive(liveHex: String(key.drop { $0 != "#" })), light = tone(false), dark = tone(true)
        let made = Color(uiColor: UIColor { traits in
            (traits.userInterfaceStyle == .dark ? dark : light) ?? bright.resolvedColor(with: traits)
        })
        liveHexLock.lock(); defer { liveHexLock.unlock() }
        liveHexColors[key] = made
        return made
    }
    private static func dynamic(liveHex: String) -> Color { Color(uiColor: adaptive(liveHex: liveHex)) }
    private static func adaptive(liveHex: String) -> UIColor {
        UIColor { traits in
            let base = UIColor(liveHex: liveHex)
            guard traits.userInterfaceStyle == .dark else { return base }
            if liveHex.uppercased() == "#007AFF" { return UIColor.systemBlue.resolvedColor(with: traits) }
            if liveHex.uppercased() == "#FF9500" { return UIColor.systemOrange.resolvedColor(with: traits) }
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            base.getRed(&r, green: &g, blue: &b, alpha: &a)
            return UIColor(red: r + (1-r)*0.18, green: g + (1-g)*0.18, blue: b + (1-b)*0.18, alpha: a)
        }
    }
}
/// What a measure of the design becomes at the reader's text size.
private enum TextGrowth {
    static func scaled(_ value: CGFloat, as style: UIFont.TextStyle, at size: DynamicTypeSize) -> CGFloat {
        UIFontMetrics(forTextStyle: style).scaledValue(for: value, compatibleWith: UITraitCollection(preferredContentSizeCategory: size.contentSizeCategory))
    }
    static func style(_ style: Font.TextStyle) -> UIFont.TextStyle {
        switch style {
        case .largeTitle: return .largeTitle
        case .title: return .title1
        case .title2: return .title2
        case .title3: return .title3
        case .headline: return .headline
        case .subheadline: return .subheadline
        case .callout: return .callout
        case .footnote: return .footnote
        case .caption: return .caption1
        case .caption2: return .caption2
        default: return .body
        }
    }
}
private struct LiveFontModifier: ViewModifier {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let style: Font.TextStyle
    let weight: Font.Weight
    let design: Font.Design
    func body(content: Content) -> some View {
        let uiStyle = TextGrowth.style(style)
        let base = UIFont.preferredFont(forTextStyle: uiStyle, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
        let size = TextGrowth.scaled(base * CGFloat(live.appearance.textScale), as: uiStyle, at: dynamicTypeSize)
        return content.font(.system(size: size, weight: weight, design: design))
    }
}
/// The place of a symbol beside text. It grows with the text, or the symbol would lie over its neighbours; but only to the
/// first of the accessibility sizes, as from there on the words need the width more than their picture does.
private struct SymbolFrameModifier: ViewModifier {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let width: CGFloat
    let height: CGFloat?
    let style: Font.TextStyle
    func body(content: Content) -> some View {
        let growth = max(1, TextGrowth.scaled(100 * CGFloat(live.appearance.textScale), as: TextGrowth.style(style), at: min(dynamicTypeSize, .accessibility1)) / 100)
        content.dynamicTypeSize(...DynamicTypeSize.accessibility1).frame(width: width * growth, height: height.map { $0 * growth })
    }
}
extension DynamicTypeSize {
    var contentSizeCategory: UIContentSizeCategory {
        switch self {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        @unknown default: return .large
        }
    }
}
extension View {
    func liveFont(_ style: Font.TextStyle, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(LiveFontModifier(style: style, weight: weight, design: design))
    }
    /// The width, or the disc, a symbol has beside its text; `style` is the one the symbol is drawn in.
    func symbolFrame(_ width: CGFloat, _ height: CGFloat? = nil, as style: Font.TextStyle = .body) -> some View {
        modifier(SymbolFrameModifier(width: width, height: height, style: style))
    }
    /// The small explanation under a list's section. Said out loud, because a sheet's first one was at times drawn like a heading, large and bold.
    func sectionNote() -> some View {
        liveFont(.footnote).foregroundStyle(MapChrome.secondaryText).textCase(nil)
    }
}

/// Animate discrete interface changes without animating every GPS or countdown update.
enum InterfaceMotion {
    static func reduced(_ system: Bool) -> Bool {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--test-reduce-motion") { return true }
#endif
        return system
    }
    /// A finger on a control: quick to press in, a touch of give on release.
    static let press = Animation.spring(response: 0.24, dampingFraction: 0.74)
    /// Floating map controls, chips and cards that appear, move or change size.
    static let chrome = Animation.spring(response: 0.38, dampingFraction: 0.86)
    /// Sheets and panels that change height or page.
    static let panel = Animation.spring(response: 0.42, dampingFraction: 0.9)
    /// Text, symbols and colours that change in place.
    static let content = Animation.smooth(duration: 0.28)
}

/// Whether decorative motion that never stops (a turning orb, a glow, a breathing ring, a loading
/// pulse) may run. In Low Power Mode or once the phone runs hot it holds still, as the map drops to
/// 60 Hz then; Reduce Motion stills it too (`ContinuousMotion` adds that). Motion that answers a
/// touch (a press, a transition, one bounce) is short and always allowed.
@MainActor
final class MotionBudget: ObservableObject {
    static let shared = MotionBudget()
    /// True while the phone asks apps to save energy or cool down, or the map is dropping frames.
    @Published private(set) var conserving = MotionBudget.evaluate()
    private var observers: [NSObjectProtocol] = []
    /// Until when measured frame drops keep the decoration still; it comes back on its own.
    private var stutterUntil = Date.distantPast
    private var resume: Task<Void, Never>?
    /// The map's display pacing over the last minute. Every iPhone keeps the full design; only
    /// when frames are actually being dropped does the never-ending decoration rest for a few
    /// minutes, giving the main thread back to the map and the trip.
    func notePacing(frames: Int, delayed: Int) {
        guard frames > 120, Double(delayed) / Double(frames) > 0.08 else { return }
        stutterUntil = Date().addingTimeInterval(180)
        refresh()
        resume?.cancel()
        resume = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(181))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }
    private init() {
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in MotionBudget.shared.refresh() }
            })
        }
    }
    nonisolated private static func evaluate() -> Bool {
#if DEBUG
        // Measurements compare the same screen with its never-ending decoration held still.
        if ProcessInfo.processInfo.arguments.contains("--test-still-decor") { return true }
#endif
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }
    func refresh() {
        let value = Self.evaluate() || Date() < stutterUntil
        if value != conserving { conserving = value }
    }
}

/// What this iPhone is, for the diagnostics that tell how the app runs on each model. Nothing here
/// lowers the design by model name; the budget above reacts to what is measured on the phone.
enum DeviceProfile {
    /// The hardware identifier, such as iPhone17,3 (the simulator reports the model it stands for).
    static let model: String = {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }()
    /// The A-series generation: iPhone11,x is A12 through iPhone18,x for A19.
    static let chip: Int? = {
        guard model.hasPrefix("iPhone"), let major = Int(model.dropFirst(6).prefix(while: \.isNumber)) else { return nil }
        return major + 1
    }()
    static let memoryGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())
    /// One line for the shared diagnostics: model, chip, memory, screen rate and system.
    static var summary: String {
        "device=\(model) chip=\(chip.map { "A\($0)" } ?? "?") memory_gb=\(memoryGB) max_hz=\(UIScreen.main.maximumFramesPerSecond) ios=\(UIDevice.current.systemVersion)"
    }
}

/// Hands its content whether never-ending decorative motion may run right now: not with Reduce
/// Motion, in Low Power Mode or on a hot phone. The content holds still and keeps its colours.
struct ContinuousMotion<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @ObservedObject private var budget = MotionBudget.shared
    private let content: (Bool) -> Content
    init(@ViewBuilder content: @escaping (_ running: Bool) -> Content) { self.content = content }
    var body: some View { content(!InterfaceMotion.reduced(systemReduceMotion) && !budget.conserving) }
}
private struct SmoothChange<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { InterfaceMotion.reduced(systemReduceMotion) }
    let value: Value
    func body(content: Content) -> some View {
        content.contentTransition(reduceMotion ? .identity : .opacity)
            .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: value)
    }
}
extension View {
    func smoothChanges<Value: Equatable>(_ value: Value) -> some View { modifier(SmoothChange(value: value)) }
    /// Rolls the digits when `value` changes. A content transition alone does nothing for
    /// data updates that arrive outside an animation, so this supplies the animation too.
    func liveNumericText<Value: Equatable>(_ value: Value, countsDown: Bool = false) -> some View {
        modifier(LiveNumericText(value: value, countsDown: countsDown))
    }
    func secondaryAction() -> some View {
        modifier(NativeActionSurface(prominent: false)).buttonBorderShape(.capsule).controlSize(.small)
    }
    func primaryAction() -> some View { modifier(NativeActionSurface(prominent: true)).buttonBorderShape(.capsule) }
    func readableMapSurface() -> some View { modifier(ReadableMapSurface()) }
}
private struct LiveNumericText<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    let value: Value
    let countsDown: Bool
    func body(content: Content) -> some View {
        let reduced = InterfaceMotion.reduced(systemReduceMotion)
        content.contentTransition(reduced ? .identity : .numericText(countsDown: countsDown))
            .animation(reduced ? nil : .smooth(duration: 0.35), value: value)
    }
}

/// The app's haptic vocabulary. Browsing stays a light selection tick so the firmer
/// patterns keep their meaning during a trip.
///
/// Each generator is made on first use, kept, and primed again after it fires, so a run of
/// taps (keys, pages, a trip's stages) lands on a Taptic Engine that is already awake instead
/// of spinning one up every time. Every caller is on the main thread.
enum Haptics {
    nonisolated(unsafe) private static var selector: UISelectionFeedbackGenerator?
    nonisolated(unsafe) private static var notifier: UINotificationFeedbackGenerator?
    nonisolated(unsafe) private static var impacts: [UIImpactFeedbackGenerator.FeedbackStyle: UIImpactFeedbackGenerator] = [:]
    private static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle, intensity: CGFloat = 1) {
        let generator = impacts[style] ?? UIImpactFeedbackGenerator(style: style)
        impacts[style] = generator
        generator.impactOccurred(intensity: intensity); generator.prepare()
    }
    private static func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        let generator = notifier ?? UINotificationFeedbackGenerator()
        notifier = generator
        generator.notificationOccurred(type); generator.prepare()
    }
    /// Picking a stop, route, bus, key, page or map mode.
    static func selection() {
        let generator = selector ?? UISelectionFeedbackGenerator()
        selector = generator
        generator.selectionChanged(); generator.prepare()
    }
    /// A deliberate step: starting a trip, boarding, alighting, a changed station, or starting
    /// and finishing a spoken request.
    static func stage() { impact(.medium) }
    /// Something finished: the destination reached, or a spoken trip planned.
    static func success() { notify(.success) }
    /// Something needs attention: the assistant could not continue, a search found nothing.
    static func warning() { notify(.warning) }
    /// The microphone opened.
    static func listening() { impact(.soft, intensity: 0.9) }
    /// The sentence was heard and is being understood.
    static func heard() { impact(.rigid, intensity: 0.7) }
    /// A question for the rider, such as consent to go online.
    static func prompt() { impact(.light) }
    /// A trip or a walk put away before its end: softer than a stage, so it never reads as arriving.
    static func ended() { impact(.soft, intensity: 0.6) }
    /// Something switched on or off in place: a favourite, the alighting reminder, following a bus.
    static func toggle(_ on: Bool) { if on { impact(.light, intensity: 0.8) } else { selection() } }
}

extension View {
    /// Swaps one SF Symbol for the next with the system Replace effect (Magic Replace from iOS 18,
    /// so a slash or a badge draws onto the same glyph), and animates the colour that comes with
    /// it. Symbol changes from data updates arrive outside an animation, so this supplies one.
    func symbolSwap<Value: Equatable>(_ value: Value) -> some View { modifier(SymbolSwap(value: value)) }
    /// One bounce of the symbols inside when `value` changes: the visible echo of a tap or of a
    /// moment worth noticing, such as arriving.
    func symbolBounce<Value: Equatable>(_ value: Value) -> some View { modifier(SymbolBounce(value: value)) }
    /// A soft ring that keeps breathing out of the view while `active`: a bus about to arrive, the
    /// rider's stop coming next. `cornerRadius` nil follows a circle or capsule. With Reduce Motion,
    /// in Low Power Mode or on a hot phone the ring holds still and the colour alone says it.
    func attentionPulse(_ active: Bool, color: Color, cornerRadius: CGFloat? = nil) -> some View {
        modifier(AttentionPulse(active: active, color: color, cornerRadius: cornerRadius))
    }
}
private struct SymbolSwap<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    let value: Value
    @ViewBuilder func body(content: Content) -> some View {
        if InterfaceMotion.reduced(systemReduceMotion) {
            content.contentTransition(.identity)
        } else if #available(iOS 18.0, *) {
            content.contentTransition(.symbolEffect(.replace.magic(fallback: .replace)))
                .animation(InterfaceMotion.content, value: value)
        } else {
            content.contentTransition(.symbolEffect(.replace)).animation(InterfaceMotion.content, value: value)
        }
    }
}
private struct SymbolBounce<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    let value: Value
    @ViewBuilder func body(content: Content) -> some View {
        if InterfaceMotion.reduced(systemReduceMotion) { content }
        else { content.symbolEffect(.bounce, value: value) }
    }
}
private struct AttentionPulse: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let active: Bool
    let color: Color
    /// nil: a circle or capsule.
    let cornerRadius: CGFloat?
    func body(content: Content) -> some View {
        ContinuousMotion { running in
            content.background {
                if active {
                    PulseRing(color: UIColor(color), cornerRadius: cornerRadius, running: running, dark: colorScheme == .dark)
                        .transition(.opacity)
                }
            }
        }
    }
}

/// The attention ring, drawn and animated by Core Animation. Once added, the animation runs in
/// the render server: it costs the app no work per frame, keeps its pace while the main thread is
/// busy planning or decoding, and asks for no more than 60 Hz on a 120 Hz screen.
private struct PulseRing: UIViewRepresentable {
    let color: UIColor
    let cornerRadius: CGFloat?
    let running: Bool
    let dark: Bool
    func makeUIView(context: Context) -> PulseRingView { PulseRingView() }
    func updateUIView(_ view: PulseRingView, context: Context) {
        view.configure(color: color.resolvedColor(with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light)),
                       cornerRadius: cornerRadius, running: running)
    }
}

final class PulseRingView: UIView {
    private let ring = CAShapeLayer()
    private var cornerRadius: CGFloat?
    private var running = false
    private static let key = "attention-pulse"
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        ring.fillColor = nil
        ring.lineWidth = 2
        layer.addSublayer(ring)
        // Returning from the background, Core Animation may have dropped a repeating animation.
        NotificationCenter.default.addObserver(self, selector: #selector(returnedToForeground),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func returnedToForeground() { applyMotion() }
    func configure(color: UIColor, cornerRadius: CGFloat?, running: Bool) {
        ring.strokeColor = color.cgColor
        let reshape = cornerRadius != self.cornerRadius
        self.cornerRadius = cornerRadius
        if running != self.running { self.running = running; applyMotion() }
        if reshape { setNeedsLayout() }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        ring.frame = bounds
        // Still, the ring sits just outside the mark; moving, it starts on its edge.
        let rect = running ? bounds : bounds.insetBy(dx: -3, dy: -3)
        let radius = cornerRadius.map { $0 + (running ? 0 : 3) } ?? min(rect.width, rect.height) / 2
        ring.path = UIBezierPath(roundedRect: rect, cornerRadius: radius).cgPath
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { applyMotion() }
    }
    private func applyMotion() {
        setNeedsLayout()
        guard running, window != nil else {
            ring.removeAnimation(forKey: Self.key)
            ring.opacity = running ? 0 : 0.8
            return
        }
        ring.opacity = 0
        guard ring.animation(forKey: Self.key) == nil else { return }
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 1; grow.toValue = 1.32
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.85; fade.toValue = 0
        let pulse = CAAnimationGroup()
        pulse.animations = [grow, fade]
        pulse.duration = 1.3
        pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
        pulse.repeatCount = .infinity
        pulse.isRemovedOnCompletion = false
        pulse.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        ring.add(pulse, forKey: Self.key)
    }
}

private struct NativeActionSurface: ViewModifier {
    @Environment(\.liveSettings) private var live
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let prominent: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            if prominent { content.buttonStyle(.glassProminent).tint(Color(accentFill: live.appearance.accentColor)) }
            else { content.buttonStyle(.glass) }
        } else {
            if prominent { content.buttonStyle(.borderedProminent).tint(Color(accentFill: live.appearance.accentColor)) }
            else { content.buttonStyle(.bordered) }
        }
    }
}

/// A switch is a filled shape: in the colour for letters it turned brown. Set on each switch, because a sheet
/// hands its own tint down over a style set further out.
private struct AccentSwitch: ViewModifier {
    @Environment(\.liveSettings) private var live
    func body(content: Content) -> some View { content.tint(Color(accentFill: live.appearance.accentColor)) }
}
extension View {
    func accentSwitch() -> some View { modifier(AccentSwitch()) }
}

private struct ReadableMapSurface: ViewModifier {
    @Environment(\.liveSettings) private var live
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.foregroundStyle(.primary)
            .background(Color(uiColor: .secondarySystemBackground).opacity(0.97), in: live.shape(.label))
            .overlay { live.shape(.label).stroke(Color.primary.opacity(scheme == .dark ? 0.18 : 0.09), lineWidth: 0.7) }
            .shadow(color: .black.opacity(scheme == .dark ? 0.3 : 0.12), radius: 9, y: 3)
    }
}

/// Published English names keep their Chinese sign text visible as a smaller
/// second line. Route/stop identifiers and search keys never change language.
struct BilingualName: View {
    @Environment(\.liveSettings) private var live
    let chinese: String
    let english: String
    init(_ station: Station) { chinese = station.name; english = station.englishName }
    init(_ stop: BusStop) { chinese = stop.name; english = stop.englishName }
    init(chinese: String, english: String) { self.chinese = chinese; self.english = english }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(live.language == .english && !english.isEmpty ? english : chinese)
            if live.language == .english, !english.isEmpty, english != chinese {
                Text(chinese).liveFont(.caption).foregroundStyle(Color(uiColor: .secondaryLabel))
            }
        }.accessibilityElement(children: .combine).smoothChanges(live.language)
    }
}

/// Taipei route families keep their published sign colours so a badge, its map
/// line and the navigation banner read as the same route at a glance. Every
/// tint keeps white text at 4.5:1 or better.
enum RouteTint {
    static let general = "#1F6FD1"
    static func hex(for name: String) -> String {
        let metro = ["文湖線":"#b57a25", "板南線":"#0a59ae", "淡水信義線":"#d90023", "松山新店線":"#107547", "中和新蘆線":"#f5a818", "環狀線":"#fedb00", "三鶯線":"#47C1E1",
            "紅線":"#E20B65", "橘線":"#FAA73F", "環狀輕軌":"#5BA83B", "綠線":"#84BD00", "Red Line":"#E20B65", "Orange Line":"#FAA73F", "Circular Light Rail":"#5BA83B", "Green Line":"#84BD00",
            "Wenhu Line":"#b57a25", "Bannan Line":"#0a59ae", "Tamsui-Xinyi Line":"#d90023", "Songshan-Xindian Line":"#107547", "Zhonghe-Xinlu Line":"#f5a818", "Circular Line":"#fedb00", "Sanying Line":"#47C1E1",
            "機場捷運普通車":"#8246AF", "機場捷運直達車":"#8246AF", "淡海輕軌":"#E63A1E", "安坑輕軌":"#9E925E", "貓空纜車":"#4E8A3C", "旗津渡輪":"#0B6E99", "Cijin Ferry":"#0B6E99",
            "Airport MRT Commuter":"#8246AF", "Airport MRT Express":"#8246AF", "Danhai Light Rail":"#E63A1E", "Ankeng Light Rail":"#9E925E", "Maokong Gondola":"#4E8A3C"]
        if let color = metro[name] ?? train(name)?.color { return color }
        let value = name.trimmingCharacters(in: .whitespaces)
        let lower = value.lowercased()
        func starts(_ chinese: String, _ english: String) -> Bool { value.hasPrefix(chinese) || lower.hasPrefix(english) }
        if starts("紅", "red") { return "#C62828" }
        if starts("藍", "blue") { return "#1A4E9C" }
        if starts("棕", "brown") { return "#8A5A2B" }
        if starts("綠", "green") { return "#1B7F38" }
        if starts("橘", "orange") { return "#C25E00" }
        if starts("黃", "yellow") { return "#8F6C00" }
        if starts("小", "minibus") || (lower.hasPrefix("s") && value.dropFirst().first?.isNumber == true) { return "#0F7C80" }
        if value.contains("幹線") || lower.contains("metro bus") { return "#6E3FA3" }
        return general
    }
    /// 「自強3000 125」: the kind of train and its number.
    static func train(_ name: String) -> RailTrainKind? {
        let parts = name.split(separator: " ")
        guard parts.count >= 2, parts.last!.first!.isNumber else { return nil }
        let kind = parts.dropLast().joined(separator: " ")
        return RailTrainKind.allCases.first { $0.name == kind || $0.englishName == kind }
    }
    static func color(for name: String) -> Color { Color(liveHex: hex(for: name)) }
    static func darkInk(for name: String) -> Bool {
        ["中和新蘆線","環狀線","三鶯線","Zhonghe-Xinlu Line","Circular Line","Sanying Line","橘線","綠線","Orange Line","Green Line","安坑輕軌","Ankeng Light Rail"].contains(name)
    }
    static func signInk(for name: String) -> Color { darkInk(for: name) ? .black : .white }
    /// The route colour for words: 環狀線's yellow or 中捷綠線's lime cannot be read on a light sheet as they are.
    static func ink(for name: String) -> Color {
        Color.toned("route:" + hex(for: name)) { UIColor(liveHex: $0 ? mapHex(for: name, dark: true) : hex(for: name)).deepened(toContrast: $0 ? 1 : 5) }
    }
    /// The route colour for lines and symbols on a sheet, lifted in dark mode to stay readable.
    static func accent(for name: String) -> Color {
        Color(uiColor: UIColor { UIColor(liveHex: mapHex(for: name, dark: $0.userInterfaceStyle == .dark)) })
    }
    /// Map lines draw on a dark basemap in dark mode, so lift them toward white.
    /// The railways' own tracks on the map, 高鐵 orange and 台鐵 slate.
    static func railHex(highSpeed: Bool, dark: Bool) -> String {
        highSpeed ? mapHex(for: "高鐵 1", dark: dark) : dark ? "#8D99AB" : "#55647A"
    }
    static func mapHex(for name: String, dark: Bool) -> String {
        guard dark else { return hex(for: name) }
        let base = UIColor(liveHex: hex(for: name))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        base.getRed(&r, green: &g, blue: &b, alpha: &a)
        func channel(_ value: CGFloat) -> Int { Int(((value + (1 - value) * 0.32) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", channel(r), channel(g), channel(b))
    }
}

/// Shared measurements for the Apple Maps style cards, banners and controls.
enum MapChrome {
    /// Corner radii, largest to smallest. A surface nested in another takes a
    /// smaller step so the two curves stay close to concentric across the padding.
    enum Corner: CGFloat {
        /// Floating trip cards and banners.
        case card = 26
        /// Glass bars, place cards and grouped blocks in a sheet.
        case panel = 22
        /// Callouts and notices that sit on the map itself.
        case label = 18
        /// Search fields, list groups, rows and tiles inside a card or sheet.
        case row = 14
        /// Route badges, keys and icon tiles.
        case badge = 10
        case badgeCompact = 7
    }
    static let controlSize: CGFloat = 48
    static let walkingLight = "#1F6FD1"
    static let walkingDark = "#5AA2FF"
    /// Readable on the light and dark trip surfaces, including small arrival and wait labels.
    static let secondaryText = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(liveHex: "#C8CDD6") : UIColor(liveHex: "#535862") })
    static let destructive = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(liveHex: "#FF6961") : UIColor(liveHex: "#C4151C") })
    static let positive = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(liveHex: "#5EDB86") : UIColor(liveHex: "#1A7F37") })
    /// Apple Maps' green Go action, dark enough for white text.
    static let go = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(liveHex: "#23813F") : UIColor(liveHex: "#1E7F3C") })
    static let caution = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(liveHex: "#FFB340") : UIColor(liveHex: "#B35900") })
}

extension MapChrome {
    /// The continuous rounded shape for `corner` at its design size, for views that do not
    /// follow the remote appearance settings (the assistant screens, sheets of system text).
    static func shape(_ corner: Corner) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: corner.rawValue, style: .continuous)
    }
}
extension LiveSettings {
    /// The continuous rounded shape for `corner`, scaled by the remote corner setting.
    func shape(_ corner: MapChrome.Corner) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: radius(corner), style: .continuous)
    }
    /// The radius of `corner`, scaled by the remote corner setting.
    func radius(_ corner: MapChrome.Corner) -> CGFloat { corner.rawValue * CGFloat(appearance.cornerScale) }
}

/// Filled or tinted capsule actions used by the trip cards, matching the
/// large rounded buttons in Apple Maps place cards and navigation.
struct MapActionStyle: ButtonStyle {
    @Environment(\.liveSettings) private var live
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    var prominent = false
    var tint: Color? = nil
    func makeBody(configuration: Configuration) -> some View {
        // The accent marks the one thing to press now; everything else on the card stays neutral.
        let color = tint ?? Color.primary
        let fill = tint ?? (prominent ? Color(accentFill: live.appearance.accentColor) : Color.primary)
        let reduced = InterfaceMotion.reduced(systemReduceMotion)
        return configuration.label
            .foregroundStyle(prominent ? Color.white : color)
            .background(prominent ? AnyShapeStyle(fill) : AnyShapeStyle(fill.opacity(tint == nil ? 0.08 : 0.13)), in: Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.42)
            .scaleEffect(configuration.isPressed && !reduced ? 0.97 : 1)
            .animation(reduced ? nil : InterfaceMotion.press, value: configuration.isPressed)
            .animation(reduced ? nil : InterfaceMotion.content, value: isEnabled)
    }
}

/// Apple Maps place-card action tiles: icon above a short label.
struct MapTileStyle: ButtonStyle {
    @Environment(\.liveSettings) private var live
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    var prominent = false
    var tint: Color? = nil
    func makeBody(configuration: Configuration) -> some View {
        let accent = tint ?? Color(accentInk: live.appearance.accentColor)
        let fill = tint ?? Color(accentFill: live.appearance.accentColor)
        let shape = live.shape(.row)
        let reduced = InterfaceMotion.reduced(systemReduceMotion)
        return configuration.label
            .labelStyle(.tile)
            .foregroundStyle(prominent ? Color.white : accent)
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(prominent ? AnyShapeStyle(fill) : AnyShapeStyle(Color(uiColor: .tertiarySystemFill)), in: shape)
            .contentShape(shape)
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.42)
            .scaleEffect(configuration.isPressed && !reduced ? 0.97 : 1)
            .animation(reduced ? nil : InterfaceMotion.press, value: configuration.isPressed)
            .animation(reduced ? nil : InterfaceMotion.content, value: isEnabled)
    }
}

/// A row in a list or search results: a soft rounded highlight under the finger, as iOS
/// lists do, instead of shrinking the whole row. The highlight shows at once on touch and
/// fades out on release; a disabled row (a search still resolving) dims.
struct RowPressStyle: ButtonStyle {
    @Environment(\.liveSettings) private var live
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    /// How far the highlight reaches past the row's own edges, for rows without inner padding.
    var bleed: CGFloat = 8
    func makeBody(configuration: Configuration) -> some View {
        let reduced = InterfaceMotion.reduced(systemReduceMotion)
        return configuration.label
            .contentShape(Rectangle())
            // Only a pressed row carries a highlight layer; long lists stay as light as before.
            .background {
                if configuration.isPressed {
                    live.shape(.row).fill(Color.primary.opacity(0.08)).padding(.horizontal, -bleed)
                        .transition(.opacity)
                }
            }
            .opacity(isEnabled ? 1 : 0.5)
            .animation(configuration.isPressed || reduced ? nil : .easeOut(duration: 0.3), value: configuration.isPressed)
            .animation(reduced ? nil : InterfaceMotion.content, value: isEnabled)
    }
}

extension View {
    /// The control a sheet opens from, so the sheet can grow out of it (the iOS 18 zoom; on iOS 26
    /// the sheet morphs out of the control's glass). Earlier systems keep the standard slide up.
    @ViewBuilder func sheetSource(_ id: String, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) { matchedTransitionSource(id: id, in: namespace) } else { self }
    }
    /// Presents this sheet out of the control marked with the same `sheetSource` id.
    @ViewBuilder func opensFromSource(_ id: String, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) { navigationTransition(.zoom(sourceID: id, in: namespace)) } else { self }
    }
}

struct TileLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 4) {
            configuration.icon.font(.system(size: 19, weight: .semibold))
            configuration.title.liveFont(.caption, weight: .semibold).lineLimit(1).minimumScaleFactor(0.75)
        }.padding(.horizontal, 6)
    }
}
extension LabelStyle where Self == TileLabelStyle {
    static var tile: TileLabelStyle { TileLabelStyle() }
}

/// A list or search with nothing to show: a symbol, what happened and what to try next,
/// in the manner of ContentUnavailableView but following the app's text scale. Callers
/// pass text that is already localized.
struct EmptyStateView<Actions: View>: View {
    @Environment(\.liveSettings) private var live
    private let symbol: String
    private let title: String?
    private let message: String
    private let actions: Actions
    init(symbol: String, title: String? = nil, message: String, @ViewBuilder actions: () -> Actions) {
        self.symbol = symbol; self.title = title; self.message = message; self.actions = actions()
    }
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).liveFont(.title, weight: .medium).foregroundStyle(MapChrome.secondaryText)
                .padding(.bottom, 4).accessibilityHidden(true)
            if let title {
                Text(title).liveFont(.headline).multilineTextAlignment(.center).lineLimit(2)
            }
            Text(message).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            actions.padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12).padding(.vertical, 24 * CGFloat(live.appearance.spacingScale))
    }
}
extension EmptyStateView where Actions == EmptyView {
    init(symbol: String, title: String? = nil, message: String) {
        self.init(symbol: symbol, title: title, message: message) { EmptyView() }
    }
}

/// Grey rows in the shape of the list that is loading, so the layout is already in place
/// and nothing jumps when the content arrives. They pulse gently unless Reduce Motion is on.
struct LoadingRows: View {
    @Environment(\.liveSettings) private var live
    var count = 3
    /// Spoken in place of the placeholder rows, already localized.
    let label: String
    @State private var dimmed = false
    var body: some View {
        ContinuousMotion { running in rows(running) }
    }
    private func rows(_ running: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                HStack(spacing: 12) {
                    live.shape(.badge).frame(width: 46, height: 28)
                    VStack(alignment: .leading, spacing: 7) {
                        Capsule().frame(width: index.isMultiple(of: 2) ? 148 : 116, height: 11)
                        Capsule().frame(width: index.isMultiple(of: 2) ? 92 : 128, height: 9)
                    }
                    Spacer(minLength: 0)
                    Capsule().frame(width: 38, height: 11)
                }
                .padding(.vertical, 12 * CGFloat(live.appearance.spacingScale))
                if index < count - 1 { Divider() }
            }
        }
        .foregroundStyle(Color(uiColor: .systemFill))
        .opacity(dimmed ? 0.5 : 1)
        .animation(running ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : nil, value: dimmed)
        .onChange(of: running, initial: true) { _, run in dimmed = run }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}

/// The line down the side of a trip or a route: dotted where the rider walks or rides a bike, the route's own colour on board.
enum TripRail: Equatable {
    case none, walk, ride(Color)
    @ViewBuilder var line: some View {
        switch self {
        case .none: Color.clear.frame(width: 4)
        case .walk: DottedRail().stroke(Color.secondary.opacity(0.55), style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [0.1, 8])).frame(width: 4)
        case .ride(let tint): Rectangle().fill(tint).frame(width: 4)
        }
    }
    static let width: CGFloat = 26, gap: CGFloat = 14
}
private struct DottedRail: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.minY + 4)); path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        }
    }
}
extension View {
    /// What happens between two places, beside its stretch of the line.
    func alongRail(_ rail: TripRail) -> some View {
        frame(maxWidth: .infinity, alignment: .leading).padding(.leading, TripRail.width + TripRail.gap)
            .background(alignment: .leading) { rail.line.frame(width: TripRail.width).frame(maxHeight: .infinity).accessibilityHidden(true) }
    }
}
/// A stop on a route's line: a ring it passes, a filled dot where the rider gets on or off. A bus on its way
/// to the stop stands on the stretch before it, as it does on the map.
struct StopRail: View {
    let tint: Color
    var first = false
    var last = false
    var marked = false
    var bus = false
    var symbol = "bus.fill"
    var body: some View {
        VStack(spacing: 0) {
            (first ? TripRail.none : .ride(tint)).line.frame(maxHeight: .infinity)
            if marked {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .heavy)).foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(width: 20, height: 20).background(tint, in: Circle())
            } else if bus, first { vehicle }
            else { Circle().strokeBorder(tint, lineWidth: 3).frame(width: 13, height: 13) }
            (last ? TripRail.none : .ride(tint)).line.frame(maxHeight: .infinity)
        }
        .frame(width: TripRail.width)
        .overlay(alignment: .top) {
            if bus, !first || marked { vehicle.offset(y: first ? -4 : -12).transition(.opacity.combined(with: .scale(scale: 0.6))) }
        }
        .accessibilityHidden(true)
    }
    private var vehicle: some View {
        Image(systemName: symbol).font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
            .frame(width: 24, height: 24).background(tint, in: Circle())
            .overlay(Circle().strokeBorder(Color(uiColor: .systemBackground), lineWidth: 2))
    }
}

/// A row icon as in iOS Settings: a white symbol on a rounded colour tile, so rows read at a glance.
struct SettingsIcon: View {
    let symbol: String
    let color: Color
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 29
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A metro exit as its sign in the station: black on yellow, with a person walking in or out when
/// it is part of a route. The same plate stands on the map, so it can be matched at a glance.
struct ExitSign: View {
    @Environment(\.liveSettings) private var live
    static let yellow = "#FFD400", ink = "#1A1A1A"
    nonisolated static var unnumbered: String { AppText.text("出口") }
    let number: String?
    var entering: Bool? = nil
    var spoken: String? = nil
    init(number: String?) { self.number = number }
    init(access: StationAccess) { number = access.exit; entering = access.entering; spoken = access.text }
    nonisolated static func symbol(entering: Bool) -> String { entering ? "figure.walk.arrival" : "figure.walk.departure" }
    var body: some View {
        HStack(spacing: 4) {
            if let entering { Image(systemName: Self.symbol(entering: entering)) }
            Text(number ?? Self.unnumbered).monospacedDigit()
        }
        .liveFont(.subheadline, weight: .bold, design: .rounded).lineLimit(1).fixedSize()
        .foregroundStyle(Color(liveHex: Self.ink))
        .padding(.horizontal, 7).padding(.vertical, 2).frame(minWidth: 26)
        .background(Color(liveHex: Self.yellow), in: live.shape(.badgeCompact))
        .accessibilityElement(children: .ignore).accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(spoken ?? (number.map { Self.unnumbered + " " + $0 } ?? Self.unnumbered))
    }
}

/// From the boarding stop (ring) to the alighting stop (dot), as in the trip's timeline.
struct RideSpan: View {
    var body: some View {
        HStack(spacing: 0) {
            Circle().strokeBorder(.white, lineWidth: 2).frame(width: 9, height: 9)
            Rectangle().fill(.white).frame(width: 12, height: 2.5)
            Circle().fill(.white).frame(width: 9, height: 9)
        }.accessibilityHidden(true)
    }
}

/// A Settings row label: the coloured tile and the title in the primary colour, also inside links and buttons.
/// The one close control of cards, sheets and prompts: a small cross on a quiet disc, as on Apple Maps.
/// The disc is 30 points; the tap area around it is the full 44.
struct CloseGlyph: View {
    var body: some View {
        Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.secondary)
            .frame(width: 30, height: 30).background(Circle().fill(Color.secondary.opacity(0.14)))
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
}

/// A control in a sheet's navigation bar: a back arrow, a cross, the menu. The bar draws its own round
/// glass on iOS 26. `Color.primary`: `.primary` alone takes the theme colour in a toolbar, and an orange
/// cross reads as a warning.
struct BarGlyph: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(Color.primary)
            .frame(minWidth: 26, minHeight: 26).contentShape(Rectangle())
    }
}
/// The same control for a sheet that draws its own header, where names may take two lines and follow the text size.
struct HeaderButton: View {
    let symbol: String
    let label: String
    var tint: Color = .primary
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(tint)
                .frame(width: 44, height: 44).contentShape(Circle())
        }.buttonStyle(PhonePressStyle()).phoneGlass(in: Circle()).accessibilityLabel(label)
    }
}
/// Every sheet has the same top: what leads back on the left, the name in the middle, the cross on the right.
struct SheetHeader<Leading: View, Title: View, Trailing: View>: View {
    @ViewBuilder let leading: Leading
    @ViewBuilder let title: Title
    @ViewBuilder let trailing: Trailing
    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) { leading }.frame(minWidth: 44, alignment: .leading)
            VStack(spacing: 2) { title }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
            HStack(spacing: 8) { trailing }.frame(minWidth: 44, alignment: .trailing)
        }.frame(minHeight: 44)
    }
}

struct SettingsLabel: View {
    let title: String
    let symbol: String
    let color: Color
    /// Opens a page outside the app.
    var leaves = false
    var body: some View {
        // `Color.primary`, not `.primary`: inside a button or a link that one is a shade of the tint, and the rows of one list
        // came out in two colours.
        HStack {
            Label { Text(title).foregroundStyle(Color.primary) } icon: { SettingsIcon(symbol: symbol, color: color) }
            if leaves {
                Spacer()
                Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(Color(.tertiaryLabel)).accessibilityHidden(true)
            }
        }
    }
}

/// A section header that carries a small coloured symbol, so long explanation pages scan by topic.
struct SectionHeader: View {
    let title: String
    let symbol: String
    var color: Color = .secondary
    var body: some View {
        Label { Text(title) } icon: { Image(systemName: symbol).foregroundStyle(color) }
    }
}

/// Places the vehicles on their way along a line that ends at the rider's stop, its last subview.
struct ApproachLayout: Layout {
    /// How far each vehicle still has to come, nearest first.
    var metres: [Double?]
    var stopWidth: CGFloat = 52
    private func slot(_ width: CGFloat) -> CGFloat { min(92, max(1, width - stopWidth) / CGFloat(max(1, metres.count))) }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let width = proposal.width ?? 320
        let heights = subviews.enumerated().map { index, view in
            view.sizeThatFits(ProposedViewSize(width: index == subviews.count - 1 ? stopWidth : slot(width), height: nil)).height
        }
        return CGSize(width: width, height: heights.max() ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        guard let stop = subviews.last else { return }
        let centres = ApproachTrack.centres(metres: metres, width: Double(bounds.width - stopWidth), slot: Double(slot(bounds.width)))
        for (view, centre) in zip(subviews.dropLast(), centres) {
            view.place(at: CGPoint(x: bounds.minX + CGFloat(centre), y: bounds.minY), anchor: .top,
                       proposal: ProposedViewSize(width: slot(bounds.width), height: nil))
        }
        stop.place(at: CGPoint(x: bounds.maxX - stopWidth / 2, y: bounds.minY), anchor: .top, proposal: ProposedViewSize(width: stopWidth, height: nil))
    }
}

/// A vehicle as it stands on a trip's line. The one being followed on the map wears a halo.
struct TripVehicle: View {
    let symbol: String
    let tint: Color
    var leading = true
    var followed = false
    var body: some View {
        let size: CGFloat = leading || followed ? 32 : 24
        Image(systemName: symbol).font(.system(size: size * 0.44, weight: .bold)).foregroundStyle(.white)
            .frame(width: size, height: size).background(tint, in: Circle())
            .overlay(Circle().strokeBorder(Color(uiColor: .systemBackground), lineWidth: 2))
            .background { Circle().fill(tint.opacity(0.28)).padding(-5).opacity(followed ? 1 : 0).scaleEffect(followed ? 1 : 0.7) }
            .frame(width: 42, height: 42)
            .smoothChanges(followed)
            .accessibilityHidden(true)
    }
}

/// The way to the stop to get off at: what is behind in full colour, what is left pale, the vehicle between them.
struct RideTrack: View {
    let symbol: String
    let tint: Color
    let stops: Int
    let remaining: Int
    var body: some View {
        let share = ApproachTrack.ridden(stops: stops, remaining: remaining)
        GeometryReader { proxy in
            let start: CGFloat = 16, length = max(1, proxy.size.width - 32), middle = proxy.size.height / 2
            ZStack(alignment: .topLeading) {
                Capsule().fill(tint.opacity(0.26)).frame(width: length, height: 5).offset(x: start, y: middle - 2.5)
                Capsule().fill(tint).frame(width: length * share, height: 5).offset(x: start, y: middle - 2.5)
                // One dot for every stop, as long as they can still be counted.
                if stops <= 16 {
                    ForEach(0..<max(0, stops), id: \.self) { index in
                        Circle().fill(Double(index) / Double(stops) <= share ? tint : Color(uiColor: .systemBackground))
                            .overlay(Circle().strokeBorder(tint, lineWidth: 2)).frame(width: 9, height: 9)
                            .position(x: start + length * CGFloat(index) / CGFloat(stops), y: middle)
                            // Never half a dot sticking out from under the vehicle.
                            .opacity(abs(CGFloat(index) / CGFloat(stops) - CGFloat(share)) * length < 24 ? 0 : 1)
                    }
                }
                Image(systemName: "figure.walk").font(.system(size: 13, weight: .bold)).foregroundStyle(tint)
                    .frame(width: 28, height: 28).background(Color(uiColor: .systemBackground), in: Circle())
                    .overlay(Circle().strokeBorder(tint, lineWidth: 3)).position(x: start + length, y: middle)
                TripVehicle(symbol: symbol, tint: tint).position(x: start + length * share, y: middle)
            }
        }
        .frame(height: 42).smoothChanges(remaining).accessibilityHidden(true)
    }
}

extension TimelineSchedule where Self == PeriodicTimelineSchedule {
    /// The minutes on a screen step on together. Each counted from the moment it appeared, they did so up to a quarter of a
    /// minute apart, and one page gave two times of arrival in between.
    static func together(_ seconds: TimeInterval) -> PeriodicTimelineSchedule { .init(from: Date(timeIntervalSince1970: 0), by: seconds) }
}

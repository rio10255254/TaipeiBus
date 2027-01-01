import SwiftUI
import TransitCore

// The light of the voice assistant: the button that spreads, and the glow around the edge.

/// Soft colour that turns calmly, swells with the voice, spins faster while thinking and turns
/// green when done; a glass core carries the symbol. Built like Siri's orb: the blurred colour is
/// drawn once and only rotated and scaled after that, so the render server animates it and the
/// app never redraws it frame by frame.
struct VoiceOrb: View {
    enum Mood: Equatable { case calm, listening, thinking, done, warning }
    let mood: Mood
    var level: VoiceLevel = .silent
    var reduceMotion = false
    /// The small orb in cards and on the search screen.
    var compact = false
    /// Light with no outline, for the orb that sits on the map itself: the colour is blurred further and
    /// thins out to nothing at the edge of its frame, and the core loses its rim.
    var diffuse = false
    @Environment(\.colorScheme) private var colorScheme

    static func colors(_ mood: Mood) -> [Color] {
        switch mood {
        case .calm, .listening:
            [Color(red: 0.28, green: 0.48, blue: 1), Color(red: 0.66, green: 0.36, blue: 1),
             Color(red: 0.18, green: 0.82, blue: 0.96), Color(red: 1, green: 0.42, blue: 0.74)]
        case .thinking:
            [Color(red: 0.42, green: 0.3, blue: 1), Color(red: 0.78, green: 0.36, blue: 0.98),
             Color(red: 0.2, green: 0.7, blue: 1), Color(red: 0.5, green: 0.9, blue: 0.95)]
        case .done:
            [Color(red: 0.16, green: 0.78, blue: 0.46), Color(red: 0.3, green: 0.9, blue: 0.75),
             Color(red: 0.1, green: 0.66, blue: 0.6), Color(red: 0.55, green: 0.92, blue: 0.5)]
        case .warning:
            [Color(red: 1, green: 0.58, blue: 0.2), Color(red: 1, green: 0.74, blue: 0.28),
             Color(red: 0.96, green: 0.4, blue: 0.3), Color(red: 1, green: 0.66, blue: 0.4)]
        }
    }
    private var symbol: String {
        switch mood {
        case .calm: "mic.fill"
        case .listening: "waveform"
        case .thinking: "sparkles"
        case .done: "checkmark"
        case .warning: "exclamationmark"
        }
    }

    var body: some View {
        ContinuousMotion { running in orb(turning: running && !reduceMotion) }
    }
    private func orb(turning: Bool) -> some View {
        GeometryReader { box in
            let side = min(box.size.width, box.size.height)
            let colors = Self.colors(mood)
            ZStack {
                // Two layers of blurred colour turning opposite ways read as moving liquid. They are
                // drawn once and turned by Core Animation, so the orb costs no main-thread work per frame.
                OrbDiscs(colors: colors, side: side, compact: compact, turning: turning, soft: diffuse)
                    .frame(width: side, height: side)
                Circle().fill(RadialGradient(colors: [.white.opacity(0.85), .white.opacity(0)], center: .center,
                                             startRadius: 0, endRadius: side * 0.3))
                    .frame(width: side * 0.6, height: side * 0.6)
                    .blendMode(.plusLighter)
                Circle().fill(.white.opacity(0.16))
                    .overlay(Circle().strokeBorder(.white.opacity(diffuse ? 0 : 0.4), lineWidth: compact ? 0.5 : 1))
                    .frame(width: side * (compact ? 0.5 : 0.34), height: side * (compact ? 0.5 : 0.34))
                    .blur(radius: diffuse ? side * 0.05 : 0)
                Image(systemName: symbol)
                    .font(.system(size: side * (compact ? 0.24 : 0.13), weight: .semibold))
                    // On a light screen the core is as good as white, and a white symbol could not be seen on it.
                    .foregroundStyle(colorScheme == .dark ? .white : Color(red: 0.2, green: 0.15, blue: 0.48))
                    // Still, inside colour that turns, breathes and swells with the voice. A repeating symbol effect
                    // here kept iOS 26's main thread at 3 to 6% for as long as it listened, pulse or variable colour.
                    .symbolEffect(.bounce, value: mood == .done)
                    .contentTransition(.symbolEffect(.replace))
            }
            .modifier(VoiceSwell(level: level, amount: mood == .listening ? 0.22 : 0))
            .frame(width: box.size.width, height: box.size.height)
            .mask {
                if diffuse {
                    RadialGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.5),
                                           .init(color: .black.opacity(0.4), location: 0.76), .init(color: .clear, location: 1)],
                                   center: .center, startRadius: 0, endRadius: side / 2)
                } else { Rectangle().padding(-side) }
            }
        }
        .animation(.easeInOut(duration: 0.45), value: mood)
    }
}

/// The orb's colour: two blurred conic discs drawn once into images by SwiftUI, then turned in
/// opposite directions and breathed by Core Animation in the render server. A new mood fades the
/// images over; nothing is redrawn per frame and a busy main thread never makes the orb stutter.
private struct OrbDiscs: UIViewRepresentable {
    let colors: [Color]
    let side: CGFloat
    let compact: Bool
    let turning: Bool
    var soft = false
    func makeUIView(context: Context) -> OrbDiscsView { OrbDiscsView() }
    func updateUIView(_ view: OrbDiscsView, context: Context) {
        view.configure(colors: colors, side: side, compact: compact, turning: turning, scale: context.environment.displayScale, soft: soft)
    }
}

final class OrbDiscsView: UIView {
    private let discs = CALayer()
    private let outer = CALayer()
    private let inner = CALayer()
    private var drawn = ""
    private var compact = false
    private var turning = false
    private var side: CGFloat = 0
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        inner.opacity = 0.75
        discs.addSublayer(outer)
        discs.addSublayer(inner)
        layer.addSublayer(discs)
        // Returning from the background, Core Animation may have dropped a repeating animation.
        NotificationCenter.default.addObserver(self, selector: #selector(returnedToForeground),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func returnedToForeground() { applyMotion() }
    private var soft = false
    func configure(colors: [Color], side: CGFloat, compact: Bool, turning: Bool, scale: CGFloat, soft: Bool = false) {
        self.compact = compact; self.soft = soft
        let key = "\(colors)|\(side)|\(compact)|\(scale)|\(soft)"
        if side > 0, key != drawn {
            drawn = key
            let resized = side != self.side
            self.side = side
            draw(colors: colors, side: side, scale: scale)
            if resized { setNeedsLayout(); discs.removeAllAnimations(); outer.removeAllAnimations(); inner.removeAllAnimations() }
        }
        if turning != self.turning || discs.animation(forKey: "breathe") == nil { self.turning = turning; applyMotion() }
    }
    private func draw(colors: [Color], side: CGFloat, scale: CGFloat) {
        let blur = side * (soft ? 0.17 : compact ? 0.08 : 0.12), innerBlur = side * (soft ? 0.12 : compact ? 0.06 : 0.1)
        let outerImage = Self.image(Circle().fill(AngularGradient(colors: colors + [colors[0]], center: .center))
            .frame(width: side * 0.78, height: side * 0.78).padding(side * 0.25).blur(radius: blur), scale: scale)
        let innerImage = Self.image(Circle().fill(AngularGradient(colors: Array(colors.reversed()) + [colors[colors.count - 1]], center: .center))
            .frame(width: side * 0.6, height: side * 0.6).padding(side * 0.2).blur(radius: innerBlur), scale: scale)
        if outer.contents != nil {
            // A new mood fades in, as the colours did before.
            let fade = CATransition(); fade.type = .fade; fade.duration = 0.45
            outer.add(fade, forKey: "recolour"); inner.add(fade, forKey: "recolour")
        }
        outer.contents = outerImage; outer.contentsScale = scale
        inner.contents = innerImage; inner.contentsScale = scale
    }
    private static func image(_ view: some View, scale: CGFloat) -> CGImage? {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        return renderer.cgImage
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        discs.bounds = bounds; discs.position = center
        outer.bounds = CGRect(x: 0, y: 0, width: side * 1.28, height: side * 1.28); outer.position = center
        inner.bounds = CGRect(x: 0, y: 0, width: side, height: side); inner.position = center
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { applyMotion() }
    }
    private func applyMotion() {
        guard turning, window != nil else {
            outer.removeAnimation(forKey: "turn"); inner.removeAnimation(forKey: "turn"); discs.removeAnimation(forKey: "breathe")
            discs.transform = CATransform3DMakeScale(0.97, 0.97, 1)
            return
        }
        discs.transform = CATransform3DIdentity
        let period = compact ? 9.0 : 6.0
        // The outer colour turns once a period, the inner one and a half times the other way.
        for (disc, turns) in [(outer, 1.0), (inner, -1.5)] where disc.animation(forKey: "turn") == nil {
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0; turn.toValue = turns * 2 * Double.pi
            turn.duration = period; turn.repeatCount = .infinity; turn.isRemovedOnCompletion = false
            turn.timingFunction = CAMediaTimingFunction(name: .linear)
            turn.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            disc.add(turn, forKey: "turn")
        }
        if discs.animation(forKey: "breathe") == nil {
            let breathe = CABasicAnimation(keyPath: "transform.scale")
            breathe.fromValue = 0.97; breathe.toValue = 1.03
            breathe.duration = 1.8; breathe.autoreverses = true; breathe.repeatCount = .infinity
            breathe.isRemovedOnCompletion = false
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            breathe.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            discs.add(breathe, forKey: "breathe")
        }
    }
}

/// Scales with the voice; only this small view follows the microphone level.
private struct VoiceSwell: ViewModifier {
    @ObservedObject var level: VoiceLevel
    let amount: Double
    func body(content: Content) -> some View {
        content
            .scaleEffect(1 + amount * level.value)
            .animation(.spring(response: 0.2, dampingFraction: 0.65), value: level.value)
    }
}

// MARK: - Edge glow

/// A window above the app for the edge glow. Only the card takes touches; everything else falls
/// through to the map and panels underneath.
private final class VoicePassthroughWindow: UIWindow {
    var touchableArea: CGRect = .zero
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { touchableArea.contains(point) }
}

@MainActor
final class VoiceGlowOverlay {
    static let shared = VoiceGlowOverlay()
    private var window: VoicePassthroughWindow?
    func show(_ session: JourneyAssistantSession) {
        guard window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let window = VoicePassthroughWindow(windowScene: scene)
        // Above the app and its sheets, below the app's own alerts.
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue - 1)
        window.backgroundColor = .clear
        let host = UIHostingController(rootView: VoiceGlowView(session: session) { [weak window] area in
            window?.touchableArea = area
        })
        host.view.backgroundColor = .clear
        window.rootViewController = host
        // Shown without becoming the key window, so the app keeps its focus and status bar.
        window.isHidden = false
        self.window = window
    }
    func hide() {
        window?.isHidden = true
        window = nil
    }
}

/// The glow around the screen edge, Apple Intelligence style: colours circle the edge, brighten
/// with the voice and turn green when done. The blurred edge masks are drawn once; the colour
/// under them only rotates, and the voice only changes opacity, so the render server animates
/// everything and the main thread stays free.
struct EdgeGlow: View {
    let mood: VoiceOrb.Mood
    var level: VoiceLevel = .silent
    var reduceMotion = false
    /// For the small preview in Settings: its own corner and thinner, tighter glow.
    var corner: CGFloat?
    var scale: CGFloat = 1
    /// Spelled out so other files can make one.
    init(mood: VoiceOrb.Mood, level: VoiceLevel = .silent, reduceMotion: Bool = false, corner: CGFloat? = nil, scale: CGFloat = 1) {
        self.mood = mood; self.level = level; self.reduceMotion = reduceMotion; self.corner = corner; self.scale = scale
    }
    var body: some View {
        ContinuousMotion { running in
            GeometryReader { box in
                // Rounded like the display on Face ID iPhones; the blur hides small differences.
                let corner: CGFloat = self.corner ?? (box.safeAreaInsets.bottom > 0 ? 54 : 0)
                let width = box.size.width + box.safeAreaInsets.leading + box.safeAreaInsets.trailing
                let height = box.size.height + box.safeAreaInsets.top + box.safeAreaInsets.bottom
                GlowLevelReader(level: level) { voice in
                    EdgeGlowLayers(colors: VoiceOrb.colors(mood), corner: corner, scale: scale,
                                   wide: Self.wideOpacity(mood, voice), thinking: mood == .thinking,
                                   turning: running && !reduceMotion)
                }
                .frame(width: width, height: height)
                .offset(x: -box.safeAreaInsets.leading, y: -box.safeAreaInsets.top)
            }
            .allowsHitTesting(false)
        }
    }
    /// The wide glow's brightness: the voice while listening, steady otherwise.
    static func wideOpacity(_ mood: VoiceOrb.Mood, _ voice: Double) -> Double {
        switch mood {
        case .listening: 0.25 + 0.75 * voice
        case .thinking: 0.7
        case .done: 0.85
        // Calm also while an answer is spoken: its words lift it a little.
        case .warning, .calm: 0.35 + 0.4 * voice
        }
    }
}

/// Only this small view follows the microphone level.
private struct GlowLevelReader<Content: View>: View {
    @ObservedObject var level: VoiceLevel
    @ViewBuilder let content: (Double) -> Content
    var body: some View { content(level.value) }
}

/// The glow around the screen edge, Apple Intelligence style, built in Core Animation: three
/// conic colour wheels, each masked by an edge drawn once (wide and soft, middle, crisp), turn in
/// the render server. The voice changes only the wide glow's opacity; the main thread does no work
/// per frame and the glow keeps its pace while the app is busy understanding or planning.
private struct EdgeGlowLayers: UIViewRepresentable {
    let colors: [Color]
    let corner: CGFloat
    let scale: CGFloat
    let wide: Double
    let thinking: Bool
    let turning: Bool
    func makeUIView(context: Context) -> EdgeGlowView { EdgeGlowView() }
    func updateUIView(_ view: EdgeGlowView, context: Context) {
        view.configure(colors: colors, corner: corner, scale: scale,
                       wide: Float(wide), thinking: thinking, turning: turning)
    }
}

final class EdgeGlowView: UIView {
    /// Wide soft glow, middle glow, crisp edge.
    private let bands = [CALayer(), CALayer(), CALayer()]
    private let wheels = [CAGradientLayer(), CAGradientLayer(), CAGradientLayer()]
    private let crisp = CAShapeLayer()
    private var colorKey = ""
    private var corner: CGFloat = 0
    private var scale: CGFloat = 1
    private var masked = ""
    private var thinking = false
    private var turning = false
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        for (band, wheel) in zip(bands, wheels) {
            wheel.type = .conic
            wheel.startPoint = CGPoint(x: 0.5, y: 0.5); wheel.endPoint = CGPoint(x: 1, y: 0.5)
            band.addSublayer(wheel)
            layer.addSublayer(band)
        }
        bands[1].opacity = 0.9
        crisp.fillColor = nil; crisp.strokeColor = UIColor.black.cgColor
        bands[2].mask = crisp
        NotificationCenter.default.addObserver(self, selector: #selector(returnedToForeground),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func returnedToForeground() { applyMotion() }
    func configure(colors: [Color], corner: CGFloat, scale: CGFloat, wide: Float, thinking: Bool, turning: Bool) {
        let key = "\(colors)"
        if key != colorKey, let first = colors.first {
            let wheelColors = (colors + [first]).map { UIColor($0).cgColor }
            for wheel in wheels {
                if !colorKey.isEmpty {
                    let blend = CABasicAnimation(keyPath: "colors")
                    blend.fromValue = wheel.colors; blend.toValue = wheelColors; blend.duration = 0.5
                    wheel.add(blend, forKey: "recolour")
                }
                wheel.colors = wheelColors
            }
            colorKey = key
        }
        if corner != self.corner || scale != self.scale { self.corner = corner; self.scale = scale; setNeedsLayout() }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.15)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        bands[0].opacity = wide
        CATransaction.commit()
        if thinking != self.thinking || turning != self.turning {
            self.thinking = thinking; self.turning = turning; applyMotion()
        }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let side = hypot(bounds.width, bounds.height)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (band, wheel) in zip(bands, wheels) {
            band.frame = bounds
            wheel.bounds = CGRect(x: 0, y: 0, width: side, height: side); wheel.position = center
        }
        let line = max(1.5, 3 * scale)
        crisp.frame = bounds; crisp.lineWidth = line
        crisp.path = UIBezierPath(roundedRect: bounds.insetBy(dx: line / 2, dy: line / 2),
                                  cornerRadius: max(0, corner - line / 2)).cgPath
        let key = "\(bounds.size)|\(corner)|\(scale)"
        if bounds.width > 0, key != masked {
            masked = key
            // The soft edges are blurred once, at one pixel per point: the blur hides the resolution.
            bands[0].mask = Self.edge(size: bounds.size, corner: corner, line: 56 * scale, blur: 34 * scale)
            bands[1].mask = Self.edge(size: bounds.size, corner: corner, line: 18 * scale, blur: 10 * scale)
        }
        CATransaction.commit()
    }
    private static func edge(size: CGSize, corner: CGFloat, line: CGFloat, blur: CGFloat) -> CALayer {
        let renderer = ImageRenderer(content: RoundedRectangle(cornerRadius: corner, style: .continuous)
            .strokeBorder(lineWidth: line).blur(radius: blur).frame(width: size.width, height: size.height))
        renderer.scale = 1
        let mask = CALayer()
        mask.frame = CGRect(origin: .zero, size: size)
        mask.contents = renderer.cgImage
        return mask
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { applyMotion() }
    }
    private func applyMotion() {
        let rate = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        guard turning, window != nil else {
            wheels.forEach { $0.removeAnimation(forKey: "turn") }
            bands[1].removeAnimation(forKey: "think")
            return
        }
        for wheel in wheels where wheel.animation(forKey: "turn") == nil {
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0; turn.toValue = 2 * Double.pi
            turn.duration = 4; turn.repeatCount = .infinity; turn.isRemovedOnCompletion = false
            turn.timingFunction = CAMediaTimingFunction(name: .linear)
            turn.preferredFrameRateRange = rate
            wheel.add(turn, forKey: "turn")
        }
        // The middle glow breathes while thinking.
        if thinking, bands[1].animation(forKey: "think") == nil {
            let think = CABasicAnimation(keyPath: "opacity")
            think.fromValue = 0.55; think.toValue = 1
            think.duration = 0.6; think.autoreverses = true; think.repeatCount = .infinity
            think.isRemovedOnCompletion = false
            think.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            think.preferredFrameRateRange = rate
            bands[1].add(think, forKey: "think")
        } else if !thinking {
            bands[1].removeAnimation(forKey: "think")
        }
    }
}

/// The edge-glow assistant: the glow, and one floating card with what was heard and the buttons.
/// The map stays visible and can still be moved while speaking.
struct VoiceGlowView: View {
    @ObservedObject var session: JourneyAssistantSession
    @ObservedObject private var speech: SpeechInput
    let reportCard: (CGRect) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @State private var shown = false
    init(session: JourneyAssistantSession, reportCard: @escaping (CGRect) -> Void) {
        self.session = session; speech = session.speech; self.reportCard = reportCard
    }
    private var phase: VoicePhase { session.voicePhase }

    var body: some View {
        ZStack(alignment: .bottom) {
            EdgeGlow(mood: session.voiceMood, level: speech.meter, reduceMotion: reduceMotion)
                .opacity(shown ? 1 : 0)
                .scaleEffect(shown || reduceMotion ? 1 : 1.04)
            card
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { reportCard(proxy.frame(in: .global)) }
                        .onChange(of: proxy.frame(in: .global)) { _, frame in reportCard(frame) }
                })
                .padding(.horizontal, 12).padding(.bottom, 6)
                .offset(y: shown || reduceMotion ? 0 : 220)
                .opacity(shown ? 1 : 0)
        }
        .onAppear { reveal(true) }
        .onChange(of: session.voiceClosing) { _, closing in reveal(!closing) }
        .onChange(of: phase) { old, new in
            switch new {
            case .understanding where old == .listening: Haptics.heard()
            case .problem, .blocked: Haptics.warning()
            case .consent: Haptics.prompt()
            default: break
            }
        }
        .onChange(of: speech.transcript.isEmpty) { _, empty in if !empty { Haptics.selection() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // Back from Settings with both permissions on: start listening right away.
            if phase == .blocked, SpeechInput.permission == .granted { session.listen() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-assistant")
    }

    private func reveal(_ visible: Bool) {
        let animation: Animation = reduceMotion ? .easeOut(duration: 0.2)
            : visible ? .spring(response: 0.45, dampingFraction: 0.8) : .easeIn(duration: 0.24)
        withAnimation(animation) { shown = visible }
    }

    private struct Choice {
        let primary: String, id: String, action: () -> Void
        var secondary: String? = nil
        var secondaryID = "voice-type"
        let other: () -> Void
    }
    private var choices: Choice? {
        let session = session
        let typing: () -> Void = { session.typeInstead() }
        switch phase {
        case .permission:
            return Choice(primary: AppText.text("允許並開始說話"), id: "voice-allow", action: { session.allowVoice() }, other: typing)
        case .blocked:
            let openURL = openURL
            return Choice(primary: AppText.text("開啟設定"), id: "voice-settings", action: {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }, other: typing)
        case .consent:
            return Choice(primary: AppText.text("使用線上理解"), id: "voice-consent-yes", action: { session.answerConsent(true) },
                          secondary: AppText.text("只在手機上理解"), secondaryID: "voice-consent-no", other: { session.answerConsent(false) })
        case .problem:
            return Choice(primary: AppText.text("再說一次"), id: "voice-retry", action: { session.listen() }, other: typing)
        default:
            return nil
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VoiceOrb(mood: session.voiceMood, level: speech.meter, reduceMotion: reduceMotion, compact: true)
                    .frame(width: 46, height: 46)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.voiceStatus).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .contentTransition(.opacity).accessibilityIdentifier("voice-status")
                    Text(session.voiceTitle)
                        .font(.body.weight(phase == .listening && !speech.transcript.isEmpty ? .semibold : .regular))
                        .foregroundStyle(phase == .preparing || (phase == .listening && speech.transcript.isEmpty) ? .secondary : .primary)
                        .lineLimit(4).fixedSize(horizontal: false, vertical: true)
                        .modifier(Shimmer(active: phase == .understanding && !reduceMotion))
                        .contentTransition(.opacity)
                        .animation(.easeOut(duration: 0.18), value: session.voiceTitle)
                        .accessibilityIdentifier("voice-headline")
                }
                Spacer(minLength: 0)
                trailing
            }
            if choices != nil || [.understanding, .consent].contains(phase), !session.voiceDetail.isEmpty {
                Text(session.voiceDetail).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
            }
            if let choices {
                HStack(spacing: 10) {
                    Button(action: choices.other) {
                        Text(choices.secondary ?? AppText.text("改用打字")).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                            .background(.thinMaterial, in: Capsule())
                    }
                    .buttonStyle(VoicePressStyle()).foregroundStyle(.primary).accessibilityIdentifier(choices.secondaryID)
                    Button(action: choices.action) {
                        Text(choices.primary).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                            .background(Color.accentFill, in: Capsule()).foregroundStyle(.white)
                    }
                    .buttonStyle(VoicePressStyle()).accessibilityIdentifier(choices.id)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .padding(14)
        .background(.regularMaterial, in: MapChrome.shape(.card))
        .overlay(MapChrome.shape(.card).strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.25), radius: 20, y: 8)
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: phase)
    }

    @ViewBuilder private var trailing: some View {
        HStack(spacing: 8) {
            if phase == .listening || phase == .preparing {
                Button { session.typeInstead() } label: {
                    Image(systemName: "keyboard").font(.system(size: 15, weight: .semibold))
                        .frame(width: 38, height: 38).background(.thinMaterial, in: Circle())
                }
                .buttonStyle(VoicePressStyle()).foregroundStyle(.primary)
                .accessibilityLabel(AppText.text("改用打字")).accessibilityIdentifier("voice-type")
                Button {
                    Haptics.stage()
                    speech.finish()
                } label: {
                    ZStack {
                        Circle().fill(Color.accentFill).frame(width: 42, height: 42)
                        Image(systemName: "checkmark").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                        SilenceRing(since: speech.silenceSince, length: speech.silenceLength).frame(width: 50, height: 50)
                    }
                    .frame(width: 50, height: 50)
                }
                .buttonStyle(VoicePressStyle())
                .disabled(phase != .listening)
                .accessibilityLabel(AppText.text("說完了")).accessibilityIdentifier("voice-done")
            }
            if phase != .done {
                Button { session.dismissVoice() } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .bold))
                        .frame(width: 30, height: 30).background(.thinMaterial, in: Circle())
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(VoicePressStyle()).foregroundStyle(.secondary)
                .accessibilityLabel(AppText.text("關閉")).accessibilityIdentifier("voice-close")
            }
        }
    }
}

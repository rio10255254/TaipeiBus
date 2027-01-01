import SwiftUI
import TransitCore

// The voice assistant on the screen: what was heard, what was understood, and the trip it leads to.

/// Shows the voice screen over whatever presents it. It appears without the sliding sheet
/// animation and fades and scales in by itself, so the tap is answered at once.
struct VoiceAssistantPresenter: ViewModifier {
    @ObservedObject var session: JourneyAssistantSession
    var enabled = true
    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: Binding(
            get: { enabled && session.voiceActive && session.voiceStyle == .fullScreen },
            set: { if !$0, session.voiceActive { session.dismissVoice() } })) {
            VoiceAssistantView(session: session).presentationBackground(.clear)
        }
    }
}

/// The home mic: the voice screen opens over the map, and the route panel follows once there is
/// something to show there — routes, a question, or the typing sheet.
struct HomeVoiceHost: ViewModifier {
    @ObservedObject var session: JourneyAssistantSession
    let enabled: Bool
    let openPanel: (_ forSheet: Bool) -> Void
    @State private var plannedAtStart = 0
    func body(content: Content) -> some View {
        content
            .modifier(VoiceAssistantPresenter(session: session, enabled: enabled))
            .onChange(of: session.voiceActive) { _, active in
                if active { plannedAtStart = session.plannedCount; return }
                guard enabled, session.plannedCount != plannedAtStart else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { openPanel(false) }
            }
            .onChange(of: session.presented) { _, presented in
                guard presented, enabled else { return }
                session.presented = false
                session.reopenSheetInPanel = true
                openPanel(true)
            }
    }
}

/// One full screen for speaking a trip: it asks for the microphone in its own words, moves with
/// the voice, shows the words as they are heard and a countdown before it stops by itself,
/// shimmers while the sentence is understood, asks about online understanding in place, and
/// ends with a check mark as the routes appear.
struct VoiceAssistantView: View {
    @ObservedObject var session: JourneyAssistantSession
    @ObservedObject private var speech: SpeechInput
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var shown = false
    init(session: JourneyAssistantSession) { self.session = session; speech = session.speech }
    private var phase: VoicePhase { session.voicePhase }
    private var mood: VoiceOrb.Mood { session.voiceMood }
    private var statusText: String { session.voiceStatus }
    private var title: String { session.voiceTitle }
    private var detail: String { session.voiceDetail }

    var body: some View {
        ZStack {
            backdrop
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 8)
                // The consent text is long; the orb steps back so the choices stay on a small screen.
                VoiceOrb(mood: mood, level: speech.meter, reduceMotion: reduceMotion)
                    .frame(width: phase == .consent ? 120 : 250, height: phase == .consent ? 120 : 250)
                    .scaleEffect(shown ? 1 : 0.55)
                    .contentShape(Circle())
                    .onTapGesture(perform: orbTapped)
                    .accessibilityHidden(true)
                message
                    .padding(.top, 20)
                    .frame(maxWidth: .infinity, minHeight: 170, alignment: .top)
                Spacer(minLength: 8)
                controls.padding(.bottom, 10).animation(reduceMotion ? nil : InterfaceMotion.chrome, value: phase)
            }
            .padding(.horizontal, 24)
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 24)
        }
        .onAppear { reveal(true) }
        .onChange(of: session.voiceClosing) { _, closing in reveal(!closing) }
        .onChange(of: phase) { old, new in feedback(from: old, to: new) }
        .onChange(of: speech.transcript.isEmpty) { _, empty in
            if !empty { Haptics.selection() }   // the first words were heard
        }
        .onChange(of: scenePhase) { _, value in
            // Back from Settings with both permissions on: start listening right away.
            if value == .active, phase == .blocked, SpeechInput.permission == .granted { session.listen() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-assistant")
    }

    private func reveal(_ visible: Bool) {
        let animation: Animation = reduceMotion ? .easeOut(duration: 0.2)
            : visible ? .spring(response: 0.5, dampingFraction: 0.82) : .easeIn(duration: 0.24)
        withAnimation(animation) { shown = visible }
    }

    // MARK: Pieces

    private var tint: Color {
        switch mood {
        case .calm, .listening: Color(red: 0.36, green: 0.42, blue: 1)
        case .thinking: Color(red: 0.55, green: 0.36, blue: 1)
        case .done: Color(red: 0.2, green: 0.78, blue: 0.5)
        case .warning: Color(red: 1, green: 0.55, blue: 0.2)
        }
    }
    private var backdrop: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Color(uiColor: .systemBackground).opacity(0.45)
            RadialGradient(colors: [tint.opacity(0.32), tint.opacity(0)], center: UnitPoint(x: 0.5, y: 0.36),
                           startRadius: 10, endRadius: 420)
                .animation(.easeInOut(duration: 0.6), value: mood)
        }
        .ignoresSafeArea()
        .opacity(shown ? 1 : 0)
    }

    private var topBar: some View {
        ZStack {
            HStack(spacing: 8) {
                statusIcon
                Text(statusText).font(.footnote.weight(.semibold)).contentTransition(.opacity)
                    .lineLimit(2).multilineTextAlignment(.center)
            }
            // At least the old pill's height, but taller when large text needs it instead of clipping.
            .padding(.horizontal, 14).padding(.vertical, 6).frame(minHeight: 34)
            .background(.thinMaterial, in: Capsule())
            .animation(reduceMotion ? nil : .snappy, value: phase)
            .accessibilityIdentifier("voice-status")
            HStack {
                Spacer()
                Button { session.dismissVoice() } label: {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .bold))
                        .frame(width: 40, height: 40).background(.thinMaterial, in: Circle())
                }
                .buttonStyle(VoicePressStyle()).foregroundStyle(.primary)
                .accessibilityLabel(AppText.text("關閉")).accessibilityIdentifier("voice-close")
            }
        }
        .padding(.top, 8)
    }
    @ViewBuilder private var statusIcon: some View {
        switch phase {
        case .listening: LiveDot(reduceMotion: reduceMotion)
        case .preparing, .understanding: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .blocked, .problem: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .permission: Image(systemName: "mic.fill").foregroundStyle(.tint)
        case .consent: Image(systemName: "sparkles").foregroundStyle(.tint)
        }
    }

    private var message: some View {
        VStack(spacing: 10) {
            Text(title)
                .font(phase == .listening && !speech.transcript.isEmpty ? .title2.weight(.semibold) : .title3.weight(.semibold))
                .foregroundStyle(phase == .preparing || (phase == .listening && speech.transcript.isEmpty) ? .secondary : .primary)
                .multilineTextAlignment(.center).lineLimit(5).minimumScaleFactor(0.75)
                .modifier(Shimmer(active: phase == .understanding && !reduceMotion))
                .contentTransition(.opacity)
                .animation(.easeOut(duration: 0.18), value: title)
                .accessibilityIdentifier("voice-headline")
            if !detail.isEmpty {
                Text(detail)
                    .font(phase == .consent ? .footnote : .subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.18), value: detail)
            }
        }
    }

    // MARK: Controls

    @ViewBuilder private var controls: some View {
        switch phase {
        case .permission:
            choices(AppText.text("允許並開始說話"), "voice-allow", primary: { session.allowVoice() })
        case .blocked:
            choices(AppText.text("開啟設定"), "voice-settings", primary: {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            })
        case .consent:
            choices(AppText.text("使用線上理解"), "voice-consent-yes", primary: { session.answerConsent(true) },
                    secondary: AppText.text("只在手機上理解"), secondaryID: "voice-consent-no", other: { session.answerConsent(false) })
        case .problem:
            choices(AppText.text("再說一次"), "voice-retry", primary: { session.listen() })
        case .preparing, .listening, .understanding, .done:
            HStack(alignment: .top) {
                side("keyboard", AppText.text("打字"), "voice-type") { session.typeInstead() }
                Spacer(minLength: 0)
                mainButton
                Spacer(minLength: 0)
                side("arrow.counterclockwise", AppText.text("再說一次"), "voice-restart") { session.listen() }
                    .disabled(phase != .listening)
            }
            .padding(.horizontal, 8)
            .opacity(phase == .done ? 0 : 1)
            .animation(.easeOut(duration: 0.2), value: phase)
        }
    }
    /// Full-width answer for a question; 「改用打字」 is always the other way out.
    private func choices(_ title: String, _ id: String, primary: @escaping () -> Void,
                         secondary: String? = nil, secondaryID: String = "voice-type", other: (() -> Void)? = nil) -> some View {
        VStack(spacing: 6) {
            Button(action: primary) {
                Text(title).font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 54)
                    .background(Color.accentFill, in: Capsule()).foregroundStyle(.white)
            }
            .buttonStyle(VoicePressStyle()).accessibilityIdentifier(id)
            Button { if let other { other() } else { session.typeInstead() } } label: {
                Text(secondary ?? AppText.text("改用打字")).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(VoicePressStyle()).foregroundStyle(.secondary).accessibilityIdentifier(secondaryID)
        }
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
    private func side(_ symbol: String, _ label: String, _ id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 19, weight: .semibold))
                    .frame(width: 56, height: 56).background(.thinMaterial, in: Circle())
                Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(VoicePressStyle()).foregroundStyle(.primary)
        .accessibilityLabel(label).accessibilityIdentifier(id)
    }
    /// 說完了: a ring fills while a pause is timed, so stopping by itself is never a surprise.
    private var mainButton: some View {
        Button {
            Haptics.stage()
            speech.finish()
        } label: {
            VStack(spacing: 8) {
                ZStack {
                    Circle().fill(Color.accentFill).frame(width: 76, height: 76)
                        .shadow(color: Color.accentColor.opacity(0.45), radius: 14, y: 4)
                    if phase == .listening {
                        Image(systemName: "checkmark").font(.system(size: 28, weight: .bold)).foregroundStyle(.white)
                            .transition(.scale.combined(with: .opacity))
                    } else {
                        ProgressView().tint(.white).transition(.opacity)
                    }
                    SilenceRing(since: speech.silenceSince, length: speech.silenceLength)
                        .frame(width: 90, height: 90)
                }
                .frame(width: 92, height: 92)
                Text(AppText.text("說完了")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(VoicePressStyle())
        .disabled(phase != .listening)
        .accessibilityLabel(AppText.text("說完了")).accessibilityIdentifier("voice-done")
    }

    private func orbTapped() {
        switch phase {
        case .listening: Haptics.stage(); speech.finish()
        case .permission: session.allowVoice()
        case .problem: session.listen()
        default: break
        }
    }
    private func feedback(from old: VoicePhase, to new: VoicePhase) {
        switch new {
        case .understanding where old == .listening: Haptics.heard()
        case .problem, .blocked: Haptics.warning()
        case .consent: Haptics.prompt()
        default: break
        }
    }
}

/// Fills while silence is timed after the words; empties when the voice starts again. One linear
/// animation per pause, run by the render server, instead of redrawing every frame.
struct SilenceRing: View {
    let since: Date?
    let length: Double
    @State private var progress: Double = 0
    var body: some View {
        Circle().trim(from: 0, to: progress)
            .stroke(Color.accentColor.opacity(0.9), style: StrokeStyle(lineWidth: 3, lineCap: .round))
            .rotationEffect(.degrees(-90))
            .opacity(since == nil ? 0 : 1)
            .allowsHitTesting(false)
            .onChange(of: since, initial: true) { _, start in
                var reset = Transaction(); reset.disablesAnimations = true
                withTransaction(reset) { progress = 0 }
                guard start != nil else { return }
                withAnimation(.linear(duration: max(length, 0.1))) { progress = 1 }
            }
    }
}

/// A red dot that breathes while the microphone is on.
private struct LiveDot: View {
    let reduceMotion: Bool
    @State private var on = false
    var body: some View {
        ContinuousMotion { running in
            Circle().fill(Color.red).frame(width: 8, height: 8)
                .overlay(Circle().stroke(Color.red.opacity(0.5), lineWidth: 2).scaleEffect(on ? 2.2 : 1).opacity(on ? 0 : 1))
                .onChange(of: running && !reduceMotion, initial: true) { _, run in
                    if run { withAnimation(.easeOut(duration: 1.1).repeatForever(autoreverses: false)) { on = true } }
                    else { var still = Transaction(); still.disablesAnimations = true; withTransaction(still) { on = false } }
                }
        }
    }
}

/// A light that sweeps across text while it is being understood.
struct Shimmer: ViewModifier {
    let active: Bool
    @State private var sweep = false
    func body(content: Content) -> some View {
        ContinuousMotion { running in shimmer(content, active: active && running) }
    }
    @ViewBuilder private func shimmer(_ content: Content, active: Bool) -> some View {
        if active {
            content.overlay {
                GeometryReader { box in
                    LinearGradient(colors: [.white.opacity(0), .white.opacity(0.75), .white.opacity(0)],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: box.size.width * 0.45)
                        .offset(x: sweep ? box.size.width : -box.size.width * 0.45)
                }
                .mask { content }
                .blendMode(.plusLighter)
                .allowsHitTesting(false)
            }
            .onAppear { withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) { sweep = true } }
            // Back at the start, so the next time something is being understood the light sweeps again.
            .onDisappear { sweep = false }
        } else {
            content
        }
    }
}

struct VoicePressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Settings › 語音與 AI: the two styles as live miniature phones, side by side. Tap one to use it.
struct VoiceStylePicker: View {
    @Binding var selection: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: Metrics.gap) {
            ForEach(VoiceStyle.allCases) { style in
                option(style)
            }
        }
        .padding(.vertical, Metrics.tight)
    }
    private func option(_ style: VoiceStyle) -> some View {
        let chosen = selection == style.rawValue
        return Button {
            guard !chosen else { return }
            Haptics.selection()
            withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8)) { selection = style.rawValue }
        } label: {
            VStack(spacing: 10) {
                preview(style)
                    .frame(height: 190)
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(chosen ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: chosen ? 2.5 : 1)
                    )
                    .scaleEffect(chosen ? 1 : 0.96)
                    .opacity(chosen ? 1 : 0.75)
                HStack(spacing: 6) {
                    Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(chosen ? Color.accentColor : Color.secondary)
                        .contentTransition(.symbolEffect(.replace))
                    Text(style.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                }
                Text(style.detail).font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("voice-style-" + style.rawValue)
    }

    /// A small phone: a calm map, then the style drawn on top of it.
    @ViewBuilder private func preview(_ style: VoiceStyle) -> some View {
        let phone = RoundedRectangle(cornerRadius: 22, style: .continuous)
        ZStack {
            MiniMap()
            switch style {
            case .glow:
                EdgeGlow(mood: .listening, reduceMotion: reduceMotion, corner: 22, scale: 0.28)
                VStack {
                    Spacer()
                    HStack(spacing: 6) {
                        VoiceOrb(mood: .listening, reduceMotion: reduceMotion, compact: true).frame(width: 18, height: 18)
                        VStack(alignment: .leading, spacing: 3) {
                            Capsule().fill(Color.primary.opacity(0.35)).frame(width: 34, height: 4)
                            Capsule().fill(Color.primary.opacity(0.6)).frame(width: 52, height: 5)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(7)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(8)
                }
            case .fullScreen:
                Rectangle().fill(.ultraThinMaterial)
                Color(uiColor: .systemBackground).opacity(0.45)
                VStack(spacing: 10) {
                    Spacer()
                    VoiceOrb(mood: .listening, reduceMotion: reduceMotion, compact: true).frame(width: 52, height: 52)
                    Capsule().fill(Color.primary.opacity(0.6)).frame(width: 58, height: 5)
                    Capsule().fill(Color.primary.opacity(0.3)).frame(width: 40, height: 4)
                    Spacer()
                    Capsule().fill(Color.accentColor).frame(width: 64, height: 12)
                        .padding(.bottom, 14)
                }
            }
        }
        .clipShape(phone)
        .compositingGroup()
    }
}

/// A few quiet streets and a park, so the previews look like the map screen.
private struct MiniMap: View {
    var body: some View {
        ZStack {
            Color(uiColor: .secondarySystemBackground)
            RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(0.18))
                .frame(width: 46, height: 38).offset(x: -18, y: -30)
            Path { path in
                path.move(to: CGPoint(x: -10, y: 40)); path.addLine(to: CGPoint(x: 200, y: 110))
                path.move(to: CGPoint(x: 60, y: -10)); path.addLine(to: CGPoint(x: 30, y: 220))
                path.move(to: CGPoint(x: -10, y: 150)); path.addLine(to: CGPoint(x: 200, y: 130))
            }
            .stroke(Color.primary.opacity(0.12), style: StrokeStyle(lineWidth: 5, lineCap: .round))
            Circle().fill(Color.blue).frame(width: 7, height: 7)
                .overlay(Circle().stroke(.white, lineWidth: 1.5))
                .offset(x: 6, y: 4)
        }
    }
}

import SwiftUI
import AppIntents
import MapKit
import TransitCore

/// The voice conversation over the map: a glow at the screen edge and one glass panel with the
/// words heard, the answer as it is spoken, and any question to answer by tapping instead. Both live
/// in a window above the app, so they stay in view when the route panel or navigation opens under them.
struct VoiceChatHost: ViewModifier {
    @ObservedObject var chat: VoiceConversation
    @Environment(\.scenePhase) private var scenePhase
    /// A place whose Apple Maps card the rider asked for.
    @State private var place: MKMapItem?
    /// The route panel, for planned routes.
    let openRoutes: () -> Void
    /// The navigation screen, once a trip has started.
    let showNavigation: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: chat.active && !chat.askingConsent) { _, visible in
                if visible { VoiceChatOverlay.shared.show(chat) } else { VoiceChatOverlay.shared.hide() }
            }
            // The microphone and voice stop when the app leaves the screen; the next tap starts a new
            // conversation. Inactive is not enough: iOS's permission prompts and Control Center pass through it.
            .onChange(of: scenePhase) { _, phase in if phase == .background, chat.active { chat.end() } }
            .alert(AppText.text("使用線上 AI？"), isPresented: Binding(
                get: { chat.askingConsent },
                set: { if !$0, chat.askingConsent { chat.answerConsent(false) } })) {
                Button(AppText.text("開始對話")) { chat.answerConsent(true) }
                Button(AppText.text("不要"), role: .cancel) { chat.answerConsent(false) }
            } message: {
                Text(AIConsent.message)
            }
            .onChange(of: chat.panelRequest) { _, request in
                guard let request else { return }
                chat.panelRequest = nil
                switch request {
                case .routes: openRoutes()
                case .navigation: showNavigation()
                case .place(let item): place = item
                }
            }
            .modifier(PlaceCard(item: $place))
    }
}

/// Apple Maps' own card for a place: opening hours, phone and website, from Apple. Before iOS 18 the
/// place opens in Apple Maps instead.
private struct PlaceCard: ViewModifier {
    @Binding var item: MKMapItem?
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.mapItemDetailSheet(item: $item)
        } else {
            content.onChange(of: item) { _, place in
                guard let place else { return }
                place.openInMaps()
                item = nil
            }
        }
    }
}

private final class VoiceChatWindow: UIWindow {
    var touchableArea: CGRect = .zero
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { touchableArea.contains(point) }
}

/// The window above the app for the conversation; only the panel takes touches, so the map, sheets
/// and buttons underneath keep working while it talks.
@MainActor
final class VoiceChatOverlay {
    static let shared = VoiceChatOverlay()
    private var window: VoiceChatWindow?
    func show(_ chat: VoiceConversation) {
        hiding?.cancel(); hiding = nil
        guard window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let window = VoiceChatWindow(windowScene: scene)
        // Above the app and its sheets, below the app's own alerts.
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue - 1)
        window.backgroundColor = .clear
        let host = UIHostingController(rootView: VoiceChatLayer(chat: chat) { [weak window] area in
            window?.touchableArea = area
        })
        host.view.backgroundColor = .clear
        window.rootViewController = host
        // Shown without becoming the key window, so the app keeps its focus and status bar.
        window.isHidden = false
        self.window = window
    }
    /// The panel's text line needs its window to be the one the keyboard types into.
    func takeKeyboard() { window?.makeKey() }
    private var hiding: Task<Void, Never>?
    /// After the panel's own exit animation, unless the conversation came back meanwhile.
    func hide(after delay: Double = 0.28) {
        hiding?.cancel()
        hiding = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            if let window = self.window, window.isKeyWindow {
                window.windowScene?.windows.first { $0 !== window && !$0.isHidden }?.makeKey()
            }
            self.window?.isHidden = true
            self.window = nil
        }
    }
}

private struct VoiceChatLayer: View {
    @ObservedObject var chat: VoiceConversation
    let reportPanel: (CGRect) -> Void
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var shown = false

    private var mood: VoiceOrb.Mood {
        switch chat.phase {
        case .listening: .listening
        case .thinking: .thinking
        case .speaking, .idle: .calm
        }
    }

    var body: some View {
        let reduceMotion = InterfaceMotion.reduced(systemReduceMotion)
        ZStack(alignment: .bottom) {
            // The rider's voice while listening, the answer's words while speaking.
            EdgeGlow(mood: mood, level: chat.phase == .speaking ? chat.output.level : chat.speech.meter, reduceMotion: reduceMotion)
                .opacity(shown ? 1 : 0)
            VoiceChatPanel(chat: chat, speech: chat.speech)
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { reportPanel(proxy.frame(in: .global)) }
                        .onChange(of: proxy.frame(in: .global)) { _, frame in reportPanel(frame) }
                })
                .padding(.horizontal, 12).padding(.bottom, 6)
                .offset(y: shown || reduceMotion ? 0 : 200)
                .opacity(shown ? 1 : 0)
        }
        .onAppear { withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.82)) { shown = true } }
        // Ending slides the panel away before the window goes.
        .onChange(of: chat.active) { _, active in
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { shown = active }
        }
    }
}

/// The glass panel: what was heard, what is said, and the choices or question that wait for an answer.
struct VoiceChatPanel: View {
    @ObservedObject var chat: VoiceConversation
    @ObservedObject var speech: SpeechInput
    @State private var askingReport = false
    @State private var draft = ""
    @FocusState private var writing: Bool
    /// The rider asked to write, so the keyboard comes up with the line; after a microphone problem it waits for a tap.
    @State private var openKeyboard = false
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    /// Every change of the panel springs into place, unless motion is reduced.
    private var motion: Animation? { InterfaceMotion.reduced(systemReduceMotion) ? nil : .spring(response: 0.36, dampingFraction: 0.86) }

    private var status: (symbol: String, text: String) {
        switch chat.phase {
        // 「請說」 only once the microphone hears, so the first word is not lost.
        case .listening: speech.listening ? ("waveform", AppText.text("請說")) : ("ellipsis", AppText.text("準備聽…"))
        case .thinking: ("ellipsis", AppText.text("想一下…"))
        case .speaking: ("speaker.wave.2.fill", AppText.text("回答中"))
        case .idle: chat.microphoneProblem != nil ? ("mic.slash.fill", AppText.text("聽不到你說話")) : ("keyboard", AppText.text("用打字問"))
        }
    }
    private func send() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = ""; writing = false
        chat.send(text)
    }
    /// A line to write in, with the microphone beside it to go back to speaking.
    private var writingRow: some View {
        HStack(spacing: 8) {
            TextField(AppText.text("想去哪裡？想問什麼？"), text: $draft).font(.body).submitLabel(.send).focused($writing)
                .onSubmit(send)
                .padding(.horizontal, 14).frame(minHeight: 44)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                // The whole capsule opens the keyboard; the field itself only hears a tap on its line of text.
                .contentShape(Capsule())
                .simultaneousGesture(TapGesture().onEnded { VoiceChatOverlay.shared.takeKeyboard(); writing = true })
                .accessibilityIdentifier("voice-chat-field")
                .onAppear { VoiceChatOverlay.shared.takeKeyboard(); if openKeyboard { openKeyboard = false; writing = true } }
            let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            Button { if empty { writing = false; chat.talk() } else { send() } } label: {
                Image(systemName: empty ? "mic.fill" : "arrow.up").font(.body.weight(.bold)).foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 44).background(Color.accentFill, in: Circle())
            }
            .buttonStyle(PhonePressStyle())
            .accessibilityLabel(empty ? AppText.text("改用說的") : AppText.text("送出"))
            .accessibilityIdentifier(empty ? "voice-chat-talk" : "voice-chat-send")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                // The light round the screen moves with the voice; the symbol only changes. Pulsing without end it
                // cost iOS 26 6% of the main thread.
                Image(systemName: status.symbol).font(.subheadline.weight(.semibold)).foregroundStyle(.tint)
                    .contentTransition(.symbolEffect(.replace))
                    .symbolFrame(22, as: .subheadline)
                Text(status.text).font(.subheadline.weight(.semibold))
                    .contentTransition(.opacity)
                Spacer(minLength: 4)
                if let remaining = chat.remaining, remaining <= 10 {
                    ModelCredit(text: AppText.text("今天還能問 %@ 次", "\(remaining)"))
                } else if let model = AssistantServer.answeredBy, chat.phase == .speaking {
                    ModelCredit(text: model)
                }
                // A wrong answer can be sent to the developer, once the rider agrees.
                if chat.reportable {
                    Button { if !chat.reported { askingReport = true } } label: {
                        Image(systemName: chat.reported ? "checkmark.bubble" : "exclamationmark.bubble").symbolSwap(chat.reported)
                            .font(.footnote.weight(.bold)).frame(width: 32, height: 32)
                            .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(chat.reported ? AppText.text("已回報") : AppText.text("回報這次回答"))
                    .accessibilityIdentifier("voice-chat-report")
                }
                // A noisy train or a quiet library: write instead.
                if !chat.typing {
                    Button { openKeyboard = true; chat.type() } label: {
                        Image(systemName: "keyboard").font(.footnote.weight(.bold)).frame(width: 32, height: 32)
                            .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AppText.text("改用打字"))
                    .accessibilityIdentifier("voice-chat-type")
                }
                // The language it listens in: a visitor can talk English to the Chinese app, and back.
                Button { chat.switchLanguage() } label: {
                    Text(verbatim: chat.language == .english ? "EN" : "中").font(.footnote.weight(.bold)).contentTransition(.opacity)
                        .frame(minWidth: 32, minHeight: 32).background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(chat.language == .english ? AppText.text("改用中文聽") : AppText.text("改用英文聽"))
                .accessibilityIdentifier("voice-chat-language")
                Button { Haptics.ended(); chat.end() } label: {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).frame(width: 32, height: 32)
                        .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                        .frame(width: 44, height: 44).contentShape(Rectangle()).padding(.horizontal, -6)
                }
                .buttonStyle(.plain).accessibilityLabel(AppText.text("結束對話")).accessibilityIdentifier("voice-chat-close")
            }
            let words = chat.phase == .listening ? speech.transcript : chat.heard
            if !words.isEmpty {
                Text(words).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    .contentTransition(.interpolate)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .accessibilityLabel(AppText.text("你說的：%@", words))
            }
            if let problem = chat.microphoneProblem, chat.phase == .idle {
                Text(problem).font(.body).fixedSize(horizontal: false, vertical: true).transition(.opacity)
                    .accessibilityIdentifier("voice-chat-problem")
                // Turned off in Settings: only there can it come back.
                if speech.blocked {
                    Button(AppText.text("開啟設定")) { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).accessibilityIdentifier("voice-chat-settings")
                }
            }
            // Listening after something was put on screen: one row, so the screen stays readable.
            let folded = chat.compact && chat.phase == .listening
            if !chat.caption.isEmpty, !folded {
                // Sentences arrive one after another; each grows in rather than jumping.
                Text(chat.caption).font(.body).fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.interpolate)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .accessibilityIdentifier("voice-chat-caption")
            }
            if let source = chat.source, !folded {
                Label(AppText.text("來源：%@", source), systemImage: "globe").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    .transition(.opacity)
            }
            // Places found on the map: a card each, with where it is and how far, tapped to choose.
            if !chat.choices.isEmpty, chat.choices.count <= 3, chat.choices.allSatisfy({ chat.place(for: $0) != nil }) {
                VStack(spacing: 6) {
                    ForEach(Array(chat.choices.enumerated()), id: \.element) { index, choice in
                        if let place = chat.place(for: choice) {
                            PlaceChoiceCard(place: place, from: chat.riderPosition, delay: Double(index) * 0.05, motion: motion) {
                                chat.choose(choice)
                            }
                        }
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            } else if !chat.choices.isEmpty {
                ChipFlow(spacing: 8) {
                    // One after another, a beat apart.
                    ForEach(Array(chat.choices.enumerated()), id: \.element) { index, choice in
                        ChoiceChip(title: choice, delay: Double(index) * 0.05, motion: motion) { chat.choose(choice) }
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
            if let pending = chat.pending {
                HStack(spacing: 8) {
                    Button { Haptics.selection(); chat.confirm(true) } label: {
                        Text(pending.question).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.borderedProminent).tint(Color.accentFill).buttonBorderShape(.capsule).accessibilityIdentifier("voice-chat-confirm")
                    Button { Haptics.selection(); chat.confirm(false) } label: {
                        Text(AppText.text("先不要")).font(.subheadline).frame(minHeight: 44).padding(.horizontal, 6)
                    }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            if chat.typing, chat.phase == .idle {
                writingRow.transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(motion, value: chat.phase)
        .animation(motion, value: chat.typing)
        .animation(motion, value: chat.microphoneProblem)
        .animation(motion, value: chat.caption)
        .animation(motion, value: chat.choices)
        .animation(motion, value: chat.compact)
        .animation(motion, value: chat.pending != nil)
        .animation(motion, value: chat.reportable)
        .animation(motion, value: chat.language)
        .animation(motion, value: speech.transcript.isEmpty)
        // A light tap when the answer starts and when listening starts again.
        .sensoryFeedback(.impact(weight: .light, intensity: 0.6), trigger: chat.phase) { _, new in new == .speaking }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .phoneGlass(in: RoundedRectangle(cornerRadius: MapChrome.Corner.card.rawValue, style: .continuous))
        // While it speaks, a tap stops it and listens: the way to cut in without waiting.
        .contentShape(RoundedRectangle(cornerRadius: MapChrome.Corner.card.rawValue, style: .continuous))
        .onTapGesture { if chat.phase == .speaking { chat.interrupt() } }
        .alert(AppText.text("回報這次回答？"), isPresented: $askingReport) {
            Button(AppText.text("回報")) { chat.reportLastAnswer() }
            Button(AppText.text("取消"), role: .cancel) {}
        } message: {
            Text(AppText.text("你說的話、這次的回答與當時的畫面摘要會傳給開發者，保存 30 天，只用來改進語音對話。"))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-chat")
    }
}

/// One choice under an answer: it springs in a beat after the one before it, and presses down when tapped.
private struct ChoiceChip: View {
    let title: String
    let delay: Double
    let motion: Animation?
    let action: () -> Void
    @State private var shown = false

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.bordered).buttonBorderShape(.capsule)
            .scaleEffect(shown ? 1 : 0.85).opacity(shown ? 1 : 0)
            .onAppear { withAnimation(motion?.delay(delay)) { shown = true } }
    }
}

/// A place offered as a choice: its name, address and distance from the rider, tapped to choose it.
private struct PlaceChoiceCard: View {
    let place: TravelPlace
    let from: Coordinate?
    let delay: Double
    let motion: Animation?
    let action: () -> Void
    @State private var shown = false

    var body: some View {
        let distance = from.map { distanceLabel($0.distance(to: place.coordinate)) }
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: place.isTransitPlace == true ? "tram.fill" : "mappin.circle.fill")
                    .font(.title3).foregroundStyle(.tint).symbolFrame(28, as: .title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.localizedName).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if !place.address.isEmpty {
                        Text(place.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if let distance { Text(distance).font(.caption.weight(.medium)).foregroundStyle(.secondary).monospacedDigit() }
                Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: MapChrome.Corner.row.rawValue, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: MapChrome.Corner.row.rawValue, style: .continuous))
        }
        .buttonStyle(PhonePressStyle())
        .scaleEffect(shown ? 1 : 0.94).opacity(shown ? 1 : 0)
        .onAppear { withAnimation(motion?.delay(delay)) { shown = true } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel([place.localizedName, place.address, distance ?? ""].filter { !$0.isEmpty }.joined(separator: "，"))
        .accessibilityHint(AppText.text("選這個地點"))
    }
}

/// 問一下 while navigating, where the home microphone is hidden.
struct VoiceChatButton: View {
    @ObservedObject var chat: VoiceConversation
    var body: some View {
        if chat.handlesMicrophone, !chat.active {
            HStack {
                Spacer()
                Button { Haptics.stage(); chat.start() } label: {
                    Label(AppText.text("問一下"), systemImage: "mic.fill").font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).frame(minHeight: 44)
                }
                .buttonStyle(PhonePressStyle()).phoneGlass(in: Capsule())
                .accessibilityIdentifier("voice-chat-navigation")
            }
        }
    }
}

/// 語音對話 (Pro) in Settings: on means the rider agreed to the conversation's use of data. Once on,
/// the rider tunes how it listens, answers and sounds.
struct VoiceChatSettings: View {
    @AppStorage(VoiceConversation.consentKey) private var enabled = false
    @AppStorage(SpeechInput.modernKey) private var modern = true
    @AppStorage(NavigationVoice.key) private var prompts = true
    @AppStorage(VoiceConversation.bargeInKey) private var bargeIn = true
    @AppStorage(VoiceSettings.cloudKey) private var cloud = true
    @AppStorage(VoiceSettings.cloudOnlyKey) private var cloudOnly = false
    @AppStorage(VoiceSettings.recognizerKey) private var recognizer = VoiceSettings.Recognizer.auto.rawValue
    @AppStorage(VoiceSettings.pauseKey) private var pause = VoiceSettings.Pause.normal.rawValue
    @AppStorage(VoiceSettings.rateKey) private var rate = VoiceSettings.Rate.normal.rawValue
    @AppStorage(VoiceSettings.lengthKey) private var length = VoiceSettings.AnswerLength.normal.rawValue
    @AppStorage(VoiceSettings.webKey) private var web = true
    @AppStorage(VoiceSettings.keepListeningKey) private var keepListening = true
    @AppStorage(VoiceSettings.chineseVoiceKey) private var chineseVoice = ""
    @AppStorage(VoiceSettings.englishVoiceKey) private var englishVoice = ""
    @State private var sample = SpeechOutput()
    /// Only the compact voice is on the phone: answers and prompts sound flat until a better one is downloaded.
    private var basicVoice: Bool {
        guard let voice = SpeechOutput.voice(language: AppLanguage.current == .english ? .english : .traditionalChinese) else { return true }
        return voice.quality == .default
    }

    var body: some View {
        Section {
            Toggle(AppText.text("使用線上 AI"), isOn: $enabled).accentSwitch().accessibilityIdentifier("voice-chat-toggle")
        } header: {
            SectionHeader(title: AppText.text("線上 AI 與語音對話"), symbol: "bubble.left.and.text.bubble.right.fill", color: Brand.accent)
        } footer: {
            Text(AppText.text("開啟後，規劃行程時由 Claude 讀懂你說或打的話，Pro 還能按麥克風和「一路」來回對話；兩者共用每天的次數（免費版 %@ 次，Pro %@ 次）。關閉時，只用手機上的規則理解中文句子。",
                              "\(OnlineJourneyReader.dailyLimit(pro: false))", "\(OnlineJourneyReader.dailyLimit(pro: true))")).sectionNote()
        }
        if enabled {
            Section {
                Toggle(AppText.text("用伺服器辨識語音"), isOn: $cloud).accentSwitch().accessibilityIdentifier("voice-chat-cloud-recognition")
                    .disabled(cloudOnly)
                if cloud {
                    Picker(AppText.text("辨識服務"), selection: $recognizer) {
                        ForEach(VoiceSettings.Recognizer.allCases) { Text($0.label).tag($0.rawValue) }
                    }.accessibilityIdentifier("voice-chat-recognizer")
                }
                // iOS 26's recogniser, on by default; off returns to the usual one, to compare.
                if #available(iOS 26.0, *) {
                    Toggle(AppText.text("新版手機語音辨識"), isOn: $modern).accentSwitch().accessibilityIdentifier("voice-chat-modern-recognition")
                        .disabled(cloudOnly)
                }
                Picker(AppText.text("說完後等多久"), selection: $pause) {
                    ForEach(VoiceSettings.Pause.allCases) { Text($0.label).tag($0.rawValue) }
                }.accessibilityIdentifier("voice-chat-pause")
                Toggle(AppText.text("回答時可以直接插話"), isOn: $bargeIn).accentSwitch().accessibilityIdentifier("voice-chat-barge-in")
                    .disabled(cloudOnly)
                Toggle(AppText.text("回答完繼續聽"), isOn: $keepListening).accentSwitch().accessibilityIdentifier("voice-chat-keep-listening")
            } header: {
                Text(AppText.text("聆聽"))
            } footer: {
                Text(cloud
                     ? AppText.text("錄音會經由本 App 的伺服器交給辨識服務（Groq 上的 Whisper 或 OpenAI）轉成文字，中英夾雜、店名和口音比較準；無法使用時改用手機上的辨識。錄音只用來轉文字，不保存。")
                     : AppText.text("只用手機上的辨識，錄音不會離開手機；中英夾雜的店名比較容易聽錯。說「我是說…」更正時，之後會自動多等一下。")).sectionNote()
            }
            Section {
                Picker(AppText.text("回答長度"), selection: $length) {
                    ForEach(VoiceSettings.AnswerLength.allCases) { Text($0.label).tag($0.rawValue) }
                }.accessibilityIdentifier("voice-chat-answer-length")
                Toggle(AppText.text("需要時上網查詢"), isOn: $web).accentSwitch().accessibilityIdentifier("voice-chat-web")
            } header: {
                Text(AppText.text("回答"))
            } footer: {
                Text(AppText.text("關閉上網查詢時，營業時間、活動等最新資訊改用模型已知的內容回答，可能不是最新的。")).sectionNote()
            }
        }
        // The voice answers and navigation prompts are spoken with; on the phone only, nothing leaves it.
        Section {
            Toggle(AppText.text("導航時語音提示"), isOn: $prompts).accentSwitch().accessibilityIdentifier("navigation-voice-toggle")
            Picker(AppText.text("語速"), selection: $rate) {
                ForEach(VoiceSettings.Rate.allCases) { Text($0.label).tag($0.rawValue) }
            }.accessibilityIdentifier("voice-chat-rate")
            voicePicker(AppText.text("中文聲音"), language: .traditionalChinese, selection: $chineseVoice)
            voicePicker(AppText.text("英文聲音"), language: .english, selection: $englishVoice)
            Button(AppText.text("試聽")) {
                let english = AppLanguage.current == .english
                sample.stop()
                sample.enqueue(english ? "The 307 to Banqiao arrives in 4 minutes." : "307 往板橋，約 4 分鐘到。",
                               language: english ? .english : .traditionalChinese)
            }.accessibilityIdentifier("voice-chat-sample")
        } header: {
            Text(AppText.text("聲音"))
        } footer: {
            if basicVoice {
                Label(AppText.text("目前只有基本語音，念起來比較生硬。到 iPhone 的「設定 > 輔助使用 > 朗讀內容 > 聲音」，在中文（台灣）下載「高品質」或「進階」語音，回答和導航提示會自然很多。"), systemImage: "waveform.badge.plus").sectionNote()
            }
        }
        if enabled {
            Section {
                // Turning it on also agrees to online understanding, which it uses for every sentence.
                Toggle(AppText.text("只用雲端"), isOn: Binding(get: { cloudOnly }, set: { on in
                    cloudOnly = on
                    if on { cloud = true; AIConsent.answer(true) }
                })).accentSwitch().accessibilityIdentifier("assistant-cloud-only")
                NavigationLink(AppText.text("資料如何使用")) {
                    List { Text(AIConsent.message) }
                        .navigationTitle(AppText.text("資料如何使用")).navigationBarTitleDisplayMode(.inline)
                }
            } header: {
                Text(AppText.text("隱私與資料"))
            } footer: {
                Text(AppText.text("只用雲端：語音辨識和理解都只交給伺服器；伺服器沒回應時會直接告訴你，不會改用手機上的結果。每句話會多等一下。")).sectionNote()
            }
        }
    }

    /// The phone's voices for a language, best first; 「自動」 picks the best each time.
    private func voicePicker(_ title: String, language: AppLanguage, selection: Binding<String>) -> some View {
        let voices = SpeechOutput.voices(language: language).sorted { ($0.quality.rawValue, $0.name) > ($1.quality.rawValue, $1.name) }
        return Picker(title, selection: selection) {
            Text(AppText.text("自動")).tag("")
            ForEach(voices, id: \.identifier) { voice in
                Text(voice.quality == .default ? voice.name : "\(voice.name)（\(AppText.text(voice.quality == .premium ? "進階" : "高品質"))）")
                    .tag(voice.identifier)
            }
        }
    }
}

/// A conversation started from Siri, picked up by the home screen when the app opens.
@MainActor
enum VoiceChatLaunch {
    static let notification = Notification.Name("TaipeiBusVoiceChatLaunch")
    private(set) static var pending = false
    static func request() {
        pending = true
        NotificationCenter.default.post(name: notification, object: nil)
    }
    static func take() -> Bool { defer { pending = false }; return pending }
}

extension AskTaipeiBusIntent {
    /// Runs the intent in the app; the widget extension, which shares the intent, never sets it.
    @MainActor static func connect() { handler = { VoiceChatLaunch.request() } }
}

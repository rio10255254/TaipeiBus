import Foundation
import AVFoundation
import MapKit
import UIKit
import TransitCore

/// Speaks the assistant's answers with the best Taiwanese Mandarin voice on the phone. The written
/// caption stays as it is; only the voice hears route numbers digit by digit.
@MainActor
final class SpeechOutput: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var speaking = false
    /// How lively the voice is right now, 0…1: each word lifts it and it settles between words, so the
    /// glow moves with the answer as it does with the rider's voice.
    let level = VoiceLevel()
    private var words = 0
    private let synthesizer = AVSpeechSynthesizer()
    /// Sentences handed to the synthesizer and not yet spoken.
    private var queued: [AVSpeechUtterance] = []
    /// Sentences cut off by `stop()`, kept until they report back late so that report cannot end the
    /// next answer early.
    private var stopped: [AVSpeechUtterance] = []
    /// With VoiceOver on, the whole answer is announced at the end in the rider's own voice settings.
    private var announcement = ""
    private var done: CheckedContinuation<Void, Never>?
    /// Navigation prompts: spoken over other audio briefly, also behind the Lock Screen.
    private let prompts: Bool

    init(prompts: Bool = false) {
        self.prompts = prompts
        super.init()
        synthesizer.delegate = self
    }

    /// The voice the rider picked in Settings, else an enhanced or premium one when downloaded, otherwise
    /// the standard one.
    static func voice(language: AppLanguage) -> AVSpeechSynthesisVoice? {
        if let chosen = VoiceSettings.voice(language: language).flatMap(AVSpeechSynthesisVoice.init(identifier:)) { return chosen }
        let voices = Self.voices(language: language)
        return voices.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: Self.code(language))
    }

    static func voices(language: AppLanguage) -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language == code(language) }
    }

    private static func code(_ language: AppLanguage) -> String { language == .english ? "en-US" : "zh-TW" }

    /// Returns when the sentence has been spoken or `stop()` cut it short.
    func speak(_ text: String, routes: [String] = [], language: AppLanguage = .current) async {
        stop()
        enqueue(text, routes: routes, language: language)
        await finishSpeaking()
    }

    /// Speaks a sentence after the ones already queued, without waiting: the first sentence of an
    /// answer starts while the rest is still on its way.
    func enqueue(_ text: String, routes: [String] = [], language: AppLanguage = .current) {
        guard !text.isEmpty else { return }
        // VoiceOver reads it in the rider's own voice settings instead of a second voice over it.
        // Behind the Lock Screen VoiceOver announces nothing, so prompts are spoken there.
        if UIAccessibility.isVoiceOverRunning, !prompts || UIApplication.shared.applicationState == .active { announcement += text; return }
        if queued.isEmpty {
            let session = AVAudioSession.sharedInstance()
            if prompts {
                try? session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            } else if session.category != .playAndRecord {
                // The conversation's own session plays as well as listens; it is left as it is.
                try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            }
            try? session.setActive(true)
        }
        let utterance = AVSpeechUtterance(string: SpokenAnswer.speakable(text, routes: routes))
        utterance.voice = Self.voice(language: language)
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * VoiceSettings.rate.multiplier)
        queued.append(utterance)
        speaking = true
        synthesizer.speak(utterance)
    }

    /// Returns once everything queued has been spoken or `stop()` cut it short.
    func finishSpeaking() async {
        if !announcement.isEmpty {
            let text = announcement
            announcement = ""
            // Until VoiceOver says it has finished, so listening does not start over it; a long
            // pause covers an announcement that never reports back.
            let finished = NotificationCenter.default.notifications(named: UIAccessibility.announcementDidFinishNotification)
            UIAccessibility.post(notification: .announcement, argument: text)
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await _ in finished { return } }
                group.addTask { try? await Task.sleep(for: .seconds(min(30, 2 + Double(text.count) * 0.35))) }
                await group.next()
                group.cancelAll()
            }
            return
        }
        guard !queued.isEmpty else { return }
        await withCheckedContinuation { continuation in
            // Only one wait at a time: an earlier one is let go rather than left hanging.
            done?.resume()
            done = continuation
        }
    }

    func stop() {
        stopped = Array((stopped + queued).suffix(8))
        queued = []
        announcement = ""
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        finish()
    }

    private func finish() {
        done?.resume(); done = nil
        speaking = false; level.value = 0
    }

    private func spokeWord() {
        words += 1
        let word = words
        level.value = Double.random(in: 0.6...0.95)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(170))
            guard let self, self.words == word, self.speaking else { return }
            self.level.value = 0.3
        }
    }

    private func spoken(_ utterance: ObjectIdentifier) {
        if let index = stopped.firstIndex(where: { ObjectIdentifier($0) == utterance }) { stopped.remove(at: index); return }
        guard let index = queued.firstIndex(where: { ObjectIdentifier($0) == utterance }) else { return }
        queued.remove(at: index)
        if queued.isEmpty { finish() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.spoken(id) }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        Task { @MainActor in self.spokeWord() }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.spoken(id) }
    }
}

/// The voice conversation (Pro): listen, think, speak, and listen again, until the rider is done or
/// stays quiet. The server reads what was said; the app supplies every number and runs the actions.
@MainActor
final class VoiceConversation: ObservableObject {
    enum Phase: Equatable { case idle, listening, thinking, speaking }
    /// What the home screen should open for the result.
    enum PanelRequest: Equatable { case routes, navigation, place(MKMapItem) }

    @Published private(set) var active = false
    @Published private(set) var phase = Phase.idle
    /// The rider writes instead of speaking: chosen with the keyboard button, or because the microphone
    /// would not open. Answers are still spoken, and nothing listens until they switch back.
    @Published private(set) var typing = false
    /// Why the conversation went over to typing by itself; nil when the rider chose it.
    @Published private(set) var microphoneProblem: String?
    /// The rider's words as they are heard.
    @Published private(set) var heard = ""
    /// What the assistant said last, as written.
    @Published private(set) var caption = ""
    /// The page an answer from the web came from, shown in small print under it.
    @Published private(set) var source: String?
    @Published private(set) var choices: [String] = []
    /// Something was put on screen for the rider: while listening, the panel keeps to one row so it
    /// covers as little of it as it can.
    @Published private(set) var compact = false
    /// Asked and waiting for a yes: shown as a button as well.
    @Published private(set) var pending: VoiceAction?
    /// Turns left today, once the server has said.
    @Published private(set) var remaining: Int?
    /// Heard and spoken in this language: the app's own until the rider switches it in the panel, so a
    /// visitor can talk English to the Chinese app. Claude answers in the language it hears.
    @Published private(set) var language = VoiceConversation.savedLanguage
    @Published var askingConsent = false
    @Published var panelRequest: PanelRequest?

    let speech = SpeechInput()
    let output = SpeechOutput()
    private unowned let model: TransitAppModel
    private var history = VoiceHistory()
    private var work: Task<Void, Never>?
    /// A trip was handed to the planner this turn: once the answer is spoken, what it found is followed up.
    private var planning = false
    /// The planner's places or options offered as choices, in the order shown.
    private var planPlaces: [TravelPlace] = []
    private var planOptions: [String] = []
    /// `planPlaces` are what 「找附近的…」 found: choosing one plans a trip to it.
    private var nearbyChoices = false
    /// The rider asked what is near: once the answer is spoken, the app finds it and says what it found.
    private var nearbyQuery: String?
    /// A later leg of the trip was asked for (「下一段」); `planLeg` is the one whose place is being chosen.
    private var legRequest: Int?
    private var planLeg: Int?
    /// Asked by the app when the conversation opens (arrived at a stop, the next one waiting).
    private var openingQuestion: (question: String, action: VoiceAction)?
    /// The Public Transportation Office's latest notices, once the conversation asked for them.
    private var notices: [OfficialNotice]?
    /// The last answer, as the rider may report it: what was heard, what was said, the state it came from.
    private var lastTurn: [String: String]?
    /// The last answer can be reported, and whether it has been.
    @Published private(set) var reportable = false
    @Published private(set) var reported = false

    init(model: TransitAppModel) { self.model = model }

    /// The place a choice names, when it is one found on the map, so it is shown as a card with its
    /// address and distance rather than a bare name.
    func place(for choice: String) -> TravelPlace? {
        if let index = choices.firstIndex(of: choice), planPlaces.indices.contains(index) { return planPlaces[index] }
        guard choice.count >= 2 else { return nil }
        let found = foundPlaces.flatMap(\.places)
        return found.first { $0.localizedName == choice }
            ?? found.first { $0.localizedName.contains(choice) || choice.contains($0.localizedName) }
    }
    /// Where the rider is, for the distance on a place card.
    var riderPosition: Coordinate? { model.location.usableCoordinate }

    static var consentKey: String { AIConsent.key }
    /// The voice consent the server's data use matches.
    static let consentVersion = 1
    /// The consent that also covers the turn's audio, given with the server recognition setting.
    static let audioConsentVersion = 2
    /// nil until asked; false keeps the microphone on the one-sentence planner.
    static var consent: Bool? { AIConsent.answer }
    static var available: Bool { AssistantServer.configured || testsPanel }
    /// A check of the panel with a microphone that will not open: no server, plan or consent is needed for it.
    private static var testsPanel: Bool {
#if DEBUG
        ProcessInfo.processInfo.arguments.contains("--test-microphone-fails")
#else
        false
#endif
    }
    static let languageKey = "voiceConversationLanguage.v1"
    private static var savedLanguage: AppLanguage {
        UserDefaults.standard.string(forKey: languageKey).flatMap(AppLanguage.init(rawValue:))
            ?? (AppLanguage.current == .english ? .english : .traditionalChinese)
    }
    /// Stop and place names put back into what was heard: 忠孝敦華 becomes 忠孝敦化. Built in the
    /// background when a conversation starts and used once ready; Chinese only.
    private var names: NameCorrection?

    /// The microphone opens the conversation for Pro riders who have not turned it down; everyone else
    /// keeps the one-sentence planner.
    var handlesMicrophone: Bool { Self.testsPanel || (Self.available && model.purchases.hasPro && Self.consent != false) }

    private static let goodbyes = ["謝謝", "沒事了", "沒有了", "不用了", "掰掰", "再見", "好了"]
    /// 「結束」 alone ends the conversation; 「結束導航」 is a request about the trip.
    private static let endings: Set<String> = ["結束", "結束吧", "結束對話", "結束了"]
    private static let englishGoodbyes = ["thanks", "thank you", "bye", "that's all", "that is all", "never mind", "nothing else"]

    private func isGoodbye(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.count <= 20, Self.englishGoodbyes.contains(where: lowered.contains) { return true }
        let plain = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if Self.endings.contains(plain) { return true }
        return text.count <= 6 && Self.goodbyes.contains(where: text.contains)
    }

    // MARK: Starting and ending

    /// `first` is what the rider already said elsewhere (into the search box), answered as the first
    /// turn; `heard` its other readings.
    func start(saying first: String? = nil, heard readings: [String] = []) {
        guard Self.available else { return }
        guard model.purchases.hasPro || Self.testsPanel else { model.showingProPlans = true; return }
        active = true; typing = false; microphoneProblem = nil
        history = VoiceHistory(); pending = nil; choices = []; caption = ""; heard = ""
        speech.duplex = true; AssistantServer.warm()
        names = nil; language = Self.savedLanguage; compact = false; planning = false; planPlaces = []; planOptions = []; notices = nil
        nearbyChoices = false; nearbyQuery = nil
        lastTurn = nil; reportable = false; reported = false
        // Built for Chinese even when listening in English, so switching languages needs no wait.
        Task { [weak self, model = self.model] in
            let built = await SpokenNames.correction(model: model)
            self?.names = built
        }
        openingTurn = first.map { ($0, readings) }
        legRequest = nil; planLeg = nil
        if Self.consent == true || Self.testsPanel { beginTalking() } else { askingConsent = true }
    }

    /// The app asks first, e.g. on arriving at one stop of a trip with several: the question is spoken
    /// and a yes, said or tapped, runs `action`. Only when the rider already talks to the assistant.
    func offer(_ question: String, action: VoiceAction) {
        guard !active, Self.available, model.purchases.hasPro, Self.consent == true else { return }
        openingQuestion = (question, action)
        start()
    }
    /// What was said before the conversation opened, waiting for it.
    private var openingTurn: (text: String, others: [String])?

    private func beginTalking() {
        if let asked = openingQuestion {
            openingQuestion = nil
            pending = asked.action
            history.append(user: "", said: asked.question)
            return respond(asked.question, followUp: true)
        }
        guard let first = openingTurn else { return listen(firstTurn: true) }
        openingTurn = nil
        alternatives = first.others
        handle(first.text)
    }

    func answerConsent(_ allowed: Bool) {
        AIConsent.answer(allowed)
        askingConsent = false
        if allowed { beginTalking() } else { openingTurn = nil; openingQuestion = nil; end() }
    }

    func end() {
        work?.cancel(); work = nil
        // A place or question about a trip it was planning stays on screen, in the planner's sheet.
        if active { model.assistant.voiceEnded() }
        speech.duplex = false
        speech.stop(); output.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        active = false; phase = .idle; typing = false; microphoneProblem = nil; pending = nil; choices = []; askingConsent = false
    }

    /// Tapped while it speaks: stop talking and listen right away.
    func interrupt() {
        guard active else { return }
        work?.cancel(); work = nil
        output.stop()
        listen(firstTurn: false)
    }

    /// The keyboard button: from now on the rider writes, until they tap the microphone again.
    func type() {
        guard active, !typing else { return }
        Haptics.selection()
        JourneyDiagnostics.shared.record("voice typing")
        work?.cancel(); work = nil
        speech.stop(); output.stop()
        typing = true; phase = .idle
    }
    /// Back to speaking, which also tries the microphone again after it would not open.
    func talk() {
        guard active else { return }
        typing = false; microphoneProblem = nil
        work?.cancel(); work = nil
        output.stop()
        listen(firstTurn: false)
    }
    func send(_ text: String) {
        let text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        guard active, !text.isEmpty else { return }
        Haptics.selection()
        microphoneProblem = nil
        speech.stop(); output.stop()
        handle(text)
    }

    func choose(_ choice: String) {
        guard active else { return }
        Haptics.selection()
        speech.stop(); output.stop()
        handle(choice)
    }

    /// Sends the last answer to the developer, kept 30 days, after the rider agreed in the panel.
    func reportLastAnswer() {
        guard let lastTurn, !reported else { return }
        reported = true
        Task {
            let body: [String: Any] = ["consent": Self.consentVersion, "feedback": lastTurn]
            let status = (try? await AssistantServer.post("converse", body: body, timeout: 10))?.1 ?? 0
            JourneyDiagnostics.shared.record("voice report status=\(status)")
            if status != 200 { reported = false }
        }
    }

    /// The panel's language button: listen in the other language from now on, starting right away.
    func switchLanguage() {
        guard active else { return }
        language = language == .english ? .traditionalChinese : .english
        UserDefaults.standard.set(language.rawValue, forKey: Self.languageKey)
        JourneyDiagnostics.shared.record("voice language \(language.rawValue)")
        work?.cancel(); work = nil
        speech.stop(); output.stop()
        guard !typing else { phase = .idle; return }
        listen(firstTurn: false)
    }

    /// The confirmation button: the same as saying yes or no.
    func confirm(_ yes: Bool) {
        guard active else { return }
        speech.stop(); output.stop()
        handle(yes ? (language == .english ? "yes" : "好") : (language == .english ? "no" : "不要"))
    }

    // MARK: The loop

    private func listen(firstTurn: Bool) {
        guard active else { return }
        guard !typing else { phase = .idle; return }
        phase = .listening; heard = ""
        // The microphone's own start says 「請說」 with its tap, so no word is said before it hears.
        speech.pauseAfterWords = pause
        // A follow-up waits a little less than the first question.
        speech.waitForWords = firstTurn ? 7 : 6
        AssistantServer.warm()
        // Already listening under the answer and nothing of it was heard back (headphones): go on with it.
        if speech.listening, speech.held, speech.transcript.isEmpty { Haptics.listening(); speech.release(); return }
        startListening(hold: false)
    }

    /// Talking over an answer (setting on, not with VoiceOver): the microphone listens while it speaks,
    /// and the answer stops once the rider says something it did not.
    static let bargeInKey = "voiceBargeIn.v1"
    static var bargeIn: Bool { UserDefaults.standard.object(forKey: bargeInKey) as? Bool ?? true }
    /// The latest words heard under the answer that were only its own voice.
    private var echo = ""

    private func listenWhileSpeaking() {
        guard Self.bargeIn, active, !typing, !UIAccessibility.isVoiceOverRunning, !speech.listening, !speech.preparing,
              !speech.failed, !speech.blocked else { return }
        echo = ""
        startListening(hold: true)
    }

    private func heardWhileSpeaking(_ text: String) {
        guard active, phase == .speaking, speech.held else { return }
        // The loudspeaker's sound reaches the microphone; headphones' does not.
        let loudspeaker = AVAudioSession.sharedInstance().currentRoute.outputs
            .contains { $0.portType == .builtInSpeaker || $0.portType == .builtInReceiver }
        guard VoiceEcho.interrupts(heard: text, spoken: caption, strict: loudspeaker) else { echo = text; return }
        JourneyDiagnostics.shared.record("voice barge-in loudspeaker=\(loudspeaker)")
        work?.cancel(); work = nil
        output.stop()
        phase = .listening; heard = ""
        Haptics.listening()
        speech.pauseAfterWords = pause; speech.waitForWords = 6
        speech.release(dropping: echo)
    }

    private func startListening(hold: Bool) {
        let hints = VoiceStateBuilder(model: model).hints(language: language)
        Task {
            await speech.start(language: language, hints: hints, modern: true, hold: hold,
                               record: VoiceSettings.cloudRecognition || VoiceSettings.cloudOnly,
                               onWords: hold ? { [weak self] text in
                self?.heardWhileSpeaking(text)
            } : nil, unheard: { [weak self] in
                guard let self else { return }
                // Silence after an answer simply ends the conversation. A microphone or recognition problem
                // says so and leaves a place to write, so the question can still be asked.
                guard self.speech.failed, let problem = self.speech.problem else { return self.end() }
                // Only listening under an answer: that answer goes on, and the next turn is written.
                self.typing = true; self.microphoneProblem = problem
                JourneyDiagnostics.shared.record("voice typing after microphone problem")
                guard !hold else { return }
                self.phase = .idle; self.heard = ""
                self.output.enqueue(problem, language: self.language)
                self.work = Task { await self.output.finishSpeaking() }
            }, finished: { [weak self] text in
                guard let self else { return }
                // 「只用雲端」: what was said is the server's, written down before anything is decided; the
                // phone's live words go with it as another reading for Claude to weigh, never in its place.
                if VoiceSettings.cloudOnly {
                    guard let sound = self.speech.audio else { return self.respond(self.phrase("伺服器沒有聽清楚，請再說一次。"), followUp: true) }
                    self.alternatives = Array(([text] + self.speech.alternatives).filter { !$0.isEmpty }.prefix(4))
                    return self.hearOnServer(sound, vocabulary: Array(hints.prefix(60)))
                }
                let corrected = self.language == .traditionalChinese ? self.names?.correct(text) ?? text : text
                if corrected != text { JourneyDiagnostics.shared.record("voice heard \(text) as \(corrected)") }
                self.alternatives = self.speech.alternatives.map {
                    self.language == .traditionalChinese ? self.names?.correct($0) ?? $0 : $0
                }
                self.audio = self.speech.audio.map { (sound: $0, vocabulary: Array(hints.prefix(60))) }
                self.handle(corrected)
            })
        }
    }

    private func hearOnServer(_ sound: Data, vocabulary: [String]) {
        phase = .thinking; heard = ""
        work = Task {
            do {
                let words = try await CloudSpeech.transcribe(sound, language: language, vocabulary: vocabulary)
                guard !Task.isCancelled, active else { return }
                handle(words)
            } catch {
                guard !Task.isCancelled, active else { return }
                JourneyDiagnostics.shared.record("voice server-only unheard \(String(describing: error).prefix(40))")
                respond(phrase("伺服器沒有聽清楚，請再說一次。"), followUp: true)
            }
        }
    }

    /// The pause that ends a turn, longer for a rider who had to correct themselves.
    static let pauseKey = "voicePause.v1"
    private var pause: Double {
        get {
            let usual = VoiceSettings.pause.seconds
            let stored = UserDefaults.standard.object(forKey: Self.pauseKey) as? Double ?? usual
            return min(max(stored, usual), VoicePatience.longest(usual: usual))
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.pauseKey) }
    }

    /// Places looked up on the map for the model (find_place, or a planned place the map could not
    /// find), shown to it in the next state; cleared when the rider says something new.
    private var foundPlaces: [(query: String, places: [TravelPlace])] = []
    private var unfoundPlace: String?
    /// The model was asked once more about a place the planner could not find; once per turn.
    private var placeRetried = false
    /// The rider's last words, for asking about them again after a lookup.
    private var lastUtterance = ""
    /// The last trip asked for, so a place corrected after the map could not find it keeps its time,
    /// later stops, preference and limits.
    private var lastPlan: (time: String, then: String, mode: String, preference: String, avoid: TripAvoidance)?

    /// The recogniser's other readings of what was just said, and its audio for the server's recogniser,
    /// sent with it once.
    private var alternatives: [String] = []
    private var audio: (sound: Data, vocabulary: [String])?

    private func handle(_ text: String) {
        guard active else { return }
        let others = alternatives, sound = audio; alternatives = []; audio = nil
        pause = VoicePatience.next(pause, after: text, usual: VoiceSettings.pause.seconds)
        // A tapped choice can arrive while the last answer is still being spoken; that answer's wait
        // must not go on to open the microphone over this one.
        work?.cancel(); work = nil
        // A breath, a cough or the answer trailing off (「嗯」) is not a turn: listen on without asking anyone.
        if pending == nil, choices.isEmpty, VoiceNoise.isFiller(text) {
            JourneyDiagnostics.shared.record("voice noise ignored")
            return listen(firstTurn: false)
        }
        heard = text
        if !planPlaces.isEmpty || !planOptions.isEmpty {
            if let index = VoiceChoice.pick(text, among: choices) { return choosePlan(index) }
            // One place offered: 「好」 takes it.
            if choices.count == 1, VoiceConfirmation.read(text) == .yes { return choosePlan(0) }
        }
        planPlaces = []; planOptions = []; planLeg = nil; nearbyChoices = false
        if let pending {
            switch VoiceConfirmation.read(text) {
            case .yes:
                self.pending = nil
                run(pending)
                respond(acknowledgement(pending), followUp: false)
                return
            case .no:
                self.pending = nil
                respond(phrase("好，先不要。"), followUp: true)
                return
            case .unclear: break
            }
        }
        if isGoodbye(text) {
            work = Task { await say(phrase("好，有需要再叫我。")); end() }
            return
        }
        foundPlaces = []; unfoundPlace = nil; placeRetried = false
        work = Task { await turn(text, alternatives: others, audio: sound, lookups: 1) }
    }

    /// `remember` is false when the same words are asked about again (after the planner could not find
    /// a place), so they are not in the history twice.
    private func turn(_ text: String, alternatives: [String] = [], audio: (sound: Data, vocabulary: [String])? = nil, lookups: Int,
                      remember: Bool = true) async {
        phase = .thinking; choices = []; source = nil
        // Names and figures in the language the rider speaks, so the voice can say them.
        let context = AppLanguage.$override.withValue(language) {
            VoiceStateBuilder(model: model).context(pending: pending, notices: notices, places: foundPlaces, unfound: unfoundPlace,
                                                    asked: unfoundPlace == nil ? nil : lastPlanSummary)
        }
        var body: [String: Any] = ["utterance": text, "alternatives": alternatives, "state": context.prompt(), "history": history.json,
                                   "consent": Self.consentVersion, "stream": true,
                                   "answerLength": VoiceSettings.answerLength.rawValue, "web": VoiceSettings.webLookups,
                                   "speechProvider": VoiceSettings.recognizer.rawValue]
        // The turn's own audio, written down again on the server; the rider agreed to it with the setting.
        if let audio {
            body["audio"] = audio.sound.base64EncodedString(); body["consent"] = Self.audioConsentVersion
            body["audioLanguage"] = language == .english ? "en" : "zh"; body["vocabulary"] = audio.vocabulary
        }
        var text = text
        var answer = SpokenTurn(context: context, heard: text)
        func speak(_ sentence: String) { speakPart(sentence, routes: context.names) }
        do {
            let (lines, response) = try await AssistantServer.stream("converse", body: body, timeout: 9)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200: break
            case 403:
                model.showingProPlans = true
                return respond(phrase("語音對話是 Pro 功能，可以在方案頁開啟。"), followUp: false)
            case 429: return respond(phrase("今天的線上 AI 次數用完了，明天再聊，或改用打字搜尋。"), followUp: false)
            default: return respond(phrase("我現在連不上，請稍後再試一次。"), followUp: false)
            }
            var final: [String: Any]?
            for try await line in lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data:"),
                      let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { continue }
                // The first sentence is spoken while the rest of the answer is still being written.
                // What the server heard in the audio: shown, and kept as what the rider said.
                if let words = event["heard"] as? String, !words.isEmpty {
                    if words != text { JourneyDiagnostics.shared.record("voice server heard \(words.count) chars") }
                    text = words; heard = words
                }
                // The places of the answer's trip or lookup, found on the map while the rest is written.
                if let names = event["looking"] as? [String], !names.isEmpty { model.assistant.lookAhead(names) }
                if let words = event["say"] as? String { answer.receive(words).forEach(speak) }
                if event["said"] as? Bool == true { answer.finishWords().forEach(speak) }
                if event["reply"] != nil || event["error"] != nil { final = event; break }
            }
            try Task.checkCancellation()
            guard let final, let json = final["reply"] as? [String: Any], let reply = VoiceReply(json: json) else {
                // Cut off after some of the answer was spoken: let the rider go on from there.
                if !answer.spoken.isEmpty { return respond(nil, followUp: true) }
                return respond(phrase("我現在連不上，請稍後再試一次。"), followUp: true)
            }
            AssistantServer.answered(by: final["model"] as? String, response: response)
            if let used = final["used"] as? Int, let limit = final["limit"] as? Int { remaining = max(0, limit - used) }
            // The state had no answer: look it up while 「我查一下」 is spoken, then ask once more.
            if lookups > 0, let lookup = reply.actions.first(where: Self.isLookup),
               await self.lookup(lookup) {
                return await turn(text, lookups: lookups - 1, remember: remember)
            }
            compact = reply.actions.contains { !Self.isLookup($0) }
            for action in reply.actions { run(action) }
            pending = reply.confirm
            choices = reply.choices
            // An answer from the web: its times may be checked against what its sources said.
            let quoted = (final["quoted"] as? [String]) ?? []
            source = ((final["sources"] as? [[String: Any]])?.first?["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            answer.finish(choices: reply.choices, quoted: quoted).forEach(speak)
            var said = answer.spoken.joined()
            if let failure = answer.refused { JourneyDiagnostics.shared.record("voice left out \(failure)") }
            // A sentence with a live figure the app cannot vouch for was left out; only when nothing at
            // all could be said is the rider told so.
            if let failure = answer.refused, answer.spoken.isEmpty {
                let fallback: String
                let planning = reply.actions.contains { if case .planTrip = $0 { true } else { false } }
                // The words failed, not what was asked: a trip already being planned is not "can't find it".
                if planning { fallback = phrase("好，我來規劃。") }
                else if case .unknownSlot = failure, !compact { fallback = phrase("這個我現在查不到，可以換個方式問嗎？") }
                else { fallback = phrase("結果在畫面上，請看一下。") }
                speak(fallback)
                said += fallback
            }
            if remember { history.append(user: text, said: said) } else { history.append(user: "", said: said) }
            lastUtterance = text
            lastTurn = ["heard": text, "said": said, "state": context.prompt(), "model": (final["model"] as? String) ?? ""]
            reportable = true; reported = false
            // Off in Settings, the conversation ends after an answer unless it asked something back.
            respond(nil, followUp: VoiceSettings.keepListening || reply.followUp)
        } catch {
            guard !Task.isCancelled else { return }
            if !answer.spoken.isEmpty { return respond(nil, followUp: true) }
            respond(phrase(typing ? "連線不穩，請再試一次。" : "連線不穩，請再說一次。"), followUp: true)
        }
    }

    /// One sentence of the answer, after any already queued; the caption grows with it.
    private func speakPart(_ sentence: String, routes: [String]) {
        guard !Task.isCancelled, active else { return }
        caption = phase == .speaking ? caption + sentence : sentence
        phase = .speaking
        output.enqueue(sentence, routes: routes, language: language)
        listenWhileSpeaking()
    }

    private static func isLookup(_ action: VoiceAction) -> Bool {
        switch action {
        case .lookup, .notices, .findPlace: true
        default: false
        }
    }

    /// Speak, then keep listening so the rider can simply go on talking. Without a sentence, it waits
    /// for what is already being spoken.
    private func respond(_ sentence: String?, followUp: Bool, routes: [String] = []) {
        work?.cancel()
        work = Task {
            if let sentence { await say(sentence, routes: routes) } else { await output.finishSpeaking() }
            guard !Task.isCancelled, active else { return }
            if let query = nearbyQuery { nearbyQuery = nil; await followNearby(query) }
            guard !Task.isCancelled, active else { return }
            if planning { planning = false; await followPlan() }
            guard !Task.isCancelled, active else { return }
            if followUp || pending != nil || !choices.isEmpty { listen(firstTurn: false) } else { end() }
        }
    }

    private func say(_ sentence: String, routes: [String] = []) async {
        caption = sentence; phase = .speaking
        output.stop()
        output.enqueue(sentence, routes: routes, language: language)
        listenWhileSpeaking()
        await output.finishSpeaking()
    }

    private func acknowledgement(_ action: VoiceAction) -> String {
        switch action {
        case .startNavigation: model.planner.started ? phrase("好，開始導航。") : phrase("目前沒有可以開始的路線。")
        case .boarded: phrase("好，已上車，我會提醒你下車。")
        case .alighted: phrase("好，已下車。")
        case .endTrip: phrase("好，行程結束。")
        default: phrase("好。")
        }
    }

    /// A fixed sentence in the language the conversation is in, which may not be the app's.
    private func phrase(_ key: String, _ values: String...) -> String { AppText.format(key, values: values, language: language) }

    // MARK: Following the planner

    /// The planner finds the places after the answer was spoken, and the answer only said what was
    /// understood: what came of it is said here, from the planner's own result. A place it could not
    /// settle is asked about, with what it found to say or tap; the sheet stays closed.
    private func followPlan() async {
        if let leg = legRequest {
            legRequest = nil
            return await followLeg(leg)
        }
        let assistant = model.assistant
        var waited = 0
        while (assistant.busy || assistant.fixSearching), waited < 48 {
            try? await Task.sleep(for: .milliseconds(250)); waited += 1
        }
        guard !Task.isCancelled, active else { return }
        // The map could not find the place Claude named: Claude sees what the search found and decides
        // (another name, a branch, or a question), once, before the rider is asked.
        if let problem = assistant.problem, !problem.keyword.isEmpty, !problem.unsaved, !placeRetried, !lastUtterance.isEmpty {
            placeRetried = true
            unfoundPlace = problem.keyword
            foundPlaces = [(problem.keyword, Array(assistant.fixResults.prefix(4)))]
            JourneyDiagnostics.shared.record("voice plan unsettled asking model places=\(assistant.fixResults.count)")
            return await turn(lastUtterance, lookups: 1, remember: false)
        }
        if let problem = assistant.problem, !problem.keyword.isEmpty {
            planPlaces = Array(assistant.fixResults.prefix(3))
            choices = planPlaces.map(\.localizedName)
            compact = false
            JourneyDiagnostics.shared.record("voice plan unsettled places=\(planPlaces.count)")
            let named = planPlaces.filter { JourneyAssistantSession.matches($0, problem.keyword) }
            let sentence: String
            if planPlaces.isEmpty {
                sentence = phrase("找不到「%@」，請換個說法，例如加上分店或附近的地標。", problem.keyword)
            } else if named.isEmpty {
                // What the search found is not what was said (a honey shop for an Apple store): shown, not offered as the answer.
                sentence = phrase("找不到「%@」，畫面上是名字相近的地點；也可以換個說法，例如加上分店或附近的地標。", problem.keyword)
            } else if planPlaces.count == 1 {
                sentence = phrase("是「%@」嗎？說「好」就規劃，或換個說法。", planPlaces[0].localizedName)
            } else {
                sentence = phrase("「%@」要去哪一個？可以直接說或點選。", problem.keyword)
            }
            await say(sentence)
        } else if assistant.problem == .location {
            compact = false
            await say(phrase("要從目前位置出發需要定位，請開啟定位，或說從哪裡出發。"))
        } else if let clarification = assistant.clarification {
            planOptions = clarification.options
            choices = Array(planOptions.prefix(3))
            compact = false
            await say(clarification.question)
        } else if let message = assistant.message {
            compact = false
            await say(message)
        } else if model.planner.destination != nil, !model.planner.started {
            await sayPlan()
        }
    }

    /// A later leg asked for by voice: shown and said once its place is known. A place the map could
    /// not settle is offered as the places it found.
    private func followLeg(_ index: Int) async {
        guard let trip = model.assistantTrip, trip.stops.indices.contains(index) else { return }
        let name = trip.stops[index].place?.localizedName ?? trip.stops[index].name
        if index == trip.leg, model.planner.destination != nil { return await sayPlan() }
        if model.planner.started, !model.planner.arrived {
            compact = false
            return await say(phrase("導航中，到了「%@」再看下一段。", model.planner.destination?.localizedName ?? phrase("目的地")))
        }
        var waited = 0
        while model.assistantTrip?.stops[index].place == nil, model.assistant.findingStops, waited < 16 {
            try? await Task.sleep(for: .milliseconds(250)); waited += 1
        }
        guard !Task.isCancelled, active else { return }
        guard model.assistantTrip?.stops[index].place != nil else {
            planPlaces = Array(model.assistant.candidates(forLeg: index).prefix(3)); planLeg = index
            choices = planPlaces.map(\.localizedName)
            compact = false
            JourneyDiagnostics.shared.record("voice leg=\(index + 1) unsettled places=\(planPlaces.count)")
            await say(planPlaces.isEmpty ? phrase("找不到「%@」，請換個說法，例如加上分店或附近的地標。", name)
                : phrase("「%@」要去哪一個？可以直接說或點選。", name))
            return
        }
        model.showAssistantLeg(index)
        guard model.assistantTrip?.leg == index else { return }
        JourneyDiagnostics.shared.record("voice leg=\(index + 1)")
        await sayPlan()
    }

    /// The planner's routes once it has some: the first option's time and arrival, which the app
    /// vouches for, and the stops still to come of a trip with several.
    private func sayPlan() async {
        let planner = model.planner
        let limits = model.assistantTrip?.constraints ?? TripConstraints()
        var waited = 0
        // The first options come within a few seconds; walking checks may still refine them afterwards.
        // With limits (只搭公車), whether any route keeps to them is known only once the checks are done.
        while waited < 40, planner.options.isEmpty ? (planner.planning || waited < 8) : !limits.isEmpty && (planner.planning || planner.checkingWalks) {
            try? await Task.sleep(for: .milliseconds(250)); waited += 1
        }
        guard !Task.isCancelled, active, let destination = planner.destination else { return }
        let now = Date()
        var sentence = AppLanguage.$override.withValue(language) { () -> String in
            let name = destination.localizedName
            // None of the routes keeps to what was asked: said first, so the rider is not misled.
            let unmet = !limits.isEmpty && planner.constraintsUnmet
                ? phrase("沒有完全符合「%@」的路線，先用一般推薦。", limits.summary.replacingOccurrences(of: " · ", with: "、")) : ""
            return unmet + planSentence(planner, name: name, now: now)
        }
        if let trip = model.assistantTrip, trip.stops.count > trip.leg + 1 {
            let later = trip.stops.dropFirst(trip.leg + 1).map { $0.place?.localizedName ?? $0.name }
            sentence += phrase("這是第 %@ 段，接著要去%@，說「下一段」就能看。", "\(trip.leg + 1)", later.joined(separator: "、"))
        }
        JourneyDiagnostics.shared.record("voice plan said options=\(planner.options.count) unmet=\(planner.constraintsUnmet)")
        history.append(user: "", said: sentence)
        await say(sentence)
    }

    /// The first option's time and arrival, which the app vouches for, or why there is none.
    private func planSentence(_ planner: JourneyPlannerModel, name: String, now: Date) -> String {
        guard let option = planner.options.first else {
            return planner.message ?? phrase("到「%@」暫時找不到可搭的路線，可以換個時間或交通方式。", name)
        }
        guard let timing = model.journeyDuration(option, at: now), timing.unknownWaits == 0 else {
            return phrase("到「%@」的路線好了，候車時間要看當天班次，請看畫面。", name)
        }
        let arrival = VoiceClock.label(timing.referenceDate.addingTimeInterval(timing.totalSeconds), now: now)
        // The car is called by hand, on the screen: nothing said aloud spends money.
        if option.taxiOnly, let fare = option.taxiFare(at: planner.clock(now)) {
            return phrase("到「%@」坐計程車%@，車資約 %@ 元，按畫面上的按鈕就能叫車。", name, timing.comparisonLabel, String(fare))
        }
        return phrase("到「%@」的路線好了：第一個方案%@，%@抵達。", name, timing.comparisonLabel, arrival)
    }

    private func choosePlan(_ index: Int) {
        let places = planPlaces, options = planOptions, leg = planLeg, nearby = nearbyChoices
        planPlaces = []; planOptions = []; choices = []; planLeg = nil; nearbyChoices = false
        if nearby, places.indices.contains(index) {
            // One of the places found nearby: a trip to that very place, not another branch of the same name.
            model.planner.setDestination(places[index], metadata: model.metadata, currentLocation: model.location.usableCoordinate)
            planning = true; compact = true
            panelRequest = .routes
            return respond(phrase("好，規劃到%@。", places[index].localizedName), followUp: true)
        }
        if let leg, places.indices.contains(index) {
            model.resolveAssistantStop(leg, place: places[index])
            legRequest = leg; planning = true; compact = true
            panelRequest = .routes
            return respond(phrase("好，改到%@。", places[index].localizedName), followUp: true)
        }
        if places.indices.contains(index) {
            model.assistant.chooseFix(places[index])
        } else if options.indices.contains(index) {
            model.assistant.answer(index)
        } else { return }
        planning = true; compact = true
        panelRequest = .routes
        respond(phrase("好，改到%@。", places.indices.contains(index) ? places[index].localizedName : options[index]), followUp: true)
    }

    // MARK: Actions

    private func run(_ action: VoiceAction) {
        let planner = model.planner
        switch action {
        case .showStop(let name):
            Task {
                guard let station = await model.findStations(query: name, limit: 5).first else { return }
                model.selectStation(station)
            }
        case .showRoute(let name):
            guard let result = model.routes(query: name).first else { return }
            model.selectRoute(result.route, variantOnly: result.matchedVariant != nil)
        case .followVehicle(let route):
            if let vehicle = VoiceStateBuilder(model: model).approachingVehicle(route: route) {
                model.trackApproachingVehicle(vehicle)
            } else if let result = model.routes(query: route).first {
                model.selectRoute(result.route, variantOnly: result.matchedVariant != nil)
            }
        case .showBike(let near):
            if let station = VoiceStateBuilder(model: model).nearestBikeStation(near: near) { model.selectBikeStation(station.id) }
        case .showPlace(let name):
            Task {
                guard let place = await Self.place(named: name) else { return }
                panelRequest = .place(place)
            }
        case .planTrip(let destination, let origin, var time, var mode, var preference, var then, var avoid):
            // A place corrected after the map could not find it: what Claude left out is the trip asked before.
            if unfoundPlace != nil, let last = lastPlan {
                if time.isEmpty { time = last.time }
                if then.isEmpty { then = last.then }
                if mode == "any" || mode.isEmpty { mode = last.mode }
                if preference == "balanced" || preference.isEmpty { preference = last.preference }
                if avoid.isEmpty { avoid = last.avoid }
            }
            lastPlan = (time, then, mode, preference, avoid)
            // 「坐計程車去」 is heard here whichever way the model wrote it down.
            if mode == "any" || mode.isEmpty, RuleJourneyReader.saysTaxi(heard) { mode = "taxi" }
            // The ordinary one-sentence planner takes it from here: places, times, later stops and questions.
            let limits = TripConstraints(avoidBus: avoid.bus, avoidMetro: avoid.metro, avoidBike: avoid.bike, avoidRoutes: avoid.routes)
            var sentence = time
            if !origin.isEmpty { sentence += "從\(origin)" }
            sentence += (["cycling": "騎單車", "walking": "走路", "taxi": "坐計程車"][mode] ?? "") + "去\(destination)"
            if !then.isEmpty { sentence += "，再去\(then)" }
            sentence += ["faster": "，快一點", "lessWalking": "，少走路", "fewerTransfers": "，少轉乘"][preference] ?? ""
            if !limits.isEmpty { sentence += "，" + limits.summary.replacingOccurrences(of: " · ", with: "、") }
            // Claude already understood it: the places are taken as it named them; only the time it wrote
            // in words (「明天 14:00 出發」), and 家/公司 by name, are read from the sentence.
            var reading = RuleJourneyReader.read(sentence).reading
            reading.destination = destination
            reading.destinationKind = JourneyAssistantContext.category(of: destination) ?? .place
            reading.origin = origin
            reading.originKind = origin.isEmpty ? .none : JourneyAssistantContext.category(of: origin) ?? .place
            if !then.isEmpty { reading.next = then }
            reading.travelMode = AssistantTravelMode(rawValue: mode).flatMap { $0 == .any ? nil : $0 } ?? reading.travelMode
            // What the trip must not use, as Claude read it (「坐公車去」 avoids the MRT).
            if !limits.isEmpty { reading.avoid = limits }
            model.assistant.plan(reading, sentence: sentence)
            planning = true
            panelRequest = .routes
        case .showLeg(let number):
            guard let trip = model.assistantTrip, trip.stops.indices.contains(number - 1) else { return }
            legRequest = number - 1; planning = true
            panelRequest = .routes
        case .chooseOption(let index):
            guard planner.shownOptions.indices.contains(index - 1), !planner.started else { return }
            // 「第一個」 is the first one on the screen.
            planner.select(planner.shownOptions[index - 1])
            panelRequest = .routes
        case .startNavigation:
            guard planner.selected != nil, !planner.started else { return }
            planner.begin()
            guard planner.started else { return }
            if case .walk(let index) = planner.currentStep { model.showWalkOnMap(index) }
            panelRequest = .navigation
        case .boarded:
            if planner.carLeg != nil { planner.boardCar(); return }
            guard planner.started, case .ride = planner.currentStep, model.boardedVehicle == nil else { return }
            model.boardCurrentRide()
        case .alighted:
            if planner.carLeg != nil { planner.leaveCar(); return }
            guard planner.started, case .ride = planner.currentStep else { return }
            model.alight()
        case .endTrip:
            guard planner.started else { return }
            model.finishJourney()
        case .saveStop(let name):
            Task {
                guard let station = await model.findStations(query: name, limit: 5).first, !model.favorites.contains(station.id) else { return }
                model.toggleFavorite(station)
            }
        case .remindAlight:
            if !model.alightReminderOn { model.toggleAlightReminder() } else { model.requestAlightReminderAccess() }
        case .findNearby(let query):
            nearbyQuery = query
            model.assistant.lookAhead([query])
        case .findPlace(let names):
            // Asked to look again after a lookup already ran: what was found is shown rather than dropped.
            if let name = names.first { nearbyQuery = name }
        case .lookup, .notices:
            break
        }
    }

    /// The last trip asked for in words, for the model when it corrects a place.
    private var lastPlanSummary: String? {
        guard let last = lastPlan else { return nil }
        var parts = ["時間 " + (last.time.isEmpty ? "現在出發" : last.time)]
        if !last.then.isEmpty { parts.append("之後要去 " + last.then) }
        if last.mode != "any", !last.mode.isEmpty { parts.append("交通方式 " + last.mode) }
        if last.preference != "balanced", !last.preference.isEmpty { parts.append("偏好 " + last.preference) }
        let avoided = [last.avoid.bus ? "公車" : "", last.avoid.metro ? "捷運" : "", last.avoid.bike ? "YouBike" : ""].filter { !$0.isEmpty } + last.avoid.routes
        if !avoided.isEmpty { parts.append("避開 " + avoided.joined(separator: "、")) }
        return parts.joined(separator: "；")
    }

    /// What 「找附近的爭鮮」 found, said by the app itself rather than by asking the model again: the nearest
    /// and how far, on its place card, with the next ones to choose; choosing one plans the trip there.
    private func followNearby(_ query: String) async {
        let found = await findPlaces([query]).first?.places ?? []
        guard !Task.isCancelled, active else { return }
        let here = model.location.usableCoordinate
        let sorted = here.map { point in found.sorted { $0.coordinate.distance(to: point) < $1.coordinate.distance(to: point) } } ?? found
        let places = Array(sorted.prefix(3))
        JourneyDiagnostics.shared.record("voice nearby results=\(places.count)")
        guard let nearest = places.first else {
            return await say(phrase("附近找不到「%@」，可以換個說法，或說是哪一區的。", query))
        }
        planPlaces = places; nearbyChoices = true; choices = places.map(\.localizedName); compact = false
        panelRequest = .place(nearest.mapItem)
        let distance = here.map { distanceLabel(nearest.coordinate.distance(to: $0)) }
        let first = distance.map { phrase("最近的是%@，%@。", nearest.localizedName, $0) } ?? phrase("找到%@。", nearest.localizedName)
        await say(first + (places.count == 1 ? phrase("要去的話說「好」。") : phrase("要去哪一家可以直接說或點選。")))
    }

    /// A walking distance as it is said: 「約 350 公尺」, 「約 1.2 公里」.
    private func distanceLabel(_ meters: Double) -> String {
        meters < 1_000 ? phrase("約 %@ 公尺", String(max(50, Int((meters / 50).rounded()) * 50)))
            : phrase("約 %@ 公里", String(format: "%.1f", meters / 1_000))
    }

    /// Each name looked up near the rider, with the station of that name first, for the model to choose from.
    private func findPlaces(_ names: [String]) async -> [(query: String, places: [TravelPlace])] {
        let finder = PlaceSearch()
        finder.setRules(vocabulary: model.vocabulary, settings: model.liveSettings.search, revision: model.liveSettings.revision)
        finder.setContext(model.location.usableCoordinate)
        var found: [(query: String, places: [TravelPlace])] = []
        for name in names {
            if let early = model.assistant.lookedAhead(name), let places = try? await early.value {
                found.append((name, Array(places.filter { $0.coordinate.isInTaiwan }.prefix(4))))
                continue
            }
            let places = ((try? await finder.find(text: name, queryLimit: 3, timeout: 4)) ?? []).filter { $0.coordinate.isInTaiwan }
            found.append((name, Array(JourneyAssistantSession.withStations(places, words: name, metadata: model.metadata).prefix(4))))
        }
        return found
    }

    /// The Apple Maps place for a name said in Taipei, for its card.
    private static func place(named name: String) async -> MKMapItem? {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = name
        request.resultTypes = .pointOfInterest
        request.region = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 25.05, longitude: 121.55),
                                            span: MKCoordinateSpan(latitudeDelta: 0.6, longitudeDelta: 0.6))
        return try? await MKLocalSearch(request: request).start().mapItems.first
    }

    /// Puts what the rider asked about on screen so the next state includes it. False when nothing matched.
    private func lookup(_ action: VoiceAction) async -> Bool {
        if case .findPlace(let names) = action {
            foundPlaces = await findPlaces(names)
            JourneyDiagnostics.shared.record("voice find_place names=\(names.count) results=\(foundPlaces.map { $0.places.count })")
            return true
        }
        if case .notices = action {
            guard notices == nil else { return false }
            notices = await model.refreshNotices() ? model.recentNotices : nil
            return notices != nil
        }
        guard case .lookup(let stop, let route) = action else { return false }
        if !stop.isEmpty, let station = await model.findStations(query: stop, limit: 5).first {
            model.selectStation(station)
            return true
        }
        if !route.isEmpty, let station = VoiceStateBuilder(model: model).nearestStation(serving: route) {
            model.selectStation(station)
            return true
        }
        return false
    }
}

/// The names misheard words are corrected to: every stop and station, the city's scenic spots and
/// landmarks, indexed once off the main thread and shared; in front of them, compared more loosely,
/// what is on screen and around the rider, including the restaurants and hotels nearby.
@MainActor
enum SpokenNames {
    private static var base: (count: Int, task: Task<NameCorrection, Never>)?

    static func correction(model: TransitAppModel) async -> NameCorrection {
        let position = model.location.usableCoordinate
        let nearby = VoiceStateBuilder(model: model).hints(language: .traditionalChinese) + VoicePlaces.shared.near(position, within: 3000, limit: 60)
        let count = model.metadata.stations.count
        let task: Task<NameCorrection, Never>
        if let base, base.count == count {
            task = base.task
        } else {
            let others = model.metadata.stations.values.map(\.name) + VoiceVocabulary.landmarks.map(\.chinese)
            task = Task.detached(priority: .userInitiated) { NameCorrection(nearby: [], others: others + VoicePlaces.shared.spots) }
            base = (count, task)
        }
        let all = await task.value
        return await Task.detached(priority: .userInitiated) { NameCorrection(nearby: nearby, adding: all) }.value
    }
}

/// The app's state in words for the server, the values behind each `{r1}`, and the names the rider can see.
@MainActor
struct VoiceStateBuilder {
    let model: TransitAppModel

    /// Names the recogniser should expect, in the language it listens in: what is on screen and nearby
    /// first, then the rider's own stops and places, then the city's best-known places.
    func hints(language: AppLanguage) -> [String] {
        let english = language == .english
        func name(_ chinese: String, _ englishName: String?) -> String { english ? englishName.flatMap { $0.isEmpty ? nil : $0 } ?? chinese : chinese }
        func place(_ place: TravelPlace) -> String { name(place.name, place.englishName) }
        var screen = nearbyStations.map { name($0.name, $0.englishName) }
        if let shown = model.mapLabelStation { screen.append(name(shown.name, shown.englishName)) }
        if let shown = model.selectedRoute { screen.append(name(shown.name, shown.englishName)) }
        if let ride = model.planner.activeRide {
            screen += [name(ride.route.name, ride.route.englishName), name(ride.boarding.name, ride.boarding.englishName),
                       name(ride.alighting.name, ride.alighting.englishName)]
        }
        if let destination = model.planner.destination { screen.append(place(destination)) }
        var own = model.favorites.compactMap { model.metadata.stations[$0] }.map { name($0.name, $0.englishName) }
        for journey in model.commutes.journeys { own += [journey.title, place(journey.destination)] + (journey.origin.map { [place($0)] } ?? []) }
        own += model.planner.recentPlaces.map(place)
        // Official place names around the rider (Chinese only), then the city's best-known places.
        let around = english ? [] : VoicePlaces.shared.near(model.location.usableCoordinate, within: 1500, limit: 15)
        let city = VoiceVocabulary.landmarks.map { english ? $0.english : $0.chinese }
        return VoiceVocabulary.hints([screen, own, around, city, VoiceVocabulary.appWords(english: english), VoiceVocabulary.brands])
    }

    func context(pending: VoiceAction?, notices: [OfficialNotice]? = nil,
                 places: [(query: String, places: [TravelPlace])] = [], unfound: String? = nil, asked: String? = nil) -> VoiceContext {
        let now = Date(), planner = model.planner
        var facts: [String] = [], items: [(meaning: String, value: String)] = [], names: [String] = []
        let screen: String

        if planner.started, let step = planner.currentStep {
            if let destination = planner.destination { facts.append("目的地：\(destination.localizedName)"); names.append(destination.localizedName) }
            facts += tripFacts(now: now).filter { !$0.hasPrefix("出發") }
            switch step {
            case .walk(let index):
                let next = planner.activeRide.map { "，走到 \($0.boarding.localizedName) 上車" } ?? "，走到目的地"
                screen = planner.carLeg == nil ? "導航中：步行\(next)"
                    : "導航中：\(planner.carRide == .aboard ? "在計程車或 Uber 上" : "等計程車或 Uber")，前往\(planner.activeRide?.boarding.localizedName ?? "目的地")"
                if let status = planner.walkingStatus(at: index) { items.append(("步行進度", status)) }
                if let ride = planner.activeRide { names += [ride.route.localizedName, ride.boarding.localizedName] }
            case .ride:
                guard let ride = planner.activeRide else { screen = "導航中"; break }
                let route = ride.route.localizedName, destination = ride.route.localizedDestination(direction: ride.direction)
                names += [route, ride.boarding.localizedName, ride.alighting.localizedName]
                facts += ["上車站：\(ride.boarding.localizedName)", "下車站：\(ride.alighting.localizedName)"]
                if model.boardedVehicle != nil {
                    screen = "導航中：在 \(route) 往 \(destination) 的車上"
                    items.append(("預計抵達下車站 \(ride.alighting.localizedName)", model.onboardStopTimeLabel(ride, stopID: ride.alighting.id, at: now)))
                } else {
                    screen = "導航中：在 \(ride.boarding.localizedName) 等 \(route) 往 \(destination)"
                    items.append(("\(route) 到 \(ride.boarding.localizedName) 的下一班", model.boardingInformation(ride, at: now).label))
                }
            }
        } else if let destination = planner.destination {
            screen = "路線方案：到 \(destination.localizedName)"
            names.append(destination.localizedName)
            facts += tripFacts(now: now)
            for (index, option) in planner.shownOptions.prefix(3).enumerated() {
                let label = option.walkingOnly ? "全程步行" : option.taxiOnly ? "全程計程車" : option.hailed ? "計程車接駁，" + option.rides.map(\.route.localizedName).joined(separator: "→") : option.bikeOnly ? "全程 YouBike" : option.rides.map(\.route.localizedName).joined(separator: "→")
                names += option.rides.map(\.route.localizedName)
                facts.append("第 \(index + 1) 個方案：\(label)")
                // A notice naming one of its routes is said before the rider sets off.
                if let warning = model.noticeWarning(option) {
                    facts.append("第 \(index + 1) 個方案的 \(warning.route) 在交通公告中被提到：\(warning.notice.title)")
                }
                if let timing = model.journeyDuration(option, at: now) {
                    items.append(("第 \(index + 1) 個方案的全程時間", timing.comparisonLabel))
                    // One time with its day, as it is said, rather than the screen's range.
                    let arrival = timing.unknownWaits > 0 ? timing.arrivalClockLabel
                        : VoiceClock.label(timing.referenceDate.addingTimeInterval(timing.totalSeconds), now: now)
                    items.append(("第 \(index + 1) 個方案的抵達時間", arrival))
                }
                // Official fares for the rider's ticket type or TPASS, after the metro↔bus transfer discount.
                if let fare = model.fareLabel(option) { items.append(("第 \(index + 1) 個方案的車資（\(model.fareDescription)）", fare)) }
            }
        } else if let station = model.mapLabelStation {
            screen = "站牌：\(station.localizedName)"
        } else if let route = model.selectedRoute {
            screen = "路線：\(route.localizedName)"
            names.append(route.localizedName)
        } else if let bike = model.selectedBikeStation {
            screen = "YouBike 站：\(bike.localizedName)"
        } else {
            screen = "地圖"
        }

        // Arrivals at the station on screen: the same times its card shows, during a trip too, for a
        // station the rider looked up.
        if let station = model.mapLabelStation {
            names.append(station.localizedName)
            for row in StationArrival.rows(station: station, metadata: model.metadata, snapshot: model.snapshot, now: now).prefix(6) {
                guard let route = row.route else { continue }
                let label = route.mode == .bus ? row.busLabel
                    : model.metroStationWaitLabel(serviceID: row.stop.serviceID, direction: row.stop.direction, stationID: row.stop.stationID, at: now)
                names.append(route.localizedName)
                items.append(("\(route.localizedName) 往 \(route.localizedDestination(direction: row.stop.direction)) 在 \(station.localizedName) 的到站", label))
            }
        }
        if let bike = model.selectedBikeStation, let dock = model.bikeDock(bike.id) {
            names.append(bike.localizedName)
            items.append(("\(bike.localizedName) 可借車輛", "\(dock.rentable) 輛"))
            items.append(("\(bike.localizedName) 可還空位", "\(dock.returnable) 格"))
        }
        // YouBike by the destination, for the last stretch or the way back.
        if let destination = planner.destination, !planner.arrived, let bike = nearestBikeStation(to: destination.coordinate, within: 500),
           let dock = model.bikeDock(bike.id) {
            names.append(bike.localizedName)
            items.append(("目的地附近 YouBike 站 \(bike.localizedName) 可借車輛", "\(dock.rentable) 輛"))
            items.append(("目的地附近 YouBike 站 \(bike.localizedName) 可還空位", "\(dock.returnable) 格"))
        }
        if let notices {
            let recent = notices.filter { now.timeIntervalSince($0.publishedAt) < 14 * 86_400 }.prefix(5)
            if recent.isEmpty { facts.append("交通公告：最近兩週沒有新的公告") }
            for (index, notice) in recent.enumerated() {
                var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "Asia/Taipei")!
                let parts = calendar.dateComponents([.month, .day], from: notice.publishedAt)
                let day = "\(parts.month ?? 0)/\(parts.day ?? 0)"
                let body = notice.body.replacingOccurrences(of: "\n", with: " ").prefix(140)
                facts.append("交通公告 \(index + 1)（臺北市公共運輸處，\(day)）：\(notice.title)。\(body)")
            }
        }
        // What the map found for names the model was unsure of, with how far each is from the rider.
        if let unfound { facts.append("規劃時找不到：\(unfound)") }
        if let asked { facts.append("剛才的要求：\(asked)") }
        let here = model.location.usableCoordinate
        for (query, found) in places {
            facts.append("地點搜尋「\(query)」：" + (found.isEmpty ? "沒有結果" : ""))
            for (index, place) in found.enumerated() {
                let distance = here.map { String(format: "｜距離 %.1f 公里", place.coordinate.distance(to: $0) / 1000) } ?? ""
                facts.append("\(index + 1). \(place.localizedName)｜\(String(place.address.prefix(40)))\(distance)")
            }
        }
        let nearby = nearbyStations.map(\.localizedName)
        if !nearby.isEmpty { facts.append("附近站牌：" + nearby.joined(separator: "、")); names += nearby }
        return VoiceContext(now: now, screen: screen, facts: facts, references: VoiceContext.numbered(items),
                            pending: pending, names: Array(Set(names)))
    }

    /// The trip the rider asked for, so a later turn keeps its time and stops: where from, when, and
    /// which stops come after this leg of 「先去 A 再去 B」.
    private func tripFacts(now: Date) -> [String] {
        let planner = model.planner
        var facts = ["出發地：\(planner.origin?.localizedName ?? "目前位置")"]
        if let deadline = planner.arrivalDeadline {
            facts.append("時間：\(VoiceClock.label(deadline, now: now)) 前抵達")
        } else if let departure = planner.scheduledDeparture {
            facts.append("時間：\(VoiceClock.label(departure, now: now)) 出發")
        } else {
            facts.append("時間：現在出發")
        }
        // The way of travelling, preference and limits the rider asked for, so a later turn keeps them.
        if let trip = model.assistantTrip {
            if trip.mode != .any { facts.append("交通方式：\(trip.mode.rawValue)") }
            if trip.preference != .balanced { facts.append("偏好：\(trip.preference.rawValue)") }
            if !trip.constraints.isEmpty { facts.append("限制：\(trip.constraints.summary)") }
        }
        if let trip = model.assistantTrip, trip.stops.count > 1 {
            facts.append("行程：\(trip.stops.map(\.name).joined(separator: " → "))，現在是第 \(trip.leg + 1) 段")
            facts.append("行程各段：" + trip.stops.enumerated().map { index, stop in
                "第 \(index + 1) 段到 \(stop.place?.localizedName ?? stop.name)\(index == trip.leg ? "（畫面上這段）" : "")"
            }.joined(separator: "、"))
            let later = trip.stops.dropFirst(trip.leg + 1).map(\.name)
            if !later.isEmpty { facts.append("之後要去：" + later.joined(separator: "、")) }
        }
        return facts
    }

    private var nearbyStations: [Station] {
        guard let position = model.location.usableCoordinate, position.isInTaiwan else { return [] }
        return model.metadata.stations.values.filter { $0.coordinate.distance(to: position) <= 600 }
            .sorted { $0.coordinate.distance(to: position) < $1.coordinate.distance(to: position) }.prefix(3).map { $0 }
    }

    /// The closest station with a stop of this route: the one on screen first, then near the rider.
    func nearestStation(serving route: String) -> Station? {
        guard let match = model.routes(query: route).first else { return nil }
        let serves: (Station) -> Bool = { station in
            station.stopIDs.contains { model.metadata.stops[$0]?.routeID == match.route.parentID || model.metadata.stops[$0]?.routeID == match.route.id }
        }
        if let station = model.mapLabelStation, serves(station) { return station }
        guard let position = model.location.usableCoordinate else { return nil }
        return model.metadata.stations.values.filter { $0.coordinate.distance(to: position) <= 1_200 && serves($0) }
            .min { $0.coordinate.distance(to: position) < $1.coordinate.distance(to: position) }
    }

    /// The first bus of this route coming to the station on screen.
    func approachingVehicle(route: String) -> BusVehicle? {
        guard let station = model.mapLabelStation else { return nil }
        return StationArrival.rows(station: station, metadata: model.metadata, snapshot: model.snapshot, now: Date())
            .first { $0.route?.localizedName == route || $0.route?.name == route }?.approaches.first?.vehicle
    }

    /// The closest YouBike station to a place, within a walk.
    func nearestBikeStation(to point: Coordinate, within meters: Double) -> BikeStation? {
        model.bikeNetwork.stations.filter { $0.coordinate.distance(to: point) <= meters }
            .min { $0.coordinate.distance(to: point) < $1.coordinate.distance(to: point) }
    }

    /// A YouBike station with bikes near the station on screen, or near the rider.
    func nearestBikeStation(near: String) -> BikeStation? {
        let center = model.mapLabelStation?.coordinate ?? model.location.usableCoordinate
        guard let center else { return nil }
        return model.bikeNetwork.stations.filter { $0.coordinate.distance(to: center) <= 800 && (model.bikeDock($0.id)?.rentable ?? 1) > 0 }
            .min { $0.coordinate.distance(to: center) < $1.coordinate.distance(to: center) }
    }
}

/// Spoken prompts while navigating (Pro), so the trip can be followed without looking: what to do at
/// each step, the bus or train coming, getting ready to get off, and arriving. Also behind the Lock
/// Screen, where navigation keeps the app running (the audio background mode lets it speak there);
/// never over the conversation. Each prompt is said once.
@MainActor
final class NavigationVoice {
    static let key = "navigationVoicePrompts.v1"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    private unowned let model: TransitAppModel
    private let output = SpeechOutput(prompts: true)
    private var said: Set<String> = []
    private var step: Int?

    init(model: TransitAppModel) { self.model = model }

    /// Called whenever navigation moves on: a location fix, a refresh, a step or boarding change.
    func update(now: Date = Date()) {
        let planner = model.planner
        guard planner.started else { said = []; step = nil; return }
        guard Self.enabled, model.purchases.hasPro, !model.voiceChat.active else { return }
        if planner.arrived {
            let here = planner.destination?.localizedName ?? AppText.text("目的地")
            // One stop of several: the next leg is offered, and a yes plans it from here.
            if let trip = model.assistantTrip, trip.stops.count > trip.leg + 1, VoiceConversation.consent == true,
               said.insert("arrived").inserted {
                let next = trip.stops[trip.leg + 1]
                JourneyDiagnostics.shared.record("navigation voice next-leg")
                model.voiceChat.offer(AppText.text("已到達「%@」。下一站是「%@」，要規劃過去的路線嗎？", here, next.place?.localizedName ?? next.name),
                                      action: .showLeg(trip.leg + 2))
                return
            }
            say("arrived", AppText.text("已到達「%@」。", here))
            return
        }
        if step != planner.stepIndex {
            step = planner.stepIndex
            if let sentence = stepSentence() { say("step-\(planner.stepIndex)", sentence) }
        }
        guard let ride = planner.activeRide else { return }
        let route = ride.route.localizedName
        // Walking to the stop, or waiting there for a bus: the vehicle coming is worth hearing.
        let waiting: Bool
        switch planner.currentStep {
        case .walk?: waiting = true
        case .ride?: waiting = ride.route.mode == .bus && model.boardedVehicle == nil
        case nil: waiting = false
        }
        if waiting, planner.carLeg == nil, model.boardedVehicle == nil { approaching(ride, route: route, now: now) }
        if case .ride = planner.currentStep, let seconds = model.onboardSecondsToAlight(ride, at: now), seconds <= AlightReminder.leadSeconds {
            say("alight-\(ride.id)", AppText.text("快到「%@」了，準備下車。", ride.alighting.localizedName))
        }
    }

    private func approaching(_ ride: TransitRide, route: String, now: Date) {
        guard let seconds = model.boardingInformation(ride, at: now).seconds, seconds > 0 else { return }
        if seconds <= 60 {
            say("arriving-\(ride.id)", AppText.text("%@ 快到「%@」了。", route, ride.boarding.localizedName))
        } else if seconds <= 180 {
            say("near-\(ride.id)", AppText.text("%@ 大約 %@ 分鐘後到「%@」。", route, String(Int((seconds / 60).rounded(.up))), ride.boarding.localizedName))
        }
    }

    private func stepSentence() -> String? {
        let planner = model.planner
        switch planner.currentStep {
        case .walk?:
            if let ride = planner.activeRide {
                return AppText.text(planner.driving ? "前往「%@」，搭 %@。" : "走到「%@」，搭 %@。", ride.boarding.localizedName, ride.route.localizedName)
            }
            return AppText.text(planner.driving ? "前往「%@」。" : "走到「%@」。", planner.destination?.localizedName ?? AppText.text("目的地"))
        case .ride?:
            guard let ride = planner.activeRide else { return nil }
            return AppText.text("搭 %@ 往 %@，在「%@」下車。", ride.route.localizedName,
                                ride.route.localizedDestination(direction: ride.direction), ride.alighting.localizedName)
        case nil: return nil
        }
    }

    private func say(_ key: String, _ sentence: String) {
        guard said.insert(key).inserted else { return }
        JourneyDiagnostics.shared.record("navigation voice \(key.split(separator: "-").first ?? "")")
        output.enqueue(sentence, language: AppLanguage.current)
        Task { [weak self] in
            await self?.output.finishSpeaking()
            // Other audio was lowered for the prompt; it comes back unless the conversation took over.
            guard let self, !self.model.voiceChat.active, !self.output.speaking else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

/// The rider's choices for the voice conversation, from Settings.
enum VoiceSettings {
    static let cloudKey = "voiceCloudRecognition.v1"
    static let pauseKey = "voicePauseStyle.v1"
    static let rateKey = "voiceSpeechRate.v1"
    static let lengthKey = "voiceAnswerLength.v1"
    static let webKey = "voiceWebLookups.v1"
    static let keepListeningKey = "voiceKeepListening.v1"
    static let chineseVoiceKey = "voiceChineseVoice.v1"
    static let englishVoiceKey = "voiceEnglishVoice.v1"

    /// How long a pause ends a turn.
    enum Pause: String, CaseIterable, Identifiable {
        case short, normal, long
        var id: String { rawValue }
        var seconds: Double {
            switch self {
            case .short: 1.0
            case .normal: VoicePatience.usual
            case .long: 1.9
            }
        }
        var label: String {
            switch self {
            case .short: AppText.text("短")
            case .normal: AppText.text("標準")
            case .long: AppText.text("長")
            }
        }
    }

    enum Rate: String, CaseIterable, Identifiable {
        case slow, normal, fast
        var id: String { rawValue }
        var multiplier: Float {
            switch self {
            case .slow: 0.9
            case .normal: 1.06
            case .fast: 1.22
            }
        }
        var label: String {
            switch self {
            case .slow: AppText.text("慢")
            case .normal: AppText.text("標準")
            case .fast: AppText.text("快")
            }
        }
    }

    /// Sent with each turn; the server tells the model.
    enum AnswerLength: String, CaseIterable, Identifiable {
        case short, normal, detailed
        var id: String { rawValue }
        var label: String {
            switch self {
            case .short: AppText.text("簡短")
            case .normal: AppText.text("標準")
            case .detailed: AppText.text("詳細")
            }
        }
    }

    private static var defaults: UserDefaults { .standard }
    /// The turn's audio is written down again on the server, which hears mixed Chinese and English far better.
    static var cloudRecognition: Bool { defaults.object(forKey: cloudKey) as? Bool ?? true }
    /// 「只用雲端」: the phone still shows the words live, finds the end of a turn and notices a rider
    /// cutting in, but what was said is always Whisper's and only Claude understands it; when the server
    /// fails, the rider is told instead of the phone stepping in.
    static let cloudOnlyKey = "assistantCloudOnly.v1"
    static let recognizerKey = "voiceSpeechProvider.v1"

    /// Which server recogniser leads; the other answers when it cannot.
    enum Recognizer: String, CaseIterable, Identifiable {
        case auto, groq, openai
        var id: String { rawValue }
        var label: String {
            switch self {
            case .auto: AppText.text("自動")
            case .groq: AppText.text("Groq Whisper（較快）")
            case .openai: AppText.text("OpenAI（較準）")
            }
        }
    }
    static var recognizer: Recognizer { defaults.string(forKey: recognizerKey).flatMap(Recognizer.init(rawValue:)) ?? .auto }
    static var cloudOnly: Bool { defaults.bool(forKey: cloudOnlyKey) }
    static var pause: Pause { defaults.string(forKey: pauseKey).flatMap(Pause.init(rawValue:)) ?? .normal }
    static var rate: Rate { defaults.string(forKey: rateKey).flatMap(Rate.init(rawValue:)) ?? .normal }
    static var answerLength: AnswerLength { defaults.string(forKey: lengthKey).flatMap(AnswerLength.init(rawValue:)) ?? .normal }
    static var webLookups: Bool { defaults.object(forKey: webKey) as? Bool ?? true }
    /// Off: the conversation ends after an answer that asks nothing back.
    static var keepListening: Bool { defaults.object(forKey: keepListeningKey) as? Bool ?? true }
    /// The voice picked for a language, or nil for the best one on the phone.
    static func voice(language: AppLanguage) -> String? {
        let chosen = defaults.string(forKey: language == .english ? englishVoiceKey : chineseVoiceKey) ?? ""
        return chosen.isEmpty ? nil : chosen
    }
}

/// The app's server writing down a recorded turn on its own (「只用雲端」).
@MainActor
enum CloudSpeech {
    enum Failure: Error { case unheard(Int) }

    static func transcribe(_ sound: Data, language: AppLanguage, vocabulary: [String], timeout: TimeInterval = 8) async throws -> String {
        let body: [String: Any] = ["transcribe": true, "consent": VoiceConversation.audioConsentVersion,
                                   "audio": sound.base64EncodedString(), "audioLanguage": language == .english ? "en" : "zh",
                                   "vocabulary": vocabulary, "speechProvider": VoiceSettings.recognizer.rawValue]
        let (data, status) = try await AssistantServer.post("converse", body: body, timeout: timeout)
        let words = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["heard"] as? String ?? ""
        guard status == 200, !words.isEmpty else { throw Failure.unheard(status) }
        JourneyDiagnostics.shared.record("speech server heard \(words.count) chars")
        return words
    }
}

import SwiftUI
import TransitCore

/// 用一句話規劃, from sentence to route. It runs where the sentence was given (the search box, the
/// microphone, a recent request, Siri) and only opens a sheet for what it cannot settle by itself:
/// several saved journeys, a place that was not found, no current location, or a failure.
@MainActor
final class JourneyAssistantSession: ObservableObject {
    /// What stopped planning, and what the rider can do about it.
    enum Problem: Equatable {
        case destination(String), origin(String), unsavedDestination(String), unsavedOrigin(String), location
        var keyword: String {
            switch self {
            case .destination(let text), .origin(let text), .unsavedDestination(let text), .unsavedOrigin(let text): text
            case .location: ""
            }
        }
        var isOrigin: Bool {
            switch self { case .origin, .unsavedOrigin, .location: true; default: false }
        }
        var unsaved: Bool {
            switch self { case .unsavedDestination, .unsavedOrigin: true; default: false }
        }
    }

    @Published var input = ""
    /// The sheet: typing from scratch, or something only the rider can answer. It takes over
    /// from the voice screen when a question or problem needs it.
    @Published var presented = false
    /// The voice assistant screen: from the tap until the routes appear.
    @Published private(set) var voiceActive = false
    /// How the voice assistant looks this time, read from Settings when it opens.
    @Published private(set) var voiceStyle = VoiceStyle.current
    /// The voice screen is fading out; it closes a moment later.
    @Published private(set) var voiceClosing = false
    /// The short ✓ moment before the voice screen gives way to the routes.
    @Published private(set) var celebrating = false
    /// Microphone and speech recognition were never asked: the voice screen explains first.
    @Published private(set) var voicePermissionStep = false
    /// The route panel opens the sheet once it has appeared (the voice screen started on the map).
    var reopenSheetInPanel = false
    private var refiningVoice = false
    /// The sentence being understood or planned.
    @Published private(set) var source = ""
    @Published private(set) var clarification: AssistantClarification?
    @Published private(set) var problem: Problem?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var activity = AppText.text("正在理解你的需求…")
    @Published private(set) var startedAt = Date()
    @Published var fixQuery = ""
    @Published private(set) var fixResults: [TravelPlace] = []
    @Published private(set) var fixSearching = false
    @Published var saveFix = true
    /// The one-time question before the first sentence goes online.
    @Published var askingConsent = false
    private var waitingForConsent = ""
    /// Counts requests that reached the route screen, so the panel can step aside.
    @Published private(set) var plannedCount = 0
    /// Planning what the voice conversation understood: a question or problem is asked there, out loud
    /// and as choices on its panel, instead of opening the sheet over it.
    private(set) var forVoice = false
    let speech = SpeechInput()

    private unowned let model: TransitAppModel
    private let search = PlaceSearch()
    private var turn: AssistantJourneyTurn?
    private var conversation: (any JourneyAssistantConversation)?
    private var prepared: (context: JourneyAssistantContext, conversation: any JourneyAssistantConversation)?
    private var activeContext: JourneyAssistantContext?
    /// Places the rider picked after a problem, kept while another one is fixed.
    private var chosenDestination: TravelPlace?
    private var chosenOrigin: TravelPlace?
    private var operation: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    /// The on-device model can be slow, but the screen must never wait indefinitely.
    private static let timeLimit: Double = 45

    init(model: TransitAppModel) { self.model = model }

    var unavailable: String? { OnDeviceJourneyAssistant.plannerUnavailableReason() }
    var currentPlace: TravelPlace? {
        model.location.usableCoordinate.flatMap { point in
            point.isInTaiwan ? TravelPlace(name: AppText.text("目前位置"), address: "", coordinate: point) : nil
        }
    }
    /// A metro station named exactly as said, first: 「淡水」 is the station, which Apple Maps' points of
    /// interest do not include (they offer 淡水美食 or a bank branch named after it).
    static func stations(named words: String, in metadata: TransitMetadata) -> [TravelPlace] {
        var key = StationSearch.normalize(StationSearch.cleanQuery(words))
        if key.hasPrefix("捷運") { key.removeFirst(2) }
        if key.hasSuffix("站"), key.count > 2 { key.removeLast() }
        guard key.count >= 2 else { return [] }
        let found = metadata.stationSearch.stations(named: key)
            .sorted { ($0.mode.isMetro ? 0 : $0.mode.isTrain ? 1 : 2, $0.id) < ($1.mode.isMetro ? 0 : $1.mode.isTrain ? 1 : 2, $1.id) }
        guard let first = found.first else { return [] }
        // Named as the station is, so it is the exact match that needs no further choosing.
        return [TravelPlace(name: first.name, address: first.mode.isMetro ? AppText.text("捷運站") : first.mode.isTrain ? AppText.text(first.address) : first.address,
                            coordinate: first.coordinate, isTransitPlace: true, englishName: first.englishName.isEmpty ? nil : first.englishName)]
    }
    /// Search results with the station of that name in front, once.
    static func withStations(_ found: [TravelPlace], words: String, metadata: TransitMetadata) -> [TravelPlace] {
        let stations = stations(named: words, in: metadata)
        return stations + found.filter { place in !stations.contains { $0.coordinate.distance(to: place.coordinate) < 150 } }
    }
    private var preference: RoutePreference {
        turn.flatMap { RoutePreference(rawValue: $0.request.preference.rawValue) } ?? .balanced
    }

    // MARK: Entry points

    /// Typing from scratch, with examples and recent requests.
    func open() {
        cancel(); forVoice = false; input = ""; prepare(); present()
    }
    /// One tap, then speak: understanding starts when the rider stops talking. On the route screen
    /// (`refining`), what is said changes the trip shown instead of starting a new one.
    /// `inline` listens where the tap was (the search box, the typing sheet) without the full voice
    /// screen; `heard`, when given, receives what was said instead of planning it, for the search box
    /// to decide where it belongs.
    func listen(refining: Bool = false, inline: Bool = false, heard: ((_ text: String, _ others: [String]) -> Void)? = nil) {
        guard unavailable == nil || heard != nil else { present(); return }
        // The voice screen replaces the keyboard.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        cancel(); speech.reset(); prepare(); forVoice = false
        refiningVoice = refining; heardElsewhere = heard
        prepareNames()
        guard !inline else { startSpeech(); return }
        voiceRound += 1; voiceClosing = false; celebrating = false
        if !voiceActive { setVoice(true) }
        // Ask in our own words first; the system prompts follow the rider's tap.
        if SpeechInput.permission == .undetermined { voicePermissionStep = true; return }
        voicePermissionStep = false
        startSpeech()
    }
    /// 「允許並開始說話」 on the voice screen.
    func allowVoice() {
        voicePermissionStep = false
        Haptics.stage()
        startSpeech()
    }
    private var heardElsewhere: ((String, [String]) -> Void)?
    /// Stop and place names put back into what was heard (忠孝敦華 → 忠孝敦化), as the voice assistant does;
    /// built in the background when listening starts and used once ready. Chinese only.
    private var names: NameCorrection?
    private func prepareNames() {
        guard names == nil, AppLanguage.current != .english else { return }
        Task { [weak self, model = self.model] in
            let built = await SpokenNames.correction(model: model)
            self?.names = built
        }
    }

    /// A sentence is heard the way the voice assistant hears a turn, wherever it was said: the newer
    /// recogniser with the names to expect, names put back, and, with Pro and server recognition on, the
    /// recording written down again on the server, the phone's readings going with it for the model to
    /// weigh. 「只用雲端」 waits for the server and says so when it cannot answer; otherwise the phone's
    /// words stand in.
    private func startSpeech() {
        let refining = refiningVoice, elsewhere = heardElsewhere
        let server = model.purchases.hasPro && VoiceConversation.consent == true && (VoiceSettings.cloudRecognition || VoiceSettings.cloudOnly)
        let cloudOnly = server && VoiceSettings.cloudOnly
        let hints = VoiceStateBuilder(model: model).hints(language: .current)
        Task {
            await speech.start(language: .current, hints: hints, modern: true, record: server) { [weak self] text in
                guard let self else { return }
                let fix = { (words: String) in self.names?.correct(words) ?? words }
                let heard = fix(text)
                var others: [String] = []
                for reading in [text] + self.speech.alternatives.map(fix) where !reading.isEmpty && reading != heard && !others.contains(reading) {
                    others.append(reading)
                }
                if heard != text { JourneyDiagnostics.shared.record("speech names corrected") }
                let deliver = { (words: String, readings: [String]) in
                    if let elsewhere { elsewhere(words, readings) }
                    else if refining { self.refine(words) }
                    else { self.run(words, heard: readings) }
                }
                guard server, let sound = self.speech.audio else {
                    if cloudOnly { self.message = AppText.text("伺服器沒有聽清楚，請再說一次，或直接打字。"); self.present(); return }
                    return deliver(heard, others)
                }
                // What the phone heard stays on screen while the server writes it down.
                self.busy = true; self.source = heard; self.startedAt = Date(); self.activity = AppText.text("正在辨識你說的話…")
                // Kept as the work under way, so 「取消」 also stops what comes back late.
                self.operation?.cancel()
                self.operation = Task { @MainActor in
                    let words = try? await CloudSpeech.transcribe(sound, language: .current, vocabulary: Array(hints.prefix(60)),
                                                                  timeout: cloudOnly ? 8 : 5)
                    guard !Task.isCancelled else { return }
                    self.busy = false
                    if let words { return deliver(words, Array(([heard] + others).filter { $0 != words }.prefix(4))) }
                    guard !cloudOnly else {
                        self.message = AppText.text("伺服器沒有聽清楚，請再說一次，或直接打字。"); self.present(); return
                    }
                    deliver(heard, others)
                }
            }
        }
    }

    /// 「改騎車」, 「晚一點」, 「不要搭公車」, 「改去101」 for the trip on screen. The online model reads the
    /// change with the trip described in words; the rules fill what it leaves out or read it alone.
    func refine(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 300 else { return }
        guard let trip = model.currentAssistantTrip else { run(value); return }
        if OnlineJourneyReader.needsConsent {
            speech.stop(); waitingForConsent = value; waitingToRefine = true; source = value; askingConsent = true
            return
        }
        speech.stop(); operation?.cancel(); deadlineTask?.cancel(); forVoice = false
        busy = true; message = nil; source = value; startedAt = Date(); activity = AppText.text("正在理解你的修改…")
        let pro = model.purchases.hasPro
        let now = Date()
        operation = Task { @MainActor in
            let cloudOnly = VoiceSettings.cloudOnly
            let rules = cloudOnly ? AssistantChange() : AssistantChange.read(value, now: now, constraints: trip.constraints, departure: trip.departure)
            var change = rules, reader = "rules", credit = AssistantCredit.rules
            if OnlineJourneyReader.enabled || cloudOnly,
               let online = try? await OnlineJourneyReader.refine(value, trip: Self.describe(trip), now: now, pro: pro) {
                change = online.filled(from: rules); reader = cloudOnly ? "online-only" : "online"; credit = AssistantCredit.online
            } else if cloudOnly {
                // 「只用雲端」: no reading on the phone stands in for the server's.
                guard !Task.isCancelled else { return }
                busy = false
                JourneyDiagnostics.shared.record("ai-refine online-only failed")
                message = AppText.text("線上 AI 暫時無法回應（已設定只用雲端），請稍後再試。")
                return
            }
            guard !Task.isCancelled else { return }
            busy = false
            JourneyDiagnostics.shared.record("ai-refine reader=\(reader) mode=\(change.mode != nil) time=\(change.time != nil) avoid=\(change.constraints != nil) place=\(!change.destination.isEmpty)")
            if change.isEmpty {
                // Nothing to change: it was a new request after all.
                run(value); return
            }
            if !change.destination.isEmpty || !change.origin.isEmpty {
                await replace(trip, with: change, request: value, credit: credit)
            } else {
                model.applyAssistantChange(change, request: value, answeredBy: credit)
                if !change.next.isEmpty { findStops() }
                Haptics.success()
                finishVoice()
            }
        }
    }
    private var waitingToRefine = false

    /// A new destination or start keeps everything else the rider already set.
    private func replace(_ trip: TransitAppModel.AssistantTrip, with change: AssistantChange, request: String, credit: String) async {
        func place(_ words: String, near: Coordinate?) async -> TravelPlace? {
            search.setRules(vocabulary: model.vocabulary, settings: model.liveSettings.search, revision: model.liveSettings.revision)
            search.setContext(near)
            let found = ((try? await search.find(text: words, queryLimit: 3)) ?? []).filter { $0.coordinate.isInTaiwan }
            return Self.withStations(found, words: words, metadata: model.metadata).first { Self.matches($0, words) }
        }
        busy = true; activity = AppText.text("正在搜尋地點…")
        let destination = change.destination.isEmpty ? trip.destination : await place(change.destination, near: model.location.usableCoordinate)
        let origin = change.origin.isEmpty ? trip.origin : await place(change.origin, near: model.location.usableCoordinate)
        busy = false
        guard let destination, change.origin.isEmpty || origin != nil else {
            // Not sure which place: the rider picks, as for a new request.
            run(request); return
        }
        var departure = trip.departure, arriveBy = trip.arriveBy
        switch change.time {
        case .now?: departure = nil; arriveBy = nil
        case .depart(let date)?: departure = date; arriveBy = nil
        case .arrive(let date)?: departure = nil; arriveBy = date
        case nil: break
        }
        let preference = change.preference.flatMap { RoutePreference(rawValue: $0.rawValue) } ?? trip.preference
        model.previewAssistantJourney(request: request, origin: origin, destination: destination, preference: preference,
                                      mode: change.mode ?? trip.mode, departure: departure, arriveBy: arriveBy,
                                      nextStop: change.next.isEmpty ? trip.nextStop : change.next,
                                      constraints: change.constraints ?? trip.constraints, answeredBy: credit)
        findStops()
        Haptics.success()
        plannedCount += 1; finishVoice()
    }
    /// The trip in words for the online model: places, way of travelling, time and limits, no coordinates.
    private static func describe(_ trip: TransitAppModel.AssistantTrip) -> String {
        let formatter = DateFormatter()
        formatter.calendar = AssistantJourneyRequest.calendar; formatter.timeZone = AssistantJourneyRequest.calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let time = trip.arriveBy.map { "\(formatter.string(from: $0)) 前抵達" } ?? trip.departure.map { "\(formatter.string(from: $0)) 出發" } ?? "現在出發"
        let limits = trip.constraints.isEmpty ? "無" : trip.constraints.summary
        return "從\(trip.origin?.name ?? "目前位置")到\(trip.destination.name)；交通方式 \(trip.mode.rawValue)；偏好 \(trip.preference.rawValue)；\(time)；限制 \(limits)"
    }
    /// Understands the sentence and plans it, without opening anything when nothing needs asking.
    /// `others` are the same words heard another way, for the online model to weigh.
    func run(_ text: String, heard others: [String] = []) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard unavailable == nil else { input = value; present(); return }
        guard !value.isEmpty, value.count <= 600 else { return }
        if OnlineJourneyReader.needsConsent {
            speech.stop(); waitingForConsent = value; input = value; source = value; askingConsent = true
            return
        }
        speech.stop(); operation?.cancel(); deadlineTask?.cancel(); forVoice = false
        input = value; source = value
        busy = true; message = nil; clarification = nil; conversation = nil; problem = nil; turn = nil
        chosenDestination = nil; chosenOrigin = nil
        let ready = prepared; prepared = nil
        let context = ready?.context ?? makeContext()
        track(context); activeContext = context
        activity = AppText.text("正在理解你的需求…"); startedAt = Date()
        startDeadline("understand", context: context)
        operation = Task { @MainActor in
            do {
                let session = try ready?.conversation ?? OnDeviceJourneyAssistant.conversation(context: context, pro: model.purchases.hasPro)
                conversation = session
                let result = try await session.begin(value, heard: others, at: Date())
                try Task.checkCancellation()
                deadlineTask?.cancel()
                record("understand", outcome: "ok", context: context)
                receive(result)
            } catch {
                guard !Task.isCancelled else { return }
                deadlineTask?.cancel()
                record("understand", outcome: "error:" + OnDeviceJourneyAssistant.failureKind(error), context: context)
                busy = false
                fail(AppText.text("這句話暫時無法理解，請換個說法再試，或直接搜尋地點。"))
            }
        }
    }
    /// What the voice conversation already understood, planned without reading the sentence again:
    /// Claude read the rider's words there, so asking it (or the rules) once more would only cost
    /// time and a second allowance. `sentence` is that request in words, for the screen.
    func plan(_ reading: JourneyReading, sentence: String) {
        speech.stop(); operation?.cancel(); deadlineTask?.cancel(); forVoice = true
        input = sentence; source = sentence
        busy = true; message = nil; clarification = nil; conversation = nil; problem = nil; turn = nil
        chosenDestination = nil; chosenOrigin = nil; prepared = nil
        let context = makeContext()
        track(context); activeContext = context
        activity = AppText.text("正在規劃路線…"); startedAt = Date()
        startDeadline("understand", context: context)
        operation = Task { @MainActor in
            do {
                let session = try OnDeviceJourneyAssistant.conversation(context: context, pro: model.purchases.hasPro)
                conversation = session
                let result = try await session.plan(reading, source: sentence, at: Date())
                try Task.checkCancellation()
                deadlineTask?.cancel()
                record("understand", outcome: "ok", context: context)
                receive(result)
            } catch {
                guard !Task.isCancelled else { return }
                deadlineTask?.cancel()
                record("understand", outcome: "error:" + OnDeviceJourneyAssistant.failureKind(error), context: context)
                busy = false
                fail(AppText.text("這句話暫時無法理解，請換個說法再試，或直接搜尋地點。"))
            }
        }
    }
    func answer(_ index: Int) {
        guard let conversation, !busy else { return }
        operation?.cancel(); busy = true; message = nil
        activity = AppText.text("正在理解你的選擇…"); startedAt = Date()
        let context = activeContext ?? makeContext()
        startDeadline("answer", context: context)
        operation = Task { @MainActor in
            do {
                let result = try await conversation.answer(option: index)
                try Task.checkCancellation()
                deadlineTask?.cancel()
                record("answer", outcome: "ok", context: context)
                receive(result)
            } catch {
                guard !Task.isCancelled else { return }
                deadlineTask?.cancel()
                record("answer", outcome: "error:" + OnDeviceJourneyAssistant.failureKind(error), context: context)
                busy = false; clarification = nil
                fail(AppText.text("這個選擇暫時無法處理，請再試一次。"))
            }
        }
    }
    /// Remembered for good; it can be changed in 資訊與設定. The waiting sentence then goes ahead.
    func answerConsent(_ allowed: Bool) {
        AIConsent.answer(allowed)
        askingConsent = false
        let text = waitingForConsent, refining = waitingToRefine; waitingForConsent = ""; waitingToRefine = false
        if !text.isEmpty { if refining { refine(text) } else { run(text) } }
    }
    /// Editing the sentence discards an answer that belonged to the old one.
    func edited() {
        guard !busy, input != source else { return }
        clarification = nil; conversation = nil; problem = nil; message = nil
    }
    /// Closes the voice screen after a brief ✓ when it led to routes.
    private func finishVoice() {
        guard voiceActive else { return }
        celebrating = true
        voiceRound += 1
        let round = voiceRound
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(750))
            // Listening again in the meantime keeps its own screen open.
            guard round == voiceRound else { return }
            closeVoice()
        }
    }
    private var voiceRound = 0
    /// The voice screen comes and goes without the sliding sheet animation; it fades itself.
    private func setVoice(_ active: Bool) {
        if active { voiceStyle = VoiceStyle.current }
        var transaction = Transaction(); transaction.disablesAnimations = true
        withTransaction(transaction) { voiceActive = active }
        // The edge glow lives in its own window above the app, so the map stays in view and usable.
        if voiceStyle == .glow {
            if active { VoiceGlowOverlay.shared.show(self) } else { VoiceGlowOverlay.shared.hide() }
        }
    }
    /// Fades the voice screen out, closes it, then runs `then` once nothing is being presented.
    private func closeVoice(then action: (() -> Void)? = nil) {
        guard voiceActive else { action?(); return }
        voiceRound += 1
        let round = voiceRound
        voiceClosing = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            guard round == voiceRound else { return }
            setVoice(false); voiceClosing = false; celebrating = false; voicePermissionStep = false
            guard let action else { return }
            try? await Task.sleep(for: .milliseconds(380))
            action()
        }
    }
    /// The rider closed the voice screen.
    func dismissVoice() { cancel(); closeVoice() }
    /// 「改用打字」: the voice screen gives way to the typing sheet.
    func typeInstead() {
        cancel()
        closeVoice { [weak self] in guard let self else { return }; input = ""; prepare(); presented = true }
    }
    /// Questions and problems need the sheet; the voice screen closes first. The voice conversation
    /// asks them itself.
    private func present() {
        guard !forVoice else { return }
        if voiceActive { closeVoice { [weak self] in self?.presented = true } } else { presented = true }
    }
    /// The voice conversation ended with its question unanswered: the sheet keeps it, with the same
    /// choices, so the trip is not lost.
    func voiceEnded() {
        guard forVoice else { return }
        forVoice = false
        if problem != nil || clarification != nil || message != nil { presented = true }
    }
    func cancel() {
        operation?.cancel(); deadlineTask?.cancel(); search.cancel(); speech.stop()
        busy = false; clarification = nil; problem = nil; message = nil; conversation = nil; turn = nil
        fixResults = []; fixSearching = false; pendingLeg = nil
        askingConsent = false; waitingForConsent = ""; waitingToRefine = false
    }
    /// The sheet was closed: nothing half-asked stays behind.
    func dismissed() {
        if busy || clarification != nil || problem != nil || message != nil { cancel() }
        prepared = nil
    }
    /// Starts loading the model while the rider types or speaks.
    func prepare() {
        guard unavailable == nil, prepared == nil else { return }
        let context = makeContext()
        guard let session = try? OnDeviceJourneyAssistant.conversation(context: context, pro: model.purchases.hasPro) else { return }
        session.prewarm()
        prepared = (context, session)
    }

    // MARK: Fixing what stopped planning

    func findFix() {
        let text = fixQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        search.setRules(vocabulary: model.vocabulary, settings: model.liveSettings.search, revision: model.liveSettings.revision)
        search.setContext(model.location.usableCoordinate)
        fixSearching = true
        Task { @MainActor in
            let found = Self.withStations((try? await search.find(text: text)) ?? [], words: text, metadata: model.metadata)
            fixResults = Array(found.filter { $0.coordinate.isInTaiwan }.prefix(6))
            fixSearching = false
            message = fixResults.isEmpty ? AppText.text("找不到服務範圍內的地點，請換個關鍵字。") : nil
        }
    }
    func chooseFix(_ place: TravelPlace) {
        guard let problem else { return }
        if let leg = pendingLeg {
            pendingLeg = nil
            model.resolveAssistantStop(leg, place: place); model.showAssistantLeg(leg)
            self.problem = nil; message = nil; presented = false; input = ""
            return
        }
        if problem.unsaved, saveFix, model.purchases.hasPro {
            let word = problem.keyword
            let symbol = JourneyAssistantContext.category(of: word) == .work ? "briefcase.fill"
                : JourneyAssistantContext.category(of: word) == .school ? "book.fill" : "house.fill"
            model.commutes.store(title: word, symbol: symbol, origin: nil, destination: place, preference: .balanced)
        }
        self.problem = nil; message = nil
        if problem.isOrigin { chosenOrigin = place } else { chosenDestination = place }
        planRightAway()
    }
    /// Location became available while it was asked for: plan from here without another tap.
    func locationReady() {
        guard problem == .location, currentPlace != nil else { return }
        problem = nil; planRightAway()
    }

    // MARK: Model

    /// The place search a request uses: around the rider, with the station of that name first.
    private func placeSearch() -> @MainActor (String) async throws -> [TravelPlace] {
        let vocabulary = model.vocabulary, settings = model.liveSettings.search, revision = model.liveSettings.revision
        let coordinate = model.location.usableCoordinate
        let metadata = model.metadata
        return { query in
            let toolSearch = PlaceSearch()
            toolSearch.setRules(vocabulary: vocabulary, settings: settings, revision: revision)
            toolSearch.setContext(coordinate)
            let found = try await toolSearch.find(text: query, queryLimit: 3, timeout: 4)
            return Self.withStations(found, words: query, metadata: metadata)
        }
    }

    /// Places the voice answer named before it was finished, already being found, so the plan or the
    /// lookup that follows starts from the results instead of searching again.
    private var earlyPlaces: [String: (at: Date, search: Task<[TravelPlace], Error>)] = [:]
    func lookAhead(_ names: [String]) {
        earlyPlaces = earlyPlaces.filter { Date().timeIntervalSince($0.value.at) < 30 }
        let search = placeSearch()
        for name in names.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        where !name.isEmpty && earlyPlaces[name] == nil && JourneyAssistantContext.category(of: name) == nil {
            earlyPlaces[name] = (Date(), Task { @MainActor in try await search(name) })
        }
        JourneyDiagnostics.shared.record("voice looking ahead places=\(names.count)")
    }
    /// The search started early for these words, once; nil when there is none or it is stale.
    func lookedAhead(_ query: String) -> Task<[TravelPlace], Error>? {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let early = earlyPlaces.removeValue(forKey: key), Date().timeIntervalSince(early.at) < 30 else { return nil }
        return early.search
    }

    private func makeContext() -> JourneyAssistantContext {
        let search = placeSearch()
        let context = JourneyAssistantContext(journeys: model.commutes.journeys, matches: Self.matches) { [weak self] query in
            if let early = self?.lookedAhead(query), let found = try? await early.value { return found }
            return try await search(query)
        }
        // Asked at the moment of choosing, so a consent given after this context was made counts.
        if OnlineJourneyReader.configured {
            let pro = model.purchases.hasPro
            context.choose = { words, sentence, places in
                await OnlineJourneyReader.choose(words, sentence: sentence, places: places, pro: pro)
            }
            context.rewrite = { words, sentence in
                await OnlineJourneyReader.rewrite(words, sentence: sentence, pro: pro)
            }
        }
        return context
    }
    private func track(_ context: JourneyAssistantContext) {
        context.onActivity = { [weak self] value in
            switch value {
            case .search: self?.activity = AppText.text("正在搜尋地點…")
            case .saved: self?.activity = AppText.text("正在查看常用行程…")
            }
        }
    }
    private func startDeadline(_ step: String, context: JourneyAssistantContext) {
        deadlineTask?.cancel()
        deadlineTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(Self.timeLimit)) } catch { return }
            guard let self, self.busy else { return }
            self.operation?.cancel()
            self.record(step, outcome: "timeout", context: context)
            self.busy = false; self.conversation = nil
            self.fail(AppText.text("手機上的模型這次回應太久，請再試一次，或直接搜尋地點。"))
        }
    }
    /// Timing and kinds only: no request text, places or answers enter the troubleshooting history.
    private func record(_ step: String, outcome: String, context: JourneyAssistantContext) {
        let searches = context.toolCalls.filter { $0.hasPrefix("searchPlaces") }.count
        let saved = context.toolCalls.filter { $0.hasPrefix("listSavedJourneys") }.count
        JourneyDiagnostics.shared.record(String(format: "ai-%@ %@ %.1fs searches=%d search=%.1fs saved=%d %@",
            step, outcome, Date().timeIntervalSince(startedAt), searches, context.searchSeconds, saved, context.trace))
    }
    private func fail(_ text: String) {
        message = text; present()
    }
    private func receive(_ result: AssistantJourneyTurn) {
        turn = result; busy = false
        clarification = result.clarification
        if result.clarification != nil { present() } else { planRightAway() }
    }

    // MARK: Planning

    /// After understanding, plan at once: unstated parts mean current location and leaving now, and
    /// the route screen is where the rider adjusts the rest.
    private func planRightAway() {
        guard let turn else { return }
        let request = turn.request
        guard let target = chosenDestination ?? turn.destinationCandidates.first else {
            stop(JourneyAssistantContext.category(of: request.destination) != nil
                 ? .unsavedDestination(request.destination) : .destination(request.destination))
            return
        }
        let statedOrigin = !request.origin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let from: TravelPlace?
        if let chosenOrigin { from = chosenOrigin }
        else if statedOrigin {
            guard let found = turn.originCandidates.first else {
                stop(JourneyAssistantContext.category(of: request.origin) != nil ? .unsavedOrigin(request.origin) : .origin(request.origin))
                return
            }
            from = found
        } else {
            guard currentPlace != nil else { stop(.location); return }
            from = nil
        }
        AssistantRecents.shared.remember(source)
        // A stated time is planned in the ordinary route view, on that day's timetables and headways:
        // an arrival time works back to when to leave.
        let arriveBy = request.arriveBy.flatMap { AssistantJourneyRequest.canPlan(arriveBy: $0) ? $0 : nil }
        let timing = arriveBy != nil ? " deadline" : turn.departAt != nil ? " departure" : ""
        JourneyDiagnostics.shared.record("ai-plan started mode=\(turn.mode.rawValue)\(timing)")
        let alternatives = chosenDestination == nil ? Array(turn.destinationCandidates.dropFirst()) : []
        model.previewAssistantJourney(request: source, origin: from, destination: target, alternatives: alternatives,
                                      preference: preference, mode: turn.mode, departure: turn.departAt, arriveBy: arriveBy,
                                      nextStop: turn.nextStop, constraints: turn.avoid, answeredBy: forVoice ? conversation?.credit : nil)
        findStops()
        Haptics.success()
        conversation = nil; clarification = nil; problem = nil; message = nil
        presented = false; input = ""; plannedCount += 1; finishVoice()
    }
    /// Whether a found place is what the words named (台大機械館 matches 機械工程學系館, not 圖書館).
    static func matches(_ place: TravelPlace, _ words: String) -> Bool {
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, JourneyAssistantContext.category(of: text) == nil, NearbyQuery(text) == nil else { return true }
        return StationSearch.placeRank(name: place.name, address: place.address, query: text) != nil
    }

    /// The later stops of 「先去 A 再去 B，最後去 C」 are looked up in the background as soon as the first
    /// leg is planned, each near the stop before it, so their numbers appear on the map and tapping one
    /// only switches legs. A name the search cannot match is looked up again by its official name.
    private func findStops() {
        stopSearch?.cancel(); stopCandidates = [:]; findingStops = false
        guard let trip = model.assistantTrip, trip.stops.count > 1 else { return }
        let pro = model.purchases.hasPro, sentence = trip.request
        let finder = PlaceSearch()
        finder.setRules(vocabulary: model.vocabulary, settings: model.liveSettings.search, revision: model.liveSettings.revision)
        findingStops = true
        stopSearch = Task { @MainActor in
            defer { if !Task.isCancelled { findingStops = false } }
            var near = trip.stops[0].place?.coordinate
            for index in trip.stops.indices.dropFirst() {
                if let place = trip.stops[index].place { near = place.coordinate; continue }
                let words = trip.stops[index].name
                finder.setContext(near)
                var found = ((try? await finder.find(text: words, queryLimit: 3)) ?? []).filter { $0.coordinate.isInTaiwan }
                var place = found.first(where: { Self.matches($0, words) })
                if place == nil, OnlineJourneyReader.enabled {
                    let queries = await OnlineJourneyReader.rewrite(words, sentence: sentence, pro: pro)
                    for query in queries where !Task.isCancelled {
                        let more = ((try? await finder.find(text: query, queryLimit: 3)) ?? []).filter { $0.coordinate.isInTaiwan }
                        found = more + found
                        place = more.first(where: { Self.matches($0, query) })
                        if place != nil { break }
                    }
                }
                guard !Task.isCancelled else { return }
                stopCandidates[index] = Array(found.prefix(6))
                if let place {
                    model.resolveAssistantStop(index, place: place)
                    near = place.coordinate
                    JourneyDiagnostics.shared.record("ai-plan stop=\(index + 1) found")
                } else {
                    JourneyDiagnostics.shared.record("ai-plan stop=\(index + 1) unsure places=\(found.count)")
                }
            }
        }
    }
    private var stopSearch: Task<Void, Never>?
    private var stopCandidates: [Int: [TravelPlace]] = [:]
    /// The later stops of the trip are still being looked up.
    private(set) var findingStops = false
    /// What the search found for a later stop it could not settle, for the rider to choose from.
    func candidates(forLeg index: Int) -> [TravelPlace] { stopCandidates[index] ?? [] }
    private var pendingLeg: Int?
    /// The numbered stops above the routes: show that leg, or ask which place when unsure.
    func showLeg(_ index: Int) {
        guard let trip = model.assistantTrip, trip.stops.indices.contains(index), index != trip.leg, !busy else { return }
        Haptics.selection()
        if trip.stops[index].place != nil {
            JourneyDiagnostics.shared.record("ai-plan leg=\(index + 1)")
            model.showAssistantLeg(index)
            return
        }
        let words = trip.stops[index].name
        pendingLeg = index; turn = nil; input = AppText.text("接著去%@", words); source = input
        forVoice = false
        problem = .destination(words); fixQuery = words; fixResults = Array((stopCandidates[index] ?? []).prefix(6)); present()
        if fixResults.isEmpty { findFix() }
    }
    private func stop(_ reason: Problem) {
        JourneyDiagnostics.shared.record("ai-plan stopped=\(reason.isOrigin ? "origin" : "destination")\(reason.unsaved ? "-unsaved" : "")")
        problem = reason; fixResults = []; present()
        fixQuery = reason.unsaved || reason == .location ? "" : reason.keyword
        if !fixQuery.isEmpty { findFix() }
    }
}

/// Beside the words being heard. Nothing else moves there: the ring of a bus about to arrive says it is live.
struct ListeningMark: View {
    var body: some View {
        Image(systemName: "waveform").font(.footnote.weight(.bold)).foregroundStyle(.white)
            .frame(width: 28, height: 28).background(Color.accentFill, in: Circle())
            .attentionPulse(true, color: .accentFill)
            .accessibilityHidden(true)
    }
}
/// Shown where the sentence was given while it is heard or understood, so nothing jumps in front.
struct AssistantInlineStatus: View {
    @ObservedObject var session: JourneyAssistantSession
    @ObservedObject private var speech: SpeechInput
    init(session: JourneyAssistantSession) { self.session = session; speech = session.speech }
    private func seconds(_ date: Date) -> String {
        AppText.text("%@ 秒", "\(max(0, Int(date.timeIntervalSince(session.startedAt))))")
    }
    var body: some View {
        if speech.preparing, !session.presented {
            HStack(spacing: 12) {
                ProgressView()
                Text(AppText.text("正在開啟麥克風…")).font(.subheadline)
                Spacer(minLength: 0)
                Button(AppText.text("取消")) { session.cancel() }.font(.subheadline).frame(minHeight: 44)
            }
            .padding(12).background(Color(uiColor: .tertiarySystemFill), in: MapChrome.shape(.row))
            .accessibilityIdentifier("ai-inline-preparing")
        } else if speech.listening, !session.presented {
            HStack(spacing: 12) {
                ListeningMark()
                Text(speech.transcript.isEmpty ? AppText.text("請說出要去哪裡…") : speech.transcript)
                    .font(.subheadline).lineLimit(3)
                Spacer(minLength: 0)
                Button(AppText.text("完成")) { speech.finish() }.font(.subheadline.weight(.semibold)).frame(minHeight: 44)
            }
            .padding(12).background(Color(uiColor: .tertiarySystemFill), in: MapChrome.shape(.row))
            .accessibilityElement(children: .contain).accessibilityIdentifier("ai-inline-listening")
        } else if session.busy, !session.presented {
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("「" + session.source + "」").font(.subheadline.weight(.semibold)).lineLimit(2)
                    TimelineView(.periodic(from: session.startedAt, by: 1)) { timeline in
                        Text(session.activity + " " + seconds(timeline.date))
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                Spacer(minLength: 0)
                Button(AppText.text("取消")) { session.cancel() }.font(.subheadline).frame(minHeight: 44)
            }
            .padding(12).background(Color(uiColor: .tertiarySystemFill), in: MapChrome.shape(.row))
            .accessibilityElement(children: .contain).accessibilityIdentifier("ai-inline-progress")
        } else if let issue = speech.problem ?? (session.forVoice || session.voiceActive ? nil : session.message), !session.presented {
            Text(issue).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("ai-inline-problem")
        }
    }
}

/// The sheet: typing from scratch, or the one thing the rider has to answer.
struct AIJourneyAssistantView: View {
    @ObservedObject var session: JourneyAssistantSession
    @ObservedObject private var speech: SpeechInput
    @ObservedObject private var recents = AssistantRecents.shared
    @ObservedObject private var location: LocationService
    @Environment(\.dismiss) private var dismiss
    @FocusState private var inputFocused: Bool
    @FocusState private var fixFocused: Bool
    private let hasPro: Bool

    init(session: JourneyAssistantSession, model: TransitAppModel) {
        self.session = session; speech = session.speech; location = model.location; hasPro = model.purchases.hasPro
    }
    private var trimmed: String { session.input.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var idle: Bool {
        !session.busy && !speech.listening && session.problem == nil && session.clarification == nil && session.message == nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if let unavailable = session.unavailable {
                    Section {
                        Text(unavailable).accessibilityIdentifier("ai-unavailable")
                        Button(AppText.text("返回手動搜尋")) { dismiss() }.accessibilityIdentifier("ai-manual-search")
                    }
                } else {
                    requestSection
                    if trimmed.isEmpty, idle { examplesSection }
                    if session.busy { progressSection }
                    if let clarification = session.clarification { clarificationSection(clarification) }
                    if let problem = session.problem { problemSection(problem) }
                    if let message = session.message { Section { Text(message).accessibilityIdentifier("ai-error") } }
                }
            }
            .navigationTitle(idle ? AppText.text("用一句話規劃") : AppText.text("規劃行程")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(AppText.text("關閉")) { dismiss() } } }
        }
        .modifier(OnlineConsentAlert(session: session, inSheet: true))
        .onChange(of: session.input) { _, _ in session.edited() }
        .onChange(of: location.usableCoordinate == nil) { _, _ in session.locationReady() }
        .onAppear {
            session.prepare()
            if session.problem != nil { if session.fixQuery.isEmpty { fixFocused = true } }
            else if idle { inputFocused = true }
        }
    }

    // MARK: Sections

    private var requestSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField(AppText.text("例如：騎單車去台大、明天 9 點前到公司"), text: $session.input)
                    .focused($inputFocused).submitLabel(.go).onSubmit { session.run(session.input) }
                    .disabled(session.busy || speech.listening)
                    .accessibilityIdentifier("ai-request")
                Button {
                    if speech.listening { speech.finish() } else { inputFocused = false; session.listen(inline: true) }
                } label: {
                    Image(systemName: speech.listening ? "stop.circle.fill" : "mic.fill")
                        .font(.title3).frame(width: 44, height: 44)
                }.buttonStyle(.borderless).disabled(session.busy)
                    .accessibilityLabel(speech.listening ? AppText.text("停止聆聽") : AppText.text("用說的"))
                    .accessibilityIdentifier("ai-voice")
            }
            if speech.preparing {
                Label(AppText.text("正在開啟麥克風…"), systemImage: "mic").foregroundStyle(.secondary)
            } else if speech.listening {
                Label(speech.transcript.isEmpty ? AppText.text("請說出要去哪裡…") : speech.transcript, systemImage: "waveform")
                    .foregroundStyle(.secondary).accessibilityIdentifier("ai-listening")
            }
            if let issue = speech.problem { Text(issue).font(.footnote).foregroundStyle(.secondary) }
            Button(AppText.text("規劃路線")) { session.run(session.input) }
                .disabled(session.busy || trimmed.isEmpty || trimmed.count > 600)
                .accessibilityIdentifier("ai-extract")
        } footer: {
            Text(OnlineJourneyReader.enabled
                 ? AppText.text("沒說出發地和時間，就從目前位置、現在出發。需要時由線上 AI（Claude）協助理解。")
                 : AppText.text("沒說出發地和時間，就從目前位置、現在出發。文字只在手機上理解。")).sectionNote()
        }
    }

    private var examplesSection: some View {
        Section(recents.items.isEmpty ? AppText.text("試試看") : AppText.text("最近說過")) {
            let examples = recents.items.isEmpty ? [AppText.text("回家"), AppText.text("騎單車去台大"), AppText.text("明天 9 點前到台北車站")] : recents.items
            ForEach(examples, id: \.self) { text in
                Button { session.run(text) } label: { Label(text, systemImage: recents.items.isEmpty ? "sparkles" : "clock") }
                    .accessibilityIdentifier("ai-example-" + text)
                    .contextMenu {
                        if !recents.items.isEmpty { Button(AppText.text("從最近說過移除"), role: .destructive) { recents.remove(text) } }
                    }
            }
        }
    }

    private var progressSection: some View {
        Section {
            HStack(spacing: 12) {
                ProgressView()
                Text(session.activity)
                Spacer()
                TimelineView(.periodic(from: session.startedAt, by: 1)) { timeline in
                    Text(AppText.text("%@ 秒", "\(max(0, Int(timeline.date.timeIntervalSince(session.startedAt))))"))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                Button(AppText.text("取消")) { session.cancel() }.buttonStyle(.borderless).accessibilityIdentifier("ai-cancel")
            }.accessibilityIdentifier("ai-progress")
        }
    }

    private func clarificationSection(_ question: AssistantClarification) -> some View {
        Section(AppText.text("確認你的意思")) {
            Text(question.question).font(.headline)
            ForEach(question.options.indices, id: \.self) { index in
                Button(question.options[index]) { session.answer(index) }
                    .disabled(session.busy).accessibilityIdentifier("ai-choice-\(index)")
            }
        }
    }

    private func problemSection(_ problem: JourneyAssistantSession.Problem) -> some View {
        Section {
            switch problem {
            case .location:
                Text(AppText.text("需要目前位置才能從這裡出發。")).font(.headline)
                Button(location.permissionDenied ? AppText.text("開啟定位設定") : AppText.text("開啟定位")) {
                    if location.permissionDenied, let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    else { location.request() }
                }
                Text(AppText.text("或輸入出發地：")).font(.footnote).foregroundStyle(.secondary)
            case .unsavedDestination(let word), .unsavedOrigin(let word):
                Text(AppText.text("還沒有儲存「%@」，輸入它的地址或附近地點：", word)).font(.headline)
            case .destination(let word), .origin(let word):
                Text(AppText.text("找不到「%@」，換個說法或選一個地點：", word)).font(.headline)
            }
            HStack {
                TextField(problem.isOrigin ? AppText.text("出發地、地址或站名") : AppText.text("地點、地址或站名"), text: $session.fixQuery)
                    .focused($fixFocused).submitLabel(.search).onSubmit { session.findFix() }
                    .accessibilityIdentifier("ai-fix-query")
                if session.fixSearching { ProgressView() }
            }
            ForEach(session.fixResults) { place in
                Button { session.chooseFix(place) } label: {
                    VStack(alignment: .leading) {
                        Text(place.localizedName)
                        if !place.address.isEmpty { Text(place.address).font(.caption).foregroundStyle(.secondary) }
                    }
                }.accessibilityIdentifier("ai-fix-\(place.name)")
            }
            if problem.unsaved, hasPro {
                Toggle(AppText.text("同時儲存為「%@」", problem.keyword), isOn: $session.saveFix).accentSwitch()
            }
        }
    }
}

/// Everything that shapes the routes below in one place: when, how, what to avoid, the next stop,
/// and for a trip planned from a sentence, what was said and how to change it. One row of chips
/// instead of stacked panels; notes collapse into one footnote.
struct TripConditionsBar: View {
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    @ObservedObject var session: JourneyAssistantSession
    let changePreference: () -> Void
    @State private var choosingTime = false
    @State private var arriving = false
    @State private var chosen = Date()
    @State private var editing = false
    @State private var change = ""
    @FocusState private var changeFocused: Bool
    @State private var comparison: (text: String, credit: String?)?
    @State private var comparing = false

    static func label(_ date: Date, now: Date = Date()) -> String {
        let calendar = AssistantJourneyRequest.calendar
        let locale = AppLanguage.current.locale
        let clock = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale,
            calendar: calendar, timeZone: calendar.timeZone))
        if calendar.isDate(date, inSameDayAs: now) { return AppText.text("今天 %@", clock) }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return AppText.text("明天 %@", clock)
        }
        let day = date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .month(.defaultDigits).day().weekday(.abbreviated))
        return day + " " + clock
    }
    private static func clock(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: AppLanguage.current.locale,
            calendar: AssistantJourneyRequest.calendar, timeZone: AssistantJourneyRequest.calendar.timeZone))
    }
    private func title(_ mode: AssistantTravelMode) -> String {
        switch mode {
        case .any: AppText.text("推薦路線")
        case .cycling: AppText.text("騎 YouBike 優先")
        case .walking: AppText.text("步行優先")
        case .taxi: AppText.text("計程車優先")
        }
    }
    private func symbol(_ mode: AssistantTravelMode) -> String {
        switch mode { case .any: "tram.fill"; case .cycling: "bicycle"; case .walking: "figure.walk"; case .taxi: "car.fill" }
    }
    private var timeTitle: String {
        if let deadline = planner.arrivalDeadline {
            let leave = planner.scheduledDeparture.map { " · " + AppText.text("%@ 出發", Self.clock($0)) } ?? ""
            return AppText.text("%@ 前抵達", Self.label(deadline)) + leave
        }
        return planner.scheduledDeparture.map { AppText.text("%@ 出發", Self.label($0)) } ?? AppText.text("現在出發")
    }
    private func chip(_ text: String, _ image: String, menu: Bool = true, tint: Bool = false, removable: Bool = false) -> some View {
        HStack(spacing: 4) {
            Image(systemName: image).font(.caption)
            Text(text).font(.subheadline.weight(tint ? .semibold : .regular)).lineLimit(1)
            if menu { Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)) }
            if removable { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 12).frame(minHeight: Metrics.chip)
        .foregroundStyle(tint ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        .background(tint ? AnyShapeStyle(Color.accentColor.opacity(0.14)) : AnyShapeStyle(Color(uiColor: .tertiarySystemFill)), in: Capsule())
        .contentShape(Capsule())
    }

    var body: some View {
        let trip = model.currentAssistantTrip
        VStack(alignment: .leading, spacing: 10) {
            if let trip { requestRow(trip) }
            // Chips wrap onto a second line rather than hiding off the edge.
            ChipFlow(spacing: Metrics.tight) {
                timeMenu
                modeMenu(trip?.mode ?? planner.preferredMode)
                // A preference of the rider's own bends every route below, so it is named among what they follow.
                if model.activeRoutePreference != .balanced {
                    Button(action: changePreference) { chip(model.activeRoutePreference.title, "slider.horizontal.3") }
                        .buttonStyle(.plain).accessibilityIdentifier("journey-active-preference")
                }
                if let trip, !trip.alternatives.isEmpty { placeMenu(trip) }
                if let trip { constraintChips(trip) }
                if OnlineJourneyReader.enabled, planner.options.count >= 2, !planner.planning { compareChip(trip) }
            }
            if trip != nil, editing { changeField }
            if let comparison {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "sparkles").font(.caption).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(comparison.text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                        if let credit = comparison.credit { ModelCredit(text: AppText.text("由 %@ 產生", credit)) }
                    }
                    Spacer(minLength: 0)
                    Button { self.comparison = nil } label: { CloseGlyph() }
                        .buttonStyle(.plain).accessibilityLabel(AppText.text("關閉"))
                }
                .padding(Metrics.gap).background(Color.accentColor.opacity(0.08), in: MapChrome.shape(.row))
                .accessibilityIdentifier("journey-comparison")
            }
            if let trip, trip.stops.count > 1 { stopStrip(trip) }
            footnotes(trip)
            if let credit = trip?.answeredBy {
                ModelCredit(text: AppText.text("由 %@ 理解", credit)).frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityIdentifier("assistant-trip-credit")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(trip == nil ? "journey-conditions" : "assistant-trip")
        .smoothChanges(comparison?.text)
        .smoothChanges(comparing)
        .smoothChanges(editing)
        .sheet(isPresented: $choosingTime) { timeSheet }
        // A comparison belongs to the routes it compared.
        .onChange(of: planner.options.map(\.id)) { _, _ in comparison = nil }
    }

    // MARK: Parts

    /// 「先去 A 再去 B」: every stop numbered like the pins on the map; tap one to see that leg.
    /// A later leg leaves when the one before it arrives.
    private func stopStrip(_ trip: TransitAppModel.AssistantTrip) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(trip.stops.enumerated()), id: \.offset) { index, stop in
                    if index > 0 {
                        Image(systemName: "chevron.right").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                    }
                    let current = index == trip.leg
                    Button { session.showLeg(index) } label: {
                        HStack(spacing: 6) {
                            Text("\(index + 1)").font(.caption.weight(.bold)).monospacedDigit()
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(current ? Color.white : Color.accentFill))
                                .foregroundStyle(current ? Color.accentColor : Color.white)
                            Text(stop.place?.localizedName ?? stop.name).font(.subheadline.weight(current ? .semibold : .regular)).lineLimit(1)
                            if stop.place == nil { Image(systemName: "questionmark.circle").font(.caption).foregroundStyle(.secondary) }
                        }
                        .padding(.leading, 6).padding(.trailing, 12).frame(minHeight: Metrics.chip)
                        .foregroundStyle(current ? Color.white : Color.primary)
                        .background(current ? AnyShapeStyle(Color.accentFill) : AnyShapeStyle(Color(uiColor: .tertiarySystemFill)), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AppText.text("第 %@ 站：%@", "\(index + 1)", stop.place?.localizedName ?? stop.name))
                    .accessibilityAddTraits(current ? .isSelected : [])
                    .accessibilityIdentifier("assistant-trip-stop-\(index + 1)")
                }
            }
        }
        .accessibilityIdentifier("assistant-trip-next")
    }
    private func requestRow(_ trip: TransitAppModel.AssistantTrip) -> some View {
        // Icon and text sit in the same columns as the start and destination rows above.
        HStack(spacing: 12) {
            Image(systemName: "sparkles").font(.caption).foregroundStyle(.tint).frame(width: Metrics.icon).accessibilityHidden(true)
            Text(trip.request).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                .accessibilityLabel(AppText.text("你說的：%@", trip.request))
            Spacer(minLength: 4)
            Button(editing ? AppText.text("完成") : AppText.text("修改")) {
                editing.toggle(); changeFocused = editing
            }.font(.subheadline.weight(.semibold)).frame(minHeight: 36).accessibilityIdentifier("assistant-trip-edit")
            Menu {
                Button(AppText.text("用說的修改"), systemImage: "mic") { session.listen(refining: true) }
                    .accessibilityIdentifier("assistant-trip-respeak")
                Button(AppText.text("再說一次"), systemImage: "arrow.counterclockwise") { session.listen() }
                    .accessibilityIdentifier("assistant-trip-again")
                Button(AppText.text("改回一般路線"), systemImage: "xmark") { model.forgetAssistantTrip() }
                    .accessibilityIdentifier("assistant-trip-dismiss")
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 36, height: 36)
            }.accessibilityLabel(AppText.text("更多")).accessibilityIdentifier("assistant-trip-menu")
        }
        .padding(.leading, Metrics.inset)
    }

    private var timeMenu: some View {
        Menu {
            Button(AppText.text("現在出發")) { model.setJourneyDeparture(nil) }
            Button(AppText.text("30 分鐘後")) { model.setJourneyDeparture(Date().addingTimeInterval(30 * 60)) }
            Button(AppText.text("1 小時後")) { model.setJourneyDeparture(Date().addingTimeInterval(3600)) }
            Button(AppText.text("指定出發時間…"), systemImage: "calendar") { chooseTime(arriving: false) }
            Button(AppText.text("指定抵達時間…"), systemImage: "flag.checkered") { chooseTime(arriving: true) }
        } label: {
            chip(timeTitle, planner.scheduledDeparture == nil ? "clock" : "calendar.badge.clock")
        }.tint(.primary).accessibilityIdentifier("journey-departure-time")
    }

    private func modeMenu(_ current: AssistantTravelMode) -> some View {
        Menu {
            ForEach(AssistantTravelMode.allCases, id: \.self) { mode in
                Button { model.setTravelMode(mode) } label: {
                    if current == mode { Label(title(mode), systemImage: "checkmark") } else { Text(title(mode)) }
                }
            }
        } label: { chip(title(current), symbol(current)) }
            .tint(.primary)
            .accessibilityLabel(AppText.text("交通方式：%@", title(current)))
            .accessibilityIdentifier("assistant-trip-adjust")
    }

    private func placeMenu(_ trip: TransitAppModel.AssistantTrip) -> some View {
        Menu {
            Section(AppText.text("不是這裡？")) {
                ForEach(trip.alternatives) { place in
                    Button(place.localizedName) { model.switchAssistantDestination(place) }
                }
            }
        } label: { chip(AppText.text("不是這裡？"), "mappin") }
            .tint(.primary).accessibilityIdentifier("assistant-trip-place")
    }

    /// Each limit is its own chip; tapping it lifts that limit.
    @ViewBuilder private func constraintChips(_ trip: TransitAppModel.AssistantTrip) -> some View {
        let limits = trip.constraints
        let items: [(String, TripConstraints)] = {
            var list: [(String, TripConstraints)] = []
            if limits.avoidBus { var c = limits; c.avoidBus = false; list.append((AppText.text("不搭公車"), c)) }
            if limits.avoidMetro { var c = limits; c.avoidMetro = false; list.append((AppText.text("不搭捷運"), c)) }
            if limits.avoidBike { var c = limits; c.avoidBike = false; list.append((AppText.text("不騎 YouBike"), c)) }
            for route in limits.avoidRoutes {
                var c = limits; c.avoidRoutes.removeAll { $0 == route }; list.append((AppText.text("避開%@", route), c))
            }
            return list
        }()
        ForEach(items, id: \.0) { item in
            Button {
                var lifted = AssistantChange(); lifted.constraints = item.1
                model.applyAssistantChange(lifted, request: trip.request)
            } label: { chip(item.0, "nosign", menu: false, removable: true) }
            .buttonStyle(.plain)
                .accessibilityLabel(AppText.text("取消限制：%@", item.0))
                .accessibilityIdentifier("assistant-trip-constraints")
        }
    }

    /// 幫我比較: the online model explains the routes on screen in a sentence or two.
    private func compareChip(_ trip: TransitAppModel.AssistantTrip?) -> some View {
        Button {
            comparing = true
            let summaries = routeSummaries(), request = trip?.request ?? "", pro = model.purchases.hasPro
            Task { @MainActor in
                let result = await OnlineJourneyReader.compare(summaries, request: request, pro: pro)
                comparison = (text: result?.text ?? AppText.text("暫時無法比較，請直接看下方路線。"), credit: result?.credit)
                if result != nil { Haptics.success() } else { Haptics.warning() }
                comparing = false
            }
        } label: {
            if comparing { HStack(spacing: 6) { ProgressView().controlSize(.mini); Text(AppText.text("比較中")).font(.subheadline) }
                .padding(.horizontal, 12).frame(minHeight: 34).background(Color(uiColor: .tertiarySystemFill), in: Capsule()) }
            else { chip(AppText.text("幫我比較"), "sparkles", menu: false, tint: true) }
        }.buttonStyle(.plain).disabled(comparing).accessibilityIdentifier("journey-compare")
    }
    /// What the comparison is given: each route's name, minutes, walking, waiting, transfers and arrival.
    private func routeSummaries() -> [String] {
        planner.options.prefix(4).enumerated().compactMap { index, option in
            guard let timing = model.journeyDuration(option, at: Date()) else { return nil }
            let name = option.walkingOnly ? AppText.text("全程步行") : option.taxiOnly ? AppText.text("全程計程車") : option.bikeOnly ? AppText.text("全程 YouBike")
                : option.rides.map(\.route.localizedName).joined(separator: "→")
            let label = planner.shownLabel(option).map { "（\($0)）" } ?? ""
            let walk = Int(timing.onFootSeconds / 60)
            // Unknown waits (no timetable at that hour) are said as unknown, never as minutes.
            let total = timing.unknownWaits > 0 ? "總時間不明（候車時間無法確認，可能沒有班次）" : "共 \(Int(timing.tripSeconds / 60)) 分，候車 \(Int(max(0, timing.heldSeconds + timing.waitingSeconds - timing.idleSeconds) / 60)) 分，\(timing.idleSeconds > 600 ? timing.clockLabel(after: timing.idleSeconds) + " 出發，" : "")\(timing.expectedArrivalLabel)"
            return "\(name)\(label)：\(total)，走路 \(walk) 分，轉乘 \(max(0, option.rides.count - 1)) 次"
        }
    }

    private var changeField: some View {
        HStack(spacing: 8) {
            TextField(AppText.text("還要怎麼改？例如：改騎車、晚一點、不要搭公車"), text: $change)
                .font(.subheadline).submitLabel(.done).focused($changeFocused)
                .onSubmit { submitChange() }
                .accessibilityIdentifier("assistant-trip-change")
            Button { session.listen(refining: true) } label: { Image(systemName: "mic").frame(width: 32, height: 36) }
                .accessibilityLabel(AppText.text("用說的修改"))
            if !change.isEmpty {
                Button(AppText.text("修改")) { submitChange() }.font(.subheadline.weight(.semibold))
            }
        }
        .padding(.horizontal, 10).frame(minHeight: 40)
        .background(Color(uiColor: .secondarySystemFill), in: MapChrome.shape(.row))
    }
    private func submitChange() {
        let text = change; change = ""; editing = false; changeFocused = false
        session.refine(text)
    }

    /// Warnings first (orange), then what the times are based on, in at most a few short lines.
    @ViewBuilder private func footnotes(_ trip: TransitAppModel.AssistantTrip?) -> some View {
        let warnings: [String] = [
            planner.arrivalDeadline.flatMap { deadline in
                planner.expectedArrival.flatMap { $0 > deadline ? AppText.text("最快約 %@ 抵達，會晚於指定時間。", Self.label($0)) : nil }
            },
            trip != nil && !(trip!.constraints.isEmpty) && planner.constraintsUnmet ? AppText.text("沒有完全符合的路線，先顯示一般推薦。") : nil,
            trip?.note,
            trip != nil ? planner.wholeTripBikeIssue().map { AppText.text("沒有全程 YouBike 路線：%@", $0) } : nil,
        ].compactMap { $0 }
        if !warnings.isEmpty {
            Text(warnings.joined(separator: "\n")).font(.caption).foregroundStyle(MapChrome.caution)
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("assistant-trip-bike-issue")
        }
        // A taxi may lead at night: what runs, and when, is said of the first trip by transit.
        let taxiLeads = planner.options.first?.taxiOnly == true
        let leading = (planner.options.first { !$0.taxiOnly } ?? planner.options.first).flatMap { planner.duration($0, at: Date()) }
        if planner.morningOnly {
            Text(taxiLeads ? AppText.text("捷運與公車已收班，早上的班次列在計程車下面。") : AppText.text("捷運與公車已收班，先列出早上的班次。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("journey-morning-note")
        }
        if let departure = planner.scheduledDeparture {
            // Between about 1:00 and 5:00 almost nothing runs; say so instead of leaving 待確認 unexplained.
            if (1..<5).contains(AssistantJourneyRequest.calendar.component(.hour, from: departure)), leading.map({ $0.unknownWaits > 0 }) ?? true {
                Text(AppText.text("這個時段公車與捷運大多已停駛，時間無法確認；可以改晚一點出發。"))
                    .font(.caption).foregroundStyle(MapChrome.caution).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("journey-night-note")
            }
            Text(AppText.text("依當天班表與班距估算，不含即時車況；時間到了再開始導航。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("journey-departure-note")
        }
    }

    private func chooseTime(arriving: Bool) {
        self.arriving = arriving
        chosen = (arriving ? planner.arrivalDeadline : planner.scheduledDeparture) ?? Date().addingTimeInterval(3600)
        choosingTime = true
    }
    private var timeSheet: some View {
        NavigationStack {
            DatePicker(arriving ? AppText.text("抵達時間") : AppText.text("出發時間"), selection: $chosen,
                       in: Date()...Date().addingTimeInterval(30 * 86_400))
                .datePickerStyle(.graphical).padding()
                // Trips run on Taiwan's clock, as the chip says, wherever the phone is.
                .environment(\.timeZone, AssistantJourneyRequest.calendar.timeZone)
                .navigationTitle(arriving ? AppText.text("抵達時間") : AppText.text("出發時間")).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(AppText.text("取消")) { choosingTime = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(AppText.text("規劃")) {
                            choosingTime = false
                            if arriving { model.setJourneyDeparture(nil, arriveBy: chosen) } else { model.setJourneyDeparture(chosen) }
                        }.accessibilityIdentifier("journey-departure-confirm")
                    }
                }
        }.presentationDetents([.large])
    }
}

/// Which model answered, in small print out of the way: Claude Haiku 5.5, Groq gpt-oss-120b, the phone's
/// model or the app's rules.
struct ModelCredit: View {
    let text: String
    var body: some View {
        Text(text).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
    }
}

/// The one-time question before a sentence is first sent to the online model.
struct OnlineConsentAlert: ViewModifier {
    @ObservedObject var session: JourneyAssistantSession
    /// The route panel asks unless the sheet is open; the sheet asks while it is.
    let inSheet: Bool
    func body(content: Content) -> some View {
        content.alert(AppText.text("使用線上 AI？"), isPresented: Binding(
            // The voice screen asks on its own page.
            get: { session.askingConsent && session.presented == inSheet && !session.voiceActive },
            set: { if !$0, session.askingConsent { session.answerConsent(false) } })) {
            Button(AppText.text("使用線上理解")) { session.answerConsent(true) }
            Button(AppText.text("只在手機上理解"), role: .cancel) { session.answerConsent(false) }
        } message: {
            Text(AIConsent.message)
        }
    }
}

/// Lays chips out left to right and wraps them onto further lines.
struct ChipFlow: Layout {
    var spacing: CGFloat = 8
    /// Measuring and placing share one line-breaking pass, so they can never disagree. They did:
    /// the measured width came back as the placing width and a rounding difference wrapped the
    /// last chip onto a line nobody had made room for, over the route card.
    /// A text wider than the whole row wraps inside it instead of being cut off.
    private func fitted(_ view: LayoutSubview, width: CGFloat) -> CGSize {
        let natural = view.sizeThatFits(.unspecified)
        return natural.width <= width + 0.5 ? natural : view.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }
    private func rows(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = fitted(view, width: width)
            if x > 0, x + size.width > width + 0.5 { x = 0; y += line + spacing; line = 0 }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing; line = max(line, size.height); widest = max(widest, x - spacing)
        }
        return (origins, CGSize(width: widest, height: y + line))
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let laid = rows(subviews, width: width)
        return CGSize(width: proposal.width ?? laid.size.width, height: laid.size.height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let laid = rows(subviews, width: proposal.width ?? bounds.width)
        for (view, origin) in zip(subviews, laid.origins) {
            let size = fitted(view, width: bounds.width)
            view.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                       proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
        }
    }
}

// MARK: - Voice assistant

enum VoicePhase: Equatable { case permission, blocked, preparing, listening, understanding, consent, done, problem }

/// Settings › 語音助理樣式: a glow around the screen edge over the app, or a full screen of its own.
enum VoiceStyle: String, CaseIterable, Identifiable {
    case glow, fullScreen
    static let key = "voiceStyle.v1"
    static var current: VoiceStyle { VoiceStyle(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .glow }
    var id: String { rawValue }
    var title: String {
        switch self {
        case .glow: AppText.text("邊框光暈")
        case .fullScreen: AppText.text("全螢幕")
        }
    }
    var detail: String {
        switch self {
        case .glow: AppText.text("螢幕邊緣發光，可以一邊看地圖一邊說")
        case .fullScreen: AppText.text("專心說話的獨立畫面")
        }
    }
}

/// What the voice screens show, shared by the full screen and the edge glow.
extension JourneyAssistantSession {
    var voicePhase: VoicePhase {
        if celebrating { return .done }
        if askingConsent { return .consent }
        if busy { return .understanding }
        if voicePermissionStep { return .permission }
        if speech.listening { return .listening }
        if speech.preparing { return .preparing }
        if speech.blocked { return .blocked }
        if speech.problem != nil || message != nil { return .problem }
        return .preparing
    }
    var voiceMood: VoiceOrb.Mood {
        switch voicePhase {
        case .permission, .preparing, .consent: .calm
        case .listening: .listening
        case .understanding: .thinking
        case .done: .done
        case .blocked, .problem: .warning
        }
    }

    var voiceStatus: String {
        switch voicePhase {
        case .permission: AppText.text("需要你的允許")
        case .blocked: AppText.text("麥克風沒有開啟")
        case .preparing: AppText.text("正在開啟麥克風…")
        case .listening: AppText.text("正在聆聽")
        case .understanding: AppText.text("正在理解")
        case .consent: AppText.text("線上理解")
        case .done: AppText.text("完成")
        case .problem: AppText.text("沒有聽清楚")
        }
    }

    var voiceTitle: String {
        switch voicePhase {
        case .permission: AppText.text("用說的，比打字更快")
        case .blocked: AppText.text("麥克風或語音辨識沒有開啟")
        case .preparing: AppText.text("請說出要去哪裡")
        case .listening: speech.transcript.isEmpty ? AppText.text("請說出要去哪裡") : speech.transcript
        case .understanding, .consent: "「" + source + "」"
        case .done: AppText.text("好了，路線來了")
        case .problem: speech.problem ?? message ?? AppText.text("沒有聽到聲音，請再說一次，或直接打字。")
        }
    }
    var voiceDetail: String {
        switch voicePhase {
        case .permission: AppText.text("按下「允許並開始說話」後，iPhone 會詢問麥克風與語音辨識權限。聲音只用來把這一句話轉成文字。")
        case .blocked: AppText.text("到「設定」開啟麥克風與語音辨識後回到 App，就會直接開始聆聽。")
        case .preparing: AppText.text("例如：明天九點前到台大、騎單車去101")
        case .listening: speech.transcript.isEmpty ? AppText.text("例如：明天九點前到台大、騎單車去101") : AppText.text("說完停一下，就會開始規劃")
        case .understanding: activity
        case .consent: AIConsent.message
        case .done, .problem: ""
        }
    }
}

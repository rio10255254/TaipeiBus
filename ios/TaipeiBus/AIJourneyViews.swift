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
                 : AppText.text("沒說出發地和時間，就從目前位置、現在出發。文字只在手機上理解。"))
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
                Button(AppText.text("改回一般路線"), systemImage: "xmark") { model.forgetAssistantTrip() }
                    .accessibilityIdentifier("assistant-trip-dismiss")
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 36, height: 36)
            }.accessibilityLabel(AppText.text("更多"))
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
private struct SilenceRing: View {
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
private struct Shimmer: ViewModifier {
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

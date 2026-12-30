import SwiftUI
import UIKit
import TransitCore

@main
struct TaipeiBusApp: App {
    @StateObject private var model = TransitAppModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var update = AppUpdateRequirement.none
    @State private var updateMessage: String?
    @AppStorage("dismissedRecommendedVersion") private var dismissedRecommendedVersion = ""
    private let updates = AppUpdateService(cacheDirectory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AppUpdate"))
    /// Loads the last calibrated arrival constants from disk at launch, then checks for new ones.
    private let tuning = ForecastTuningService(cacheDirectory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ForecastTuning"))

    init() { AskTaipeiBusIntent.connect() }

    var body: some Scene {
        WindowGroup {
            root
                .onOpenURL { model.open($0) }
                .onChange(of: scenePhase, initial: true) { _, phase in
#if DEBUG || ISLAND_RENDER_AUDIT
                    // The gallery owns a separate real activity controller.
                    // Do not let an empty home-screen model clean up its session.
                    if ProcessInfo.processInfo.arguments.contains("--preview-island") { return }
                    // The motion lab measures the decoration alone, without feeds polling behind it.
                    if ProcessInfo.processInfo.arguments.contains("--test-motion-lab") { return }
#endif
                    model.setActive(phase == .active)
                    if phase == .active { Task { await checkForUpdate() }; Task { await tuning.refresh() } }
                }
                .overlay { if update == .required { RequiredUpdateView(message: updateMessage) } }
                .alert(AppText.text("有新版本"), isPresented: Binding(
                    get: { if case .recommended(let version) = update { return version != dismissedRecommendedVersion }; return false },
                    set: { shown in if !shown, case .recommended(let version) = update { dismissedRecommendedVersion = version } })) {
                    Button(AppText.text("更新")) { UIApplication.shared.open(AppUpdateService.storeURL) }
                    Button(AppText.text("稍後"), role: .cancel) {}
                } message: {
                    Text(updateMessage ?? AppText.text("新版本包含修正與改進，建議更新。"))
                }
        }
    }

    private func checkForUpdate() async {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let result = await updates.requirement(appVersion: version,
            systemVersion: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)")
        updateMessage = await updates.message(english: model.language == .english)
        update = result
    }

    @ViewBuilder private var root: some View {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--preview-island") {
            IslandPreviewGallery(language: model.language).environment(\.locale, model.language.locale)
        } else if ProcessInfo.processInfo.arguments.contains("--preview-widgets") {
            WidgetPreviewGallery(language: model.language).environment(\.locale, model.language.locale)
        } else if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--test-motion-lab") {
            let arguments = ProcessInfo.processInfo.arguments
            MotionLabView(component: arguments.indices.contains(index + 1) ? arguments[index + 1] : "idle")
        } else if ProcessInfo.processInfo.arguments.contains("--test-motion-cost") {
            home.overlay(alignment: .topLeading) { MotionCostLabel() }.onAppear { MotionCostProbe.shared.start() }
        } else if TouchLog.enabled {
            home.overlay(alignment: .topLeading) { TouchLogLabel() }
                .overlay(alignment: .topLeading) {
                    // A check's two fingers land in the corners of what it pinches: for the whole map, one of them
                    // is on the trip's panel. This marks open map between the panels, and takes no touches itself.
                    if ProcessInfo.processInfo.arguments.contains("--test-open-map") {
                        Color.clear.frame(width: 330, height: 255).contentShape(Rectangle()).accessibilityElement()
                            .accessibilityIdentifier("open-map").offset(y: 190).allowsHitTesting(false)
                    }
                }
        } else { home }
#elseif ISLAND_RENDER_AUDIT
        if ProcessInfo.processInfo.arguments.contains("--preview-island") {
            IslandPreviewGallery(language: ProcessInfo.processInfo.arguments.contains("en") ? .english : .traditionalChinese)
        } else { home }
#else
        home
#endif
    }
    private var home: some View {
            TransitHomeView(model: model)
                .environment(\.liveSettings, model.presentationSettings)
                .environment(\.locale, model.language.locale)
                .modifier(AuditTextSize())
                .accentColor(Color(accentInk: model.liveSettings.appearance.accentColor))
                .tint(Color(accentInk: model.liveSettings.appearance.accentColor))
    }
}

private struct AuditTextSize: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--test-accessibility-text") {
            content.dynamicTypeSize(.accessibility3)
        } else { content }
#else
        content
#endif
    }
}

/// Covers the whole app until it is updated; shown only when the App Store already offers
/// a version that meets the remote minimum and runs on this phone.
private struct RequiredUpdateView: View {
    let message: String?
    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "arrow.down.app.fill").font(.system(size: 56)).foregroundStyle(.tint)
            Text(AppText.text("需要更新 App")).font(.title2.weight(.semibold))
            Text(message ?? AppText.text("這個版本已不再提供服務，請更新到最新版本後繼續使用。"))
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button { UIApplication.shared.open(AppUpdateService.storeURL) } label: {
                Text(AppText.text("前往 App Store")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .accessibilityAddTraits(.isModal)
    }
}

#if DEBUG
/// For measurements only (`--test-motion-cost`, `--test-motion-lab`): how much of the main thread
/// the interface takes and how evenly frames arrive, in five-second windows. UI tests read the
/// windows from a hidden label once, after they have passed, so reading never lands inside one.
@MainActor
final class MotionCostProbe: NSObject, ObservableObject {
    static let shared = MotionCostProbe()
    @Published private(set) var report = "{}"
    private var link: CADisplayLink?
    private var pacing = FramePacingWindow(interval: 5)
    private var windowStart: (wall: CFTimeInterval, main: Double, process: Double)?
    private var windows: [[String: Any]] = []
    private var mapFrames = 0
    /// One frame of the map drawn (MapLibre finished rendering it).
    func noteMapFrame() { mapFrames += 1 }
    /// The frame rate the map last asked for, and whether something moving held the full rate.
    var mapRate = 0
    var mapRateBusy = false
    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }
    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if windowStart == nil { windowStart = (now, Self.mainThreadSeconds(), Self.processSeconds()); mapFrames = 0 }
        guard let frames = pacing.observe(timestamp: link.timestamp, targetInterval: link.targetTimestamp - link.timestamp),
              let start = windowStart else { return }
        let main = Self.mainThreadSeconds(), process = Self.processSeconds()
        let wall = max(0.001, now - start.wall)
        windowStart = (now, main, process)
        let ended = Date().timeIntervalSince1970
        windows.append(["began": ended - wall, "ended": ended, "seconds": wall, "fps": frames.framesPerSecond, "frames": frames.frames,
                        "delayed": frames.delayedFrames, "longest_ms": frames.longestGapMilliseconds,
                        "main_cpu_pct": (main - start.main) / wall * 100,
                        "process_cpu_pct": (process - start.process) / wall * 100,
                        "map_fps": Double(mapFrames) / wall, "map_rate": mapRate, "map_rate_busy": mapRateBusy])
        mapFrames = 0
        let environment = ProcessInfo.processInfo.environment
        let value: [String: Any] = ["windows": Array(windows.suffix(12)), "count": windows.count,
            "os": UIDevice.current.systemVersion,
            "device": environment["SIMULATOR_DEVICE_NAME"] ?? UIDevice.current.model,
            "model": environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "",
            "screen_hz": UIScreen.main.maximumFramesPerSecond,
            "still": MotionBudget.shared.conserving, "low_power": ProcessInfo.processInfo.isLowPowerModeEnabled]
        if JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            report = String(decoding: data, as: UTF8.self)
        }
    }
    /// CPU time the main thread has used, in seconds.
    private static func mainThreadSeconds() -> Double {
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
            + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
    }
    /// CPU time every thread of the app has used, in seconds.
    private static func processSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
    }
}

struct MotionCostLabel: View {
    @ObservedObject private var probe = MotionCostProbe.shared
    var body: some View {
        Text(probe.report).font(.system(size: 1)).foregroundStyle(.clear).frame(width: 1, height: 1)
            .accessibilityIdentifier("motion-cost-state").allowsHitTesting(false)
    }
}

/// One piece of never-ending decoration at a time, alone on a plain screen, as the app shows it.
/// Launched with `--test-still-decor` the same piece holds still, which is the baseline.
private struct MotionLabView: View {
    let component: String
    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            switch component {
            case "orb":
                // As on the home screen, beside the search field.
                VoiceOrb(mood: .calm, compact: true, diffuse: true)
                    .frame(width: 100, height: 100).frame(width: 56, height: 56)
            case "orb-large":
                VoiceOrb(mood: .listening).frame(width: 250, height: 250)
            case "glow":
                EdgeGlow(mood: .listening)
            case "preview":
                // The voice style card in Settings: glow and orb inside a clipped, composited,
                // faded group, as the unchosen card shows them.
                ZStack {
                    Color(uiColor: .secondarySystemBackground)
                    EdgeGlow(mood: .listening, corner: 22, scale: 0.28)
                    VoiceOrb(mood: .listening, compact: true).frame(width: 52, height: 52)
                }
                .frame(width: 150, height: 300)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .compositingGroup()
                .opacity(0.75)
            case "pulse":
                // The waiting banner's route sign with a bus arriving, the riding banner's next-stop dot, and the listening mark.
                VStack(spacing: 28) {
                    RouteBadge(name: "307", tintName: "307").attentionPulse(true, color: Color(liveHex: "#6EE7A0"), cornerRadius: 10)
                    Circle().fill(Color(liveHex: "#FFD60A")).frame(width: 8, height: 8).attentionPulse(true, color: Color(liveHex: "#FFD60A"))
                    ListeningMark()
                }
                .padding(28).background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            case "loading":
                LoadingRows(count: 5, label: "loading").padding(.horizontal, 18)
            case "symbols":
                ContinuousMotion { running in
                    // The one repeating symbol left, on the YouBike card. A waveform here cost iOS 26 6%.
                    Image(systemName: "figure.walk").font(.title).symbolEffect(.pulse, options: .repeating, isActive: running)
                }
            default:
                EmptyView()
            }
            MotionCostLabel().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear { MotionCostProbe.shared.start() }
    }
}

/// For tap checks only (`--test-tap-log`): what happened to every touch. A control can light up under
/// the finger and still not act, and a screenshot cannot tell why. Each touch is kept with its phases,
/// the state its gesture recognizers ended in, the actions that ran and any stall of the main thread.
/// The log is published only once a touch has been over for a while, so reading it never disturbs one.
@MainActor
final class TouchLog: ObservableObject {
    static let shared = TouchLog()
    static let enabled = ProcessInfo.processInfo.arguments.contains("--test-tap-log")
    @Published private(set) var report = "{}"
    private var entries: [String] = []
    private var touches = 0
    private var actions = 0
    private var began: CFTimeInterval = 0
    private var started = false
    private var pulse: DispatchSourceTimer?
    func start() {
        guard Self.enabled, !started else { return }
        started = true
        if let original = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.sendEvent(_:))),
           let logged = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.touchLogSendEvent(_:))) {
            method_exchangeImplementations(original, logged)
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "touch-log-pulse"))
        timer.schedule(deadline: .now(), repeating: 0.05)
        timer.setEventHandler {
            let sent = CACurrentMediaTime()
            DispatchQueue.main.async {
                let late = CACurrentMediaTime() - sent
                if late > 0.12 { MainActor.assumeIsolated { TouchLog.shared.add(String(format: "stall:%.0fms", late * 1000)) } }
            }
        }
        timer.resume()
        pulse = timer
    }
    static func action(_ name: String) {
        guard enabled else { return }
        shared.actions += 1; shared.add("action:" + name)
    }
    static func note(_ text: String) {
        guard enabled else { return }
        shared.add(text)
    }
    private func add(_ text: String) {
        entries.append(String(format: "%+.0f ", (CACurrentMediaTime() - began) * 1000) + text)
        if entries.count > 60 { entries.removeFirst(entries.count - 60) }
    }
    fileprivate func observe(_ event: UIEvent, deliver: () -> Void) {
        let changed = (event.type == .touches ? event.allTouches ?? [] : []).filter { $0.phase != .moved && $0.phase != .stationary }
        for touch in changed where touch.phase == .began {
            touches += 1; began = CACurrentMediaTime()
            add("touch\(touches) in \(touch.view.map { String(describing: type(of: $0)).prefix(40) } ?? "none")")
        }
        // Kept first: a recognizer lets go of a touch as soon as it has failed.
        let recognizers = changed.reduce(into: [UIGestureRecognizer]()) { $0 += $1.gestureRecognizers ?? [] }
        let lag = changed.map { CACurrentMediaTime() - $0.timestamp }.max() ?? 0
        deliver()
        guard !changed.isEmpty else { return }
        let phases = changed.map { String($0.phase.rawValue) }.joined(separator: ",")
        let states = recognizers.map { "\(String(describing: type(of: $0)).prefix(34))=\($0.state.rawValue)" }.joined(separator: " ")
        add(String(format: "phase%@ lag%.0fms ", phases, lag * 1000) + states)
        if changed.contains(where: { $0.phase == .ended || $0.phase == .cancelled }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { MainActor.assumeIsolated { self.publish() } }
        }
    }
    private func publish() {
        let value: [String: Any] = ["touches": touches, "actions": actions, "entries": entries]
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) { report = String(decoding: data, as: UTF8.self) }
    }
}

extension UIApplication {
    /// Exchanged with `sendEvent(_:)` while the log is on, so calling itself reaches UIKit.
    @objc fileprivate func touchLogSendEvent(_ event: UIEvent) {
        TouchLog.shared.observe(event) { touchLogSendEvent(event) }
    }
}

struct TouchLogLabel: View {
    @ObservedObject private var log = TouchLog.shared
    var body: some View {
        Text("Touches").font(.system(size: 1)).foregroundStyle(.clear).frame(width: 1, height: 1)
            .accessibilityLabel(log.report).accessibilityIdentifier("touch-log").allowsHitTesting(false)
            .onAppear { TouchLog.shared.start() }
    }
}
#endif

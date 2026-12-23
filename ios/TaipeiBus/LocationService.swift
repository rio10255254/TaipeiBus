import CoreLocation
import Combine
import UIKit
import TransitCore

@MainActor
final class LocationService: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    @Published private(set) var coordinate: Coordinate?
    @Published private(set) var message: String?
    @Published private(set) var requesting = false
    @Published private(set) var accuracy: Double?
    @Published private(set) var updatedAt: Date?
    @Published private(set) var revision = 0
    /// Navigation consumes fixes even when the Lock Screen suspends SwiftUI.
    var onNavigationUpdate: (() -> Void)?
    var onAuthorizationChange: (() -> Void)?
    private(set) var heading: Double?
    /// Direction of travel from GPS, a real reading: in a moving bus, or when the compass is
    /// disturbed by steel and wiring around stations, it is the better arrow.
    private var course: (degrees: Double, time: Date)?
    private(set) var headingAccuracy: Double?
    private var headingTime = Date.distantPast
    private let manager = CLLocationManager()
    private var sample: LocationSample?
    private var active = false
    private var updating = false
    private var permissionRequested = false
    private var timeoutTask: Task<Void, Never>?
    private let cacheKey = "recentDeviceLocation.v1"
    private var settings = LiveSettings.defaults
    private var lastRestart = Date.distantPast
    private var walkingNavigation = false
    var permissionDenied: Bool { manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted }
    private var ridingNavigation = false
    /// A trip in progress keeps receiving fixes behind the Lock Screen. Classic background
    /// updates keep the app running even while the rider stands still, so the trip's feed
    /// refresh and its Live Activity stay current. Updates delivered only on movement (via
    /// `CLLocationUpdate` behind the Live Activity) let iOS suspend the app at a stop, and the
    /// island then expired to "點一下更新".
    private(set) var backgroundNavigation = false
    var onDiagnostic: ((String) -> Void)?
    var navigationPermission: NavigationPermission {
        if authorized { return .allowed }
        return permissionDenied ? .denied : .notDetermined
    }
    func setBackgroundNavigation(_ enabled: Bool) {
        let enabled = enabled && authorized
        guard backgroundNavigation != enabled else { return }
        backgroundNavigation = enabled
        onDiagnostic?("location background=\(enabled)")
        manager.allowsBackgroundLocationUpdates = enabled
        manager.showsBackgroundLocationIndicator = enabled
        manager.pausesLocationUpdatesAutomatically = !(enabled || precise)
        if enabled, authorized, !updating { manager.startUpdatingLocation(); updating = true }
        if !enabled, !active { manager.stopUpdatingLocation(); updating = false }
    }
    /// Walking and riding both want continuous, navigation-grade fixes; otherwise save power.
    private var precise: Bool { walkingNavigation || ridingNavigation }
    /// Navigation-grade fixes on every update: walking, and riding with the app on screen. Behind
    /// the Lock Screen on board, ten-metre fixes every ten metres still count the stops and time
    /// the alighting reminder, without the GPS and sensor fusion of turn-by-turn navigation.
    private var fineFixes: Bool { walkingNavigation || (ridingNavigation && active) }
    func setWalkingNavigation(_ enabled: Bool) {
        guard walkingNavigation != enabled else { return }
        walkingNavigation = enabled
        applyPrecision()
    }
    /// On board, the phone's own fix is the freshest reading of the confirmed bus.
    func setRidingNavigation(_ enabled: Bool) {
        guard ridingNavigation != enabled else { return }
        ridingNavigation = enabled
        applyPrecision()
    }
    private var fullAccuracyRequested = false
    private func applyPrecision() {
        manager.desiredAccuracy = fineFixes ? kCLLocationAccuracyBestForNavigation : kCLLocationAccuracyNearestTenMeters
        // Every fix (about once a second) while walking or riding on screen, so the dot, the
        // remaining distance and the stop count move with the rider rather than in 3–5 m steps.
        manager.distanceFilter = fineFixes ? kCLDistanceFilterNone : precise ? 10 : 20
        manager.activityType = walkingNavigation ? .fitness : ridingNavigation ? .automotiveNavigation : .otherNavigation
        manager.pausesLocationUpdatesAutomatically = !(precise || backgroundNavigation)
        if precise, active, authorized { manager.startUpdatingLocation(); updating = true }
        requestFullAccuracyIfNeeded()
    }
    /// With Precise Location off, fixes are kilometres wide and walking guidance can never
    /// match the path. Ask once per launch, and only on screen, where iOS can show the prompt.
    private func requestFullAccuracyIfNeeded() {
        guard precise, !fullAccuracyRequested, authorized, manager.accuracyAuthorization == .reducedAccuracy,
              UIApplication.shared.applicationState == .active else { return }
        fullAccuracyRequested = true
        onDiagnostic?("location reduced accuracy, asking for precise")
        manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "Navigation")
    }
#if DEBUG
    var walkingAccuracyConfigured: Bool { manager.desiredAccuracy == kCLLocationAccuracyBestForNavigation && manager.distanceFilter == kCLDistanceFilterNone }
    private(set) var requestStartedAt: Date?
    private(set) var firstUsableMilliseconds: Double?
#endif
    private var authorized: Bool {
#if DEBUG
        if auditLocationEnabled { return true }
#endif
        return manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways
    }
    func navigationSample(at date: Date) -> LocationSample? {
        guard authorized, let sample, sample.canPlan(at:date) else { return nil }
        return sample
    }
#if DEBUG
    private var auditLocationEnabled = false
    private var pinned: Coordinate?
    /// Every later fix keeps its time and accuracy but reports this place.
    func pinForTest(_ place: Coordinate) {
        pinned = place
        accept(LocationSample(coordinate: place, accuracy: 5, timestamp: Date()))
    }
    func auditLocation(_ value: LocationSample, notify: Bool = false) {
        auditLocationEnabled = true; sample = value
        coordinate = value.coordinate; accuracy = value.accuracy; updatedAt = value.timestamp; revision += 1
        if notify { onNavigationUpdate?() }
    }
#endif
    var displayCoordinate: Coordinate? {
        guard authorized, let sample, sample.canDisplay(at: Date()) else { return nil }
        return sample.coordinate
    }
    var usableCoordinate: Coordinate? {
        guard authorized, let sample, sample.canPlan(at: Date()) else { return nil }
        return sample.coordinate
    }
    var currentHeading: Double? {
#if DEBUG
        if active, authorized, ProcessInfo.processInfo.arguments.contains("--test-device-heading") { return 90 }
#endif
        guard active, authorized else { return nil }
        // A compass inside a vehicle reads the phone, not the bus; a bus held at a stop still
        // faces the way it last drove, while a walker may have turned.
        let travel = course.flatMap { Date().timeIntervalSince($0.time) <= (ridingNavigation ? 60 : 5) ? $0.degrees : nil }
        if ridingNavigation, let travel { return travel }
        return Date().timeIntervalSince(headingTime) <= 60 ? heading : travel
    }
    private func updateHeadingActivity() {
        manager.headingOrientation = .portrait
        manager.headingFilter = 3
        if active, authorized, CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }
        else { manager.stopUpdatingHeading() }
#if DEBUG
        if active, authorized, ProcessInfo.processInfo.arguments.contains("--test-device-heading") {
            heading = 90; headingAccuracy = 5; headingTime = Date()
        }
#endif
    }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 20
        manager.activityType = .otherNavigation
        manager.pausesLocationUpdatesAutomatically = true
    }
    func updateSettings(_ settings: LiveSettings) {
        self.settings = settings
        if let sample, sample.accuracy > 120, sample.canDisplay(at: Date()), sample.coordinate.isInServiceArea {
            message = AppText.text("位置約 ±%@ 公尺", Int(sample.accuracy.rounded()))
        } else if let value = message { message = settings.text(value) }
    }
    func setActive(_ active: Bool) {
        let changed = self.active != active
        self.active = active
        if changed, ridingNavigation, !walkingNavigation {
            manager.desiredAccuracy = fineFixes ? kCLLocationAccuracyBestForNavigation : kCLLocationAccuracyNearestTenMeters
            manager.distanceFilter = fineFixes ? kCLDistanceFilterNone : 10
        }
        if active { requestIfAuthorized(); updateHeadingActivity(); requestFullAccuracyIfNeeded() }
        else if backgroundNavigation {
            timeoutTask?.cancel(); timeoutTask = nil; requesting = false
            manager.stopUpdatingHeading()
        } else {
            timeoutTask?.cancel(); timeoutTask = nil
            manager.stopUpdatingLocation(); updating = false; requesting = false
            manager.stopUpdatingHeading()
        }
    }
    func request() {
#if DEBUG
        if requestStartedAt == nil { requestStartedAt = Date() }
#endif
        switch manager.authorizationStatus {
        case .notDetermined:
            guard !permissionRequested else { return }
            permissionRequested = true; requesting = true; message = nil
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            permissionRequested = false
            // Start with recent positions already available to the app and the system.
            if let bytes = UserDefaults.standard.data(forKey: cacheKey),
               let cached = try? JSONDecoder().decode(LocationSample.self, from: bytes) { accept(cached) }
            if let cached = manager.location { accept(Self.sample(cached)) }
            requesting = displayCoordinate == nil
            if usableCoordinate != nil { message = nil }
            else if let sample, sample.canDisplay(at: Date()), Date().timeIntervalSince(sample.timestamp) > 60 { message = settings.text("上次位置，正在更新") }
            guard active else { return }
            if updating {
                guard Date().timeIntervalSince(updatedAt ?? .distantPast) > 30, Date().timeIntervalSince(lastRestart) > 10 else { return }
                manager.stopUpdatingLocation()
            }
            updating = true
            lastRestart = Date()
            manager.desiredAccuracy = fineFixes ? kCLLocationAccuracyBestForNavigation : kCLLocationAccuracyHundredMeters
            manager.startUpdatingLocation()
            updateHeadingActivity()
            timeoutTask?.cancel()
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self else { return }
                self.requesting = false
                if self.displayCoordinate == nil { self.message = self.settings.text("目前無法定位，可手動選擇出發地或站牌") }
                // Keep foreground updates available to recover from a temporarily missing fix.
            }
        case .restricted, .denied:
            permissionRequested = false; requesting = false; updating = false
            manager.stopUpdatingLocation(); timeoutTask?.cancel()
            manager.stopUpdatingHeading(); heading = nil
            sample = nil; coordinate = nil; accuracy = nil; updatedAt = nil; revision += 1
            message = settings.text("定位未開啟，可手動選擇出發地")
        @unknown default:
            requesting = false
            message = settings.text("目前無法定位，可手動選擇出發地或站牌")
        }
    }
    func requestIfAuthorized() { if authorized { request() } }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        requestFullAccuracyIfNeeded()
        if authorized, active || permissionRequested { request() }
        else if manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted { request() }
        onAuthorizationChange?()
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        for location in locations.sorted(by: { $0.timestamp < $1.timestamp }) {
            // Course is only meaningful while actually moving; standing still it wanders.
            if location.course >= 0, location.speed >= (ridingNavigation ? 3 : 0.8),
               location.courseAccuracy >= 0, location.courseAccuracy <= 25, location.horizontalAccuracy <= 35 {
                course = (location.course, location.timestamp)
            }
            accept(Self.sample(location))
        }
        if displayCoordinate != nil {
            requesting = false; timeoutTask?.cancel(); timeoutTask = nil
            // Refinement happens after publishing the first useful position.
            manager.desiredAccuracy = fineFixes ? kCLLocationAccuracyBestForNavigation : kCLLocationAccuracyNearestTenMeters
        }
    }
    func locationManager(_ manager: CLLocationManager, didUpdateHeading value: CLHeading) {
        guard active, authorized else { return }
        guard value.headingAccuracy >= 0, value.headingAccuracy <= 45,
              abs(value.timestamp.timeIntervalSinceNow) <= 10 else { heading = nil; headingAccuracy = nil; return }
        let direction = value.trueHeading >= 0 ? value.trueHeading : value.magneticHeading
        guard direction.isFinite, direction >= 0 else { return }
        heading = direction.truncatingRemainder(dividingBy: 360); headingTime = value.timestamp; headingAccuracy = value.headingAccuracy
    }
    private static func sample(_ location: CLLocation) -> LocationSample {
        LocationSample(coordinate: Coordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude),
                       accuracy: location.horizontalAccuracy, timestamp: location.timestamp)
    }
    private func accept(_ received: LocationSample) {
#if DEBUG
        let value = pinned.map { LocationSample(coordinate: $0, accuracy: received.accuracy, timestamp: received.timestamp) } ?? received
#else
        let value = received
#endif
        guard authorized, value.shouldReplace(sample, at: Date()) else { return }
        guard value != sample else { return }
        sample = value; coordinate = value.coordinate; accuracy = value.accuracy; updatedAt = value.timestamp
        if let bytes = try? JSONEncoder().encode(value) { UserDefaults.standard.set(bytes, forKey: cacheKey) }
        if !value.coordinate.isInServiceArea { message = settings.text("目前在服務範圍外，可手動選擇雙北的出發地") }
        else if Date().timeIntervalSince(value.timestamp) > 60 { message = settings.text("上次位置，正在更新") }
        else if value.accuracy > 120 { message = AppText.text("位置約 ±%@ 公尺", Int(value.accuracy.rounded())) }
        else { message = nil }
        revision += 1
        onNavigationUpdate?()
#if DEBUG
        if firstUsableMilliseconds == nil, value.canPlan(at: Date()), let started = requestStartedAt {
            firstUsableMilliseconds = Date().timeIntervalSince(started) * 1_000
        }
#endif
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let failure = error as? CLError, failure.code == .locationUnknown { return }
        requesting = false
        if usableCoordinate == nil { message = settings.text("目前無法定位，可手動選擇出發地或站牌") }
    }
}

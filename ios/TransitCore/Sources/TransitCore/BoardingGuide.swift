import Foundation

public struct BoardingGuide: Sendable {
    public let ride: TransitRide
    public let station: Station?
    public let estimateSeconds: Int?
    public let estimateUpdatedAt: Date?
    public let approaches: [VehicleApproach]
    public let emptyPositionLabel: String
    private let date: Date

    public init(ride: TransitRide, metadata: TransitMetadata, snapshot: TransitSnapshot, at date: Date) {
        self.ride = ride; self.date = date
        station = metadata.stations[ride.boarding.stationID]
        estimateSeconds = snapshot.estimates.value(routeID: ride.route.parentID, stopID: ride.boarding.id, at: date)
        estimateUpdatedAt = estimateSeconds == nil ? nil : snapshot.estimates.updatedAt
        approaches = [-2, -3, -4].contains(estimateSeconds ?? 0) ? [] :
            Self.vehicles(ride: ride, metadata: metadata, snapshot: snapshot, at: date, approachingOnly: true)
        if [-2, -3, -4].contains(estimateSeconds ?? 0) { emptyPositionLabel = EstimateFeed.label(estimateSeconds) }
        else if !Self.vehicles(ride: ride, metadata: metadata, snapshot: snapshot, at: date, approachingOnly: false).isEmpty,
                approaches.isEmpty {
            // The official feed can already time the next bus while it has not yet appeared on
            // the route (still at the terminal or not reporting). Say that, instead of implying
            // there is nothing coming.
            emptyPositionLabel = (estimateSeconds ?? -1) >= 0 ? "下一班" : "後續班次尚未回報位置"
        }
        // 「尚未發車」 is an answer, not an estimate: the banner's minutes then come from the timetable.
        else if let estimateSeconds { emptyPositionLabel = estimateSeconds < 0 ? EstimateFeed.label(estimateSeconds) : "依官方到站預估" }
        // With a healthy feed and nothing reporting, there really is no bus right now (late night,
        // or service ended); "updating" is only true while the position feed itself is failing.
        else { emptyPositionLabel = snapshot.vehicleError == nil ? "此方向暫無車輛回報" : "車輛定位更新中" }
    }

    /// The official feed times a next bus that has no live position to list yet.
    public var nextBusWithoutPosition: Bool { approaches.isEmpty && (estimateSeconds ?? -1) >= 0 }

    /// The official estimate puts the next bus within a minute of the boarding stop,
    /// where the labels switch to "arriving".
    public var arrivingSoon: Bool { estimateSeconds.map { (0...60).contains($0) } ?? false }

    public var arrivalLabel: String {
        guard let seconds = estimateSeconds else { return AppText.text("目前沒有到站預估") }
        if seconds < 0 { return EstimateFeed.label(seconds) }
        if let clock = WaitClock.label(after: Double(seconds), at: date) { return AppText.text("%@ 到上車站", clock) }
        return arrivingSoon ? AppText.text("即將到上車站") : AppText.text("約 %@ 分鐘到上車站", max(1, seconds / 60))
    }

    public var arrivalShortLabel: String {
        guard let seconds = estimateSeconds else { return "—" }
        if seconds < 0 { return EstimateFeed.label(seconds) }
        if let clock = WaitClock.label(after: Double(seconds), at: date) { return clock }
        return arrivingSoon ? AppText.text("即將到站") : AppText.minutes(max(1, seconds / 60))
    }

    public static func vehicles(ride: TransitRide, metadata: TransitMetadata, snapshot: TransitSnapshot,
                                at date: Date, approachingOnly: Bool) -> [VehicleApproach] {
        // One or two ids, compared with each of the city's 3,000 buses where they lie: only the line's own are taken out.
        let routeIDs = Array(metadata.routeIDs(serving: ride)), all = snapshot.vehicles
        let running = all.indices.filter { all[$0].direction == ride.direction && routeIDs.contains(all[$0].routeID) }
        return running.compactMap { index -> VehicleApproach? in
            let bus = all[index]
            guard bus.hasReliablePosition(at: date), ["0", "3"].contains(bus.status) else { return nil }
            let progress = metadata.journey(routeID: bus.routeID, direction: bus.direction)?
                .progress(stopID: ride.boarding.id, vehicle: bus, at: date)
            if approachingOnly, let progress, progress.distance < -20 { return nil }
            return VehicleApproach(vehicle: bus, alongDistance: progress.map { max(0, $0.distance) },
                                   directDistance: bus.rawCoordinate.distance(to: ride.boarding.coordinate))
        }.sorted {
            if ($0.alongDistance != nil) != ($1.alongDistance != nil) { return $0.alongDistance != nil }
            let a = $0.alongDistance ?? $0.directDistance, b = $1.alongDistance ?? $1.directDistance
            return a == b ? $0.id < $1.id : a < b
        }
    }
}

public extension TransitMetadata {
    /// Co-operated variants can carry the same ride only when every stop between
    /// boarding and alighting matches, in order. A common route name is insufficient.
    func routeIDs(serving ride: TransitRide) -> Set<String> {
        let required = ride.stops.map(\.id)
        func serves(_ id: String) -> Bool {
            if let path = paths[id], !path.isEmpty, !path.contains(where: { $0.stopID == ride.boarding.id }) { return false }
            let stops = orderedStops(routeID: id, direction: ride.direction).map(\.id)
            guard let start = stops.firstIndex(of: ride.boarding.id), start + required.count <= stops.count else { return false }
            return Array(stops[start..<(start + required.count)]) == required
        }
        var ids = Set(variants(routeID: ride.route.id).filter { serves($0.id) }.map(\.id))
        ids.insert(ride.route.id)
        if serves(ride.route.parentID) { ids.insert(ride.route.parentID) }
        return ids
    }
    func canServe(_ ride: TransitRide, vehicle: BusVehicle) -> Bool {
        vehicle.direction == ride.direction && routeIDs(serving: ride).contains(vehicle.routeID)
    }
}

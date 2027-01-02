import Foundation

public enum VehicleArrivalEstimate: Equatable, Sendable {
    case nearStop
    case minutes(lower: Int, upper: Int)
    case unavailable

    public var label: String {
        switch self {
        case .nearStop: return AppText.text("已在站牌附近")
        case .minutes(let lower, let upper): return AppText.text("約 %@ 分", max(1, Int((Double(lower + upper) / 2).rounded())))
        case .unavailable: return AppText.text("暫無法估算")
        }
    }
}

public struct VehicleArrivalPrediction: Equatable, Sendable {
    /// `cityPace`: some segments had no evidence and took the city's pace for the hour. `official`: the official
    /// estimate for the next bus, shown when the App's own time is missing or disagrees with it.
    public enum Evidence: String, Sendable { case roadHistory, officialProfile, officialEstimates, recentMovement, routeProgress, cityPace, official, limited }
    public let seconds: Double
    public let uncertaintySeconds: Double
    public let evidence: Evidence
    public let nearStop: Bool
    /// Precise enough to plan a wait or a transfer with.
    public var hasUsableTime: Bool {
        nearStop || (evidence != .limited && evidence != .cityPace && evidence != .official && seconds <= 1_800 &&
            uncertaintySeconds <= (evidence == .routeProgress ? 180 : 300) &&
            uncertaintySeconds <= max(60, seconds * 0.4))
    }
    /// Worth showing a rider as minutes with its reference range: every time but a stale or unfounded one.
    /// Riders asked for a time on every bus; the range says how sure it is (tools/arrival-benchmark/display-2026-10.md).
    /// Beyond half an hour every source runs long (buses came well before 99% of such claims), so those
    /// keep the stop count.
    public var isShowable: Bool { nearStop || (evidence != .limited && seconds <= 1_800) }
    public var label: String {
        if nearStop { return AppText.text("站牌附近") }
        guard isShowable else { return AppText.text("時間待確認") }
        // Nearest minute: rounding up made buses look later than they were (tools/arrival-benchmark).
        return AppText.text("約 %@ 分", max(1, Int((seconds / 60).rounded())))
    }
    public var rangeLabel: String {
        let tuning = ForecastTuning.current
        let lower = max(1, Int(((seconds - uncertaintySeconds * tuning.rangeEarlyScale) / 60).rounded()))
        let upper = max(lower, Int(((seconds + uncertaintySeconds * tuning.rangeLateScale) / 60).rounded()))
        return lower == upper ? AppText.text("約 %@ 分", lower) : AppText.text("參考範圍 %@–%@ 分", lower, upper)
    }
    public var evidenceLabel: String {
        switch evidence {
        case .roadHistory: return AppText.text("依近期車輛通過各站的時間估算")
        case .officialProfile: return AppText.text("依官方分時段車程與近期車流估算")
        case .officialEstimates: return AppText.text("依官方到站預估的站間差距估算")
        case .cityPace: return AppText.text("較遠的路段依一般車速與時段估算")
        case .official: return AppText.text("依官方到站預估")
        case .recentMovement: return AppText.text("依這輛車近期的行駛情況估算")
        case .routeProgress: return AppText.text("依 GPS 位置與沿線車程估算")
        case .limited: return AppText.text("行駛紀錄較少，時間僅供參考")
        }
    }
}

public struct VehicleArrivalDisplay: Equatable, Sendable {
    public let label: String
    public let positionLabel: String
    public let explanation: String
    /// Present only when there is sufficient evidence and no known source conflict.
    public let prediction: VehicleArrivalPrediction?
    /// The official time of the stop counts down to this very bus: beside that time, its own says the same minutes.
    public var isOfficialNext = false
}

/// A whole-ride planning estimate, never the official arrival time of a named bus.
public struct RidingTimeEstimate: Equatable, Sendable {
    public enum Evidence: String, Sendable {
        case stationHistory, officialProfile, officialEstimates, railProfile, railTimetable, recentTraffic, typical
        /// Share of the ride time it may plausibly run early or late, by how the time was obtained.
        /// Calibrated remotely (ForecastTuning) against recorded arrivals.
        public var spreadFraction: Double {
            let tuning = ForecastTuning.current
            switch self {
            case .railProfile: return tuning.railSpread
            case .railTimetable: return 0
            case .stationHistory: return tuning.stationHistorySpread
            // Official arrival estimates measured as close to actual times as the profiles (TravelTimeModel).
            case .officialProfile, .officialEstimates: return tuning.officialProfileSpread
            case .recentTraffic: return tuning.recentTrafficSpread
            case .typical: return tuning.typicalSpread
            }
        }
    }
    public let seconds: Double
    public let evidence: Evidence
    public let observedVehicles: Int
    public init(seconds: Double, evidence: Evidence, observedVehicles: Int) {
        self.seconds = seconds; self.evidence = evidence; self.observedVehicles = observedVehicles
    }
    public var spreadSeconds: Double { seconds * evidence.spreadFraction }
    /// What a whole journey's riding rests on: its weakest ride's evidence.
    public static func weakest(_ estimates: [RidingTimeEstimate]) -> Evidence {
        let order: [Evidence] = [.typical, .recentTraffic, .officialEstimates, .officialProfile, .railProfile, .railTimetable]
        return order.first { kind in estimates.contains { $0.evidence == kind } } ?? .stationHistory
    }
    public var sourceLabel: String {
        switch evidence {
        case .stationHistory: return AppText.text("依近期站間紀錄")
        case .officialProfile: return AppText.text("依官方分時段車程")
        case .officialEstimates: return AppText.text("依官方到站預估")
        case .railProfile: return AppText.text("依官方捷運站間車程")
        case .railTimetable: return AppText.text("依時刻表")
        case .recentTraffic: return AppText.text("依目前路線車流")
        case .typical: return AppText.text("一般車程估計")
        }
    }
}

/// Predictions belong to a physical vehicle. Official route/stop ETAs have no vehicle identifier.
public struct VehicleArrivalForecast: Sendable {
    private struct Observation: Sendable { let along: Double; let date: Date }
    /// What one bus reported while it stayed on one route and direction.
    private struct Track: Sendable {
        let route: String, direction: String
        var reports: [Observation]
        func follows(_ bus: BusVehicle) -> Bool { route == bus.routeID && direction == bus.direction }
    }
    private struct Crossing: Sendable { let index: Int; let date: Date }
    private struct SegmentSample: Sendable { let vehicleID: String; let seconds: Double; let date: Date }
    private var history: [String: Track] = [:] { didSet { onRoute = Self.byRoute(history) } }
    /// The buses of each route and direction in `history`: a ride asks for those of its own line, not for all of the city's.
    private var onRoute: [String: [String]] = [:]
    private var crossings: [String: Crossing] = [:]
    private var segments: [String: [SegmentSample]] = [:]
    private var metadataRevision: UUID?
    private var roadSignatures: [String: Int] = [:]
    private var timingFeedback = ArrivalTimingFeedback()
    private var feedbackCursor = 0
    /// The latest official arrival estimates, for segments the shared rule times from their differences.
    private var estimates: EstimateFeed?
    public init() {}
    private static func byRoute(_ history: [String: Track]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for (id, track) in history { result[track.route + ":" + track.direction, default: []].append(id) }
        return result
    }
    /// What the bus reported on the way it runs now, in the three minutes before its latest report.
    private func recentReports(of bus: BusVehicle) -> ArraySlice<Observation> {
        guard let track = history[bus.id], track.follows(bus) else { return [] }
        let reports = track.reports
        let first = reports.firstIndex { (-5...180).contains(bus.observedAt.timeIntervalSince($0.date)) } ?? reports.endIndex
        return reports[first...].prefix { (-5...180).contains(bus.observedAt.timeIntervalSince($0.date)) }
    }

    /// - Parameter estimates: the official arrival estimates that came with these positions, if any.
    public mutating func ingest(_ vehicles: [BusVehicle], metadata: TransitMetadata, at date: Date, estimates: EstimateFeed? = nil) {
        if let estimates { self.estimates = estimates }
        if metadataRevision != metadata.revision {
            var signatures: [String: Int] = [:]
            let contexts = vehicles.map { ($0.routeID, $0.direction) } + history.values.map { ($0.route, $0.direction) }
            for (route, direction) in contexts {
                let key = route + ":" + direction
                guard signatures[key] == nil else { continue }
                var hash = Hasher()
                for anchor in metadata.journey(routeID: route, direction: direction)?.anchors ?? [] {
                    hash.combine(anchor.stop.id); hash.combine(anchor.match.along)
                }
                for point in metadata.line(route, direction: direction)?.coordinates ?? [] {
                    hash.combine(point.latitude); hash.combine(point.longitude)
                }
                signatures[key] = hash.finalize()
            }
            history = history.filter { _, track in
                let key = track.route + ":" + track.direction
                return signatures[key] != nil && signatures[key] == roadSignatures[key]
            }
            crossings = crossings.filter { history[$0.key] != nil }
            roadSignatures = signatures; metadataRevision = metadata.revision
        }
        // One missing packet must not erase the preceding traffic sample. The
        // public prediction still requires a fresh GPS report from this vehicle.
        var current = history.filter { $0.value.reports.last.map { (-5...90).contains(date.timeIntervalSince($0.date)) } ?? false }
        var currentCrossings = crossings.filter { current[$0.key] != nil }
        for bus in vehicles {
            current[bus.id] = nil; currentCrossings[bus.id] = nil
            guard bus.hasReliablePosition(at: date), ["0", "3"].contains(bus.status), bus.aligned, let match = bus.roadMatch,
                  let journey = metadata.journey(routeID: bus.routeID, direction: bus.direction) else {
                timingFeedback.discard(vehicle: bus.id); continue
            }
            var samples = history[bus.id].flatMap { $0.follows(bus) ? $0.reports : nil } ?? []
            samples.removeAll { !(-5...600).contains(date.timeIntervalSince($0.date)) }
            let along = match.along * Double(journey.direction)
            var crossing = samples.isEmpty ? nil : crossings[bus.id]
            if let last = samples.last,
               along < last.along - 20 || bus.observedAt.timeIntervalSince(last.date) > 90 {
                samples.removeAll(); crossing = nil; timingFeedback.discard(vehicle: bus.id)
            }
            if samples.isEmpty { timingFeedback.discard(vehicle: bus.id) }
            if samples.last.map({ bus.observedAt > $0.date }) ?? true {
                if let last = samples.last {
                    let interval = bus.observedAt.timeIntervalSince(last.date), moved = along - last.along
                    if (1...90).contains(interval), moved > 2, moved / interval <= 25 {
                        for (index, point) in journey.travelled.enumerated() where point > last.along && point <= along {
                            let time = last.date.addingTimeInterval(interval * (point - last.along) / moved)
                            if index > 0 {
                                timingFeedback.crossed(vehicle: bus.id,
                                    key: segmentKey(bus.routeID,bus.direction,journey,index,metadata),stopID: journey.anchors[index].stop.id,at: time)
                            }
                            if let prior = crossing, prior.index == index - 1 {
                                let seconds = time.timeIntervalSince(prior.date)
                                if (5...900).contains(seconds) {
                                    let key = segmentKey(bus.routeID, bus.direction, journey, index, metadata)
                                    segments[key, default: []].append(SegmentSample(vehicleID: bus.id, seconds: seconds, date: time))
                                    segments[key] = Array(segments[key, default: []].suffix(30))
                                }
                            }
                            crossing = Crossing(index: index, date: time)
                        }
                    }
                }
                samples.append(Observation(along: along, date: bus.observedAt))
            }
            if samples.count > 40 { samples.removeFirst(samples.count - 40) }
            current[bus.id] = Track(route: bus.routeID, direction: bus.direction, reports: samples); currentCrossings[bus.id] = crossing
        }
        history = current; crossings = currentCrossings
        segments = segments.compactMapValues { values in
            let fresh = values.filter { (-5...1_200).contains(date.timeIntervalSince($0.date)) }
            return fresh.isEmpty ? nil : fresh
        }
        timingFeedback.prune(at: date)
        // Feedback is auxiliary work on the main app's snapshot path. Rotate a
        // bounded sample so a city-wide refresh cannot add thousands of forecasts.
        let count = min(64,vehicles.count)
        for offset in 0..<count {
            let bus = vehicles[(feedbackCursor+offset) % vehicles.count]
            guard bus.hasReliablePosition(at:date), ["0","3"].contains(bus.status) else { continue }
            guard timingFeedback.needsPrediction(vehicle:bus.id),
                  let journey = metadata.journey(routeID: bus.routeID,direction: bus.direction),
                  let along = bus.roadMatch.map({ $0.along * Double(journey.direction) }),
                  let index = journey.anchors.indices.dropFirst().first(where: {
                      journey.anchors[$0].match.along * Double(journey.direction) > along
                  }), journey.anchors[index].match.along * Double(journey.direction) > along+30,
                  let estimate = prediction(bus,stopID:journey.anchors[index].stop.id,metadata:metadata,
                      at:bus.observedAt,applyCalibration:false), estimate.hasUsableTime,
                  estimate.evidence == .routeProgress || estimate.evidence == .recentMovement else { continue }
            timingFeedback.begin(vehicle:bus.id,key:segmentKey(bus.routeID,bus.direction,journey,index,metadata),
                stopID:journey.anchors[index].stop.id,seconds:estimate.seconds,at:bus.observedAt)
        }
        if !vehicles.isEmpty { feedbackCursor = (feedbackCursor+count) % vehicles.count }
    }

    public func estimate(_ approach: VehicleApproach, ride: TransitRide, metadata: TransitMetadata,
                         at date: Date) -> VehicleArrivalEstimate {
        guard approach.alongDistance != nil, metadata.canServe(ride, vehicle: approach.vehicle),
              let result = prediction(approach.vehicle, stopID: ride.boarding.id, metadata: metadata, at: date),
              result.isShowable else { return .unavailable }
        if result.nearStop { return .nearStop }
        // Symmetric, so the label's midpoint stays the estimate rounded to the nearest minute.
        let lower = max(1, Int(((result.seconds - result.uncertaintySeconds) / 60).rounded()))
        let upper = max(lower, Int(((result.seconds + result.uncertaintySeconds) / 60).rounded()))
        return .minutes(lower: lower, upper: upper)
    }

    public func prediction(_ bus: BusVehicle, stopID: String, metadata: TransitMetadata, at date: Date,
                           allowTypicalWhenStopped: Bool = false, applyCalibration: Bool = true) -> VehicleArrivalPrediction? {
        let tuning = ForecastTuning.current
        guard bus.hasReliablePosition(at: date), bus.aligned, let match = bus.roadMatch,
              (-5...90).contains(date.timeIntervalSince(bus.observedAt)),
              let journey = metadata.journey(routeID: bus.routeID, direction: bus.direction),
              let target = journey.anchors.firstIndex(where: { $0.stop.id == stopID }),
              let progress = journey.progress(stopID: stopID, vehicle: bus, at: date), progress.distance >= -20 else { return nil }
        if bus.hasHeading, bus.hasSpeed, bus.speed >= 8,
           let line = metadata.line(bus.routeID, direction: bus.direction),
           RouteLine.headingDifference(bus.heading, line.bearing(at: match, direction: journey.direction)) > 135 {
            return nil // The reported direction and actual moving heading disagree; keep GPS available, withhold ETA.
        }
        let age = max(0, date.timeIntervalSince(bus.observedAt))
        if progress.distance <= 40 {
            guard age <= 30 else { return nil }
            return VehicleArrivalPrediction(seconds: 0, uncertaintySeconds: 30, evidence: .recentMovement, nearStop: true)
        }
        let samples = recentReports(of: bus)
        var speed: Double?, movingHistory = false, matureHistory = false, observedDistance = 0.0, speedVariation = 0.3
        if let first = samples.first, let last = samples.last {
            let interval = last.date.timeIntervalSince(first.date), moved = last.along - first.along
            if interval >= 20, moved >= 30 {
                // Include stopped reports in elapsed time, so congestion and station dwell are not discarded.
                speed = min(18, max(0.6, moved / interval)); movingHistory = true
                observedDistance = moved
                matureHistory = samples.count >= 3 && interval >= 45 && moved >= 80
                let rates = zip(samples, samples.dropFirst()).compactMap { a, b -> Double? in
                    let dt = b.date.timeIntervalSince(a.date)
                    return dt >= 5 ? max(0, b.along - a.along) / dt : nil
                }
                if !rates.isEmpty { speedVariation = min(0.6, max(0.12, median(rates.map { abs($0 - speed!) }) / speed!)) }
            }
        }
        if speed == nil, bus.hasSpeed, (5...80).contains(bus.speed) {
            // A current speed is a short sample; blend it with a conservative urban driving baseline.
            speed = min(16, tuning.typicalSpeed * 0.6 + bus.speed / 3.6 * 0.4)
        }
        let along = match.along * Double(journey.direction)
        let firstAlong = journey.anchors.first.map { $0.match.along * Double(journey.direction) } ?? along
        let route = metadata.route(bus.routeID) ?? BusRoute(id: bus.routeID, parentID: bus.parentRouteID, name: "", variantName: "", departure: "", destination: "")
        let inService = movingHistory || (bus.hasSpeed && bus.speed >= 5) || along > firstAlong + 150
        let live = TravelTimeModel.liveEstimates(estimates, at: date)
        /// What a time to a stop `distance` metres ahead rests on, when each segment is timed by the shared rule
        /// and this bus's own pace.
        func ownEvidence(seconds: Double, distance: Double, learned: Int, profiled: Int, estimated: Int,
                         fallback: Int) -> VehicleArrivalPrediction.Evidence {
            // A short movement sample cannot describe distant traffic or extrapolate a terminal dwell over the whole route.
            let withinObservedHorizon = seconds <= 900 && distance <= max(1_200, observedDistance * 4 + 40)
            // One fresh moving GPS report can provide a short-range estimate before
            // history matures. Never extend a terminal layover or a 50-minute crawl
            // across the route, and never use a straight-line distance to the stop.
            let localGPS = age <= 30 && inService && bus.hasSpeed && (5...80).contains(bus.speed) &&
                seconds <= 600 && distance <= 2_500
            return age > 30 ? .limited :
                fallback == 0 && profiled + estimated > 0 ? (estimated > profiled ? .officialEstimates : .officialProfile) :
                learned > 0 && fallback == 0 ? .roadHistory : matureHistory && withinObservedHorizon ? .recentMovement :
                localGPS ? .routeProgress : .limited
        }
        // One walk along the remaining segments by the shared rule. Segments without crossings, an official
        // profile or official estimates take this bus's own pace, or with `cityPace` the city's pace for the hour.
        func walk(cityPace: Bool) -> (seconds: Double, variance: Double, learned: Int, profiled: Int, estimated: Int,
                                      fallback: Int, paced: Double, reached: Double)? {
            var seconds = 0.0, variance = 0.0, learned = 0, profiled = 0, estimated = 0, fallback = 0, paced = 0.0
            // The time to the last stop before the target that this bus's own evidence still describes.
            var reached = 0.0
            let leads = along < firstAlong
            for index in journey.anchors.indices.dropFirst().prefix(target) {
                let start = journey.anchors[index - 1].match.along * Double(journey.direction)
                let end = journey.anchors[index].match.along * Double(journey.direction)
                let span = end - start, remaining = end - max(start, along)
                guard span > 1, remaining > 0 else { continue }
                let fraction = min(1, remaining / span)
                let key = segmentKey(bus.routeID, bus.direction, journey, index, metadata)
                let travellingAt = date.addingTimeInterval(seconds)
                let pace: TravelTimeModel.Pace = cityPace ? .city : (speed ?? (allowTypicalWhenStopped ? tuning.typicalSpeed : nil))
                    .map { .vehicle(metersPerSecond: $0, variation: speedVariation, moving: movingHistory) } ?? TravelTimeModel.Pace.none
                // A bus standing at its first stop may be in a terminal layover; the official
                // running time says nothing about when it leaves.
                guard let segment = TravelTimeModel.segment(route: route, meters: remaining, fraction: fraction,
                    crossings: recentCrossings(key, at: date),
                    official: { inService ? metadata.officialTravelTimes.seconds(route: bus.parentRouteID, subroute: bus.routeID,
                        direction: bus.direction, from: journey.anchors[index - 1].stop.id, to: journey.anchors[index].stop.id,
                        travellingAt: travellingAt, observedAt: date) : nil },
                    estimates: {
                        guard inService, let live else { return nil }
                        let to = journey.anchors[index].stop.id
                        guard along > start else {
                            return TravelTimeModel.estimated(live, parentRouteID: bus.parentRouteID, from: journey.anchors[index - 1].stop.id, to: to)
                        }
                        // On this segment, the next stop's own estimate is this bus's, unless another bus is ahead of
                        // it or the estimate is impossible for it (slower than a 2 m/s crawl with five minutes standing).
                        guard !hasBusAhead(of: bus, from: along, to: end, at: date),
                              let whole = TravelTimeModel.estimatedRemaining(live, parentRouteID: bus.parentRouteID, to: to,
                                                                             fraction: fraction, at: date),
                              whole * fraction <= remaining / 2 + 300 else { return nil }
                        return whole
                    },
                    pace: pace, travellingAt: travellingAt,
                    correction: applyCalibration && !cityPace ? timingFeedback.factor(for: key, at: date) : 1, tuning: tuning) else { return nil }
                switch segment.source {
                case .crossings: learned += 1
                case .officialProfile: profiled += 1
                case .officialEstimates: estimated += 1
                case .vehiclePace, .fleetPace: fallback += 1
                case .cityPace: fallback += 1; paced += segment.seconds
                }
                seconds += segment.seconds; variance += segment.margin * segment.margin
                if !cityPace, index < target, ownEvidence(seconds: seconds, distance: end - along, learned: learned, profiled: profiled,
                                                          estimated: estimated, fallback: fallback + (leads ? 1 : 0)) != .limited {
                    reached = seconds
                }
            }
            if target == 0 || along < firstAlong {
                guard let pace = speed ?? (allowTypicalWhenStopped || cityPace ? tuning.typicalSpeed : nil) else { return nil }
                let leading = (target == 0 ? progress.distance : firstAlong - along) * tuning.paceFactor(at: date.addingTimeInterval(seconds))
                seconds += leading / pace; variance += pow(leading / pace * speedVariation, 2); fallback += 1
                if reached > 0 { reached += leading / pace }
            }
            return seconds > 0 ? (seconds, variance, learned, profiled, estimated, fallback, paced, reached) : nil
        }
        guard var timed = walk(cityPace: false) else { return nil }
        var evidence = ownEvidence(seconds: timed.seconds, distance: progress.distance, learned: timed.learned,
            profiled: timed.profiled, estimated: timed.estimated, fallback: timed.fallback)
        if evidence == .limited, isUnderWay(bus, journey: journey, at: date), let city = walk(cityPace: true) {
            // This bus's own pace would be extrapolated past what it describes (a bus held at a light made
            // distant stops 5–12 minutes late): the segments without evidence take the city's pace instead.
            // A bus slower than the city would then reach this stop before a nearer one timed by its own pace,
            // so the change of rule never goes back behind that stop.
            let reached = timed.reached
            timed = city; evidence = .cityPace
            timed.seconds = max(city.seconds, reached)
        }
        // Do not count down a stopped bus, or manufacture an arrival after GPS updates cease.
        let elapsed = bus.hasSpeed && bus.speed >= 5 ? min(age, 15, timed.seconds * 0.1) : 0
        let share = evidence == .limited ? tuning.limitedUncertainty : tuning.minimumUncertainty
        return VehicleArrivalPrediction(seconds: max(15, timed.seconds - elapsed),
            uncertaintySeconds: max(30, sqrt(timed.variance), timed.seconds * share, timed.paced * tuning.typicalSpread) + age * 0.35,
            evidence: evidence, nearStop: false)
    }

    public func display(_ bus: BusVehicle, stopID: String, metadata: TransitMetadata, at date: Date,
                        officialSeconds: Int? = nil, allowTypicalWhenStopped: Bool = false) -> VehicleArrivalDisplay {
        let officialAdvice = (officialSeconds ?? -1) >= 0 ? AppText.text("候車請以官方下一班為準。") : ""
        guard let journey = metadata.journey(routeID: bus.routeID, direction: bus.direction),
              let progress = journey.progress(stopID: stopID, vehicle: bus, at: date) else {
            return VehicleArrivalDisplay(label: AppText.text("位置待確認"), positionLabel: AppText.text("位置待確認"),
                explanation: AppText.text("車輛位置尚未確認，暫停推估到站時間。") + officialAdvice, prediction: nil)
        }
        if progress.distance < -20 {
            return VehicleArrivalDisplay(label: AppText.text("已過站"), positionLabel: AppText.text("已過站"),
                explanation: AppText.text("這輛車已通過此站。"), prediction: nil)
        }
        let stops = journey.upcoming(vehicle: bus, at: date)
        let count = stops.firstIndex { $0.stop.id == stopID }.map { $0 + 1 }
        let position = progress.distance <= 40 ? AppText.text("站牌附近") : count.map { AppText.remainingStops($0) } ?? AppText.text("位置待確認")
        if let official = officialSeconds, official < 0 {
            return VehicleArrivalDisplay(label: position, positionLabel: position,
                explanation: AppText.text("官方目前標示「%@」，候車以官方資訊為準。", EstimateFeed.label(official)), prediction: nil)
        }
        guard date.timeIntervalSince(bus.observedAt) <= 30 else {
            return VehicleArrivalDisplay(label: AppText.text("位置更新中"), positionLabel: AppText.text("上次位置 · ") + position,
                explanation: AppText.text("車輛位置等待更新，暫停顯示分鐘數。") + officialAdvice, prediction: nil)
        }
        // For the next bus to reach the stop, the official estimate counts down to this very bus: it stands in
        // when the App's own time is missing, rests only on the city's pace, or disagrees with it.
        let isNext = isUnderWay(bus, journey: journey, at: date) && bus.roadMatch.map { match in
            let along = match.along * Double(journey.direction)
            return !hasBusAhead(of: bus, from: along, to: along + progress.distance, at: date)
        } ?? false
        /// The official estimate for this bus, met halfway by the App's own time when that rests on route
        /// evidence (an official profile, other buses' crossings or estimate differences): in the replays that
        /// halved the error of either alone, while a time from this bus's own pace or the city's only made it worse.
        func officialNext(_ own: VehicleArrivalPrediction?) -> VehicleArrivalPrediction? {
            // It must also be possible for this bus: not faster than 16 m/s, nor slower than a 2 m/s crawl with
            // five minutes standing (an official 12 minutes for a bus 100 m away belongs to some other bus).
            guard isNext, let official = officialSeconds, (0...1_800).contains(official), Double(official) >= progress.distance / 16 - 30,
                  Double(official) <= progress.distance / 2 + 300 else { return nil }
            let stated = Double(max(official, 15))
            let routeEvidence: Set<VehicleArrivalPrediction.Evidence> = [.officialProfile, .roadHistory, .officialEstimates]
            let seconds = own.map { routeEvidence.contains($0.evidence) ? ($0.seconds + stated) / 2 : stated } ?? stated
            let spread = max(30, seconds * ForecastTuning.current.officialSegmentMargin, abs(seconds - stated))
            return VehicleArrivalPrediction(seconds: seconds, uncertaintySeconds: spread, evidence: .official, nearStop: false)
        }
        func shown(_ value: VehicleArrivalPrediction) -> VehicleArrivalDisplay {
            VehicleArrivalDisplay(label: value.label, positionLabel: position, explanation: value.evidenceLabel, prediction: value,
                // Much later than that time, it is another bus that is meant, one that reports no position.
                isOfficialNext: officialNext(nil).map { value.seconds <= $0.seconds + max(150, $0.seconds * 0.3) } ?? false)
        }
        guard let result = prediction(bus, stopID: stopID, metadata: metadata, at: date,
                                      allowTypicalWhenStopped: allowTypicalWhenStopped) else {
            if let official = officialNext(nil) { return shown(official) }
            return VehicleArrivalDisplay(label: position, positionLabel: position,
                explanation: AppText.text("尚未累積足夠行駛紀錄，先顯示車輛距離此站的站數。") + officialAdvice, prediction: nil)
        }
        if let official = officialSeconds, official >= 0,
           (result.seconds + result.uncertaintySeconds + max(60, Double(official) * 0.1) < Double(official) ||
            (result.evidence == .routeProgress && abs(result.seconds - Double(official)) > 60)) {
            if let official = officialNext(result) { return shown(official) }
            return VehicleArrivalDisplay(label: position, positionLabel: position,
                explanation: AppText.text("候車請以官方下一班為準。車輛推估尚不一致，先保留位置與站數，不指定到站車牌。"), prediction: nil)
        }
        if result.evidence == .cityPace, let official = officialNext(result) { return shown(official) }
        guard result.isShowable else {
            if let official = officialNext(result) { return shown(official) }
            return VehicleArrivalDisplay(label: position, positionLabel: position,
                explanation: AppText.text("行駛紀錄較少或變化較大，先顯示站數，等待時間確認。") + officialAdvice, prediction: nil)
        }
        // The official estimate is for the next bus, so one with another bus ahead of it cannot come sooner:
        // the list read 「約 2 分」 for the first bus and 「約 1 分」 for the second.
        if let official = officialSeconds, !result.nearStop, result.seconds < Double(official), let match = bus.roadMatch {
            let along = match.along * Double(journey.direction)
            if hasBusAhead(of: bus, from: along, to: along + progress.distance, at: date) {
                return shown(VehicleArrivalPrediction(seconds: Double(official), uncertaintySeconds: result.uncertaintySeconds,
                                                      evidence: result.evidence, nearStop: false))
            }
        }
        return shown(result)
    }

    /// Only real, fresh, upstream buses on the complete requested stop pattern.
    /// A route-level official ETA is kept independent of these physical buses.
    public func departures(for ride: TransitRide, metadata: TransitMetadata, snapshot: TransitSnapshot,
                           at date: Date) -> [BoardingDeparture] {
        guard ride.route.mode == .bus else { return [] }
        let official = snapshot.estimates.value(routeID: ride.route.parentID, stopID: ride.boarding.id, at: date)
        if let official, official < 0 { return [] }
        return BoardingGuide.vehicles(ride: ride, metadata: metadata, snapshot: snapshot, at: date, approachingOnly: true)
            .compactMap { approach in
                let result = display(approach.vehicle, stopID: ride.boarding.id, metadata: metadata,
                    at: date, officialSeconds: official).prediction
                guard let result, result.hasUsableTime else { return nil }
                return BoardingDeparture(seconds: result.seconds, spread: result.uncertaintySeconds)
            }.sorted { $0.seconds < $1.seconds }
    }

    public func ridingSeconds(_ ride: TransitRide, metadata: TransitMetadata, at date: Date) -> Double {
        ridingEstimate(ride, metadata: metadata, at: date).seconds
    }

    /// Walk and waiting time determine the hour in which each ride actually starts.
    /// Observation freshness stays anchored to now, even for a later transfer.
    public func plannedRidingEstimates(_ trip: TransitTrip, metadata: TransitMetadata, estimates: EstimateFeed,
                                      walkingDurations: [Double?], preferences: LiveSettings.Planning = .init(),
                                      at date: Date, departures: [[BoardingDeparture]] = []) -> [RidingTimeEstimate] {
        let walks = trip.planningWalkSeconds.enumerated().map { index, seconds in
            walkingDurations.indices.contains(index) ? walkingDurations[index] ?? seconds : seconds
        }
        var durations = trip.rideSeconds, result: [RidingTimeEstimate] = [], elapsed = 0.0
        for (index, ride) in trip.rides.enumerated() {
            let assessment = TripRanking.assessment(trip, estimates: estimates, at: date, preferences: preferences,
                walkingDurations: walkingDurations, ridingDurations: durations, departures: departures)
            elapsed += max(0, walks[index]) + assessment.waits[index].seconds
            let value = ridingEstimate(ride, metadata: metadata, at: date, travellingAt: date.addingTimeInterval(elapsed), estimates: estimates)
            durations[index] = value.seconds; result.append(value); elapsed += value.seconds
        }
        return result
    }

    /// A ride's time by the shared rule (TravelTimeModel), with the route's recent traffic as its pace.
    /// `estimates` are the official arrival estimates, used only for a ride leaving now.
    public func ridingEstimate(_ ride: TransitRide, metadata: TransitMetadata, at date: Date,
                              travellingAt: Date? = nil, progress: OnboardProgress? = nil, to stopID: String? = nil,
                              estimates: EstimateFeed? = nil) -> RidingTimeEstimate {
        let tuning = ForecastTuning.current
        let riderProgress = progress?.rideID == ride.id ? progress : nil
        let targetID = stopID ?? ride.alighting.id
        if let train = ride.train {
            let index = stopID.flatMap { id in ride.stops.firstIndex { $0.id == id } } ?? train.arrivals.count - 1
            return RidingTimeEstimate(seconds: max(0, train.arrivals[index].timeIntervalSince(train.departure)), evidence: .railTimetable, observedVehicles: 0)
        }
        if ride.route.mode != .bus, let seconds = metadata.metro.ridingSeconds(routeID: ride.route.id, direction: ride.direction,
            from: ride.boarding.stationID, to: ride.alighting.stationID) {
            return RidingTimeEstimate(seconds: seconds, evidence: .railProfile, observedVehicles: 0)
        }
        let start = travellingAt ?? date
        let live = TravelTimeModel.liveEstimates(estimates, at: start)
        var seconds = 0.0, sources: [TravelTimeModel.Source] = []
        func time(_ from: String, _ to: String, meters: Double, fraction: Double, crossings: (seconds: [Double], vehicles: Int) = ([], 0),
                  scheduled: Double?, pace: TravelTimeModel.Pace, correction: Double = 1) {
            let at = start.addingTimeInterval(seconds)
            guard let segment = TravelTimeModel.segment(route: ride.route, meters: meters, fraction: fraction, crossings: crossings,
                official: { metadata.officialTravelTimes.seconds(route: ride.route.parentID, subroute: ride.route.id,
                    direction: ride.direction, from: from, to: to, travellingAt: at, observedAt: date) },
                estimates: { live.flatMap { TravelTimeModel.estimated($0, parentRouteID: ride.route.parentID, from: from, to: to) } },
                scheduled: scheduled, pace: pace, travellingAt: at, correction: correction, tuning: tuning) else { return }
            seconds += segment.seconds; sources.append(segment.source)
        }
        guard let journey = metadata.journey(routeID: ride.route.id, direction: ride.direction),
              let first = journey.anchors.firstIndex(where: { $0.stop.id == ride.boarding.id }),
              let last = journey.anchors.firstIndex(where: { $0.stop.id == targetID }), last > first else {
            let endIndex = ride.stops.firstIndex(where: { $0.id == targetID }) ?? ride.stops.count-1
            for index in ride.stops.indices.dropFirst() where index <= endIndex {
                let from = ride.stops[index - 1], to = ride.stops[index]
                let fraction: Double = riderProgress?.remainingSegmentFraction(from: from.id, to: to.id) ?? (riderProgress?.remainingFraction ?? 1.0)
                guard fraction > 0 else { continue }
                time(from.id, to.id, meters: TravelTimeModel.meters(from: from, to: to, along: [:]) * fraction, fraction: fraction,
                     scheduled: TravelTimeModel.scheduled(from: from, to: to), pace: .city)
            }
            return RidingTimeEstimate(seconds: seconds, evidence: Self.rideEvidence(sources), observedVehicles: 0)
        }
        let traffic = observedRidePace(ride, journey: journey, first: first, last: last, at: date)
        for index in (first + 1)...last {
            let fraction: Double = riderProgress?.remainingSegmentFraction(from: journey.anchors[index-1].stop.id,
                to: journey.anchors[index].stop.id) ?? 1
            guard fraction > 0 else { continue }
            let key = segmentKey(ride.route.id, ride.direction, journey, index, metadata)
            let distance = abs(journey.anchors[index].match.along - journey.anchors[index - 1].match.along)
            time(journey.anchors[index - 1].stop.id, journey.anchors[index].stop.id, meters: distance * fraction, fraction: fraction,
                 crossings: recentCrossings(key, at: date),
                 scheduled: TravelTimeModel.scheduled(from: journey.anchors[index - 1].stop, to: journey.anchors[index].stop), pace: traffic.map { .fleet(metersPerSecond: $0.speed) } ?? .city,
                 correction: timingFeedback.factor(for: key, at: date))
        }
        return RidingTimeEstimate(seconds: seconds, evidence: Self.rideEvidence(sources), observedVehicles: traffic?.count ?? 0)
    }

    /// What a ride's time rests on, for its label and spread: the weakest kind among its segments.
    static func rideEvidence(_ sources: [TravelTimeModel.Source]) -> RidingTimeEstimate.Evidence {
        if sources.isEmpty || sources.contains(.cityPace) || sources.contains(.vehiclePace) { return .typical }
        if sources.contains(.fleetPace) { return .recentTraffic }
        if sources.contains(.officialEstimates) { return .officialEstimates }
        if sources.contains(.officialProfile) { return .officialProfile }
        return .stationHistory
    }

    /// A fresh report of a bus genuinely running its route: moving now or lately, or already past its terminal.
    /// Only such a bus may be timed from the city's pace or given the official estimate; a bus parked at its
    /// terminal, or one whose snapshots never moved, gets no invented time.
    private func isUnderWay(_ bus: BusVehicle, journey: RouteJourney, at date: Date) -> Bool {
        guard (0...30).contains(date.timeIntervalSince(bus.observedAt)), let match = bus.roadMatch else { return false }
        if bus.hasSpeed && bus.speed >= 5 { return true }
        let along = match.along * Double(journey.direction)
        if let first = journey.anchors.first, along > first.match.along * Double(journey.direction) + 150 { return true }
        let samples = recentReports(of: bus)
        guard let oldest = samples.first, let newest = samples.last else { return false }
        let interval = newest.date.timeIntervalSince(oldest.date)
        return interval >= 20 && (newest.along - oldest.along) / interval >= 1
    }

    /// Whether another bus on the same route and direction was last seen between `from` and `to`.
    private func hasBusAhead(of bus: BusVehicle, from: Double, to: Double, at date: Date) -> Bool {
        (onRoute[bus.routeID + ":" + bus.direction] ?? []).contains { id in
            guard id != bus.id, let last = history[id]?.reports.last else { return false }
            return last.along > from + 5 && last.along < to && date.timeIntervalSince(last.date) <= 90
        }
    }

    private func observedRidePace(_ ride: TransitRide, journey: RouteJourney, first: Int, last: Int,
                                  at date: Date) -> (speed: Double, count: Int)? {
        let start = journey.anchors[first].match.along * Double(journey.direction)
        let end = journey.anchors[last].match.along * Double(journey.direction)
        let span = end - start
        guard span >= 800 else { return nil }
        let terminalStart = journey.anchors.first!.match.along * Double(journey.direction)
        let terminalEnd = journey.anchors.last!.match.along * Double(journey.direction)
        var durations = 0.0, distance = 0.0, positions: [Double] = []
        for id in onRoute[ride.route.id + ":" + ride.direction] ?? [] {
            guard let records = history[id]?.reports, let latest = records.last,
                  (-5...30).contains(date.timeIntervalSince(latest.date)) else { continue }
            let samples = records.filter { latest.date.timeIntervalSince($0.date) <= 180 }
            guard samples.count >= 3, let earliest = samples.first else { continue }
            let elapsed = latest.date.timeIntervalSince(earliest.date)
            let moved = max(0, latest.along - earliest.along)
            let midpoint = (latest.along + earliest.along) / 2
            guard elapsed >= 45, moved / elapsed <= 18,
                  earliest.along >= start - 20, latest.along <= end + 20,
                  midpoint > terminalStart + 75, midpoint < terminalEnd - 75 else { continue }
            // Include stationary vehicles inside the ride, not terminal layovers.
            durations += elapsed; distance += moved; positions.append(midpoint)
        }
        guard positions.count >= 3,
              (positions.max()! - positions.min()!) / span >= 0.35,
              Set(positions.map { min(7, max(0, Int(($0 - start) / span * 8))) }).count >= 3,
              durations > 0 else { return nil }
        let speed = distance / durations
        guard (0.6...18).contains(speed) else { return nil }
        return (speed, positions.count)
    }

    /// Crossing times of a segment in the last 20 minutes and how many distinct buses made them.
    private func recentCrossings(_ key: String, at date: Date) -> (seconds: [Double], vehicles: Int) {
        let records = (segments[key] ?? []).filter { (-5...1_200).contains(date.timeIntervalSince($0.date)) }
        return (records.map(\.seconds), Set(records.map(\.vehicleID)).count)
    }

    private func segmentKey(_ route: String, _ direction: String, _ journey: RouteJourney, _ index: Int,
                            _ metadata: TransitMetadata) -> String {
        let from = journey.anchors[index - 1], to = journey.anchors[index]
        let family = metadata.routes[route]?.parentID ?? route
        // Share measured traffic across co-operators, but distinguish detours with the same two stop IDs.
        let span = abs(to.match.along - from.match.along)
        let line = metadata.line(route, direction: direction)
        let midpoint = line.flatMap { $0.length > 0 ? $0.sample(fraction: (from.match.along + to.match.along) / 2 / $0.length).0 : nil }
        let geometry = midpoint.map { "\(Int(($0.latitude * 10_000).rounded())):\(Int(($0.longitude * 10_000).rounded()))" } ?? route
        return "\(family):\(direction):\(from.stop.id):\(to.stop.id):\(Int((span / 50).rounded())):\(geometry)"
    }
    private func median(_ values: [Double]) -> Double {
        let sorted = values.sorted(), middle = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}

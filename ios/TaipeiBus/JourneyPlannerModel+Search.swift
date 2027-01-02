import SwiftUI
import MapKit
import TransitCore

// Finding the ways there, and checking them against real streets.
extension JourneyPlannerModel {
    func option(_ trip: TransitTrip, metadata: TransitMetadata, origin: TravelPlace, destination: TravelPlace) -> JourneyOption {
        func entrance(_ stop: BusStop, toward point: Coordinate) -> Coordinate {
            metadata.nearestExit(stationID: stop.stationID, to: point)?.coordinate ?? stop.coordinate
        }
        let first = trip.rides[0], last = trip.rides.last!
        let firstExit = metadata.nearestExit(stationID: first.boarding.stationID, to: origin.coordinate)
        var walks = [WalkingLeg(from: origin.coordinate, to: entrance(first.boarding, toward: origin.coordinate),
            stationSeconds: first.boardingAccessSeconds, stationAccess: firstExit.map(StationAccess.entering))]
        for index in trip.rides.indices.dropFirst() {
            let a = trip.rides[index - 1].alighting, b = trip.rides[index].boarding
            let transfer = metadata.metro.transfers.first { $0.from == a.stationID && $0.to == b.stationID }
            let internalTransfer = a.mode != .bus && b.mode != .bus &&
                (a.stationID == b.stationID || transfer?.external == false || (a.mode.isTrain && b.mode.isTrain))
            let officialSeconds = trip.transferSeconds.indices.contains(index - 1) ? trip.transferSeconds[index - 1] : 0
            if internalTransfer {
                walks.append(WalkingLeg(from: a.coordinate, to: b.coordinate, distance: 0, duration: officialSeconds,
                    instructions: [AppText.text("站內轉乘")], internalTransfer: true))
            } else {
                walks.append(WalkingLeg(from: entrance(a, toward: b.coordinate), to: entrance(b, toward: a.coordinate),
                    stationSeconds: trip.rides[index - 1].alightingAccessSeconds + trip.rides[index].boardingAccessSeconds,
                    stationAccess: b.mode.isTrain ? metadata.nearestExit(stationID: b.stationID, to: a.coordinate).map(StationAccess.entering).flatMap { $0.exit == nil ? nil : $0 }
                        // A pier is walked onto from the street: it has neither gates nor platforms.
                        : b.mode != .bus && b.mode != .ferry
                        ? metadata.nearestExit(stationID: b.stationID, to: a.coordinate).map(StationAccess.entering) ?? StationAccess(text: AppText.text("進站至月台"))
                        : a.mode != .bus ? metadata.nearestExit(stationID: a.stationID, to: b.coordinate).map(StationAccess.leaving) : nil,
                    minimumDuration: transfer?.seconds ?? 0))
            }
        }
        let lastExit = metadata.nearestExit(stationID: last.alighting.stationID, to: destination.coordinate)
        walks.append(WalkingLeg(from: entrance(last.alighting, toward: destination.coordinate), to: destination.coordinate,
            stationSeconds: last.alightingAccessSeconds, stationAccess: lastExit.map(StationAccess.leaving)))
        for index in Set([0, walks.count - 1]) where walks[index].from.distance(to: walks[index].to) < 300 {
            let leg = walks[index]
            walks[index].throughStation = metadata.rail.stations.contains {
                $0.coordinate.distance(to: leg.from) < 220 && $0.coordinate.distance(to: leg.to) < 220
            }
        }
        func exits(_ stop: BusStop, toward point: Coordinate) -> [(Coordinate, MetroExit?)] {
            let values = metadata.exits(stationID: stop.stationID).sorted {
                $0.coordinate.distance(to: point) < $1.coordinate.distance(to: point)
            }
            return values.isEmpty ? [(stop.coordinate, nil)] : values.prefix(3).map { ($0.coordinate, $0) }
        }
        // Compare real public entrances, rather than assuming the straight-line
        // closest door is also the shortest walk around the block.
        for index in walks.indices where !walks[index].internalTransfer {
            let starts: [(Coordinate, MetroExit?)] = index == 0 ? [(origin.coordinate, nil)] :
                exits(trip.rides[index - 1].alighting, toward: walks[index].to)
            let ends: [(Coordinate, MetroExit?)] = index == trip.rides.count ? [(destination.coordinate, nil)] :
                exits(trip.rides[index].boarding, toward: walks[index].from)
            var alternatives: [WalkingEntrance] = []
            for a in starts { for b in ends {
                guard a.0.distance(to: walks[index].from) > 1 || b.0.distance(to: walks[index].to) > 1 else { continue }
                let access = b.1.map(StationAccess.entering) ?? a.1.map(StationAccess.leaving)
                alternatives.append(.init(from: a.0, to: b.0, access: access))
            } }
            walks[index].entranceAlternatives = Array(alternatives.sorted {
                $0.from.distance(to: $0.to) < $1.from.distance(to: $1.to)
            }.prefix(2))
        }
        for index in trip.drives where walks.indices.contains(index) {
            walks[index].drives = true; walks[index].hailSeconds = TaxiRide.hailSeconds; walks[index].entranceAlternatives = []
        }
        for (index, connection) in trip.bikeConnections where walks.indices.contains(index) && !walks[index].internalTransfer {
            walks[index].bike = BikeLeg(connection); walks[index].drives = false; walks[index].hailSeconds = 0
        }
        let aligned = trip.withEndpointDistances(access: walks[0].from.distance(to: walks[0].to),
            egress: walks.last!.from.distance(to: walks.last!.to))
        return JourneyOption(id: aligned.id, trip: aligned, walks: walks)
    }
    /// All the way by taxi, where that is neither a walk nor a journey of hours.
    private static func taxi(from: Coordinate, to: Coordinate) -> JourneyOption? {
        guard TaxiRide.offered(from: from, to: to) else { return nil }
        var leg = WalkingLeg(from: from, to: to); leg.drives = true; leg.hailSeconds = TaxiRide.hailSeconds
        return JourneyOption(id: "taxi", trip: nil, walks: [leg])
    }
    /// Main-thread work over 100 ms, for the troubleshooting history.
    static func recordSlow(_ step: String, since began: TimeInterval) {
        let milliseconds = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
        if milliseconds >= 100 { JourneyDiagnostics.shared.record("main_slow \(step) ms=\(milliseconds)") }
    }
    func plan(metadata: TransitMetadata) {
        defer { onNavigationChange?() }
        durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true)
        lastMetadata = metadata; selectionConfirmed = false; selectionChosen = false
        seenRecommendation = nil; chosenTiming = nil; listedTimings = [:]; alertedRoutes = []
        cancelRequests()
        hadTemporaryStreetFailure = false
        JourneyDiagnostics.shared.record("plan_start")
        planBegan = ProcessInfo.processInfo.systemUptime; recordedFirstChoice = false; optionReasons = [:]; timeline = [:]
        verifiedPool = []; farWalks = [:]; optionLabels = [:]; alternativeTransitSeconds = nil; comparisonChanged = false
#if DEBUG
        testRejections = []
#endif
        attemptedBikeConnections = []; connectionBases = [:]; searchedBikeGateways = false
        integratedSearchHasSupply = false; lastIntegratedBikeSearch = .distantPast; lastIntegratedSupplyAt = .distantPast
        options = []; selectedID = nil; started = false; stepIndex = 0; message = nil; mapRevision += 1
        guard let origin, let destination else {
            message = "選擇出發地，才能找附近可搭的站牌。"; return
        }
        guard origin.coordinate.isInTaiwan, destination.coordinate.isInTaiwan else {
            message = "目前只規劃台灣本島的行程"; return
        }
        let local = RegionCatalog.shared.sharedRegion(origin.coordinate, destination.coordinate) != nil
        let byCoach = !local && RegionCatalog.shared.joinsByBus(origin.coordinate, destination.coordinate)
        guard !metadata.routes.isEmpty else { message = "路線資料載入後即可規劃。"; return }
        planning = true
        let token = generation
        let preferences = self.preferences
        let supply = bikeAvailability, bikes = bikeNetwork
        let budget = JourneySearchBudget(distance: origin.coordinate.distance(to: destination.coordinate), cycling: supply != nil)
        task = Task { [weak self] in
            guard let self, !Task.isCancelled, token == generation else { return }
            let metadata = await addingCities?(metadata, origin.coordinate, destination.coordinate) ?? metadata
            guard !Task.isCancelled, token == generation else { return }
            lastMetadata = metadata
            let observation = latestSnapshot.estimates, departure = clock(Date())
            let deadline = arrivalDeadline, scheduled = scheduledDeparture != nil
            // Within a city a train saves time only over some distance; between cities it is the way.
            let byTrain = !local || origin.coordinate.distance(to: destination.coordinate) >= 5_000
            let earliest = deadline == nil ? departure : max(Date().addingTimeInterval(360), departure.addingTimeInterval(-10 * 3_600))
            let from = origin.coordinate, to = destination.coordinate, network = self.network
            // Without the day's timetable nothing is known about its trains; that is not the same as there being none.
            timetableMissing = false
            let stream = AsyncStream<(trips: [TransitTrip], complete: Bool, leave: Date?)> { continuation in
                let search = Task {
                    var cityTrips: [TransitTrip] = []
                    if local {
                        let trips = await network.options(metadata: metadata, from: from, to: to,
                            preferences: preferences, estimates: observation, at: departure, bikeNetwork: bikes, bikeAvailability: supply,
                            onPreliminary: { continuation.yield(($0, false, nil)) })
                        cityTrips = trips
                        if !Task.isCancelled { continuation.yield((trips, true, nil)) }
                    }
                    if byTrain, !Task.isCancelled {
                        var trips: [TransitTrip]?
                        if let rail = await RailTimetableStore.shared.planner(network: metadata.rail, at: departure), !Task.isCancelled {
                            trips = await network.trains(rail, metadata: metadata, from: from, to: to, preferences: preferences,
                                estimates: observation, at: earliest, deadline: deadline, now: !scheduled)
                        } else if !Task.isCancelled { await self.missTimetable(token: token) }
                        if !Task.isCancelled, trips != nil || !local { continuation.yield((trips ?? [], true, trips?.compactMap(Self.setsOut).min())) }
                    }
                    // The coaches between cities come after the trains.
                    if byCoach, !Task.isCancelled {
                        func coaches(at date: Date) async -> [TransitTrip] {
                            await network.options(metadata: metadata, from: from, to: to, preferences: preferences, estimates: observation, at: date,
                                                  bikeNetwork: bikes, bikeAvailability: supply)
                        }
                        var trips = await coaches(at: departure), leave: Date?
                        // To arrive by a time, the first search says how long it takes and the second leaves that much earlier.
                        if let deadline, !Task.isCancelled,
                           let seconds = trips.map({ TripRanking.assessment($0, estimates: .init(), at: departure, preferences: preferences) }).filter({ !$0.unavailable }).map(\.elapsedSeconds).min() {
                            let start = max(Date().addingTimeInterval(360), deadline.addingTimeInterval(-seconds - 900))
                            leave = start; trips = await coaches(at: start)
                        }
                        if !Task.isCancelled { continuation.yield((trips, true, leave)) }
                    }
                    // Last, a taxi: to the metro where that saves enough, and all the way (added below).
                    if !Task.isCancelled { continuation.yield((await network.taxis(from: cityTrips, origin: from, destination: to, preferences: preferences, estimates: observation, at: departure), true, nil)) }
                    continuation.finish()
                }
                continuation.onTermination = { _ in search.cancel() }
            }
            var recoveryCandidates: [JourneyOption] = []
            var leaves: Date?
            for await (trips, complete, leave) in stream {
            guard !Task.isCancelled, token == generation else { return }
            mark(complete ? "planner_ms" : "preliminary_ms")
            integratedSearchHasSupply = supply != nil; lastIntegratedBikeSearch = Date(); lastIntegratedSupplyAt = supply?.receivedAt ?? .distantPast
            // Trains and coaches found for a time to arrive by decide when to set out.
            if deadline != nil, let leave {
                // City trips already share the set time; a train only moves it earlier.
                leaves = min(leave, (local ? scheduledDeparture : leaves) ?? leave)
                scheduledDeparture = max(Date().addingTimeInterval(360), leaves!)
                durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true)
            }
            let date = clock(Date())
            let observations = latestSnapshot.estimates, currentForecast = forecast
            let currentSnapshot = latestSnapshot, laterSnapshot = scheduledSnapshot
            // Within a city a train is checked on the streets only where it could be listed: one on to the next
            // station asked for what the metro beside it needed.
            let confirmed = !local || deadline != nil ? nil : verifiedPool.filter { !$0.hailed }.compactMap { duration($0, at: Date())?.totalSeconds }.min()
            let ordered = await Task.detached(priority: .userInitiated) {
                var worthwhile = trips
                if let confirmed {
                    let longest = JourneyChoiceRanking.longest(beside: confirmed) + 600
                    worthwhile.removeAll { $0.trainFamily != nil && TripRanking.assessment($0, estimates: observations, at: date, preferences: preferences).elapsedSeconds > longest }
                }
                let departures = Dictionary(uniqueKeysWithValues: worthwhile.map { trip in
                    let held = TripRanking.heldSeconds(trip, at: date)
                    return (trip.id, trip.rides.map { currentForecast.departures(for: $0, metadata: metadata, snapshot: held > 0 ? laterSnapshot : currentSnapshot, at: date.addingTimeInterval(held)) })
                })
                let initialRiding = Dictionary(uniqueKeysWithValues: worthwhile.map { trip in
                    (trip.id, currentForecast.plannedRidingEstimates(trip, metadata: metadata, estimates: observations,
                        walkingDurations: [], preferences: preferences, at: date, departures: departures[trip.id] ?? []).map(\.seconds))
                })
                return TripRanking.recommended(worthwhile, estimates: observations, at: date,
                    preferences: preferences, limit: budget.candidates, ridingDurations: initialRiding, diverse: false,
                    departureOptions: departures)
            }.value
            guard !Task.isCancelled, token == generation else { return }
            // Verify several families plus their alternative platforms, not just the three eventual rows.
            // Half of each batch is kept for routes that need no rental: a bicycle shortens nearly every
            // route, so by score alone its variants took every street check and the plain metro or bus
            // routes were never confirmed, and so never offered.
            var families = Set<String>()
            let distinct = ordered.filter { trip in
                families.insert(trip.familyID + "|" + trip.bikeConnections.keys.sorted().map(String.init).joined(separator: "-")).inserted
            }
            var selected = MultimodalPlanner.balanced(distinct, limit: min(12, budget.verification))
            let leading = Set(selected.map(\.id))
            selected += MultimodalPlanner.balanced(ordered.filter { !leading.contains($0.id) },
                                                   limit: max(0, budget.verification - selected.count))
            if !complete { selected = Array(selected.filter { $0.bikeConnections.isEmpty }.prefix(1)) }
            // Around the corner, the first answer is to walk, not a bus one stop down the road.
            let distance = origin.coordinate.distance(to: destination.coordinate), nearby = distance <= preferences.walkingOnlyMeters
            if nearby, !complete { selected = [] }
            else if selected.isEmpty, !complete { selected = Array(ordered.filter { $0.bikeConnections.count <= 1 }.prefix(1)) }
            let building = ProcessInfo.processInfo.systemUptime
            var pending = selected.filter { trip in !verifiedPool.contains { $0.id == trip.id } }
                .map { option($0, metadata: metadata, origin: origin, destination: destination) }
            Self.recordSlow("options count=\(pending.count)", since: building)
            connectionBases.merge(Dictionary(uniqueKeysWithValues: pending.map { ($0.id, $0) })) { _, new in new }
            // Out where a bus comes every two hours, walking may still be the quicker way.
            let quickest = complete && distance > 2_000 && distance <= WholeWalk.longest
                ? ordered.prefix(8).map { TripRanking.assessment($0, estimates: observations, at: date, preferences: preferences) }.filter { !$0.unavailable }.map(\.elapsedSeconds).min() : 0
            if complete || nearby, !verifiedPool.contains(where: { $0.walkingOnly }),
               WholeWalk.offered(meters: distance, nearby: preferences.walkingOnlyMeters, quickestRide: quickest) {
                pending.insert(JourneyOption(id: "walking", trip: nil,
                    walks: [WalkingLeg(from: origin.coordinate, to: destination.coordinate)]), at: 0)
            }
            if complete || preferredMode == .taxi, !verifiedPool.contains(where: \.taxiOnly), let taxi = Self.taxi(from: origin.coordinate, to: destination.coordinate) {
                pending.append(taxi)
            }
            if complete, preferredMode == .cycling, !verifiedPool.contains(where: \.bikeOnly),
               let whole = wholeTripBikeChoice(), attemptedBikeConnections.insert(bikeChoiceKey(whole)).inserted {
                pending.insert(whole, at: 0)
            }
            if options.isEmpty { options = Array(pending.prefix(3)); selectedID = nil }
            if !options.isEmpty { mark("listed_ms") }
            planning = false; checkingWalks = true
            recoveryCandidates.append(contentsOf: pending)
            if pending.isEmpty || hadTemporaryStreetFailure { continue }
            let cycling = pending.filter(\.cycles)
            attemptedBikeConnections.formUnion(cycling.map(bikeChoiceKey))
            if complete {
                await checkCandidates(pending, limit: budget.verification, token: token)
            } else {
                await verifyConnections(pending.filter { !$0.cycles }, cycling: cycling,
                    limit: budget.verification, discoverBikes: false, token: token)
            }
            guard token == generation, !Task.isCancelled else { return }
            }
            guard token == generation, !Task.isCancelled else { return }
            planning = false
            var recoveryIDs = Set<String>()
            let pending = recoveryCandidates.filter { recoveryIDs.insert($0.id).inserted }
            let cycling = pending.filter(\.cycles)
            startAlternativeTransit(from: origin.coordinate, to: destination.coordinate, token: token)
            // A provider interruption is not a proof that every street connection
            // is absent. Retain confirmed legs and retry a small leading set once.
            if hadTemporaryStreetFailure {
                JourneyDiagnostics.shared.record("plan_recover_temporary_service")
                do { try await Task.sleep(for:.seconds(2)) } catch { return }
                guard token == generation, !Task.isCancelled else { return }
                let recovery = primaryContenders(pending.filter { candidate in !verifiedPool.contains { $0.id == candidate.id } })
                recovery.forEach { reserveStreets($0) }
                await verifyConnections(recovery.filter { !$0.cycles }, cycling:recovery.filter(\.cycles),
                    limit:budget.verification,discoverBikes:false,token:token)
                guard token == generation, !Task.isCancelled else { return }
            }
            await refineLeadingEntrances(token: token)
            await refineLeadingStations(token: token)
            guard token == generation, !Task.isCancelled else { return }
            offerFarWalks()
            checkingWalks = false
            mark("checked_ms")
            publishRecommendations()
            if verifiedPool.isEmpty {
                message = timetableMissing ? "火車時刻表還沒下載到，請確認網路後再試一次。" : !local && recoveryCandidates.isEmpty ? "這段時間沒有查到合適的火車或客運，可以換個出發時間，或查看其他交通方式。" : "步行接駁暫時無法確認，請稍後重試或查看其他交通方式。"
                options = []; selectedID = nil
            }
            JourneyDiagnostics.shared.record("plan_end checked=\(verifiedPool.count) offered=\(options.count) temporary_service=\(hadTemporaryStreetFailure)")
            discoverBikeConnections()

        }
    }
    private func missTimetable(token: UUID) { if token == generation { timetableMissing = true } }
    func select(_ option: JourneyOption) {
        defer { onNavigationChange?() }
        // A row can still receive its tap while a fresh recommendation removes it
        // from the compact list. Resolve the checked choice and retain it before
        // changing selection; never leave selectedID pointing at an absent option.
        guard let current = verifiedPool.first(where: { $0.id == option.id }) ?? options.first(where: { $0.id == option.id }),
              current.verified, current.walkIssue == nil, unavailableBoarding(current) == nil else { return }
        if !options.contains(where: { $0.id == current.id }) { options.append(current) }
        selectionConfirmed = true; selectionChosen = true
        // Opening the steps of the route already on the card is not turning the better one down.
        if better == nil || selectedID != current.id {
            seenRecommendation = checkingWalks ? nil : options.first?.id
            better = nil
        }
        chosenTiming = duration(current, at: JourneyDuration.previewDate(Date()))
        promoted = nil
        comparisonChanged = current.id != options.first?.id
        guard selectedID != current.id else { return }
        endWalkingGuidance()
        selectedID = current.id; started = false; stepIndex = 0; mapRevision += 1
        // Every caller is the rider choosing a card, page, row or a spoken option.
        Haptics.selection()
    }
    /// Once a usable card has appeared, later results may improve the list but cannot
    /// replace its Go button or map underneath the reader's finger.
    func retainVisiblePreview() {
        guard !started, let selected, selected.verified, selected.walkIssue == nil else { return }
        selectionConfirmed = true
    }
    func enrich(_ option: JourneyOption, compareStations: Bool = false) async throws -> JourneyOption {
        var result = option
        var checked: [Int: WalkingLeg] = [:]
        // Reserve both street slots for the leading choice's two ends. A second
        // option no longer delays its first usable door-to-door result.
        if !option.cycles, verifiedPool.isEmpty {
            try await withThrowingTaskGroup(of: (Int, WalkingLeg).self) { group in
                for index in option.walks.indices.filter({ !option.walks[$0].internalTransfer }).prefix(2) {
                    group.addTask { [self] in (index, try await checkedWalk(option.walks[index])) }
                }
                for try await (index, leg) in group { checked[index] = leg }
            }
        }
        for index in option.walks.indices {
            try Task.checkCancellation()
            if option.walks[index].internalTransfer { continue }
            if option.walks[index].bike != nil {
                var leg = option.walks[index]
                let starts = connectionStarts(result, at: Date())
                leg.plannedStartAfter = starts.indices.contains(index) ? starts[index] : 0
                result.walks[index] = try await cycle(leg, compareStations: compareStations)
                if !result.walks[index].verified { break }
                continue
            }
            if let leg = checked[index] { result.walks[index] = leg }
            else { result.walks[index] = try await checkedWalk(option.walks[index]) }
            if !result.walks[index].verified { break }
        }
        let hasLongWalk = result.walks.enumerated().contains { index, leg in
            // On a cycling leg only the two walks count; the ride itself is meant to be long.
            if let bike = leg.bike { return max(bike.toPickupMeters, bike.fromDropoffMeters) > 900 }
            if leg.drives { return false }
            let transfer = index > 0 && index < result.walks.count - 1
            // One walk to or from a train hours long is worth more than one for a bus around the corner.
            let train = option.trip?.trainFamily != nil
            if option.walksFar { return (leg.distance ?? 0) > (transfer ? Self.farTransfer : Self.farWalk) }
            return (leg.distance ?? 0) > (option.walkingOnly ? 6_500 : transfer ? (train ? 1_200 : 600) : train ? 2_800 : 1_800)
        }
        if hasLongWalk { result.walkIssue = result.cycles ? "接駁步行過長" : "步行接駁過長" }
        if !result.verified { result.walkIssue = result.cycles ? "YouBike 路線待確認" : "步行接駁待確認" }
        if hasLongWalk || !result.verified {
#if DEBUG
            testRejections.append(option.id + " " + result.walks.map { ($0.internalTransfer ? "in" : $0.verified ? String(Int($0.distance ?? -1)) + "m" : $0.temporaryStreetFailure ? "busy" : "none") }.joined(separator: ","))
#endif
            JourneyDiagnostics.shared.record("choice_rejected long_walk=\(hasLongWalk) verified=\(result.verified) legs=\(result.walks.count)")
        }
        return result
    }
    /// How far one still walks for the only bus there is: about forty minutes, and a quarter of an hour between two.
    private static let farWalk = 3_200.0, farTransfer = 1_200.0
    /// Each walk was found too long, and nothing but a taxi is left: a long way to the only bus is still a way, and it says how long.
    private func offerFarWalks() {
        guard !verifiedPool.contains(where: { $0.trip != nil && !$0.hailed }) else { return }
        let reachable = farWalks.values.compactMap { option -> (JourneyOption, Double)? in
            let inner = option.walks.dropFirst().dropLast()
            guard option.walks.allSatisfy({ ($0.distance ?? 0) <= Self.farWalk }), inner.allSatisfy({ ($0.distance ?? 0) <= Self.farTransfer }) else { return nil }
            var kept = option; kept.walkIssue = nil; kept.walksFar = true
            return duration(kept, at: Date()).map { (kept, $0.totalSeconds) }
        }.sorted { ($0.1, $0.0.id) < ($1.1, $1.0.id) }
        guard !reachable.isEmpty else { return }
        verifiedPool.append(contentsOf: reachable.prefix(3).map(\.0)); message = nil
        JourneyDiagnostics.shared.record("far_walks offered=\(min(3, reachable.count))")
    }
    func checkedWalk(_ leg: WalkingLeg) async throws -> WalkingLeg {
        func finish(_ path: WalkingLeg, requested: WalkingLeg) -> WalkingLeg {
            var result = path
            result.stationSeconds = requested.stationSeconds; result.stationAccess = requested.stationAccess
            result.minimumDuration = requested.minimumDuration; result.entranceAlternatives = requested.entranceAlternatives
            result.throughStation = requested.throughStation; result.hailSeconds = requested.hailSeconds
            let straight = requested.from.distance(to: requested.to)
            if requested.throughStation, let walked = path.distance, walked > max(600, straight * 3) {
                result.coordinates = [requested.from, requested.to]; result.road = nil; result.instructions = []; result.turns = []
                result.distance = straight * 1.3; result.duration = straight * 1.3 / 1.1
            }
            result.streetDuration = result.duration
            if let seconds = result.duration { result.duration = max(requested.minimumDuration, seconds + requested.stationSeconds + requested.hailSeconds) }
            return result
        }
        if leg.drives {
            var road = finish(try await walk(leg, transport: .automobile), requested: leg)
            // Whoever drives reads the road in their own map app; without one the usual pace still tells the time.
            if !road.verified, !road.temporaryStreetFailure {
                road = leg; road.distance = leg.from.distance(to: leg.to) * 1.35
                // That pace has the wait for the taxi in it already.
                road.streetDuration = max(60, TrainTripPlanner.driveSeconds(leg.from.distance(to: leg.to)) - TaxiRide.hailSeconds)
                road.duration = road.streetDuration! + leg.stationSeconds + leg.hailSeconds
            }
            road.drives = true; return road
        }
        let initial = finish(try await walk(leg), requested: leg)
        guard !initial.verified, !initial.temporaryStreetFailure else { return initial }
        for entry in leg.entranceAlternatives {
            try Task.checkCancellation()
            var candidate = leg; candidate.from = entry.from; candidate.to = entry.to
            candidate.stationAccess = entry.access; candidate.entranceAlternatives = []
            let result = finish(try await walk(candidate), requested: candidate)
            if result.verified || result.temporaryStreetFailure { return result }
        }
        return offPath(leg).map { finish($0, requested: leg) } ?? initial
    }
    /// The map knows no way at all over the last stretch to the rider's own place, and it is short enough to see across.
    private func offPath(_ leg: WalkingLeg) -> WalkingLeg? {
        let straight = leg.from.distance(to: leg.to), starts = leg.from == origin?.coordinate, ends = leg.to == destination?.coordinate
        guard starts || ends, straight <= AnchoredPedestrianPath.maximumOffPath else { return nil }
        var result = leg; result.entranceAlternatives = []
        if ends { result.offPathEnd = straight } else { result.offPathStart = straight }
        result.distance = straight; result.duration = straight / BikeRouting.walkingSpeed
        result.coordinates = [leg.from, leg.to]; result.road = RouteLine(coordinates: result.coordinates)
        return result
    }
    func refineLeadingEntrances(token: UUID) async {
        var remaining = 2
        for original in recommendations(at: Date()).prefix(2) {
            var candidate = original
            for index in original.walks.indices where original.walks[index].bike == nil {
                let leg = candidate.walks[index]
                for entry in leg.entranceAlternatives {
                    guard remaining > 0, !Task.isCancelled, token == generation, !started, !selectionConfirmed else { return }
                    remaining -= 1
                    var alternate = leg; alternate.from = entry.from; alternate.to = entry.to
                    alternate.stationAccess = entry.access; alternate.entranceAlternatives = []
                    guard let checked = try? await checkedWalk(alternate), !checked.temporaryStreetFailure else { return }
                    if checked.verified, (checked.duration ?? .infinity) + 15 < (candidate.walks[index].duration ?? .infinity) {
                        candidate.walks[index] = checked
                    }
                }
            }
            guard token == generation, !Task.isCancelled, !started, !selectionConfirmed else { return }
            if candidate.walks.map(\.to) != original.walks.map(\.to) || candidate.walks.map(\.from) != original.walks.map(\.from) {
                verifiedPool.removeAll { $0.id == candidate.id }; verifiedPool.append(candidate)
                publishRecommendations(); if selectedID == candidate.id { mapRevision += 1 }
            }
        }
    }
    /// Verifies a cycling leg: the walk to the station, the streets the bike will take, and the
    /// walk on from where it is returned. Never substitute pedestrian directions for cycling.
    func cycle(_ leg: WalkingLeg, compareStations: Bool = true) async throws -> WalkingLeg {
#if DEBUG
        if let testCycle { return try await testCycle(leg) }
#endif
        guard let original = leg.bike else { return leg }
        var pairs = [original.connection]
        if compareStations {
            pairs += BikeRouting.connections(from: leg.from, to: leg.to, network: bikeNetwork,
                availability: bikeAvailability, preferences: preferences, limit: 3)
        }
        var seen = Set<String>(), best: WalkingLeg?, bestCost = Double.infinity
        var interrupted = false
        for pair in pairs where seen.insert(BikeRouting.pairID(pair)).inserted {
            try Task.checkCancellation()
            // A direct test of the provider can omit live supply. Offered journeys cannot.
            if !bikeNetwork.stations.isEmpty &&
                (!BikeRouting.confirmed(pair.pickup, availability: bikeAvailability, renting: true) ||
                 !BikeRouting.confirmed(pair.dropoff, availability: bikeAvailability, renting: false)) { continue }
            guard let result = try? await verifyPair(leg, connection: pair) else { continue }
            if result.temporaryStreetFailure { interrupted = true; break }
            guard result.verified, let bike = result.bike else { continue }
            let risk = bikeNetwork.stations.isEmpty ? 0 : BikeRouting.supplyPenalty(bike.connection,
                availability: bikeAvailability, pickupAfter: leg.plannedStartAfter)
            let cost = (result.duration ?? .infinity) + bike.walkingSeconds * max(0, preferences.walkingWeight - 1 + 0.35) + risk
            if cost < bestCost { best = result; bestCost = cost }
        }
        if let best { return best }
        var unresolved = leg; unresolved.duration = nil; unresolved.temporaryStreetFailure = interrupted; return unresolved
    }
    func verifyPair(_ leg: WalkingLeg, connection: BikeConnection) async throws -> WalkingLeg {
        var bike = BikeLeg(connection), result = leg
        let access = try await walk(WalkingLeg(from: leg.from, to: bike.pickup.coordinate))
        guard access.verified else { result.duration = nil; result.temporaryStreetFailure = access.temporaryStreetFailure; return result }
        let street = try await walk(WalkingLeg(from: bike.pickup.coordinate, to: bike.dropoff.coordinate), transport: .cycling)
        guard street.verified else { result.duration = nil; result.temporaryStreetFailure = street.temporaryStreetFailure; return result }
        let egress = try await walk(WalkingLeg(from: bike.dropoff.coordinate, to: leg.to))
        guard egress.verified else { result.duration = nil; result.temporaryStreetFailure = egress.temporaryStreetFailure; return result }
        guard let accessSeconds = access.duration, let egressSeconds = egress.duration,
              let rideMeters = street.distance, let rideSeconds = street.duration, rideMeters > 0, rideSeconds > 0 else {
            result.duration = nil; return result
        }
        bike.toPickup = access.coordinates; bike.toPickupMeters = access.distance ?? leg.from.distance(to: bike.pickup.coordinate)
        bike.toPickupSeconds = accessSeconds; bike.ride = street.coordinates
        bike.rideMeters = rideMeters; bike.rideSeconds = rideSeconds
        bike.fromDropoff = egress.coordinates; bike.fromDropoffMeters = egress.distance ?? bike.dropoff.coordinate.distance(to: leg.to)
        bike.fromDropoffSeconds = egressSeconds
        result.bike = bike; result.coordinates = bike.coordinates
        result.road = RouteLine(coordinates: result.coordinates); result.distance = bike.totalMeters
        result.streetDuration = bike.totalSeconds; result.duration = bike.totalSeconds + leg.stationSeconds
        result.instructions = access.instructions + street.instructions + egress.instructions
        return result
    }
    /// Comparison remains integrated in one menu. These distinct contenders only
    /// decide which real streets to check first, before optional platform variants.
    private func primaryContenders(_ choices: [JourneyOption]) -> [JourneyOption] {
        let rail = choices.filter { $0.rides.contains { $0.route.mode != .bus } }
        var ids = Set<String>(), result: [JourneyOption] = []
        for choice in [choices.first, rail.first(where: { !$0.cycles }), rail.first(where: \.cycles),
                       choices.first(where: { !$0.rides.isEmpty && $0.rides.allSatisfy { $0.route.mode == .bus } })] {
            if let choice, ids.insert(choice.id).inserted { result.append(choice) }
            if result.count == 3 { break }
        }
        return result
    }
    private func streetKey(_ leg: WalkingLeg, transport: MKDirectionsTransportType) -> String {
        "\(transport.rawValue):\(leg.from.latitude):\(leg.from.longitude):\(leg.to.latitude):\(leg.to.longitude):\(AppLanguage.current.rawValue)"
    }
    /// The leading choices first, then the best routes without a bicycle, then whatever else there is room for.
    func checkCandidates(_ pending: [JourneyOption], limit: Int, token: UUID) async {
        // A quickly checked provisional bus must not spend the comparison
        // reserve before a much better rail or rail+cycling trip is checked.
        let contenders = primaryContenders(pending), ids = Set(contenders.map(\.id))
        contenders.forEach { reserveStreets($0) }
        await verifyConnections(contenders.filter { !$0.cycles }, cycling: contenders.filter(\.cycles),
            limit: limit, discoverBikes: false, token: token)
        guard token == generation, !Task.isCancelled, !hadTemporaryStreetFailure else { return }
        let remaining = pending.filter { !ids.contains($0.id) }
        reserveOrdinary(remaining)
        await verifyConnections(remaining.filter { !$0.cycles }, cycling: remaining.filter(\.cycles), limit: limit, token: token)
    }
    /// Whoever does not ride a bicycle needs a way there too, and it may well be as quick.
    func reserveOrdinary(_ choices: [JourneyOption]) {
        choices.filter { !$0.cycles && !$0.hailed && $0.trip != nil }.prefix(3).forEach { reserveStreets($0, leading: false) }
    }
    private func reserveStreets(_ choice: JourneyOption, leading: Bool = true) {
        guard !evaluatingRemainingJourney else { return }
        func reserve(_ from: Coordinate, _ to: Coordinate, _ mode: MKDirectionsTransportType = .walking) {
            let key = streetKey(WalkingLeg(from:from,to:to),transport:mode)
            if leading { primaryStreetKeys.insert(key) } else { ordinaryStreetKeys.insert(key) }
        }
        for leg in choice.walks where !leg.internalTransfer {
            if let bike = leg.bike {
                reserve(leg.from,bike.pickup.coordinate)
                reserve(bike.pickup.coordinate,bike.dropoff.coordinate,.cycling)
                reserve(bike.dropoff.coordinate,leg.to)
            } else {
                reserve(leg.from,leg.to,leg.drives ? .automobile : .walking)
                for entrance in leg.entranceAlternatives { reserve(entrance.from,entrance.to) }
            }
        }
    }
    func walk(_ leg: WalkingLeg, guidance: Bool = false, transport: MKDirectionsTransportType = .walking) async throws -> WalkingLeg {
        let cacheKey = streetKey(leg, transport: transport)
        if guidance { return try await calculateStreet(leg, guidance: true, transport: transport) }
        if let cached = walkingCache[cacheKey], Date().timeIntervalSince(cached.date) < 900 { return cached.leg }
        if !changingBikeStation, let unavailable = unavailableStreets[cacheKey], Date().timeIntervalSince(unavailable.date) < 15 { return unavailable.leg }
        // A deliberate dock change has its own navigation reserve; it must not
        // inherit a background comparison that was deferred or briefly unavailable.
        if !changingBikeStation, let request = walkingRequests[cacheKey] { return try await request.task.value }
        let id = UUID()
        let task = Task { try await self.calculateStreet(leg, guidance: false, transport: transport) }
        walkingRequests[cacheKey] = (id, task)
        defer { if walkingRequests[cacheKey]?.id == id { walkingRequests[cacheKey] = nil } }
        let result = try await task.value
        try Task.checkCancellation()
        if result.verified {
            if walkingCache.count >= 512, let oldest = walkingCache.min(by: { $0.value.date < $1.value.date }) { walkingCache[oldest.key] = nil }
            walkingCache[cacheKey] = (result, Date())
        } else if !result.temporaryStreetFailure { unavailableStreets[cacheKey] = (result, Date()) }
        return result
    }
    private func calculateStreet(_ leg: WalkingLeg, guidance: Bool, transport: MKDirectionsTransportType) async throws -> WalkingLeg {
        let token = generation, key = streetKey(leg, transport: transport)
        let ready = options.contains { canUse($0) }
        let priority: DirectionsRequestGate.Priority = guidance || changingBikeStation ? .navigation :
            evaluatingRemainingJourney ? .alternatives : primaryStreetKeys.contains(key) || !ready ? .firstChoice :
            ordinaryStreetKeys.contains(key) ? .ordinary : .alternatives
#if DEBUG
        if let testStreet {
            do {
                guard let testGate else { return try await testStreet(leg,transport) }
                return try await testGate.execute(priority) { try await testStreet(leg,transport) }
            } catch { return try streetFailure(leg,error:error,token:token) }
        }
#endif
        var result = leg
        if leg.from.distance(to: leg.to) < 1 {
            result.distance = 0; result.duration = 0; result.coordinates = [leg.from, leg.to]; result.road = RouteLine(coordinates: result.coordinates); return result
        }
        // Only the rider's own two ends may lie off the mapped paths; a stop or a dock stands on one.
        let openStart = guidance || leg.from == origin?.coordinate, openEnd = leg.to == destination?.coordinate
        let request = MKDirections.Request()
        request.source = TravelPlace(name: "起點", address: "", coordinate: leg.from).mapItem
        request.destination = TravelPlace(name: "終點", address: "", coordinate: leg.to).mapItem
        request.transportType = transport
        request.requestsAlternateRoutes = true
        let operation = MKDirections(request: request); directions.append(operation)
        if guidance { walkingRequest = operation }
        defer { directions.removeAll { $0 === operation }; if walkingRequest === operation { walkingRequest = nil } }
        do {
            let response = try await DirectionsRequestGate.shared.calculate(operation, priority: priority)
            try Task.checkCancellation()
            for route in response.routes where route.polyline.pointCount > 0 {
                let first = route.polyline.points()[0].coordinate
                let last = route.polyline.points()[route.polyline.pointCount-1].coordinate
                let startGap = leg.from.distance(to:.init(latitude:first.latitude,longitude:first.longitude))
                let endGap = leg.to.distance(to:.init(latitude:last.latitude,longitude:last.longitude))
                let accepted = (transport == .cycling || route.transportType == transport) &&
                    PedestrianPath.leg(route,from:leg.from,to:leg.to,transport:transport,openStart:openStart,openEnd:openEnd) != nil
                JourneyDiagnostics.shared.record("street_response requested=\(transport.rawValue) returned=\(route.transportType.rawValue) points=\(route.polyline.pointCount) start_gap_m=\(startGap.isFinite ? Int(startGap.rounded()) : -1) end_gap_m=\(endGap.isFinite ? Int(endGap.rounded()) : -1) accepted=\(accepted)")
            }
            if response.routes.isEmpty { JourneyDiagnostics.shared.record("street_no_routes mode=\(transport.rawValue)") }
#if DEBUG
            if auditStreetDiagnostics {
                for route in response.routes where route.polyline.pointCount > 0 {
                    let first = route.polyline.points()[0].coordinate
                    let last = route.polyline.points()[max(0, route.polyline.pointCount - 1)].coordinate
                    let startGap = leg.from.distance(to: Coordinate(latitude: first.latitude, longitude: first.longitude))
                    let endGap = leg.to.distance(to: Coordinate(latitude: last.latitude, longitude: last.longitude))
                    print("STREET_RESPONSE mode=\(transport.rawValue) kind=\(route.transportType.rawValue) meters=\(route.distance) seconds=\(route.expectedTravelTime) startGap=\(startGap) endGap=\(endGap) anchored=\(PedestrianPath.leg(route, from: leg.from, to: leg.to, transport:transport) != nil)")
                }
            }
#endif
            // MapKit currently labels cycling responses/steps as automobile even when their
            // geometry, notices and ETA are bicycle-specific (verified against driving and
            // walking queries on the same station pair). The single-mode request is the source
            // of truth; never change a cycling request into a walking or driving fallback.
            if let path = response.routes.filter({ route in transport == .cycling || route.transportType == transport })
                .compactMap({ PedestrianPath.leg($0, from: leg.from, to: leg.to, transport:transport, openStart: openStart, openEnd: openEnd) })
                .min(by: { ($0.duration ?? .infinity) < ($1.duration ?? .infinity) }) { result = path }
        } catch {
#if DEBUG
            if auditStreetDiagnostics { print("STREET_ERROR mode=\(transport.rawValue) error=\(error)") }
#endif
            return try streetFailure(leg,error:error,token:token)
        }
        return result
    }
    private func streetFailure(_ leg: WalkingLeg, error: Error, token: UUID) throws -> WalkingLeg {
        try Task.checkCancellation()
        if error is CancellationError || error is DirectionsRequestGate.Deferred { throw error }
        let value = error as NSError
        let temporary = DirectionsRequestGate.isTemporary(error)
        JourneyDiagnostics.shared.record("street_error domain=\(value.domain) code=\(value.code) temporary=\(temporary)")
        if token == generation, temporary { hadTemporaryStreetFailure = true }
        var unresolved = leg; unresolved.temporaryStreetFailure = temporary
        // A failed request supplies no verified path or travel time.
        unresolved.duration = nil; unresolved.distance = nil; unresolved.coordinates = []; unresolved.road = nil
        return unresolved
    }
}

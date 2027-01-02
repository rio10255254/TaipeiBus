import SwiftUI
import MapKit
import TransitCore

// YouBike in a trip: stations that can be counted on, and another one when they cannot.
extension JourneyPlannerModel {
    /// A rider who asked to cycle gets a whole-trip YouBike route up to 20 km; otherwise rides stay
    /// within the usual limit (5 km), beyond which public transport is normally the better offer.
    /// Why no whole-trip YouBike route can be offered for a rider who asked to cycle, or nil when
    /// one is listed or may still appear (its streets are still being checked).
    func wholeTripBikeIssue(at date: Date = Date()) -> String? {
        guard preferredMode == .cycling, let origin, let destination, !options.contains(where: \.bikeOnly) else { return nil }
        guard let availability = bikeAvailability else { return AppText.text("YouBike 即時車位尚未載入。") }
        let limits = wholeTripBikePreferences
        let distance = origin.coordinate.distance(to: destination.coordinate)
        if distance > limits.bikeMaximumRideMeters {
            return AppText.text("距離超過 %@ 公里，不適合全程騎 YouBike。", "\(Int(limits.bikeMaximumRideMeters / 1000))")
        }
        if distance < limits.bikeMinimumRideMeters { return AppText.text("距離很近，走路就能到。") }
        func usable(_ point: Coordinate, renting: Bool) -> Bool {
            bikeNetwork.stations(near: point, radius: limits.bikeAccessMeters, limit: 40).contains { station in
                guard let dock = availability.dock(station.id, at: date), dock.active else { return false }
                return Double(renting ? dock.rentable : dock.returnable) >= (renting ? limits.bikeMinimumBikes : limits.bikeMinimumDocks)
            }
        }
        let meters = "\(Int(limits.bikeAccessMeters))"
        if !usable(origin.coordinate, renting: true) { return AppText.text("出發地 %@ 公尺內沒有可借的 YouBike。", meters) }
        if !usable(destination.coordinate, renting: false) { return AppText.text("目的地 %@ 公尺內沒有可還車的 YouBike 站。", meters) }
        return nil
    }
    private var wholeTripBikePreferences: LiveSettings.Planning {
        guard preferredMode == .cycling else { return preferences }
        var value = preferences
        value.bikeMaximumRideMeters = max(value.bikeMaximumRideMeters, 20_000)
        return value
    }
    /// Every station an offered trip would rent a bike from.
    var plannedPickupStations: [BikeStation] {
        var seen = Set<String>()
        return options.flatMap { $0.walks.compactMap { $0.bike?.pickup } }.filter { seen.insert($0.id).inserted }
    }
    /// True while the chosen trip rides a YouBike, or while one is still among the choices,
    /// so counts stay fresh exactly as long as they are needed.
    var cyclingInPlan: Bool { selected.map(\.cycles) ?? options.contains(where: \.cycles) }
    /// The ridden part of each leg on the map, drawn apart from the walked parts.
    var bikeCoordinates: [[Coordinate]] {
        guard let option = selected else { return [] }
        let legs: [WalkingLeg]
        if started, case .walk(let index) = currentStep, option.walks.indices.contains(index) { legs = [option.walks[index]] }
        else if started { legs = [] }
        else { legs = option.walks }
        return legs.compactMap { $0.bike }.map(\.ride).filter { $0.count >= 2 }
    }
    func entrance(_ stop: BusStop, toward point: Coordinate, metadata: TransitMetadata) -> Coordinate {
        metadata.nearestExit(stationID: stop.stationID, to: point)?.coordinate ?? stop.coordinate
    }
    func updateBikes(network: BikeNetwork, availability: BikeAvailability?) {
        bikeNetwork = network; bikeAvailability = availability
        if !started, !verifiedPool.isEmpty { publishRecommendations() }
        discoverBikeConnections()
    }
    func bikeChoiceKey(_ option: JourneyOption) -> String {
        option.id + "|" + option.walks.enumerated().compactMap { index, leg in
            leg.bike.map { "\(index):\($0.pickup.id):\($0.dropoff.id)" }
        }.joined(separator: "|")
    }
    /// Offer the first checked connection promptly, then verify several station pairs for
    /// the leading choices. Every alternative is ranked as a whole journey, including
    /// which departure its changed access/transfer can actually catch.
    func refineLeadingStations(token: UUID) async {
        guard !holdsBikeStations else { return }
        let leading = recommendations(at: Date()).filter(\.cycles).prefix(2)
        for original in leading {
            guard !Task.isCancelled, token == generation, !started else { return }
            let key = bikeChoiceKey(original)
            if let date = stationRefinements[key], Date().timeIntervalSince(date) < 180 { continue }
            stationRefinements[key] = Date()
            var variants = [original]
            for index in original.walks.indices where original.walks[index].bike != nil {
                let leg = original.walks[index]
                let pairs = original.trip == nil
                    ? BikeRouting.connections(from:leg.from,to:leg.to,network:bikeNetwork,availability:bikeAvailability,preferences:preferences,limit:3)
                    : BikeRouting.feederConnections(from:leg.from,to:leg.to,network:bikeNetwork,availability:bikeAvailability,preferences:preferences,limit:3)
                var checked: [WalkingLeg] = [leg]
                for pair in pairs where BikeRouting.pairID(pair) != leg.bike.map({ BikeRouting.pairID($0.connection) }) {
                    guard !Task.isCancelled, token == generation, !started else { return }
                    if let result = try? await verifyPair(leg, connection: pair), result.verified { checked.append(result) }
                }
                var expanded: [JourneyOption] = []
                for variant in variants { for checkedLeg in checked {
                    var walks = variant.walks; walks[index] = checkedLeg
                    let connections = Dictionary(uniqueKeysWithValues: walks.enumerated().compactMap { index, leg in
                        leg.bike.map { (index, $0.connection) }
                    })
                    let trip = variant.trip?.withBikeConnections(connections)
                    let id = trip?.id ?? "youbike:" + connections.keys.sorted().map { BikeRouting.pairID(connections[$0]!) }.joined(separator: "|")
                    expanded.append(JourneyOption(id: id, trip: trip, walks: walks))
                } }
                let unique = Dictionary(expanded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                guard !Task.isCancelled, token == generation, !started else { return }
                for option in unique.values where supplyRisk(option, at: Date()).isFinite {
                    verifiedPool.removeAll { $0.id == option.id }; verifiedPool.append(option)
                }
                publishRecommendations()
                let offered = Set(recommendations(at: Date()).map(\.id))
                variants = Array(unique.values.filter { offered.contains($0.id) }.prefix(3))
                if variants.isEmpty { variants = [original] }
            }
        }
    }
    /// Pull freshly possible bike choices between verification batches. A feed arriving
    /// mid-search must not wait for every ordinary boarding platform to finish first.
    private func takeBikeConnections(limit: Int) -> [JourneyOption] {
        guard preferences.bikeRouting else { return [] }
        // A rider who asked to cycle always gets the whole-trip ride checked, even after transit
        // feeder rides have used the comparison budget; it used to never be tried on long trips.
        var priority: [JourneyOption] = []
        if preferredMode == .cycling, let whole = wholeTripBikeChoice(),
           attemptedBikeConnections.insert(bikeChoiceKey(whole)).inserted { priority = [whole] }
        guard attemptedBikeConnections.count < limit else { return priority }
        var choices = integratedSearchHasSupply ? [] : bikeConnections(for: Array(connectionBases.values), at: Date())
        if let whole = wholeTripBikeChoice(), !attemptedBikeConnections.contains(bikeChoiceKey(whole)) { choices.append(whole) }
        let reserved = Array(choices.prefix(limit - attemptedBikeConnections.count))
        attemptedBikeConnections.formUnion(reserved.map(bikeChoiceKey))
        return priority + reserved
    }
    /// Riding YouBike all the way, when stations with bikes and docks are near both ends.
    func wholeTripBikeChoice() -> JourneyOption? {
        guard preferences.bikeRouting, let origin, let destination,
              let whole = BikeRouting.connection(from: origin.coordinate, to: destination.coordinate,
                  network: bikeNetwork, availability: bikeAvailability, preferences: wholeTripBikePreferences) else { return nil }
        var leg = WalkingLeg(from: origin.coordinate, to: destination.coordinate); leg.bike = BikeLeg(whole)
        return JourneyOption(id: "youbike", trip: nil, walks: [leg])
    }
    /// One ordinary route and one cycling alternative share each batch. Later walking
    /// platforms cannot monopolize the queue; at most two routes are verified at once.
    func verifyConnections(_ ordinary: [JourneyOption], cycling initial: [JourneyOption] = [], limit: Int = 12,
                                   discoverBikes: Bool = true, token: UUID) async {
        var walking = ordinary, cycling = initial
        while !Task.isCancelled, token == generation {
            if discoverBikes { cycling.append(contentsOf: takeBikeConnections(limit: limit)) }
            var batch: [JourneyOption] = []
            let batchLimit = verifiedPool.isEmpty ? 1 : 2
            if !walking.isEmpty { batch.append(walking.removeFirst()) }
            if batch.count < batchLimit, !cycling.isEmpty { batch.append(cycling.removeFirst()) }
            while batch.count < batchLimit, !walking.isEmpty { batch.append(walking.removeFirst()) }
            while batch.count < batchLimit, !cycling.isEmpty { batch.append(cycling.removeFirst()) }
            guard !batch.isEmpty else { return }
            var serviceInterrupted = false
            await withTaskGroup(of: JourneyOption?.self) { group in
                for choice in batch { group.addTask { [weak self] in try? await self?.enrich(choice) } }
                for await result in group {
                    guard token == self.generation, !Task.isCancelled, let result else { continue }
                    if result.walks.contains(where: \.temporaryStreetFailure) { serviceInterrupted = true }
                    if result.trip?.variant.isEmpty == true { self.connectionBases[result.id] = result }
                    if result.verified, result.walkIssue == nil {
                        if !self.recordedFirstChoice {
                            self.recordedFirstChoice = true; self.mark("first_choice_ms")
                            JourneyDiagnostics.shared.record("first_choice_ms=\(Int((ProcessInfo.processInfo.systemUptime-self.planBegan)*1000))")
                        }
                        self.verifiedPool.removeAll { $0.id == result.id }
                        self.verifiedPool.append(result); self.message = nil
                        // Publish as soon as either half is ready, not after the slower half.
                        self.publishRecommendations()
                    } else if result.verified, !result.cycles, result.trip != nil { self.farWalks[result.id] = result }
                }
            }
            // An outage is shared by the provider, not unique to a platform.
            // Stop the batch and let the bounded recovery pass handle it instead
            // of immediately sending the same failing access leg for every option.
            if serviceInterrupted { return }
        }
    }
    /// Compare single and combined access, transfer and egress connections. An indoor
    /// platform change is never turned into a street bike ride. Verification remains bounded.
    func bikeConnections(for choices: [JourneyOption], at suppliedDate: Date) -> [JourneyOption] {
        let date = clock(suppliedDate)
        var candidates: [(choice: JourneyOption, score: Double, gain: Double)] = []
        var seen = Set<String>()
        for base in choices where !base.cycles && !base.hailed {
            guard let trip = base.trip else { continue }
            let originalDurations = trip.planningWalkSeconds.enumerated().map { i, seconds in base.walks.indices.contains(i) ? base.walks[i].duration ?? seconds : seconds }
            let original = TripRanking.assessment(trip, estimates: latestSnapshot.estimates, at: date,
                preferences: preferences, walkingDurations: originalDurations.map { Optional($0) })
            var links: [(index: Int, connection: BikeConnection, gain: Double)] = []
            for index in base.walks.indices where !base.walks[index].internalTransfer {
                let leg = base.walks[index]
                guard let connection = BikeRouting.feederConnections(from: leg.from, to: leg.to, network: bikeNetwork,
                    availability: bikeAvailability, preferences: preferences, at: date, limit:1).first else { continue }
                let walk = leg.duration.map { max(0, $0 - leg.stationSeconds) } ?? BikeRouting.walkingSeconds(leg.from.distance(to: leg.to))
                let gain = walk - connection.totalSeconds
                guard gain > 0 else { continue }
                links.append((index, connection, gain))
            }
            guard !links.isEmpty else { continue }
            // At most five street connections for four transit rides, so the subsets are
            // cheap to enumerate; road queries are reserved for the best distinct choices.
            for mask in 1..<(1 << min(links.count, 5)) {
                let chosen = links.indices.filter { mask & (1 << $0) != 0 }
                let indices = chosen.map { links[$0].index }
                let name: String
                if indices == [0] { name = "youbike-access" }
                else if indices == [base.walks.count - 1] { name = "youbike-finish" }
                else { name = "youbike-legs-" + indices.map(String.init).joined(separator: "-") }
                let variant = trip.asVariant(name)
                guard seen.insert(variant.id).inserted else { continue }
                var walks = base.walks
                var predicted = originalDurations
                var cycling = 0.0, gain = 0.0
                for slot in chosen {
                    let item = links[slot], leg = base.walks[item.index]
                    var replacement = WalkingLeg(from: leg.from, to: leg.to,
                        stationSeconds: leg.stationSeconds, stationAccess: leg.stationAccess)
                    replacement.bike = BikeLeg(item.connection); walks[item.index] = replacement
                    predicted[item.index] = item.connection.totalSeconds + leg.stationSeconds
                    cycling += item.connection.rideSeconds + item.connection.handlingSeconds; gain += item.gain
                }
                let assessment = TripRanking.assessment(variant, estimates: latestSnapshot.estimates, at: date,
                    preferences: preferences, walkingDurations: predicted.map { Optional($0) }, cyclingSeconds: cycling,
                    rentalCount: chosen.count)
                // A short local saving can catch a departure that walking would miss.
                guard !assessment.unavailable,
                      gain >= preferences.bikeWalkGainSeconds || assessment.elapsedSeconds <= original.elapsedSeconds - preferences.bikeWalkGainSeconds else { continue }
                let choice = JourneyOption(id: variant.id, trip: variant, walks: walks)
                guard !attemptedBikeConnections.contains(bikeChoiceKey(choice)) else { continue }
                candidates.append((choice, assessment.score, gain))
            }
        }
        candidates.sort {
            if $0.score != $1.score { return $0.score < $1.score }
            return $0.gain == $1.gain ? $0.choice.id < $1.choice.id : $0.gain > $1.gain
        }
        // Preserve two alternatives per transit chain until their actual streets are checked.
        var families: [String: Int] = [:], result: [JourneyOption] = []
        for item in candidates {
            let family = item.choice.trip!.familyID
            guard families[family, default: 0] < 2 else { continue }
            families[family, default: 0] += 1; result.append(item.choice)
            if result.count == 8 { break }
        }
        return result
    }
    /// Search independently reachable rail corridors at each end, instead of assuming
    /// that the closest dock towards the destination opens the best transit route.
    func bikeGatewayProbes(at suppliedDate: Date) -> [(Coordinate, Coordinate)] {
        let date = clock(suppliedDate)
        guard !searchedBikeGateways, preferences.bikeRouting, bikeAvailability != nil,
              let origin, let destination, let metadata = lastMetadata,
              origin.coordinate.distance(to: destination.coordinate) >= 2_000 else { return [] }
        func gateways(_ point: Coordinate, other: Coordinate, access: Bool) -> [Coordinate] {
            var candidates: [(coordinate: Coordinate, corridor: String, score: Double)] = []
            for station in metadata.metro.stations {
                let entrance = metadata.metro.nearestExit(stationID: station.id, to: point)?.coordinate ?? station.coordinate
                let distance = point.distance(to: entrance)
                guard distance > preferences.expandedWalkMeters, distance <= min(TransitBikePolicy.maximumFeederMeters, preferences.bikeMaximumRideMeters) else { continue }
                let from = access ? point : entrance, to = access ? entrance : point
                guard let connection = BikeRouting.feederConnections(from: from, to: to, network: bikeNetwork,
                    availability: bikeAvailability, preferences: preferences, at: date,limit:1).first else { continue }
                let corridor = metadata.metro.line(of: station)?.id ?? station.id
                candidates.append((entrance, corridor, connection.totalSeconds + entrance.distance(to: other) / 8))
            }
            candidates.sort { $0.score == $1.score ? $0.corridor < $1.corridor : $0.score < $1.score }
            var lines = Set<String>(), result: [Coordinate] = []
            for candidate in candidates where lines.insert(candidate.corridor).inserted {
                result.append(candidate.coordinate); if result.count == 2 { break }
            }
            // Preserve the bus-only gateway when no rail corridor is reachable by bike.
            if result.isEmpty, access,
               let station = BikeRouting.gateway(from: point, to: other, network: bikeNetwork,
                   availability: bikeAvailability, preferences: TransitBikePolicy.feederPreferences(preferences), at: date),
               !BikeRouting.feederConnections(from: point, to: station.coordinate, network: bikeNetwork,
                   availability: bikeAvailability, preferences: preferences, at: date,limit:1).isEmpty {
                result.append(station.coordinate)
            }
            return result
        }
        let starts = gateways(origin.coordinate, other: destination.coordinate, access: true)
        let ends = gateways(destination.coordinate, other: origin.coordinate, access: false)
        var probes = starts.map { ($0, destination.coordinate) } + ends.map { (origin.coordinate, $0) }
        for start in starts { for end in ends { probes.append((start, end)) } }
        var seen = Set<String>()
        return probes.filter { from, to in seen.insert("\(from.latitude):\(from.longitude):\(to.latitude):\(to.longitude)").inserted }
    }
    /// Late counts and new bike-reachable corridors are verified without clearing the
    /// inspected route. An explicitly started journey cancels all remaining work.
    func discoverBikeConnections() {
        guard !holdsBikeStations, !started, !planning, !checkingWalks, bikeRefinementTask == nil else { return }
        let shouldSearch = bikeAvailability != nil && lastMetadata != nil && origin != nil && destination != nil &&
            RegionCatalog.shared.sharedRegion(origin!.coordinate, destination!.coordinate) != nil &&
            (!integratedSearchHasSupply || (bikeAvailability?.receivedAt ?? .distantPast) > lastIntegratedSupplyAt ||
                Date().timeIntervalSince(lastIntegratedBikeSearch) >= 60)
        let candidates = takeBikeConnections(limit: 12)
        guard !candidates.isEmpty || shouldSearch else { return }
        checkingWalks = true; message = nil
        let token = generation
        bikeRefinementTask = Task { [weak self] in
            guard let self else { return }
            await self.verifyConnections([], cycling: candidates, token: token)
            if shouldSearch, let metadata = self.lastMetadata, let origin = self.origin, let destination = self.destination {
                self.lastIntegratedBikeSearch = Date()
                let supply = self.bikeAvailability
                self.lastIntegratedSupplyAt = supply?.receivedAt ?? .distantPast
                let routes = await self.network.options(metadata: metadata, from: origin.coordinate, to: destination.coordinate,
                    preferences: self.preferences, estimates: self.latestSnapshot.estimates, at: self.clock(Date()),
                    bikeNetwork: self.bikeNetwork, bikeAvailability: supply)
                guard !Task.isCancelled, token == self.generation else { return }
                self.integratedSearchHasSupply = true
                let budget = JourneySearchBudget(distance: origin.coordinate.distance(to: destination.coordinate), cycling: true)
                let known = Set(self.verifiedPool.map(\.id))
                let pending = routes.filter { !known.contains($0.id) }.prefix(budget.verification).map {
                    self.option($0, metadata: metadata, origin: origin, destination: destination)
                }
                for choice in pending where self.connectionBases[choice.id] == nil { self.connectionBases[choice.id] = choice }
                let cycling = pending.filter(\.cycles)
                self.attemptedBikeConnections.formUnion(cycling.map(self.bikeChoiceKey))
                self.reserveOrdinary(pending)
                await self.verifyConnections(pending.filter { !$0.cycles }, cycling: cycling,
                    limit: budget.verification, token: token)
            } else {
                await self.verifyConnections([], limit: 24, token: token)
            }
            guard !Task.isCancelled, token == self.generation else { return }
            await self.refineLeadingStations(token: token)
            guard !Task.isCancelled, token == self.generation else { return }
            self.checkingWalks = false; self.bikeRefinementTask = nil
            self.publishRecommendations()
        }
    }
    /// A YouBike station this trip is counting on that can no longer be counted on, with the
    /// nearest station that can take its place. Checked only while that end is still ahead.
    enum BikeAlert: Equatable {
        case noBikes(BikeStation, replacement: BikeStation?)
        case noDocks(BikeStation, replacement: BikeStation?)
        var station: BikeStation {
            switch self { case .noBikes(let station, _), .noDocks(let station, _): return station }
        }
        var replacement: BikeStation? {
            switch self { case .noBikes(_, let station), .noDocks(_, let station): return station }
        }
        /// True when the rider still has to find a bike, false when they have to return one.
        var renting: Bool { if case .noBikes = self { return true }; return false }
    }
    /// A trip may rent again after transit. Past rental stations must not hide or replace
    /// the upcoming connection's stations, or interrupt a completed rental.
    var upcomingBikeLegIndex: Int? {
        guard let option = selected else { return nil }
        return option.walks.indices.first { option.walks[$0].bike != nil && (!started || $0 * 2 >= stepIndex) }
    }
    var bikeAlert: BikeAlert? {
        guard let option = selected, let index = upcomingBikeLegIndex, let bike = option.walks[index].bike else { return nil }
        let legStep = steps.firstIndex(of: .walk(index))
        let passed = started && (legStep ?? .max) < stepIndex
        guard !passed else { return nil }
        let phase = started && legStep == stepIndex ? cyclingPhase(at: index) : .toPickup
        guard phase != .fromDropoff else { return nil }
        let date = Date()
        func replacement(_ station: BikeStation, renting: Bool) -> BikeStation? {
            BikeRouting.replacement(for: station, network: bikeNetwork, availability: bikeAvailability,
                                    renting: renting, preferences: preferences, at: date)
        }
        if phase == .toPickup, !BikeRouting.stillUsable(bike.pickup, availability: bikeAvailability, renting: true, preferences: preferences, at: date) {
            return .noBikes(bike.pickup, replacement: replacement(bike.pickup, renting: true))
        }
        if !BikeRouting.stillUsable(bike.dropoff, availability: bikeAvailability, renting: false, preferences: preferences, at: date) {
            return .noDocks(bike.dropoff, replacement: replacement(bike.dropoff, renting: false))
        }
        return nil
    }
    /// Moves one end of the cycling leg to another station and re-checks the streets for it,
    /// keeping the rest of the trip as it is.
    func moveBikeStation(to station: BikeStation, renting: Bool) {
        guard let option = selected, let index = upcomingBikeLegIndex, var bike = option.walks[index].bike,
              options.contains(where: { $0.id == option.id }) else { return }
        if renting { bike.pickup = station; bike.bikes = bikeAvailability?.dock(station.id)?.rentable ?? 0 }
        else { bike.dropoff = station; bike.docks = bikeAvailability?.dock(station.id)?.returnable ?? 0 }
        var leg = option.walks[index]
        // Keep the confirmed trip visible until the replacement has a complete route.
        leg.bike = bike
        let id = option.id, token = generation
        pickupTask?.cancel()
        let request = UUID(); pickupGeneration = request
        let step = stepIndex
        changingBikeStation = true; bikeStationUpdateMessage = nil
        pickupTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.pickupGeneration == request { self.changingBikeStation = false } }
            let updated = try? await self.cycle(leg, compareStations: false)
            guard !Task.isCancelled, token == self.generation, request == self.pickupGeneration,
                  self.selectedID == id, self.stepIndex == step,
                  let slot = self.options.firstIndex(where: { $0.id == id }) else { return }
            guard let updated, updated.verified,
                  BikeRouting.stillUsable(station, availability: self.bikeAvailability, renting: renting,
                                         preferences: self.preferences) else {
                self.bikeStationUpdateMessage = "保留原行程，請稍後再試"
                return
            }
            self.options[slot].walks[index] = updated
            if let verified = self.verifiedPool.firstIndex(where: { $0.id == id }) {
                self.verifiedPool[verified].walks[index] = updated
            }
            self.endWalkingGuidance()
            self.walkingRevision += 1; self.walkingRouteRevision += 1; self.mapRevision += 1
            Haptics.stage()
        }
    }
}

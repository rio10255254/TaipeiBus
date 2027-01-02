import SwiftUI
import Combine
import UIKit
import TransitCore

// What is on the road and the rails now: metro and airport line trains, other counties' buses, late trains, the timetable.
extension TransitAppModel {
    /// Official trains when an authorized feed is live, otherwise the sighting-based estimates.
    var metroTrains: [MetroTrainReport] {
        let now = Date()
        if let official = metroRealtime?.trains.filter({ (-15...60).contains(now.timeIntervalSince($0.observedAt)) }), !official.isEmpty {
            return official
        }
        return estimatedTrains
    }
    func metroTrain(_ id: String?) -> MetroTrainReport? {
        guard let id else { return nil }
        return metroTrains.first { $0.id == id }
    }
    func pollPlatformInBackground() {
        guard runsLiveWork, platformTask == nil else { return }
        let token = UUID(); platformGeneration = token
        let network = metadata.metro
        platformTask = Task { [weak self] in
            guard let self else { return }
            let sightings = await self.service.metroPlatformEvents(network: network)
            if !Task.isCancelled, self.runsLiveWork, self.platformGeneration == token, let sightings, !sightings.isEmpty {
                let merged = MetroPlatformFeed.merge(self.metroPlatformEvents, sightings, at: Date())
                if merged != self.metroPlatformEvents { self.metroPlatformEvents = merged }
                self.updateEstimatedTrains(with: sightings)
            }
            if self.platformGeneration == token { self.platformTask = nil }
        }
    }
    /// Only for those near the line, or on their way with it.
    private var needsAirportLine: Bool {
        let line = AirportLineFeed.operatorID
        guard scheduledTrains.contains(where: { $0.train.lineID.contains(line) }) else { return false }
        if planner.selected?.rides.contains(where: { $0.route.id.contains(line) }) == true || selectedTrainID?.contains(line) == true { return true }
        if airportStations.isEmpty { airportStations = metadata.metro.stations.filter { $0.operatorID == line }.map(\.coordinate) }
        let places = [mapCenter, location.usableCoordinate].compactMap { $0 }
        return airportStations.contains { station in places.contains { $0.distance(to: station) < 6_000 } }
    }
    func pollAirportLineInBackground() {
        guard runsLiveWork, airportTask == nil, needsAirportLine else { return }
        let token = platformGeneration
        airportTask = Task { [weak self] in
            guard let self else { return }
            let reports = await self.service.airportTrains()
            if !Task.isCancelled, self.runsLiveWork, self.platformGeneration == token, let reports { self.placeAirportTrains(reports) }
            self.airportTask = nil
        }
    }
    private func placeAirportTrains(_ seen: [AirportTrainReport]) {
        let now = ScheduleClock.now
        var reports = seen
#if DEBUG
        // Pictures and interface checks at any hour: every train three minutes late, seen a minute ago.
        if ProcessInfo.processInfo.arguments.contains("--preview-airport-live") {
            reports = scheduledTrains.filter { $0.train.lineID.contains(AirportLineFeed.operatorID) }.compactMap { running in
                var bare = running; bare.news = nil
                guard let place = bare.position(at: now.addingTimeInterval(-240)), let from = AirportLineFeed.order(running.train.stops[place.previousIndex].stationID),
                      let to = AirportLineFeed.order(running.train.stops[place.atPlatform ? place.previousIndex : place.nextIndex].stationID) else { return nil }
                return AirportTrainReport(car: running.id, express: running.train.lineID.hasSuffix("AE"), direction: running.train.direction, from: from, to: to,
                                          observedAt: now.addingTimeInterval(-60), crowding: [.roomy, .some, .busy, .roomy])
            }
        }
#endif
        var tracker = airportTracker ?? AirportLineTracker(network: metadata.metro)
        tracker.ingest(reports, schedule: scheduledTrains.map(\.train).filter { $0.lineID.contains(AirportLineFeed.operatorID) }, at: now)
        airportTracker = tracker
        let news = tracker.news(after: airportNews, at: now)
        guard news != airportNews else { return }
        airportNews = news
        scheduledTrains = scheduledTrains.map { var train = $0; train.news = trainNews[train.id]; return train }
    }
    /// What is known of any train on the map beyond its timetable.
    private var trainNews: [String: LiveTrainNews] { railNews.isEmpty ? airportNews : airportNews.merging(railNews) { a, _ in a } }
    /// Only what somebody is waiting for: the stop on screen, and the next ride of the trip.
    private var cityQuestions: [CityLiveQuestion] {
        var stops: [BusStop] = [], railway = selectedStation?.mode == .train || selectedTrainID?.hasPrefix("rail:TRA") == true
        if let station = selectedStation, station.mode == .bus { stops += station.stopIDs.compactMap { metadata.stops[$0] } }
        if let stop = routeBoardingStop { stops.append(stop) }
        if planner.scheduledDeparture == nil, let option = planner.selected {
            let waiting = planner.boardingRideIndex.flatMap { option.rides.indices.contains($0) ? option.rides[$0] : nil }
            if let waiting, waiting.route.mode == .bus { stops.append(waiting.boarding) }
            // On the train, how late it is says when to get off.
            let rides = planner.started ? planner.activeRide.map { [$0] } ?? [] : option.rides
            let soon = Date().addingTimeInterval(2 * 3_600)
            if rides.contains(where: { $0.train.map { $0.operatorID == "TRA" && $0.departure < soon } ?? false }) { railway = true }
        }
        return Array(CityLiveQuestion.about(stops, metadata: metadata).prefix(2)) + (railway ? [.railway] : [])
    }
    func pollCityLiveInBackground() {
        guard runsLiveWork, cityLiveTask == nil else { return }
        let questions = cityQuestions
        guard !questions.isEmpty else { return }
        let token = platformGeneration
        cityLiveTask = Task { [weak self] in
            for question in questions {
#if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--preview-city-live") { self?.previewCityLive(question); continue }
#endif
                guard let data = await CityLiveRelay.shared.answer(question) else { continue }
                guard !Task.isCancelled, let self, self.runsLiveWork, self.platformGeneration == token else { break }
                self.take(data, for: question)
            }
            self?.cityLiveTask = nil
        }
    }
    private func take(_ data: Data, for question: CityLiveQuestion) {
        switch question {
        case .railway:
            guard let (at, delays) = try? CityLiveFeed.delays(data) else { return }
            takeDelays(delays, at: at)
        case .stop(let city, let name):
            guard let (at, arrivals) = try? CityLiveFeed.arrivals(data) else { return }
            let stops = metadata.stops.values.filter { $0.name == name && $0.mode == .bus && CityLiveQuestion.about([$0], metadata: metadata) == [.stop(city: city, name: name)] }
            takeArrivals(CityLiveFeed.estimates(arrivals, at: at, stops: stops, metadata: metadata), for: question)
        }
    }
    private func takeDelays(_ delays: [String: RailDelay], at: Date) {
        railDelays = delays; railDelaysAt = at
        railNews = CityLiveFeed.news(delays, trains: scheduledTrains.map(\.train), after: railNews, fetchedAt: at, at: ScheduleClock.now)
        scheduledTrains = scheduledTrains.map { var train = $0; train.news = trainNews[train.id]; return train }
    }
    private func takeArrivals(_ feed: EstimateFeed, for question: CityLiveQuestion) {
        cityFeeds[question] = feed
        busArrivals = withCities(busArrivals); snapshot.estimates = withCities(snapshot.estimates)
        planner.updateSnapshot(snapshot, forecast: arrivalForecast)
    }
    /// The cities' answers beside the home region's own feed, while they are worth anything.
    func withCities(_ home: EstimateFeed) -> EstimateFeed {
        cityFeeds = cityFeeds.filter { Date().timeIntervalSince($0.value.updatedAt ?? .distantPast) < 120 }
        return cityFeeds.isEmpty ? home : EstimateFeed.combining(Array(cityFeeds.values) + [home])
    }
    /// Minutes behind its timetable, as TRA has announced it; nil when nothing is known.
    func delay(number: String, operatorID: String, departure: Date, at date: Date = Date()) -> Int? {
        guard operatorID == "TRA", date.timeIntervalSince(railDelaysAt) < 300, departure < date.addingTimeInterval(3 * 3_600) else { return nil }
        return railDelays[number]?.minutes
    }
    func delay(of run: RailRun, at date: Date = Date()) -> Int? { delay(number: run.number, operatorID: run.operatorID, departure: run.departure, at: date) }
    /// Where a train's time comes from, and what is known beyond it.
    static func trainNote(delay: Int?) -> String {
        guard let delay else { return AppText.text("時刻表時間，未含誤點") }
        return delay == 0 ? AppText.text("台鐵公告：準點") : AppText.text("台鐵公告：晚 %@ 分", delay)
    }
#if DEBUG
    /// Pictures and interface checks without the relay: a bus every four minutes, and trains seven minutes late.
    private func previewCityLive(_ question: CityLiveQuestion) {
        let now = Date()
        switch question {
        case .railway:
            var delays: [String: RailDelay] = [:]
            for value in scheduledTrains where value.train.lineID == "rail:TRA" { delays[value.train.number] = RailDelay(minutes: 7, observedAt: now) }
            for ride in planner.selected?.rides ?? [] { if let run = ride.train { delays[run.number] = RailDelay(minutes: 7, observedAt: now) } }
            for number in 1...4_999 where delays[String(number)] == nil && selectedStation != nil { delays[String(number)] = RailDelay(minutes: number % 3 == 0 ? 7 : 0, observedAt: now) }
            takeDelays(delays, at: now)
        case .stop(_, let name):
            let stops = metadata.stops.values.filter { $0.name == name && $0.mode == .bus }.sorted { $0.id < $1.id }
            var seconds: [String: Int] = [:]
            for (index, stop) in stops.enumerated() where index % 3 != 2 {
                for id in Set([stop.routeID, metadata.route(at: stop)?.parentID ?? stop.routeID]) { seconds[id + ":" + stop.id] = 130 + 240 * (index % 6) }
            }
            takeArrivals(EstimateFeed(seconds: seconds, updatedAt: now), for: question)
        }
    }
#endif
    /// The next train of the airport line a rider can take, when it is one whose place is known.
    func nextReportedTrain(routeID: String, direction: String, from: String, to: String?, at date: Date) -> (train: RunningTrain, seconds: Double)? {
        guard !airportNews.isEmpty, let pattern = metadata.metro.pattern(routeID, direction: direction), pattern.lineID.contains(AirportLineFeed.operatorID),
              let service = metadata.metro.combinedService(routeID: routeID, direction: direction, from: from, to: to, at: date) else { return nil }
        return AirportLineTracker.next(from: from, to: to, lineIDs: [pattern.lineID], direction: direction, departures: service.departures, running: scheduledTrains, at: date)
            .map { ($0.train, $0.date.timeIntervalSince(date)) }
    }
    func nextReportedTrain(_ ride: TransitRide, at date: Date) -> (train: RunningTrain, seconds: Double)? {
        nextReportedTrain(routeID: ride.route.id, direction: ride.direction, from: ride.boarding.stationID, to: ride.alighting.stationID, at: date)
    }
    func updateEstimatedTrains(with sightings: [MetroPlatformEvent]?) {
        let now = Date()
        if let sightings { trainTracker.ingest(sightings, network: metadata.metro, at: now) } else { trainTracker.prune(network: metadata.metro, at: now) }
        let reports = trainTracker.reports(network: metadata.metro, at: now)
        // Reports carry their own timeline, so the map only reloads when a plan changes.
        guard reports.map({ $0.id }) != estimatedTrains.map({ $0.id }) || reports.map({ $0.plan }) != estimatedTrains.map({ $0.plan }) else { return }
        estimatedTrains = reports
        reacquireBoardedTrain(at: now)
        metroRevision += 1
    }
    func scheduledTrain(_ id: String?) -> RunningTrain? {
        guard let id else { return nil }
        return scheduledTrains.first { $0.id == id }
    }
    /// Metres from cab to cab of the chosen train, so that its card keeps clear of all of it.
    var selectedTrainLength: Double {
        if let train = scheduledTrain(selectedTrainID) { return train.train.length }
        guard let report = metroTrain(selectedTrainID), let pattern = metadata.metro.pattern(report.patternID, direction: report.direction) else { return 40 }
        return TrainStyle.of(lineID: pattern.lineID).length()
    }
    func runSchedule() {
        guard scheduleTask == nil else { return }
        // Working the trains out takes a tenth of a second, away from the main thread; as spare-time work it waited behind
        // the bus catalogs for as long as the phone was busy.
        scheduleTask = Task(priority: .userInitiated) { [weak self] in
#if DEBUG
            let began = Date()
#endif
            // The first map comes first.
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            while !Task.isCancelled {
                guard let network = self?.railways else { return }
                let ready = !network.metro.stations.isEmpty
                var more = false
                if ready {
#if DEBUG
                    if let self, self.scheduleSeconds["network"] == nil { self.scheduleSeconds["network"] = Date().timeIntervalSince(began) }
#endif
                    let found = await ScheduleStore.shared.running(metro: network.metro, rail: network.rail, at: ScheduleClock.now, news: self?.trainNews ?? [:]), running = found.trains
                    more = found.more
                    guard !Task.isCancelled, let self else { return }
#if DEBUG
                    if self.scheduleSeconds["trains"] == nil, !running.isEmpty { self.scheduleSeconds["trains"] = Date().timeIntervalSince(began) }
                    if self.scheduleSeconds["railways"] == nil, running.contains(where: { $0.train.kind != nil }) { self.scheduleSeconds["railways"] = Date().timeIntervalSince(began) }
#endif
                    if running.map(\.id) != self.scheduledTrains.map(\.id) {
                        // A chosen train that has reached its terminus is let go.
                        if self.scheduledTrain(self.selectedTrainID) != nil, !running.contains(where: { $0.id == self.selectedTrainID }) {
                            self.selectedTrainID = nil; self.followingTrain = false
                        }
                        self.scheduledTrains = running.map { var train = $0; train.news = self.trainNews[train.id]; return train }
                    }
                }
                if more { continue }
                // The coming days can wait for a quiet moment.
                if ready { Task.detached(priority: .utility) { await RailTimetableStore.shared.refresh() } }
                do { try await Task.sleep(for: .seconds(ready ? 20 : 1)) } catch { return }
            }
        }
    }
    /// The train of a planned ride: the very one on a railway, the next one that goes there on a metro.
    func scheduledTrain(for ride: TransitRide, at date: Date) -> RunningTrain? {
        if let run = ride.train {
            return scheduledTrains.first { $0.id.hasPrefix(ride.route.id + "@") && ($0.train.departure(from: ride.boarding.stationID, at: run.departure.addingTimeInterval(-30)).map { abs($0.date.timeIntervalSince(run.departure)) < 90 } ?? false) }
        }
        guard ride.route.mode.isMetro, let pattern = metadata.metro.pattern(ride.route.id, direction: ride.direction) else { return nil }
        return scheduledTrains.compactMap { running -> (RunningTrain, Date)? in
            let train = running.train
            guard train.lineID == pattern.lineID, train.direction == ride.direction,
                  let next = running.departure(from: ride.boarding.stationID, at: date), train.calls(at: ride.alighting.stationID, after: next.index) else { return nil }
            return (running, next.date)
        }.min { $0.1 < $1.1 }?.0
    }
    /// Lets go of a tapped timetable train; the one the rider is on stays.
    func releaseScheduledTrain() -> Bool {
        guard boardedAt == nil, scheduledTrain(selectedTrainID) != nil else { return false }
        selectedTrainID = nil; followingTrain = false
        return true
    }
    /// The camera follows a train by its timetable. Pro, or one of today's free trials.
    func followScheduledTrain(_ id: String, userInitiated: Bool = true) {
        guard scheduledTrain(id) != nil else { return }
        guard !userInitiated || spendTrial("train:" + id, limitNote: AppText.text("今日免費跟隨已用完，Pro 可無限跟隨")) else { return }
        selectedTrainID = id; following = false; followingTrain = true
        focusMap(.metroTrain(id))
    }
}

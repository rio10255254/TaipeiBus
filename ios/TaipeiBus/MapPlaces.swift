import UIKit
import MapLibre
import TransitCore

// The shops, sights and offices named on the map: which ones, how many, and where their tiles come from.

/// Only nearby, budgeted places enter the symbol layout pipeline. Queries are
/// coalesced after gestures and reused inside a buffered geographic viewport.
final class ViewportPlaceRenderer {
    /// How every tile place was drawn before the viewport budget (tile rank and class), kept so
    /// the legacy-poi probe still measures that cost. MapPlacePriority now decides what is shown.
    static func legacyFilter(_ layerID: String) -> [Any] {
        let landmarks = ["hospital", "college", "library", "park", "zoo", "museum", "attraction", "monument", "castle", "town_hall", "railway"]
        let ordinary = NativeBusMap.Coordinator.poiCategories.flatMap(\.classes).filter { !landmarks.contains($0) }
        let rank: [Any] = layerID == "poi_landmark" ? ["<=", ["get", "rank"], 3] : layerID == "poi" ? ["<=", ["get", "rank"], 25] :
            layerID == "poi_dense" ? ["all", [">", ["get", "rank"], 25], ["<=", ["get", "rank"], 120]] : [">", ["get", "rank"], 120]
        return ["all", ["match", ["get", "class"], layerID == "poi_landmark" ? landmarks : ordinary, true, false], ["has", "name"], rank]
    }
    /// Labels are pre-placed this far past each screen edge so a short pan shows places at once.
    private static let overscan: CGFloat = 120
    private weak var map: MLNMapView?
    private var source: MLNShapeSource?
    private var pending: DispatchWorkItem?
    private var trailing: DispatchWorkItem?
    private var generation = 0
    private var loadGeneration = 0
    private var lastEvaluation = 0.0
    private var lastPlacement = 0.0
    private var cacheBounds: GeoBounds?
    private var cacheBand = -1
    private var cacheAt = 0.0
    private var records: [String: MLNPointFeature] = [:]
    private var previous = Set<String>()
    private var lastStamp = ""
    private var lastCenter: Coordinate?
    private var lastZoom = -1.0
    private var lastHeading = -1.0
    private var lastPitch = -1.0
    private var lastInset = UIEdgeInsets.zero
    private var unpublished = false
    /// Whether a trip, a route or a bus is what the map is showing: shops then step aside, landmarks stay.
    var travelling: () -> Bool = { false }
    private var lastTravelling = false
    var interacting = false
    var flying = false
    var dataReady = false
    private var emptyAttempts = 0
    private var count = 0
    private var ringCount = 0
    private var candidates = 0
    private var queries = 0
    private var reuses = 0
    private var lastQueryMs = 0.0
    private var maxQueryMs = 0.0
    private var deferred = 0
    private var sourceCount = 0
    private let provider = PlaceTileProvider()
    private var loadTask: Task<Void, Never>?
    var diagnostics: [String: Any] {
        ["bounded": source != nil, "count": count, "ringCount": ringCount, "candidateCount": candidates, "queries": queries,
         "cacheReuses": reuses, "queryMs": lastQueryMs, "maxQueryMs": maxQueryMs,
         "deferred": deferred, "interacting": interacting, "flying": flying, "ready": dataReady,
         "travelling": lastTravelling, "band": cacheBand, "sourceCount": sourceCount, "budget": PlaceLabelBudget.maximum]
    }
    func install(map: MLNMapView, style: MLNStyle) {
        stop(); self.map = map; source = style.source(withIdentifier: "viewport-places") as? MLNShapeSource
        cacheBounds = nil; cacheBand = -1; records.removeAll(); previous.removeAll()
        lastStamp = ""; count = 0; ringCount = 0; lastCenter = nil; lastEvaluation = 0; lastPlacement = 0
        dataReady = false; emptyAttempts = 0; unpublished = false
        request()
    }
    func stop() {
        generation += 1; loadGeneration += 1
        pending?.cancel(); pending = nil; trailing?.cancel(); trailing = nil
        loadTask?.cancel(); loadTask = nil; source = nil
    }
    /// Gestures only hold back publication. A tile fetch already under way keeps going in
    /// the background so its places are ready the moment the map settles.
    func suspend() { generation += 1; pending?.cancel(); pending = nil; deferred += 1 }
    private func band(_ zoom: Double) -> Int { MapPlacePriority.band(zoom) }
    func request() {
        guard let map, source != nil else { return }
        let now = CACurrentMediaTime()
        guard now - lastEvaluation >= 0.25 else {
            // Never drop the last request of a burst: the map stops rendering once it is idle.
            if trailing == nil {
                let job = DispatchWorkItem { [weak self] in self?.trailing = nil; self?.request() }
                trailing = job
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.26 - (now - lastEvaluation), execute: job)
            }
            return
        }
        lastEvaluation = now
        guard !interacting, !flying else { return }
        let center = Coordinate(latitude: map.centerCoordinate.latitude, longitude: map.centerCoordinate.longitude)
        let footprint = map.bounds.inset(by: map.contentInset)
        guard footprint.width > 40, footprint.height > 40 else { return }
        let scale = 40_075_016.0 * cos(center.latitude * .pi / 180) / (512 * pow(2, map.zoomLevel))
        let distance = max(5, scale * 28)
        let needs = lastCenter.map { $0.distance(to: center) > distance } ?? true
        let changed = needs || unpublished || travelling() != lastTravelling || band(map.zoomLevel) != cacheBand || abs(map.zoomLevel - lastZoom) > 0.25 ||
            abs(map.direction - lastHeading) > 12 || abs(map.camera.pitch - lastPitch) > 8 || lastInset != map.contentInset
        let emptyRetry = records.isEmpty && emptyAttempts < 3 && now - cacheAt > 2
        guard changed || emptyRetry else { return }
        guard pending == nil else { return }
        let token = generation
        let job = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.pending = nil
            guard !self.interacting, !self.flying else { self.deferred += 1; return }
            self.refresh()
        }
        pending = job
        // Places already loaded for this area appear almost at once; new ones wait a beat so a
        // quick follow-up gesture does not pay for a layout it will immediately discard.
        let delay = unpublished ? 0.08 : max(0.16, 0.65 - (now - lastPlacement))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: job)
    }
    private func bounds(_ rect: CGRect, map: MLNMapView) -> GeoBounds? {
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
            .map { map.convert($0, toCoordinateFrom: map) }
        guard corners.allSatisfy({ $0.latitude.isFinite && $0.longitude.isFinite && abs($0.latitude) < 85 && abs($0.longitude) <= 180 }) else { return nil }
        return GeoBounds(south: corners.map(\.latitude).min()!, west: corners.map(\.longitude).min()!,
                         north: corners.map(\.latitude).max()!, east: corners.map(\.longitude).max()!)
    }
    private func covers(_ outer: GeoBounds, _ inner: GeoBounds) -> Bool {
        outer.south <= inner.south && outer.north >= inner.north && outer.west <= inner.west && outer.east >= inner.east
    }
    private func refresh() {
        guard !interacting, !flying, let map, let source else { return }
        let now = CACurrentMediaTime(), zoom = map.zoomLevel, currentBand = band(zoom)
        let viewport = map.bounds.inset(by: map.contentInset)
        guard viewport.width > 40, viewport.height > 40 else { return }
        if currentBand == 0 {
            if count + ringCount != 0 { source.shape = nil; count = 0; ringCount = 0; previous.removeAll(); lastStamp = "" }
            cacheBounds = nil; records.removeAll(); cacheAt = now; cacheBand = 0; emptyAttempts = 3; unpublished = false
            remember(map, at: now); return
        }
        // A tilted camera already sees far ahead; a ring past its top edge would reach toward
        // the horizon and multiply the area to load for little benefit.
        let outer = ring(for: map)
        guard let needed = bounds(viewport.insetBy(dx: -outer - 16, dy: -outer - 16), map: map),
              let buffered = bounds(viewport.insetBy(dx: -outer - 80, dy: -outer - 80), map: map) else { return }
        let reuse = cacheBounds.map { covers($0, needed) } == true && currentBand == cacheBand && !records.isEmpty
        if reuse { reuses += 1; publish(map, source: source, zoom: zoom, viewport: viewport); return }
        // A fetch for an older area finishes first and then asks again (see below).
        guard loadTask == nil else { return }
        let token = loadGeneration
        let started = CACurrentMediaTime()
        queries += 1
        let eligibleZoom = MapPlacePriority.zoomSteps[currentBand - 1]
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.loadGeneration == token { self.loadTask = nil } }
            do {
                let values = try await self.provider.places(in: buffered, zoom: eligibleZoom)
                try Task.checkCancellation()
                guard self.loadGeneration == token, self.source != nil else { return }
                self.sourceCount = values.count
                self.lastQueryMs = (CACurrentMediaTime() - started) * 1000
                self.maxQueryMs = max(self.maxQueryMs, self.lastQueryMs)
                var fresh: [String: MLNPointFeature] = [:]
                fresh.reserveCapacity(values.count)
                for (place, priority) in values {
                    let feature = MLNPointFeature(); feature.coordinate = place.coordinate.locationCoordinate
                    feature.identifier = place.id
                    // `tier` picks the style layer; `rank` orders labels there and in the budget below.
                    var attributes: [String: Any] = ["class": place.kind, "tier": priority.tier.rawValue, "rank": priority.score]
                    for (key, value) in place.names { attributes[key] = value }
                    feature.attributes = attributes; fresh[place.id] = feature
                }
                self.records = fresh; self.cacheBounds = buffered; self.cacheBand = currentBand; self.cacheAt = CACurrentMediaTime()
                self.emptyAttempts = fresh.isEmpty ? self.emptyAttempts + 1 : 0
                // Publish now if the map is still, otherwise as soon as it settles. If the camera
                // moved on meanwhile, the next request reuses or replaces this area.
                self.unpublished = true
                self.loadTask = nil
                self.lastEvaluation = 0
                self.request()
            } catch {
                if self.loadGeneration == token { self.cacheAt = CACurrentMediaTime(); self.emptyAttempts += 1 }
            }
        }
    }
    private func ring(for map: MLNMapView) -> CGFloat { map.camera.pitch > 20 ? 40 : Self.overscan }
    private func publish(_ map: MLNMapView, source: MLNShapeSource, zoom: Double, viewport: CGRect) {
        let projected = records.map { id, feature -> PlaceLabelCandidate in
            let pixel = map.convert(feature.coordinate, toPointTo: map)
            let tier = (feature.attribute(forKey: "tier") as? NSNumber)?.intValue
            let rank = (feature.attribute(forKey: "rank") as? NSNumber)?.doubleValue ?? 999999
            return PlaceLabelCandidate(id: id, x: pixel.x - viewport.minX, y: pixel.y - viewport.minY,
                                       rank: rank, landmark: tier == MapPlacePriority.Tier.sight.rawValue)
        }
        candidates = projected.count
        let ids = PlaceLabelBudget.select(projected, zoom: zoom, width: viewport.width, height: viewport.height,
                                          previous: previous, overscan: Double(ring(for: map)), landmarksOnly: travelling()).sorted()
        // Identifiers already carry the class, name and position of each place.
        let stamp = ids.joined(separator: "|")
        if stamp != lastStamp {
            source.shape = MLNShapeCollectionFeature(shapes: ids.compactMap { records[$0] })
            lastStamp = stamp; previous = Set(ids)
            let onScreen = Set(projected.lazy.filter {
                $0.x >= -48 && $0.x <= viewport.width + 48 && $0.y >= -48 && $0.y <= viewport.height + 48
            }.map(\.id))
            count = ids.filter(onScreen.contains).count; ringCount = ids.count - count
        }
        unpublished = false
        remember(map, at: CACurrentMediaTime())
    }
    private func remember(_ map: MLNMapView, at time: Double) {
        lastCenter = Coordinate(latitude: map.centerCoordinate.latitude, longitude: map.centerCoordinate.longitude)
        lastZoom = map.zoomLevel; lastHeading = map.direction; lastPitch = map.camera.pitch
        lastInset = map.contentInset; lastPlacement = time; lastTravelling = travelling()
    }
}

/// Actor isolation keeps HTTP, protobuf decoding and geographic scans off the UI thread.
private actor PlaceTileProvider {
    private struct Configuration: Decodable { let tiles: [String]; let maxzoom: Int? }
    private var configuration: Configuration?
    /// Only places the map draws, each ranked once when its tile is decoded.
    private var cache: [String: [(MapPlace, MapPlacePriority)]] = [:]
    private var order: [String] = []
    /// Tile URLs carry the data version, so a dedicated disk cache can serve them across
    /// launches without a second download of what the map itself already fetched once.
    private let session: URLSession = {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("place-tiles", isDirectory: true)
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 96 * 1024 * 1024, directory: folder)
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()
    private let agent = "TaipeiBus/" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1")
    private func bytes(_ url: URL, policy: URLRequest.CachePolicy) async throws -> Data {
        guard url.scheme == "https", url.host == "tiles.openfreemap.org" else { throw FeedError.invalid("Place tile endpoint") }
        var request = URLRequest(url: url, cachePolicy: policy, timeoutInterval: 20)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 8 * 1024 * 1024 else { throw FeedError.invalid("Place tile response") }
        return data
    }
    /// The places in `bounds` that may be shown from `zoom` (one of MapPlacePriority.zoomSteps).
    func places(in bounds: GeoBounds, zoom eligibleZoom: Double) async throws -> [(MapPlace, MapPlacePriority)] {
        if configuration == nil {
            // The tile list names the current data version; revalidate it so an old cached
            // version that the server has retired never leaves the map without places.
            let data = try await bytes(URL(string: "https://tiles.openfreemap.org/planet")!, policy: .useProtocolCachePolicy)
            configuration = try JSONDecoder().decode(Configuration.self, from: data)
        }
        guard let configuration, let template = configuration.tiles.first else { return [] }
        var zoom = min(14, max(0, configuration.maxzoom ?? 14)), size = 1 << zoom
        func tileX(_ longitude: Double) -> Int { min(size - 1, max(0, Int(floor((longitude + 180) / 360 * Double(size))))) }
        func tileY(_ latitude: Double) -> Int {
            let value = min(85, max(-85, latitude)) * .pi / 180
            return min(size - 1, max(0, Int(floor((1 - log(tan(value) + 1 / cos(value)) / .pi) / 2 * Double(size)))))
        }
        var west = tileX(bounds.west), east = tileX(bounds.east), north = tileY(bounds.north), south = tileY(bounds.south)
        while (east - west + 1) * (south - north + 1) > 16 && zoom > 10 {
            zoom -= 1; size = 1 << zoom
            west = tileX(bounds.west); east = tileX(bounds.east); north = tileY(bounds.north); south = tileY(bounds.south)
        }
        guard east >= west, south >= north, (east - west + 1) * (south - north + 1) <= 16 else { return [] }
        var result: [String: (MapPlace, MapPlacePriority)] = [:]
        var failures = 0, tiles = 0
        for x in west...east { for y in north...south {
            try Task.checkCancellation()
            tiles += 1
            let key = "\(zoom)/\(x)/\(y)"
            let points: [(MapPlace, MapPlacePriority)]
            if let cached = cache[key] { points = cached }
            else {
                let text = template.replacingOccurrences(of: "{z}", with: String(zoom)).replacingOccurrences(of: "{x}", with: String(x)).replacingOccurrences(of: "{y}", with: String(y))
                guard let url = URL(string: text) else { continue }
                // One unreachable tile leaves a gap instead of blanking the whole screen.
                do {
                    points = try MapPlaceTile.decode(try await bytes(url, policy: .returnCacheDataElseLoad), zoom: zoom, x: x, y: y)
                        .compactMap { place in MapPlacePriority(place).map { (place, $0) } }
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    failures += 1; continue
                }
                cache[key] = points; order.removeAll { $0 == key }; order.append(key)
                if order.count > 24 { cache.removeValue(forKey: order.removeFirst()) }
            }
            for (point, priority) in points where point.coordinate.latitude >= bounds.south && point.coordinate.latitude <= bounds.north &&
                point.coordinate.longitude >= bounds.west && point.coordinate.longitude <= bounds.east {
                // Only places the current zoom band can draw compete for the hand-off below.
                if priority.minimumZoom <= eligibleZoom { result[point.id] = (point, priority) }
            }
        } }
        if failures > 0, failures == tiles {
            // Every tile failed: the cached tile list may name a retired data version.
            self.configuration = nil
            throw FeedError.invalid("Place tiles unavailable")
        }
        let center = Coordinate(latitude: (bounds.south + bounds.north) / 2, longitude: (bounds.west + bounds.east) / 2)
        let keyed = result.values.map { place, priority in
            (place: place, priority: priority, distance: Int(place.coordinate.distance(to: center) / 20))
        }
        let ordered = keyed.sorted { a, b in
            if (a.priority.tier == .sight) != (b.priority.tier == .sight) { return a.priority.tier == .sight }
            if a.distance != b.distance { return a.distance < b.distance }
            return a.priority.score == b.priority.score ? a.place.id < b.place.id : a.priority.score < b.priority.score
        }
        // A pathological dense tile never delivers thousands of UIKit objects.
        return ordered.prefix(512).map { ($0.place, $0.priority) }
    }
}

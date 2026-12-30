import Foundation

public enum FeedError: Error, LocalizedError {
    case invalid(String)
    public var errorDescription: String? {
        switch self { case .invalid(let name): return "\(name)資料格式錯誤" }
    }
}

public enum FeedDecoder {
    public static func taipeiDate(_ value: String) -> Date? {
        taipeiDate(value, formatter: makeTaipeiFormatter())
    }

    static func makeTaipeiFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.isLenient = false
        return formatter
    }

    static func taipeiDate(_ value: String, formatter: DateFormatter) -> Date? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        if let date = formatter.date(from: text) { return date }
        let iso = ISO8601DateFormatter()
        return iso.date(from: text)
    }

    static func rows(_ data: Data) throws -> ([[String: Any]], Date?) {
        var bytes = data
        if bytes.starts(with: [0xef, 0xbb, 0xbf]) { bytes.removeFirst(3) }
        let root = try JSONSerialization.jsonObject(with: bytes)
        if let array = root as? [[String: Any]] { return (array, nil) }
        guard let object = root as? [String: Any], let rows = object["BusInfo"] as? [[String: Any]]
                ?? (object["specificTimeTables"] as? [String: Any])?["specificTimeTable"] as? [[String: Any]] else {
            throw FeedError.invalid("公開來源")
        }
        let essential = object["EssentialInfo"] as? [String: Any]
        return (rows, (essential?["UpdateTime"] as? String).flatMap(taipeiDate))
    }

    /// Every field of every catalog row passes through here, about two million times for the two cities,
    /// so strings and numbers skip `String(describing:)` and only text with blank edges is trimmed.
    static func text(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        let raw: String
        if let string = value as? String { raw = string }
        else if let number = value as? NSNumber { raw = number.stringValue }
        else { raw = String(describing: value) }
        guard let first = raw.unicodeScalars.first, let last = raw.unicodeScalars.last,
              blank.contains(first) || blank.contains(last) else { return raw }
        return raw.trimmingCharacters(in: blank)
    }
    private static let blank = CharacterSet.whitespacesAndNewlines
    static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, !(value is String) {
            let result = number.doubleValue
            return result.isFinite ? result : nil
        }
        guard let result = Double(text(value)), result.isFinite else { return nil }
        return result
    }

    public static func validateMetadataFeed(_ data: Data) throws {
        let (entries, _) = try rows(data)
        guard !entries.isEmpty else { throw FeedError.invalid("路線／站牌") }
    }

    public static func metadata(feeds: [String: Data]) throws -> TransitMetadata { try metadata(sources: [feeds]) }

    /// Several sources' feeds, the first being the one the app cannot work without. Taipei's and New Taipei's
    /// files come from one dynamic information centre with one numbering: their route, stop, provider and
    /// vehicle ids never overlap, and both use the same stop location ids, so a stop location both cities
    /// serve becomes one station with both cities' routes. An id an earlier source defined is never replaced,
    /// and a later source whose routes or stops cannot be read is left out rather than half loaded.
    public static func metadata(sources: [[String: Data]]) throws -> TransitMetadata {
        try metadata(sources: sources.map { (source: "", feeds: $0) })
    }

    /// The same, with each source's id kept on its routes (`BusRoute.source`). Without `indexed` neither search index is
    /// built: attaching the metro builds both anew, over everything.
    public static func metadata(sources: [(source: String, feeds: [String: Data])], indexed: Bool = true) throws -> TransitMetadata {
        var metadata = TransitMetadata()
        // Each city's files are read on a core of their own, then merged in the order given.
        let parts = concurrently(sources.count) { index in try source(feeds: sources[index].feeds) }
        for (index, entry) in sources.enumerated() {
            do {
                var part = try parts[index].get()
                for id in part.routes.keys { part.routes[id]?.source = entry.source }
                if let fares = part.cityFares.removeValue(forKey: "") { part.cityFares[entry.source] = fares }
                if index == 0 { metadata = part } else { metadata.absorb(part) }
            } catch { if index == 0 { throw error } }
        }
        guard !metadata.routes.isEmpty, !metadata.stations.isEmpty else { throw FeedError.invalid("路線／站牌") }
        guard indexed else { metadata.rebuildJourneys(); return metadata }
        // The search index needs only the stations, so it is built while the routes' journeys are.
        let stations = Array(metadata.stations.values)
        let search = SideWork { StationSearchIndex(stations: stations) }
        metadata.rebuildRouteCatalog()
        metadata.rebuildJourneys()
        metadata.stationSearch = search.value()
        return metadata
    }

    /// Results of `count` independent pieces of work, run in parallel and returned in order.
    private static func concurrently<T>(_ count: Int, _ work: (Int) throws -> T) -> [Result<T, Error>] {
        var results = [Result<T, Error>?](repeating: nil, count: count)
        results.withUnsafeMutableBufferPointer { slots in
            DispatchQueue.concurrentPerform(iterations: count) { index in slots[index] = Result { try work(index) } }
        }
        return results.map { $0! }
    }

    /// A city's feeds are independent files filling different parts of its catalog, so they are read in
    /// parallel. A required feed that cannot be read fails the city; an optional one is left out.
    private static func source(feeds: [String: Data]) throws -> TransitMetadata {
        let names = feeds.keys.sorted()
        let parts = concurrently(names.count) { index in try feed(names[index], feeds[names[index]]!) }
        var metadata = TransitMetadata()
        for (name, part) in zip(names, parts) {
            let required = name == "GetRoute" || name == "GetStop"
            guard let part = try? part.get() else {
                if required { _ = try part.get() }
                continue
            }
            switch name {
            case "GetFare": metadata.cityFares = part.cityFares
            case "GetProvider": metadata.providers = part.providers; metadata.englishProviders = part.englishProviders
            case "GetRoute": metadata.routes = part.routes
            case "GetStop": metadata.stops = part.stops; metadata.stations = part.stations
            case "GetPathDetail": metadata.paths = part.paths
            case "GetBusShape": metadata.lines = part.lines; metadata.directionalLines = part.directionalLines
            case "GetTimeTable", "GetSemiTimeTable", "GetSpecTimeTable": metadata.schedules.add(part.schedules)
            default: break
            }
        }
        guard !metadata.routes.isEmpty, !metadata.stations.isEmpty else { throw FeedError.invalid("路線／站牌") }
        return metadata
    }

    /// One feed's rows, read into the parts of a catalog that feed provides.
    private static func feed(_ name: String, _ data: Data) throws -> TransitMetadata {
        var metadata = TransitMetadata()
        let required = name == "GetRoute" || name == "GetStop"
        // Fares are a table of their own, not rows.
        if name == "GetFare" { metadata.cityFares[""] = try JSONDecoder().decode(CityBusFares.self, from: data); return metadata }
        let (rows, _) = try rows(data)
        guard !rows.isEmpty else { if required { throw FeedError.invalid(name) }; return metadata }
        switch name {
        case "GetProvider":
            for row in rows {
                let id = text(row["id"]), name = text(row["nameZn"])
                guard !id.isEmpty else { continue }
                if !name.isEmpty { metadata.providers[id] = name }
                let english = text(row["nameEn"])
                if !english.isEmpty { metadata.englishProviders[id] = english }
            }
        case "GetRoute":
            for row in rows {
                let id = text(row["pathAttributeId"]), parent = text(row["Id"])
                guard !id.isEmpty, !parent.isEmpty else { continue }
                var route = BusRoute(id: id, parentID: parent, name: text(row["nameZh"]),
                                     variantName: text(row["pathAttributeName"]),
                                     departure: text(row["departureZh"]), destination: text(row["destinationZh"]))
                route.englishName = text(row["nameEn"])
                route.englishVariantName = text(row["pathAttributeEname"])
                route.englishDeparture = text(row["departureEn"])
                route.englishDestination = text(row["destinationEn"])
                route.aliasName = text(row["aliasName"])
                let notes = ["busTimeDesc", "holidayBusTimeDesc", "headwayDesc", "holidayHeadwayDesc"].map { text(row[$0]) }
                /// A route with one run a day is published with the same first and last time.
                func day(_ first: String, _ last: String, headway: BusHeadway?, times: String, holiday: Bool, prefix: String) -> BusDayService {
                    // A timetable built by build-city-bus.py says all of this outright.
                    if row[prefix + "Rests"] as? Bool == true { var service = BusDayService(); service.rests = true; return service }
                    if let departures = row[prefix + "Departures"] as? [Int], !departures.isEmpty {
                        return BusDayService(window: BusServiceWindow(first: first, last: last), departures: departures.filter { (0..<1_440).contains($0) })
                    }
                    let window = BusServiceWindow(first: first, last: last), listed = BusDayService.publishedDepartures(times)
                    let only = window.flatMap { $0.firstMinute == $0.lastMinute && $0.firstMinute > 0 && listed.isEmpty ? [$0.firstMinute] : nil }
                    var service = BusDayService(window: window, headway: only == nil ? headway : nil, departures: only ?? listed)
                    service.rests = BusDayService.rests(notes, holiday: holiday) && (window == nil || window!.firstMinute == window!.lastMinute)
                    return service
                }
                for (direction, prefix) in [("0", "go"), ("1", "back")] {
                    let holiday = "holiday" + prefix.prefix(1).uppercased() + String(prefix.dropFirst())
                    route.serviceWindows[direction] = [prefix, holiday].compactMap { key in
                        BusServiceWindow(first: text(row[key + "FirstBusTime"]), last: text(row[key + "LastBusTime"]))
                    }
                    let regular = day(text(row[prefix + "FirstBusTime"]), text(row[prefix + "LastBusTime"]),
                        headway: BusHeadway.envelope(["peakHeadway", "offPeakHeadway", prefix + "Headway"].compactMap { BusHeadway(published: text(row[$0])) }),
                        times: text(row["busTimeDesc"]), holiday: false, prefix: prefix)
                    let off = day(text(row[holiday + "FirstBusTime"]), text(row[holiday + "LastBusTime"]),
                        headway: BusHeadway.envelope(["holidayPeakHeadway", "holidayOffPeakHeadway", holiday + "Headway"].compactMap { BusHeadway(published: text(row[$0])) }),
                        times: text(row["holidayBusTimeDesc"]), holiday: true, prefix: holiday)
                    route.servicePlans[direction] = BusServicePlan(weekday: regular, holiday: off)
                    // Seven lists of departures from Sunday, where Friday's or a market day's buses are its own.
                    if let week = row[prefix + "Week"] as? [[Int]], week.count == 7 {
                        route.servicePlans[direction] = BusServicePlan(week: week.map { times in
                            let times = times.filter { (0..<1_440).contains($0) }.sorted()
                            var service = BusDayService(window: times.count > 1 ? BusServiceWindow(firstMinute: times[0], lastMinute: times.last!) : nil, departures: times)
                            service.rests = times.isEmpty
                            return service
                        })
                    }
                }
                metadata.routes[id] = route
            }
        case "GetStop":
            // Most of a station's stops share one English name; its aliases are worked out once.
            var englishAliases: [String: [String]] = [:]
            for row in rows {
                let id = text(row["Id"])
                guard !id.isEmpty, let lat = number(row["latitude"]), let lon = number(row["longitude"]) else { continue }
                let coordinate = Coordinate(latitude: lat, longitude: lon)
                guard coordinate.isInServiceArea else { continue }
                let name = text(row["nameZh"])
                // Published path references can retain explicitly withdrawn platforms.
                // Exclude that route's stop, while other active stops at the physical station remain available.
                guard !["裁撤", "停用", "暫停使用", "暂停使用", "取消停靠"].contains(where: name.contains) else { continue }
                let stationID = text(row["stopLocationId"]).isEmpty ? id : text(row["stopLocationId"])
                var stop = BusStop(id: id, routeID: text(row["routeId"]), stationID: stationID,
                                   name: name, direction: text(row["goBack"]),
                                   sequence: Int(number(row["seqNo"]) ?? 0), coordinate: coordinate)
                stop.englishName = text(row["nameEn"])
                stop.isMarker = name.contains("虛擬站") || name.contains("不停靠")
                if stop.isMarker { stop.boards = false; stop.alights = false }
                switch text(row["boarding"]) { case "on": stop.alights = false; case "off": stop.boards = false; case "none": stop.boards = false; stop.alights = false; default: break }
                stop.scheduledSeconds = number(row["seconds"]).flatMap { (0...43_200).contains($0) ? $0 : nil }
                metadata.stops[id] = stop
                // Expressway routes list markers such as 「國道1號41Km(虛擬站不停靠)」 so the line can be drawn
                // and timed. No bus stops there: the marker stays in the route's stop order but is never a
                // station, so it cannot be searched, shown as a nearby stop, boarded, alighted or transferred at.
                if stop.isMarker { continue }
                // Taken out of the dictionary while it changes, so its arrays grow in place instead of
                // being copied for every stop a busy station has.
                var station = metadata.stations.removeValue(forKey: stationID)
                    ?? Station(id: stationID, name: stop.name, coordinate: coordinate,
                               address: text(row["address"]), bearing: text(row["bearing"]), stopIDs: [])
                if station.englishName.isEmpty { station.englishName = stop.englishName }
                station.stopIDs.append(id)
                for name in [stop.name, stop.englishName] where !name.isEmpty && !station.searchNames.contains(name) {
                    station.searchNames.append(name)
                }
                let aliases = englishAliases[stop.englishName] ?? StationSearch.englishNames(stop.englishName)
                englishAliases[stop.englishName] = aliases
                for alias in aliases where !station.searchNames.contains(alias) {
                    station.searchNames.append(alias)
                }
                metadata.stations[stationID] = station
            }
        case "GetPathDetail":
            for row in rows {
                let type = text(row["type"] ?? row["Type"])
                guard type.isEmpty || type == "0" else { continue }
                let id = text(row["pathAttributeId"] ?? row["PathAttributeId"])
                let stopID = text(row["stopId"] ?? row["StopId"])
                guard !id.isEmpty, !stopID.isEmpty else { continue }
                metadata.paths[id, default: []].append(StopReference(stopID: stopID,
                    sequence: Int(number(row["sequenceNo"] ?? row["SequenceNo"]) ?? 0)))
            }
        case "GetTimeTable": metadata.schedules = BusSchedules(departures: rows)
        case "GetSemiTimeTable": metadata.schedules = BusSchedules(headways: rows)
        case "GetSpecTimeTable": metadata.schedules = BusSchedules(dated: rows)
        case "GetBusShape":
            for row in rows {
                guard let line = RouteLine.parse(wkt: text(row["wkt"])) else { continue }
                let sub = text(row["SubRouteID"])
                // Taipei numbers a variant, 0 or -1 for none; a timetabled city names it by its id.
                let key = (number(row["SubRouteID"]) ?? (sub.isEmpty ? -1 : 1)) > 0 ? "sub:\(sub)" : "route:\(text(row["RouteID"]))"
                let direction = text(row["GoBack"])
                if ["0", "1"].contains(direction) { metadata.directionalLines["\(key):\(direction)"] = line }
                if metadata.lines[key] == nil || direction == "0" { metadata.lines[key] = line }
            }
        default: break
        }
        return metadata
    }

    public static func estimates(_ data: Data) throws -> EstimateFeed {
        let (rows, updatedAt) = try rows(data)
        guard !rows.isEmpty, let updatedAt else { throw FeedError.invalid("到站預估") }
        var values: [String: Int] = [:]
        for row in rows {
            guard let number = number(row["EstimateTime"]), abs(number) < 86_400 else { continue }
            values["\(text(row["RouteID"])):\(text(row["StopID"]))"] = Int(number)
        }
        return EstimateFeed(seconds: values, updatedAt: updatedAt)
    }

    public static func vehicles(_ data: Data, metadata: TransitMetadata,
                                previous: [BusVehicle], now: Date) throws -> (vehicles: [BusVehicle], updatedAt: Date?) {
        let (rows, updatedAt) = try rows(data)
        guard !rows.isEmpty, updatedAt != nil else { throw FeedError.invalid("車輛定位") }
        let prior = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.observedAt > b.observedAt ? a : b })
        let dateFormatter = makeTaipeiFormatter()
        var unique: [String: BusVehicle] = [:]
        var ended: [String: Date] = [:]
        for row in rows {
            let plate = text(row["BusID"]), routeID = text(row["RouteID"])
            let carID = text(row["CarID"]), id = carID.isEmpty ? plate : carID
            guard !plate.isEmpty, let date = taipeiDate(text(row["DataTime"]), formatter: dateFormatter),
                  (-60...900).contains(now.timeIntervalSince(date)) else { continue }
            if text(row["DutyStatus"]) == "2" || text(row["BusStatus"]) == "99" {
                if date >= (prior[id]?.observedAt ?? .distantPast) { ended[id] = max(ended[id] ?? .distantPast, date) }
                continue
            }
            guard let lat = number(row["Latitude"]), let lon = number(row["Longitude"]) else { continue }
            let coordinate = Coordinate(latitude: lat, longitude: lon)
            guard coordinate.isInServiceArea else { continue }
            if let other = unique[id], other.observedAt >= date { continue }
            let route = metadata.route(routeID), direction = text(row["GoBack"])
            let speed = number(row["Speed"]) ?? 0
            let heading = number(row["Azimuth"]) ?? 0
            var vehicle = BusVehicle(id: id, plate: plate, routeID: routeID, parentRouteID: route?.parentID ?? routeID,
                routeName: route?.variantName.isEmpty == false ? route!.variantName : route?.name ?? routeID,
                direction: direction, destination: route?.destination(direction: direction) ?? "方向未提供",
                coordinate: coordinate, rawCoordinate: coordinate,
                heading: (heading.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360),
                speed: (0..<180).contains(speed) ? speed : 0, observedAt: date,
                status: text(row["BusStatus"]), lowFloor: text(row["CarType"]) == "1",
                provider: metadata.providers[text(row["ProviderID"])])
            vehicle.hasHeading = number(row["Azimuth"]).map { (0...360).contains($0) } ?? false
            vehicle.englishRouteName = route.map { $0.englishVariantName.isEmpty ? $0.englishName : $0.englishVariantName } ?? ""
            vehicle.englishDestination = direction == "0" ? route?.englishDestination ?? "" : route?.englishDeparture ?? ""
            vehicle.englishProvider = metadata.englishProviders[text(row["ProviderID"])]
            vehicle.hasSpeed = number(row["Speed"]).map { (0..<180).contains($0) } ?? false
            unique[id] = vehicle
        }
        unique = unique.filter { id, vehicle in ended[id].map { $0 < vehicle.observedAt } ?? true }
        let accepted = unique.values.map { VehicleTracker.accept($0, previous: prior[$0.id], metadata: metadata, now: now) }
        let retired = Set(ended.keys.filter { unique[$0] == nil })
        let retained = VehicleTracker.retainMissing(previous: previous, current: accepted, ended: retired, now: now)
        return ((accepted + retained).sorted { $0.id < $1.id }, updatedAt)
    }
}

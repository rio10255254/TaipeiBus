import Foundation

/// The county a place is in, from the Ministry of the Interior's outlines on a grid of about a kilometre.
public struct CountyMap: Sendable {
    public static let shared = bundled
    private let south: Double, west: Double, step: Double, columns: Int
    private let names: [String]
    /// One number for each square, row by row from the south: an index into `names`, or 255 at sea.
    private let cells: [UInt8]
    private struct Document: Decodable {
        let south: Double, west: Double, step: Double, columns: Int
        let counties: [String], rows: [String]
    }
    private static var bundled: CountyMap? {
        Bundle.module.url(forResource: "counties", withExtension: "json").flatMap { try? Data(contentsOf: $0) }.flatMap(CountyMap.init(data:))
    }
    /// Each row is written as runs: 「87.1p119.」 is 87 squares of sea, one of the sixteenth county and 119 of sea.
    init?(data: Data) {
        guard let document = try? JSONDecoder().decode(Document.self, from: data), document.step > 0, document.columns > 0 else { return nil }
        var cells: [UInt8] = []
        cells.reserveCapacity(document.rows.count * document.columns)
        for row in document.rows {
            var count = 0, begin = cells.count
            for byte in row.utf8 {
                if byte >= 48, byte <= 57 { count = min(count * 10 + Int(byte - 48), document.columns); continue }
                let county = byte == 46 ? 255 : Int(byte) - 97
                guard county == 255 || document.counties.indices.contains(county) else { return nil }
                cells.append(contentsOf: repeatElement(UInt8(county), count: count)); count = 0
            }
            begin = cells.count - begin
            guard begin == document.columns else { return nil }
        }
        south = document.south; west = document.west; step = document.step; columns = document.columns
        names = document.counties; self.cells = cells
    }
    public func county(at point: Coordinate) -> String? {
        guard point.latitude.isFinite, point.longitude.isFinite else { return nil }
        let row = Int(((point.latitude - south) / step).rounded(.down)), column = Int(((point.longitude - west) / step).rounded(.down))
        guard column >= 0, column < columns, row >= 0, cells.indices.contains(row * columns + column) else { return nil }
        let county = Int(cells[row * columns + column])
        return names.indices.contains(county) ? names[county] : nil
    }
}

/// A county's official taxi meter: so much to start, then NT$5 for every stretch of road and of standing still.
/// Checked on 2027-01-02; a county is listed only when its whole rate was found.
public struct TaxiMeter: Equatable, Sendable {
    public struct Rate: Equatable, Sendable {
        public let start: Int
        public let startMeters: Double
        public let stepMeters: Double
        public let slowSeconds: Double
        init(_ start: Int, _ startMeters: Double, _ stepMeters: Double, _ slowSeconds: Double) {
            self.start = start; self.startMeters = startMeters; self.stepMeters = stepMeters; self.slowSeconds = slowSeconds
        }
    }
    let day: Rate
    let night: Rate
    /// The hours of the night rate, in Taipei time: from this hour to six.
    let nightFrom: Int
    init(_ day: Rate, night: Rate? = nil, from hour: Int = 23) { self.day = day; self.night = night ?? day; nightFrom = hour }

    /// Below this pace a road is not driven but waited on: 40 km/h where nothing is in the way.
    private static let freeFlow = 11.0
    /// How much of the time beyond that the wheels stand still, which is what the meter counts (under 5 km/h).
    private static let standing = 0.6

    public func rate(at date: Date) -> Rate {
        let hour = Self.calendar.component(.hour, from: date)
        return hour >= nightFrom || hour < 6 ? night : day
    }
    /// What the meter will about show for a road this long that takes this long.
    public func fare(meters: Double, seconds: Double? = nil, at date: Date) -> Int {
        let rate = rate(at: date), road = meters.isFinite ? max(0, meters) : 0
        let slow = max(0, (seconds.flatMap { $0.isFinite ? $0 : nil } ?? 0) - road / Self.freeFlow) * Self.standing
        let steps = (max(0, road - rate.startMeters) / rate.stepMeters).rounded(.up) + (slow / rate.slowSeconds).rounded(.down)
        return rate.start + Int(min(steps, 10_000)) * 5
    }

    /// The meter of the county the ride starts in; nil where the rate is not known.
    public static func at(_ point: Coordinate, date: Date) -> TaxiMeter? { CountyMap.shared?.county(at: point).flatMap { of($0, date: date) } }
    static func of(_ county: String, date: Date) -> TaxiMeter? {
        let day = calendar.dateComponents([.year, .month, .day], from: date), key = (day.year ?? 0) * 10_000 + (day.month ?? 0) * 100 + (day.day ?? 0)
        switch county {
        case "臺北市", "新北市", "基隆市":
            // The three share one fare; on 2027-04-01 the start rises from 85 to 100 and the night's surcharge from 20 to 30.
            // Before that, over 2027-02-01 to 02-10, every ride is NT$50 more.
            let start = key >= 20_270_401 ? 100 : 85, extra = (20_270_201...20_270_210).contains(key) ? 50 : 0
            return TaxiMeter(Rate(start + extra, 1_250, 200, 60), night: Rate(start + extra + (key >= 20_270_401 ? 30 : 20), 1_250, 200, 60))
        case "桃園市": return TaxiMeter(Rate(90, 1_250, 200, 80))
        case "新竹市", "新竹縣", "苗栗縣": return TaxiMeter(Rate(100, 1_250, 200, 80), night: Rate(120, 1_250, 200, 80))
        case "臺中市", "彰化縣": return TaxiMeter(Rate(85, 1_250, 200, 60), night: Rate(105, 1_250, 200, 60))
        case "南投縣": return TaxiMeter(Rate(100, 1_850, 200, 100), night: Rate(120, 1_850, 200, 100))
        case "雲林縣": return TaxiMeter(Rate(100, 1_250, 200, 100), night: Rate(120, 1_250, 200, 100), from: 22)
        case "嘉義市", "嘉義縣": return TaxiMeter(Rate(100, 1_250, 220, 100), night: Rate(120, 1_250, 220, 100), from: 22)
        case "臺南市", "高雄市": return TaxiMeter(Rate(85, 1_250, 200, 100), night: Rate(85, 1_042, 167, 83))
        case "屏東縣": return TaxiMeter(Rate(100, 1_000, 200, 100), night: Rate(100, 833, 167, 83))
        case "宜蘭縣": return TaxiMeter(Rate(120, 1_500, 250, 120), night: Rate(120, 1_250, 200, 100))
        case "花蓮縣", "臺東縣":
            // Hualien followed Taitung's rise of the start from 100 to 120 on 2027-01-01.
            let start = county == "花蓮縣" && key < 20_270_101 ? 100 : 120
            return TaxiMeter(Rate(start, 1_000, 230, 120), night: Rate(start, 834, 192, 100), from: 22)
        default: return nil
        }
    }
    /// For weighing a ride where the county's own rate is not known; never shown as a price.
    static let usual = TaxiMeter(Rate(100, 1_250, 200, 80), night: Rate(120, 1_250, 200, 80))
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Taipei")!
        return calendar
    }()
}

/// A ride in a taxi or an Uber from one place to another.
public enum TaxiRide {
    /// Calling one and waiting for it to come.
    public static let hailSeconds = 300.0
    /// The road is about this much longer than the straight line.
    static let detour = 1.35
    /// Further than this, straight, a taxi is not a way across town but a journey of its own.
    public static let longest = 40_000.0
    /// Shorter than this it is walked before the car has come.
    public static let shortest = 1_000.0
    /// The meter's reading, and whether it is the county's published rate and so may be shown.
    public static func fare(from: Coordinate, to: Coordinate, meters: Double? = nil, seconds: Double? = nil, at date: Date) -> (amount: Int, published: Bool) {
        let meter = TaxiMeter.at(from, date: date)
        return ((meter ?? .usual).fare(meters: meters ?? from.distance(to: to) * detour, seconds: seconds, at: date), meter != nil)
    }
    /// Seconds a rider would give for not paying that: ten minutes for NT$100, and half an hour for choosing a car at all.
    public static func expense(_ amount: Int) -> Double { 1_800 + Double(amount) * 6 }
    public static func offered(from: Coordinate, to: Coordinate) -> Bool {
        (shortest...longest).contains(from.distance(to: to)) && from.isInTaiwan && to.isInTaiwan
    }
}

/// A taxi for the awkward end of a trip and the metro for the rest: the trips the planner found, with everything
/// before their first train, or after their last one, replaced by a car.
public enum TaxiConnections {
    /// Further than this to the station, the taxi may as well go all the way.
    static let longest = 7_000.0
    /// What a car has to save over the best trip without one.
    public static let worthwhile = 600.0

    public static func trips(from base: [TransitTrip], origin: Coordinate, destination: Coordinate, at date: Date,
                             estimates: EstimateFeed = .init(), preferences: LiveSettings.Planning = .init()) -> [TransitTrip] {
        func assessed(_ trip: TransitTrip) -> TripAssessment { TripRanking.assessment(trip, estimates: estimates, at: date, preferences: preferences) }
        let plain = base.filter { $0.drives.isEmpty && !$0.rides.isEmpty && !$0.rides.contains { $0.train != nil } }
        guard let usual = plain.map(assessed).filter({ !$0.unavailable && $0.unknownWaits == 0 }).map(\.elapsedSeconds).min() else { return [] }
        let whole = origin.distance(to: destination), direct = TaxiRide.fare(from: origin, to: destination, at: date).amount
        var found: [String: (trip: TransitTrip, score: Double)] = [:]
        for trip in plain where trip.bikeConnections.isEmpty {
            for cut in [access(trip, from: origin), egress(trip, to: destination)].compactMap({ $0 }) {
                let first = cut.drives.contains(0), stop = first ? cut.rides[0].boarding.coordinate : cut.rides.last!.alighting.coordinate
                let length = first ? cut.accessDistance : cut.egressDistance
                guard (TaxiRide.shortest...longest).contains(length), length <= whole * 0.5 else { continue }
                let fare = TaxiRide.fare(from: first ? origin : stop, to: first ? stop : destination, at: date).amount
                // Paying nearly as much as for the whole way, nobody changes to the metro halfway.
                guard Double(fare) <= Double(direct) * 0.65 else { continue }
                let time = assessed(cut)
                guard !time.unavailable, time.unknownWaits == 0, time.elapsedSeconds <= usual - worthwhile else { continue }
                let score = time.score + TaxiRide.expense(fare), end = first ? "access" : "egress"
                if found[end].map({ score < $0.score || score == $0.score && cut.id < $0.trip.id }) ?? true { found[end] = (cut, score) }
            }
        }
        return found.values.sorted { ($0.score, $0.trip.id) < ($1.score, $1.trip.id) }.map(\.trip)
    }
    private static func access(_ trip: TransitTrip, from origin: Coordinate) -> TransitTrip? {
        guard let index = trip.rides.firstIndex(where: { $0.route.mode != .bus }), index > 0 || trip.accessDistance >= 900 else { return nil }
        return cut(trip, index...trip.rides.count - 1, access: origin.distance(to: trip.rides[index].boarding.coordinate), egress: trip.egressDistance, driven: 0, name: "taxi-access")
    }
    private static func egress(_ trip: TransitTrip, to destination: Coordinate) -> TransitTrip? {
        guard let index = trip.rides.lastIndex(where: { $0.route.mode != .bus }), index < trip.rides.count - 1 || trip.egressDistance >= 900 else { return nil }
        return cut(trip, 0...index, access: trip.accessDistance, egress: trip.rides[index].alighting.coordinate.distance(to: destination), driven: index + 1, name: "taxi-egress")
    }
    private static func cut(_ trip: TransitTrip, _ kept: ClosedRange<Int>, access: Double, egress: Double, driven: Int, name: String) -> TransitTrip {
        let walks = Array(trip.walkingDistances.dropFirst().dropLast()), changes = kept.lowerBound..<kept.upperBound
        let distances = changes.map { walks[$0] }
        var result = TransitTrip(rides: Array(trip.rides[kept]), accessDistance: access, egressDistance: egress,
            transferDistance: distances.reduce(0, +), score: trip.score, rideSeconds: Array(trip.rideSeconds[kept]),
            transferDistances: distances, transferSeconds: changes.map { trip.transferSeconds.indices.contains($0) ? trip.transferSeconds[$0] : -1 })
        result.drives = [driven]; result.forTheMorning = trip.forTheMorning
        return result.asVariant(name)
    }
}

/// Hands a ride over to Uber with both ends filled in: https://developer.uber.com/docs/riders/ride-requests/tutorials/deep-links/introduction
public enum UberLink {
    /// For a phone without Uber. Uber's own page for that leads to the American store and forgets the destination.
    public static let store = URL(string: "https://apps.apple.com/tw/app/id368677368")!
    /// Opens the installed app with both ends filled in. Without `from`, Uber picks up where the phone is.
    public static func ride(from: Coordinate?, pickup: String = "", to: Coordinate, name: String, address: String = "") -> URL? {
        var items = [URLQueryItem(name: "action", value: "setPickup")]
        func place(_ key: String, _ point: Coordinate) {
            items.append(URLQueryItem(name: key + "[latitude]", value: String(format: "%.6f", point.latitude)))
            items.append(URLQueryItem(name: key + "[longitude]", value: String(format: "%.6f", point.longitude)))
        }
        if let from {
            place("pickup", from)
            // 「捷運市政府站 2 號出口」 finds a rider sooner than the house number nearest to it.
            if !pickup.isEmpty { items.append(URLQueryItem(name: "pickup[nickname]", value: pickup)) }
        } else { items.append(URLQueryItem(name: "pickup", value: "my_location")) }
        place("dropoff", to)
        // Uber shows no destination at all without a name for it.
        items.append(URLQueryItem(name: "dropoff[nickname]", value: name.isEmpty ? "目的地" : name))
        if !address.isEmpty { items.append(URLQueryItem(name: "dropoff[formatted_address]", value: address)) }
        var parts = URLComponents(string: "uber://"); parts?.queryItems = items
        // A plus stays a plus in a query unless it is written out.
        let query = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = query
        return parts?.url
    }
}

/// Taiwan Taxi, 55688. It publishes no way to hand a ride over with its ends filled in, so the rider is given
/// what to say or paste instead.
public enum TaiwanTaxi {
    public static let phone = URL(string: "tel:55688")!
    /// Its page in the store: 「打開」 there where the app is installed, 「取得」 where it is not.
    public static let store = URL(string: "https://apps.apple.com/tw/app/id579255069")!

    /// An address as one says it on the phone: 「臺北市信義區市府路1號」, without the postcode or the country. Empty when it is not in Chinese.
    public static func spoken(_ address: String) -> String {
        var text = address.replacingOccurrences(of: "\n", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: #"^\d{3,6}\s*"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^(中華民國|[台臺]灣(?!大道))[,，\s]*"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^\d{3,6}\s*"#, with: "", options: .regularExpression)
        return text.range(of: #"\p{Han}"#, options: .regularExpression) == nil ? "" : text
    }
    /// The same from the parts a map gives for a point. Empty without a street: a district alone sends nobody anywhere.
    public static func spoken(city: String?, district: String?, street: String?, number: String?) -> String {
        guard let street, !street.isEmpty else { return "" }
        var result = ""
        for part in [city, district, street].compactMap({ $0 }) where !part.isEmpty && !result.hasSuffix(part) {
            result = !result.isEmpty && part.hasPrefix(result) ? part : result + part
        }
        if let number, !number.isEmpty, !result.hasSuffix(number) { result += number + (number.last?.isNumber == true ? "號" : "") }
        return spoken(result)
    }
}

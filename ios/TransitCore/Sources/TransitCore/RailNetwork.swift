import Foundation

/// How riders choose between trains: the type decides the speed, the fare and whether a seat must be booked.
public enum RailTrainKind: String, Codable, Sendable, CaseIterable {
    case hsr, taroko, puyuma, emu3000 = "3000", tzeChiang, chuKuang, fuHsing, fast, local, ordinary
    /// What the train is called on the boards: 「高鐵」, 「自強3000」, 「區間快」.
    public var name: String {
        switch self {
        case .hsr: "高鐵"
        case .taroko: "太魯閣"
        case .puyuma: "普悠瑪"
        case .emu3000: "自強3000"
        case .tzeChiang: "自強"
        case .chuKuang: "莒光"
        case .fuHsing: "復興"
        case .fast: "區間快"
        case .local: "區間車"
        case .ordinary: "普快"
        }
    }
    public var englishName: String {
        switch self {
        case .hsr: "THSR"
        case .taroko: "Taroko"
        case .puyuma: "Puyuma"
        case .emu3000: "Tze-Chiang 3000"
        case .tzeChiang: "Tze-Chiang"
        case .chuKuang: "Chu-Kuang"
        case .fuHsing: "Fu-Hsing"
        case .fast: "Fast Local"
        case .local: "Local"
        case .ordinary: "Ordinary"
        }
    }
    public var localizedName: String { AppLanguage.current == .english ? englishName : name }
    /// Trains any TRA ticket or an EasyCard boards without a seat.
    public var isLocal: Bool { [.local, .fast, .ordinary].contains(self) }
}

public struct RailStation: Identifiable, Sendable {
    /// 「rail:TRA:1000」, 「rail:THSR:1000」.
    public let id: String
    public let name: String
    public let englishName: String
    public let coordinate: Coordinate
    /// TRA's station class, 0 special to 5 unstaffed; every high-speed station is 0.
    public let rank: Int
    public let exits: [MetroExit]
    public var isHighSpeed: Bool { id.hasPrefix("rail:THSR:") }
    public var mode: TransportMode { isHighSpeed ? .highSpeed : .train }
    public var localizedName: String { AppLanguage.current == .english && !englishName.isEmpty ? englishName : name }
    /// From the street to the platform: the gates, and for a booked train finding the car in time.
    public var entrySeconds: Double { isHighSpeed ? 420 : rank <= 1 ? 300 : rank <= 3 ? 210 : 150 }
    public var exitSeconds: Double { isHighSpeed ? 210 : rank <= 1 ? 180 : 90 }
    /// Between two trains of the same railway.
    public var changeSeconds: Double { isHighSpeed ? 600 : rank <= 1 ? 360 : 240 }
}

public struct RailLine: Identifiable, Sendable {
    public struct Track: Sendable { public let from: String; public let to: String; public let coordinates: [Coordinate]; public let length: Double }
    public let id: String
    public let operatorID: String
    public let name: String
    public let englishName: String
    public let color: String
    public let tracks: [Track]
    /// Where the line runs on viaducts, and the same track cut there for the map.
    public fileprivate(set) var profile: MetroHeightProfile?
    public fileprivate(set) var pieces: [(structure: MetroStructure, coordinates: [Coordinate])] = []
    /// The whole line for the map: its stretches joined end to end.
    public var coordinates: [Coordinate] {
        tracks.reduce(into: []) { $0 += $0.isEmpty ? $1.coordinates : Array($1.coordinates.dropFirst()) }
    }
}

/// The TRA and high-speed networks bundled with the app: stations, track, walks between the two, and fares.
/// Trains come from `RailTimetable`, one service day at a time.
public struct RailNetwork: Sendable {
    public let stations: [RailStation]
    public private(set) var lines: [RailLine]
    public let source: String
    private let byID: [String: RailStation]
    private let walks: [String: [(to: String, seconds: Double)]]
    private let near: [String: [(to: String, line: Int, track: Int, forward: Bool)]]
    private let thsrIndex: [String: Int], thsr: (reserved: [[Int]], unreserved: [[Int]], business: [[Int]])
    private let traIndex: [String: Int], tra: [String: [UInt16]]
    public static let empty = RailNetwork()

    private init() {
        stations = []; lines = []; source = ""; byID = [:]; walks = [:]; near = [:]; thsrIndex = [:]; thsr = ([], [], []); traIndex = [:]; tra = [:]
    }
    private struct File: Decodable {
        struct Station: Decodable { let id: String; let name: String; let englishName: String; let coordinate: Coordinate; let rank: Int; let exits: [MetroExit] }
        struct Line: Decodable { let id: String; let operatorID: String; let name: String; let englishName: String; let color: String; let tracks: [[String]] }
        struct Transfer: Decodable { let from: String; let to: String; let seconds: Double }
        struct THSR: Decodable { let stations: [String]; let reserved: [[Int]]; let unreserved: [[Int]]; let business: [[Int]] }
        struct TRA: Decodable { let stations: [String]; let express: Data; let chuKuang: Data; let local: Data }
        let schema: Int; let source: String; let stations: [Station]; let lines: [Line]; let transfers: [Transfer]; let thsrFares: THSR; let traFares: TRA
    }
    public init(data: Data) throws {
        let file = try JSONDecoder().decode(File.self, from: data)
        guard file.schema == 1, file.stations.count <= 400, Set(file.stations.map(\.id)).count == file.stations.count else { throw FeedError.invalid("Rail network") }
        source = file.source
        stations = file.stations.map { RailStation(id: "rail:" + $0.id, name: $0.name, englishName: $0.englishName, coordinate: $0.coordinate, rank: $0.rank, exits: $0.exits) }
        let known = Dictionary(uniqueKeysWithValues: stations.map { ($0.id, $0) }); byID = known
        lines = try file.lines.map { line in
            RailLine(id: "rail:" + line.id, operatorID: line.operatorID, name: line.name, englishName: line.englishName, color: line.color,
                tracks: try line.tracks.map { row in
                    guard row.count == 3, known["rail:" + row[0]] != nil, known["rail:" + row[1]] != nil else { throw FeedError.invalid("Rail track") }
                    let path = Coordinate.polyline(row[2])
                    guard path.count >= 2 else { throw FeedError.invalid("Rail track") }
                    return RailLine.Track(from: "rail:" + row[0], to: "rail:" + row[1], coordinates: path, length: zip(path, path.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) })
                })
        }
        var walks: [String: [(to: String, seconds: Double)]] = [:]
        for t in file.transfers {
            walks["rail:" + t.from, default: []].append(("rail:" + t.to, t.seconds)); walks["rail:" + t.to, default: []].append(("rail:" + t.from, t.seconds))
        }
        self.walks = walks
        var near: [String: [(to: String, line: Int, track: Int, forward: Bool)]] = [:]
        for (l, line) in lines.enumerated() {
            for (t, track) in line.tracks.enumerated() {
                near[track.from, default: []].append((track.to, l, t, true)); near[track.to, default: []].append((track.from, l, t, false))
            }
        }
        self.near = near
        let fast = file.thsrFares.stations.count
        guard [file.thsrFares.reserved, file.thsrFares.unreserved, file.thsrFares.business].allSatisfy({ $0.count == fast && $0.allSatisfy { $0.count == fast } }) else { throw FeedError.invalid("THSR fares") }
        thsrIndex = Dictionary(uniqueKeysWithValues: file.thsrFares.stations.enumerated().map { ("rail:" + $0.element, $0.offset) })
        thsr = (file.thsrFares.reserved, file.thsrFares.unreserved, file.thsrFares.business)
        let count = file.traFares.stations.count
        traIndex = Dictionary(uniqueKeysWithValues: file.traFares.stations.enumerated().map { ("rail:" + $0.element, $0.offset) })
        tra = try ["express": file.traFares.express, "chuKuang": file.traFares.chuKuang, "local": file.traFares.local].mapValues { data in
            guard data.count == count * (count - 1) else { throw FeedError.invalid("TRA fares") }
            let bytes = [UInt8](data)
            return stride(from: 0, to: bytes.count, by: 2).map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 }
        }
    }
    public func station(_ id: String) -> RailStation? { byID[id] }
    /// The walk from one railway's station to the other's, both sets of gates included.
    public func walks(from id: String) -> [(to: String, seconds: Double)] { walks[id] ?? [] }
    /// The adult fare in NT$: a reserved standard seat on the high-speed line, the train type's fare on TRA.
    public func fare(from: String, to: String, kind: RailTrainKind, unreserved: Bool = false) -> Int? {
        if kind == .hsr {
            guard let a = thsrIndex[from], let b = thsrIndex[to] else { return nil }
            let price = (unreserved ? thsr.unreserved : thsr.reserved)[a][b]; return price > 0 ? price : nil
        }
        guard let first = traIndex[from], let second = traIndex[to], first != second else { return nil }
        let i = min(first, second), j = max(first, second), n = traIndex.count
        let index = i * (2 * n - i - 1) / 2 + j - i - 1
        let table: String
        switch kind {
        case .taroko, .puyuma, .emu3000, .tzeChiang: table = "express"
        case .chuKuang: table = "chuKuang"
        default: table = "local"
        }
        guard let values = tra[table], values.indices.contains(index) else { return nil }
        return Int(values[index])
    }
    /// The track a train runs over between the stations it calls at, station by station.
    public func path(through ids: [String]) -> [Coordinate] {
        var result: [Coordinate] = []
        for (a, b) in zip(ids, ids.dropFirst()) {
            var piece = stretch(from: a, to: b)
            if piece.isEmpty, let from = byID[a]?.coordinate, let to = byID[b]?.coordinate { piece = [from, to] }
            result += result.isEmpty ? piece : Array(piece.dropFirst())
        }
        return result
    }
    private func stretch(from: String, to: String) -> [Coordinate] {
        steps(from: from, to: to).map { step -> [Coordinate] in
            let track = lines[step.line].tracks[step.track].coordinates; return step.forward ? track : track.reversed()
        }.reduce(into: []) { $0 += $0.isEmpty ? $1 : Array($1.dropFirst()) }
    }
    private typealias Step = (from: String, line: Int, track: Int, forward: Bool)
    /// The shortest way over the tracks, piece by piece.
    private func steps(from: String, to: String) -> [Step] {
        var best = [from: 0.0], before: [String: Step] = [:], open: Set<String> = [from], done = Set<String>()
        while let node = open.min(by: { (best[$0]!, $0) < (best[$1]!, $1) }) {
            open.remove(node); if node == to { break }
            done.insert(node)
            for link in near[node] ?? [] where !done.contains(link.to) {
                let cost = best[node]! + lines[link.line].tracks[link.track].length
                if cost < best[link.to] ?? .infinity { best[link.to] = cost; before[link.to] = (node, link.line, link.track, link.forward); open.insert(link.to) }
            }
        }
        var result: [Step] = [], node = to
        while node != from {
            guard let step = before[node] else { return [] }
            result.append(step); node = step.from
        }
        return result.reversed()
    }
    /// The track between two stops of a train, with the heights of the viaducts it runs over. `via` is the
    /// timetable's own word for the way between 竹南 and 彰化: 1 through the mountains, 2 along the coast.
    public func leg(from: String, to: String, via: Int = 0) -> TrackLeg? {
        var route = steps(from: from, to: to)
        let mountain = Self.mountain, coast = Self.coast
        if via == 1 || via == 2, route.contains(where: { $0.from == (via == 1 ? coast : mountain) }) {
            let way = via == 1 ? mountain : coast
            let other = steps(from: from, to: way) + steps(from: way, to: to)
            if !other.isEmpty { route = other }
        }
        guard !route.isEmpty else { return nil }
        var coordinates: [Coordinate] = [], spans: [TrackLeg.Span] = [], start = 0.0
        for step in route {
            let track = lines[step.line].tracks[step.track], points = step.forward ? track.coordinates : track.coordinates.reversed()
            coordinates += coordinates.isEmpty ? points : Array(points.dropFirst())
            if let profile = lines[step.line].profile {
                spans.append(.init(start: start, length: track.length, profile: profile,
                                   offset: lines[step.line].tracks.prefix(step.track).reduce(0) { $0 + $1.length }, forward: step.forward))
            }
            start += track.length
        }
        let line = RouteLine(coordinates: coordinates)
        return line.length > 0 ? TrackLeg(line: line, from: 0, to: line.length, spans: spans) : nil
    }
    /// 苗栗 and 大甲: one station on each of the two ways between 竹南 and 彰化.
    static let mountain = "rail:TRA:3160", coast = "rail:TRA:2200"
    /// Puts the stations with the others, for search, the map and saved places. They have no stops: trains
    /// are planned from the day's timetable.
    /// Bundled viaducts, each used only if it was measured along this very track.
    public func withLevels(_ levels: MetroLevels) -> RailNetwork {
        var copy = self
        for index in copy.lines.indices {
            guard let keyframes = levels.profiles[copy.lines[index].id], let end = keyframes.last?.first else { continue }
            let track = RouteLine(coordinates: copy.lines[index].coordinates)
            guard abs(track.length - end) < 50, let profile = MetroHeightProfile(keyframes: keyframes) else { continue }
            copy.lines[index].profile = profile
            copy.lines[index].pieces = profile.pieces(of: track, step: 40)
        }
        return copy
    }
    public func attach(to metadata: inout TransitMetadata) {
        metadata.rail = self
        for station in stations {
            let system = station.isHighSpeed ? "高鐵" : "台鐵"
            var value = Station(id: station.id, name: station.name, coordinate: station.coordinate, address: system, bearing: "", stopIDs: [])
            value.englishName = station.englishName; value.mode = station.mode
            value.searchNames = [system + station.name, station.name + "車站", system + station.name + "站", station.name + "火車站", station.englishName + (station.isHighSpeed ? " HSR" : "")]
            metadata.stations[value.id] = value
        }
    }
}

extension Coordinate {
    /// Google's encoded polyline at 1e-5 degrees.
    static func polyline(_ text: String) -> [Coordinate] {
        var result: [Coordinate] = [], values = [0, 0], axis = 0, shift = 0, current = 0
        for byte in text.utf8 {
            let bits = Int(byte) - 63
            guard bits >= 0, shift < 40 else { return [] }
            current |= (bits & 31) << shift; shift += 5
            guard bits < 32 else { continue }
            values[axis] += current & 1 == 1 ? ~(current >> 1) : current >> 1
            if axis == 1 { result.append(Coordinate(latitude: Double(values[0]) / 1e5, longitude: Double(values[1]) / 1e5)) }
            axis = 1 - axis; shift = 0; current = 0
        }
        return result
    }
}

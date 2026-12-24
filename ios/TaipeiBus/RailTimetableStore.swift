import CryptoKit
import Foundation
import TransitCore

/// The TRA and high-speed timetables, one file per service day (rail-timetables.yml publishes four weeks
/// ahead). The coming week is kept on the phone, so trains are planned without a connection too.
actor RailTimetableStore {
    static let shared = RailTimetableStore()
    private struct Manifest: Codable {
        struct Day: Codable { let bytes: Int; let sha256: String }
        let schema: Int; let generatedAt: String; let days: [String: Day]
    }
    private static let release = "https://github.com/rio10255254/TaipeiBus/releases/download/travel-time-data/"
    private let directory: URL
    private let fetch: @Sendable (URL) async -> Data?
    private var tables: [String: RailTimetable] = [:]
    private var planner: (key: String, value: RailPlanner)?
    private var refreshing: Task<Void, Never>?

    init(directory: URL? = nil, fetch: (@Sendable (URL) async -> Data?)? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("RailTimetables", isDirectory: true)
        self.fetch = fetch ?? { url in
            var request = URLRequest(url: url); request.timeoutInterval = 12; request.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (bytes, response) = try? await URLSession.shared.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return bytes
        }
    }
    private func file(_ day: String) -> URL { directory.appendingPathComponent("rail-\(day).json.gz") }
    private var manifestFile: URL { directory.appendingPathComponent("manifest.json") }
    private func manifest() -> Manifest? { (try? Data(contentsOf: manifestFile)).flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) } }

    /// Fetches what changed among the coming days; asks at most every six hours unless forced.
    func refresh(force: Bool = false, at date: Date = Date()) async {
        if let refreshing { return await refreshing.value }
        let checked = (try? FileManager.default.attributesOfItem(atPath: manifestFile.path))?[.modificationDate] as? Date
        let coming = (0..<7).map { RailTimetable.day(date, offset: $0) }
        if !force, let checked, date.timeIntervalSince(checked) < 6 * 3_600, FileManager.default.fileExists(atPath: file(coming[0]).path) { return }
        let task = Task { await self.download(coming) }
        refreshing = task; await task.value; refreshing = nil
        // Yesterday's trains still run after midnight; older days are over.
        let oldest = "rail-" + RailTimetable.day(date, offset: -1)
        for url in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        where url.lastPathComponent.hasPrefix("rail-") && url.lastPathComponent < oldest { try? FileManager.default.removeItem(at: url) }
    }
    private func download(_ days: [String]) async {
        guard let url = URL(string: Self.release + "rail-manifest.json"), let bytes = await fetch(url), bytes.count <= 65_536,
              let manifest = try? JSONDecoder().decode(Manifest.self, from: bytes), manifest.schema == 1 else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? bytes.write(to: manifestFile, options: .atomic)
        for day in days { _ = await install(day, manifest: manifest) }
    }
    /// The day's file, downloaded when the published one differs from the copy here; nil when it does not check out.
    private func install(_ day: String, manifest: Manifest) async -> Bool {
        guard let expected = manifest.days[day] else { return false }
        func matches(_ data: Data) -> Bool {
            data.count == expected.bytes && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == expected.sha256
        }
        if let kept = try? Data(contentsOf: file(day)), matches(kept) { return true }
        guard let url = URL(string: Self.release + "rail-\(day).json.gz"), let bytes = await fetch(url), matches(bytes),
              let table = try? RailTimetable(data: try Gzip.inflate(bytes)), table.day == day else { return false }
        try? bytes.write(to: file(day), options: .atomic)
        tables[day] = table; planner = nil
        return true
    }
    private func table(_ day: String) async -> RailTimetable? {
        if let table = tables[day] { return table }
        if !FileManager.default.fileExists(atPath: file(day).path) {
            // A day further ahead than the kept week, or the first use.
            if manifest()?.days[day] == nil { await refresh(force: true) }
            if let manifest = manifest() { _ = await install(day, manifest: manifest) }
        }
        guard let bytes = try? Data(contentsOf: file(day)), let table = try? RailTimetable(data: try Gzip.inflate(bytes)), table.day == day else { return nil }
        if tables.count >= 6 { tables.removeAll() }
        tables[day] = table
        return table
    }
    /// The next trains of one station: the rest of its day, and the morning after once the evening is thin.
    func departures(from stationID: String, after date: Date, limit: Int = 60) async -> [RailDeparture] {
        var found: [RailDeparture] = []
        for offset in [-1, 0, 1] where offset != 1 || found.count < 12 {
            if offset == -1, BusServiceWindow.secondsOfDay(at: date) > 5 * 3_600 { continue }
            if let table = await table(RailTimetable.day(date, offset: offset)) { found += table.departures(from: stationID, after: date) }
        }
        return Array(found.sorted { $0.departure < $1.departure }.prefix(limit))
    }
    /// The timetables of the trains running at `date`; the evening before still runs after midnight.
    func tables(at date: Date) async -> [RailTimetable] {
        var found: [RailTimetable] = []
        for offset in BusServiceWindow.secondsOfDay(at: date) < 4 * 3_600 ? [-1, 0] : [0] {
            if let table = await table(RailTimetable.day(date, offset: offset)) { found.append(table) }
        }
        return found
    }
    /// Every train around `date`: its day, with the evening before or the next morning when the trip may reach them.
    func planner(network: RailNetwork, at date: Date) async -> RailPlanner? {
        guard !network.stations.isEmpty else { return nil }
        let hour = Int(BusServiceWindow.secondsOfDay(at: date) / 3_600)
        let days = [hour < 5 ? -1 : nil, 0, hour >= 15 ? 1 : nil].compactMap { $0 }.map { RailTimetable.day(date, offset: $0) }
        let key = days.joined(separator: "|")
        if let planner, planner.key == key { return planner.value }
        var found: [RailTimetable] = []
        for day in days { if let table = await table(day) { found.append(table) } }
        let today = RailTimetable.day(date)
        guard found.contains(where: { $0.day == today }) else { return nil }
        let value = RailPlanner(network: network, timetables: found)
        if found.count == days.count { planner = (key, value) }
        return value
    }
}

/// The moment the scheduled trains are drawn for: now, except in the interface checks, which run at any hour.
enum ScheduleClock {
#if DEBUG
    static let shift: TimeInterval = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "--preview-train-hour"), arguments.indices.contains(at + 1), let hour = Double(arguments[at + 1]) else { return 0 }
        return hour * 3_600 - BusServiceWindow.secondsOfDay(at: Date())
    }()
    static var now: Date { Date().addingTimeInterval(shift) }
#else
    static var now: Date { Date() }
#endif
}

/// The trains running by the timetable, worked out off the main thread.
actor ScheduleStore {
    static let shared = ScheduleStore()
    private var board: (key: String, value: ScheduleBoard, complete: Bool, builtAt: Date)?

    func running(metro: MetroNetwork, rail: RailNetwork, at date: Date) async -> [RunningTrain] {
        let early = BusServiceWindow.secondsOfDay(at: date) < 4 * 3_600
        let days = early ? [date.addingTimeInterval(-86_400), date] : [date]
        let key = ([metro.generatedAt, String(metro.heightProfiles.count), String(rail.stations.count)] + days.map { RailTimetable.day($0) }).joined(separator: "|")
        // Without the railways' timetable the metros still run; it is asked for again every few minutes.
        if let board, board.key == key, board.complete || date.timeIntervalSince(board.builtAt) < 300 { return board.value.running(at: date) }
        let tables = rail.stations.isEmpty ? [] : await RailTimetableStore.shared.tables(at: date)
        let value = ScheduleBoard(metro: metro, rail: rail, timetables: tables, days: days)
        board = (key, value, tables.contains { $0.day == RailTimetable.day(date) }, date)
        return value.running(at: date)
    }
}

enum Gzip {
    /// Plain data passes through unchanged.
    static func inflate(_ data: Data) throws -> Data {
        guard data.starts(with: [0x1f, 0x8b]) else { return data }
        var output: UnsafeMutablePointer<UInt8>?
        var length = 0
        let status = data.withUnsafeBytes { bytes in
            TaipeiBusInflateGzip(bytes.bindMemory(to: UInt8.self).baseAddress, data.count, &output, &length)
        }
        guard status == 0, let output else { throw FeedError.invalid(AppText.text("壓縮來源")) }
        defer { TaipeiBusFreeBytes(output) }
        return Data(bytes: output, count: length)
    }
}

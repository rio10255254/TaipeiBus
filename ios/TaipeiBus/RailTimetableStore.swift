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
    private var refreshedAt: Date?
    private var asking: Task<Void, Never>?
    private var installing: [String: Task<Bool, Never>] = [:]
    /// Grows when a day's timetable is replaced by a newer one.
    private(set) var revision = 0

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

    /// Fetches what changed among the coming days; asks at most every six hours once the week is here.
    func refresh(at date: Date = Date()) async {
        if let refreshing { return await refreshing.value }
        if let refreshedAt, abs(date.timeIntervalSince(refreshedAt)) < 1_800 { return }
        let checked = (try? FileManager.default.attributesOfItem(atPath: manifestFile.path))?[.modificationDate] as? Date
        let coming = (0..<7).map { RailTimetable.day(date, offset: $0) }, known = manifest()
        let whole = coming.allSatisfy { known?.days[$0] == nil || keeps($0) }
        if let checked, date.timeIntervalSince(checked) < 6 * 3_600, whole { return }
        refreshedAt = date
        let task = Task {
            await self.askManifest()
            guard let manifest = self.manifest() else { return }
            for day in coming { _ = await self.install(day, manifest: manifest) }
        }
        refreshing = task; await task.value; refreshing = nil
        // Yesterday's trains still run after midnight; older days are over.
        let oldest = "rail-" + RailTimetable.day(date, offset: -1)
        for url in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        where url.lastPathComponent.hasPrefix("rail-") && url.lastPathComponent < oldest { try? FileManager.default.removeItem(at: url) }
    }
    private func askManifest() async {
        if let asking { return await asking.value }
        let task = Task {
            guard let url = URL(string: Self.release + "rail-manifest.json"), let bytes = await self.fetch(url), bytes.count <= 65_536,
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: bytes), manifest.schema == 1 else { return }
            try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
            try? bytes.write(to: self.manifestFile, options: .atomic)
        }
        asking = task; await task.value; asking = nil
    }
    private func keeps(_ day: String) -> Bool { tables[day] != nil || FileManager.default.fileExists(atPath: file(day).path) }
    /// Whether the trains at `date` can be told without a download.
    func keeps(at date: Date) -> Bool { days(at: date).allSatisfy(keeps) }
    private func install(_ day: String, manifest: Manifest) async -> Bool {
        if let task = installing[day] { return await task.value }
        let task = Task { await self.fetchDay(day, manifest: manifest) }
        installing[day] = task
        let done = await task.value
        installing[day] = nil
        return done
    }
    /// The day's file, downloaded when the published one differs from the copy here; nil when it does not check out.
    private func fetchDay(_ day: String, manifest: Manifest) async -> Bool {
        guard let expected = manifest.days[day] else { return false }
        func matches(_ data: Data) -> Bool {
            data.count == expected.bytes && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == expected.sha256
        }
        if let kept = try? Data(contentsOf: file(day)), matches(kept) { return true }
        guard let url = URL(string: Self.release + "rail-\(day).json.gz"), let bytes = await fetch(url), matches(bytes),
              let table = try? RailTimetable(data: try Gzip.inflate(bytes)), table.day == day else { return false }
        if keeps(day) { revision += 1 }
        try? bytes.write(to: file(day), options: .atomic)
        tables[day] = table; planner = nil
        return true
    }
    private func table(_ day: String) async -> RailTimetable? {
        if let table = tables[day] { return table }
        if !FileManager.default.fileExists(atPath: file(day).path) {
            // A day further ahead than the kept week, or the first use: this day only, the rest of the week can wait.
            if manifest()?.days[day] == nil { await askManifest() }
            var done = false
            if let manifest = manifest() { done = await install(day, manifest: manifest) }
            // A list kept for hours may describe a file published anew since, and one lost request is no verdict:
            // the list is asked for again, and the day once more.
            if !done, !Task.isCancelled {
                await askManifest()
                if let manifest = manifest() { _ = await install(day, manifest: manifest) }
            }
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
        for day in days(at: date) { if let table = await table(day) { found.append(table) } }
        return found
    }
    private func days(at date: Date) -> [String] {
        (BusServiceWindow.secondsOfDay(at: date) < 4 * 3_600 ? [-1, 0] : [0]).map { RailTimetable.day(date, offset: $0) }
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

    /// `more` is true while the railways' trains are still to come: the metros do not wait for that download.
    func running(metro: MetroNetwork, rail: RailNetwork, at date: Date, news: [String: LiveTrainNews] = [:]) async -> (trains: [RunningTrain], more: Bool) {
        let early = BusServiceWindow.secondsOfDay(at: date) < 4 * 3_600, store = RailTimetableStore.shared
        let days = early ? [date.addingTimeInterval(-86_400), date] : [date]
        let key = await ([metro.generatedAt, String(metro.heightProfiles.count), String(rail.stations.count), String(store.revision)] + days.map { RailTimetable.day($0) }).joined(separator: "|")
        // Without the railways' timetable the metros still run; it is asked for again every few minutes.
        if let board, board.key == key, board.complete || date.timeIntervalSince(board.builtAt) < 300 { return (board.value.running(at: date, news: news), false) }
        if board == nil, !rail.stations.isEmpty, !(await store.keeps(at: date)) {
            let value = ScheduleBoard(metro: metro, rail: rail, timetables: [], days: days)
            board = (key, value, false, .distantPast)
            return (value.running(at: date, news: news), true)
        }
        let tables = rail.stations.isEmpty ? [] : await store.tables(at: date)
        let value = ScheduleBoard(metro: metro, rail: rail, timetables: tables, days: days)
        board = (key, value, tables.contains { $0.day == RailTimetable.day(date) }, date)
        return (value.running(at: date, news: news), false)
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

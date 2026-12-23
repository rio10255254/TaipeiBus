import Foundation

public struct RailCall: Equatable, Sendable {
    public let stationID: String
    /// Minutes after the service day's midnight; past 1440 for a train that runs into the next day.
    public let arrival: Int
    public let departure: Int
}
public struct RailTrain: Identifiable, Sendable {
    public var id: String { operatorID + ":" + number }
    public let operatorID: String
    public let number: String
    public let kind: RailTrainKind
    /// 1 mountain line, 2 coast line, 0 where it does not apply.
    public let via: Int
    /// Sold by seat: a rider needs a ticket for this very train.
    public let reserved: Bool
    public let calls: [RailCall]
    /// 「121」: riders know the number without its leading zeros.
    public var shownNumber: String { number.drop { $0 == "0" }.isEmpty ? number : String(number.drop { $0 == "0" }) }
}

/// One line of a station's departure board.
public struct RailDeparture: Identifiable, Sendable {
    public var id: String { train.id + "@" + String(Int(departure.timeIntervalSince1970)) }
    public let train: RailTrain
    public let departure: Date
    public let terminusID: String
}

/// Every TRA and high-speed train of one service day, as published by the operators (rail_timetable.py).
public struct RailTimetable: Sendable {
    /// The service day, `2026-12-25`.
    public let day: String
    public let midnight: Date
    public let generatedAt: String
    public let trains: [RailTrain]

    public init(data: Data) throws {
        guard let file = try JSONSerialization.jsonObject(with: data) as? [String: Any], file["schema"] as? Int == 1,
              let day = file["date"] as? String, let midnight = Self.midnight(day), let stations = file["stations"] as? [String],
              let rows = file["trains"] as? [[Any]], stations.count <= 400, rows.count <= 3_000 else { throw FeedError.invalid("Rail timetable") }
        self.day = day; self.midnight = midnight; generatedAt = file["generatedAt"] as? String ?? ""
        let ids = stations.map { "rail:" + $0 }
        trains = try rows.map { row in
            guard row.count == 6, let operatorID = row[0] as? String, let number = row[1] as? String, let kind = (row[2] as? String).flatMap(RailTrainKind.init(rawValue:)),
                  let via = row[3] as? Int, let reserved = row[4] as? Int, let flat = row[5] as? [Int], flat.count >= 6, flat.count % 3 == 0 else { throw FeedError.invalid("Rail train") }
            var clock = 0
            let calls = try stride(from: 0, to: flat.count, by: 3).map { i -> RailCall in
                guard ids.indices.contains(flat[i]), flat[i + 1] >= 0, flat[i + 2] >= 0 else { throw FeedError.invalid("Rail call") }
                let arrival = clock + flat[i + 1]; clock = arrival + flat[i + 2]
                return RailCall(stationID: ids[flat[i]], arrival: arrival, departure: clock)
            }
            guard clock < 2_880 else { throw FeedError.invalid("Rail call") }
            return RailTrain(operatorID: operatorID, number: number, kind: kind, via: via, reserved: reserved != 0, calls: calls)
        }
    }
    /// The trains leaving a station from a moment on, in the order they leave.
    public func departures(from stationID: String, after date: Date) -> [RailDeparture] {
        let start = date.timeIntervalSince(midnight) / 60
        return trains.compactMap { train in
            guard let index = train.calls.firstIndex(where: { $0.stationID == stationID }), index < train.calls.count - 1,
                  Double(train.calls[index].departure) >= start else { return nil }
            return RailDeparture(train: train, departure: midnight.addingTimeInterval(Double(train.calls[index].departure) * 60), terminusID: train.calls.last!.stationID)
        }.sorted { $0.departure == $1.departure ? $0.id < $1.id : $0.departure < $1.departure }
    }
    static let calendar: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Taipei")!; return c }()
    static func midnight(_ day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
    /// The service day a moment falls in by the calendar: `2026-12-25`.
    public static func day(_ date: Date, offset: Int = 0) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: calendar.date(byAdding: .day, value: offset, to: date) ?? date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

/// A train as a rider takes it: which one, and when it leaves and arrives at each stop of the ride.
public struct RailRun: Sendable, Equatable {
    public let operatorID: String
    public let number: String
    public let kind: RailTrainKind
    public let via: Int
    public let reserved: Bool
    /// The adult fare of this ride in NT$.
    public var fare: Int?
    public let arrivals: [Date]
    public let departures: [Date]
    public var departure: Date { departures.first! }
    public var arrival: Date { arrivals.last! }
    public var seconds: Double { arrival.timeIntervalSince(departure) }
    /// 「高鐵 121」, 「自強3000 125」, 「區間車」 with its number.
    public var title: String { kind.localizedName + " " + number }
    /// The timetable as BoardingTime reads it: this departure and no other, in minutes of the day of `date`.
    public func service(at date: Date) -> BusDayService {
        let midnight = RailTimetable.calendar.startOfDay(for: date)
        return BusDayService(departures: [Int((departure.timeIntervalSince(midnight) / 60).rounded(.down))])
    }
}

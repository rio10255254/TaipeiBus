import Foundation

/// What rides cost on a timetabled city's buses, by stop of boarding and leaving (release/build-city-fares.py).
public struct CityBusFares: Decodable, Sendable, Equatable {
    /// One direction: a price throughout, no price at all, or rows of 「from this stop on it costs so much」.
    enum Way: Decodable, Sendable, Equatable {
        case flat(Int)
        case table(rows: [String], at: [Int])
        private struct Table: Decodable { let rows: [String]; let at: [Int] }
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let price = try? value.decode(Int.self) { self = .flat(price) }
            else if (try? value.decode(String.self)) == "free" { self = .flat(0) }
            else { let table = try value.decode(Table.self); self = .table(rows: table.rows, at: table.at) }
        }
    }
    let routes: [String: [String: Way]]

    /// The full fare between two places in a direction, counted from 1. `exact` is false where only the least it can be is known.
    func price(route: String, direction: String, from: Int, to: Int) -> (price: Int, exact: Bool)? {
        guard from >= 1, to > from, let way = routes[route]?[direction] else { return nil }
        switch way {
        case .flat(let price): return (abs(price), price >= 0)
        case .table(let rows, let at):
            guard at.indices.contains(from - 1), rows.indices.contains(at[from - 1]) else { return nil }
            var price = 0
            for step in rows[at[from - 1]].split(separator: " ") {
                let parts = step.split(separator: ":")
                guard parts.count == 2, let first = Int(parts[0]), let value = Int(parts[1]), first <= to else { break }
                price = value
            }
            return price == 0 ? nil : (abs(price), price > 0)
        }
    }
}

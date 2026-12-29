import Foundation

/// The order of a list that goes on improving while somebody reads it: what is there keeps its place, so a
/// finger on its way down lands on the row it was aimed at.
public enum SteadyOrder {
    /// `kind` is what the rider would call the same choice: the same lines, though from another stop.
    public struct Entry: Equatable, Sendable {
        public let id: String, kind: String
        public init(id: String, kind: String) { self.id = id; self.kind = kind }
    }
    /// `ranked` in the places its members already have in `shown`. A choice that is gone leaves its place to the
    /// same one in its new form, then to the best of the new ones; the rest of the new ones follow at the end.
    public static func arrange(_ ranked: [Entry], after shown: [Entry]) -> [Entry] {
        let present = Dictionary(ranked.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let old = Set(shown.map(\.id))
        var fresh = ranked.filter { !old.contains($0.id) }
        var places = shown.map { present[$0.id] }
        for index in places.indices where places[index] == nil {
            guard let same = fresh.firstIndex(where: { $0.kind == shown[index].kind }) else { continue }
            places[index] = fresh.remove(at: same)
        }
        for index in places.indices where places[index] == nil && !fresh.isEmpty { places[index] = fresh.removeFirst() }
        return places.compactMap { $0 } + fresh
    }
    /// Whether any row is now where another one was: only then can a tap reach the wrong one.
    public static func moved(from shown: [Entry], to next: [Entry]) -> Bool {
        zip(shown, next).contains { $0.id != $1.id }
    }
}

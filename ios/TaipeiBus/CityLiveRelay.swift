import Foundation
import TransitCore

/// Asks the shared relay for live arrivals outside Taipei and for the railway's delays. Everyone shares one free
/// account's calls, so a phone asks only for the stop somebody is waiting at, and not again before the answer is old.
/// Whatever goes wrong, the timetables stay as they are.
actor CityLiveRelay {
    static let shared = CityLiveRelay()
    /// Kept short of the two minutes an arrival is believed for.
    private static let pause: TimeInterval = 55
    private var askedAt: [CityLiveQuestion: Date] = [:]
    private var silentUntil = Date.distantPast
    /// Refusals in a row. The account may ask only a few times a minute, so the first is likely over in moments;
    /// when they go on, the day's or the month's calls are spent.
    private var refusals = 0

    func answer(_ question: CityLiveQuestion) async -> Data? {
        let now = Date()
        guard now >= silentUntil, now.timeIntervalSince(askedAt[question] ?? .distantPast) >= (question == .railway ? 2 : 1) * Self.pause,
              let url = AssistantServer.baseURL.flatMap(question.url(base:)) else { return nil }
        askedAt = askedAt.filter { now.timeIntervalSince($0.value) < 600 }
        askedAt[question] = now
        var request = URLRequest(url: url)
        request.timeoutInterval = 12; request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request), let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        if status == 200 { refusals = 0; return data }
        let reason = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String
        // Not there: no use asking at the next stop either.
        if status == 404 || reason == "not_configured" { silentUntil = Date().addingTimeInterval(1_800) }
        else if reason == "spent" {
            refusals += 1; askedAt[question] = nil
            silentUntil = Date().addingTimeInterval(min(900, 15 * pow(2, Double(min(refusals, 8)))))
        } else if reason == "busy" { askedAt[question] = now.addingTimeInterval(10 - Self.pause) } // Somebody else's answer is on its way.
        return nil
    }
}

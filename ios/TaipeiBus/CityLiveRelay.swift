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

    func answer(_ question: CityLiveQuestion) async -> Data? {
        let now = Date()
        guard now >= silentUntil, now.timeIntervalSince(askedAt[question] ?? .distantPast) >= (question == .railway ? 2 : 1) * Self.pause,
              let url = AssistantServer.baseURL.flatMap(question.url(base:)) else { return nil }
        askedAt = askedAt.filter { now.timeIntervalSince($0.value) < 600 }
        askedAt[question] = now
        var request = URLRequest(url: url)
        request.timeoutInterval = 12; request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request), let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        if status == 200 { return data }
        let reason = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String
        // Not there, or the month's calls are spent: no use asking at the next stop either.
        if status == 404 || reason == "not_configured" { silentUntil = Date().addingTimeInterval(1_800) }
        else if reason == "spent" { silentUntil = Date().addingTimeInterval(180) }
        return nil
    }
}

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
    private var patience = RelayPatience()

    func answer(_ question: CityLiveQuestion) async -> Data? {
        let now = Date()
        guard patience.mayAsk(at: now), now.timeIntervalSince(askedAt[question] ?? .distantPast) >= (question == .railway ? 2 : 1) * Self.pause,
              let url = AssistantServer.baseURL.flatMap(question.url(base:)) else { return nil }
        askedAt = askedAt.filter { now.timeIntervalSince($0.value) < 600 }
        askedAt[question] = now
        var request = URLRequest(url: url)
        request.timeoutInterval = 12; request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request), let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        if status == 200 { patience.heard(.answer, at: Date()); return data }
        let reason = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String
        if status == 404 || reason == "not_configured" { patience.heard(.absent, at: Date()) }
        else if reason == "spent" { patience.heard(.spent, at: Date()); askedAt[question] = nil }
        else if reason == "busy" { askedAt[question] = now.addingTimeInterval(10 - Self.pause) } // Somebody else's answer is on its way.
        else { patience.heard(.trouble, at: Date()) }
        return nil
    }
}

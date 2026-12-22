import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Keep a small map label near its pin without covering controls or the pin itself.
public enum MapLabelPlacement {
    public static func frame(anchor: CGPoint, size: CGSize, inside bounds: CGRect, avoiding obstacles: [CGRect] = [], anchorArea: CGRect? = nil) -> CGRect {
        guard !bounds.isEmpty, anchor.x.isFinite, anchor.y.isFinite, size.width.isFinite, size.height.isFinite else { return .zero }
        let width = min(max(1, size.width), bounds.width), height = min(max(1, size.height), bounds.height)
        let gap: CGFloat = 18
        let target = anchorArea ?? CGRect(origin:anchor,size:.zero)
        let origins = [CGPoint(x: anchor.x - width / 2, y: target.minY - height - gap),
            CGPoint(x: anchor.x - width / 2, y: target.maxY + gap),
            CGPoint(x: target.maxX + gap, y: anchor.y - height / 2),
            CGPoint(x: target.minX - width - gap, y: anchor.y - height / 2)]
        // Each place is also tried with the card pushed clear of the controls down the side of the map.
        let limits = [bounds.maxX - width] + obstacles.map { $0.minX - width - 6 }.filter { $0 >= bounds.minX }
        let candidates: [(index: Int, origin: CGPoint, limit: CGFloat)] = origins.enumerated().flatMap { entry in
            limits.map { (index: entry.offset, origin: entry.element, limit: $0) }
        }
        return candidates.map { candidate -> (CGRect, CGFloat) in
            let (index, origin, limit) = candidate
            let x = min(limit, bounds.maxX - width, max(bounds.minX, origin.x))
            let y = min(bounds.maxY - height, max(bounds.minY, origin.y))
            let frame = CGRect(x: x, y: y, width: width, height: height)
            let adjusted = hypot(x - origin.x, y - origin.y)
            let reserved = obstacles + (anchorArea.map { [$0] } ?? [])
            let overlap = reserved.reduce(CGFloat.zero) { total, obstacle in
                let intersection = frame.intersection(obstacle)
                return total + (intersection.isNull ? 0 : intersection.width * intersection.height)
            }
            return (frame, adjusted * 2 + CGFloat(index) * 4 + overlap * 10 + (frame.contains(anchor) ? 10_000 : 0))
        }.min { $0.1 < $1.1 }!.0
    }
}

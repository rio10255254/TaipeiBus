import Foundation

extension TrainStyle {
    /// How briskly it gathers speed and brakes, in m/s² averaged over the whole ramp; the peak is half as much again.
    public var acceleration: Double {
        switch self {
        case .wenhu: 0.8
        case .taipei, .circular, .sanying, .kaohsiung, .taichung, .airportCommuter, .airportExpress: 0.75
        case .kaohsiungTram, .danhai, .ankeng: 0.7
        case .commuter: 0.5
        case .tilting: 0.45
        case .express3000, .express: 0.4
        case .highSpeed: 0.33
        case .coach: 0.25
        }
    }
    /// The fastest it runs in service, in m/s.
    public var topSpeed: Double {
        switch self {
        case .highSpeed: 300 / 3.6
        case .tilting, .express3000, .express: 130 / 3.6
        case .commuter, .coach: 110 / 3.6
        case .taipei, .circular, .sanying, .kaohsiung, .taichung, .wenhu: 80 / 3.6
        case .kaohsiungTram: 50 / 3.6
        case .danhai, .ankeng: 70 / 3.6
        case .airportCommuter, .airportExpress: 100 / 3.6
        }
    }
    /// The speed its track is banked for, in m/s, and the steepest lean in degrees: the track's own bank, plus
    /// the body's tilt on 太魯閣 and 普悠瑪. Trams run on level streets.
    var banking: (speed: Double, limit: Double) {
        switch self {
        case .wenhu, .circular, .sanying: (14, 4)
        case .taipei, .kaohsiung, .taichung: (17, 4.5)
        case .airportCommuter, .airportExpress: (22, 4.5)
        case .kaohsiungTram, .danhai, .ankeng: (0, 0)
        case .highSpeed: (75, 7)
        case .tilting: (34, 8)
        case .commuter, .express3000, .express, .coach: (26, 4.5)
        }
    }
}

public enum TrainPhysics {
    /// `elapsed` seconds into a run of `length` metres that takes `duration`: how far, and how fast. Speed
    /// builds up and falls away along an S, so neither the start nor the stop has a jolt, and the train
    /// runs just as fast in between as it has to for arriving on time.
    public static func run(_ elapsed: Double, duration: Double, length: Double, style: TrainStyle) -> (distance: Double, speed: Double) {
        guard duration > 0, length > 0 else { return (elapsed > 0 ? max(0, length) : 0, 0) }
        let t = max(0, min(duration, elapsed))
        // A hop too quick for this train is still arrived at on time, pulling harder.
        func steady(_ acceleration: Double) -> Double {
            let spare = duration * duration - 4 * length / acceleration
            return spare > 0 ? acceleration * (duration - spare.squareRoot()) / 2 : 2 * length / duration
        }
        var top = steady(style.acceleration)
        if top > style.topSpeed { top = max(style.topSpeed, steady(style.acceleration * 1.7)) }
        let ramp = duration - length / top
        func starting(_ t: Double) -> (Double, Double) {
            let u = t / ramp; return (top * ramp * (u * u * u - u * u * u * u / 2), top * u * u * (3 - 2 * u))
        }
        if t < ramp { let (d, v) = starting(t); return (d, v) }
        if t > duration - ramp { let (d, v) = starting(duration - t); return (length - d, v) }
        return (top * (t - ramp / 2), top)
    }
    /// How far the doors stand open, 0 to 1: a moment after the stop, and shut again before leaving.
    public static func doors(sinceArrival: Double, untilDeparture: Double) -> Double {
        let open = min((sinceArrival - 1) / doorSeconds, (untilDeparture - 2) / doorSeconds)
        return eased(open)
    }
    static let doorSeconds = 2.2
    static func eased(_ t: Double) -> Double { let u = max(0, min(1, t)); return u * u * (3 - 2 * u) }
}

/// One car of a train on its own bit of track.
public struct TrainCarPose: Sendable {
    public let coordinate: Coordinate
    /// Degrees: the way it points, nose up on a climb, and leaning to its right in a right-hand curve.
    public let heading: Double, pitch: Double, roll: Double
    public let elevation: Double

    /// A car stands on its two bogies, so it turns into a curve bit by bit and takes the slope under it.
    /// `track` gives a point of the train's own track, in metres ahead of the train's middle.
    public static func at(_ offset: Double, wheelbase: Double, style: TrainStyle, reversed: Bool = false, on track: (Double) -> VehiclePose?) -> TrainCarPose? {
        guard let front = track(offset + wheelbase / 2), let back = track(offset - wheelbase / 2) else { return nil }
        let apart = back.coordinate.distance(to: front.coordinate), forward = apart > 1 ? back.coordinate.bearing(to: front.coordinate) : front.heading
        var roll = 0.0
        let banking = style.banking
        if banking.limit > 0 {
            // The bend is measured over about three seconds of travel: the bank comes and goes as gently as the
            // track's does, and a corner in the map's line does not make the car lurch.
            let reach = max(28, banking.speed * 1.5)
            if let far = track(offset + reach), let middle = track(offset), let near = track(offset - reach) {
                let a = near.coordinate.distance(to: middle.coordinate), b = middle.coordinate.distance(to: far.coordinate)
                if a > reach / 2, b > reach / 2 {
                    let turn = turned(near.coordinate.bearing(to: middle.coordinate), middle.coordinate.bearing(to: far.coordinate)) * .pi / 180
                    let balance = atan(banking.speed * banking.speed * turn / ((a + b) / 2) / 9.81) * 180 / .pi
                    // Banked for most of the force; the rest is what a rider feels. It eases into the limit.
                    roll = banking.limit * tanh(balance * (style == .tilting ? 1 : 0.75) / banking.limit)
                }
            }
        }
        let pitch = apart > 1 ? atan((front.elevation - back.elevation) / apart) * 180 / .pi : 0
        return TrainCarPose(coordinate: back.coordinate.interpolate(to: front.coordinate, fraction: 0.5),
                            heading: (forward + (reversed ? 180 : 0)).truncatingRemainder(dividingBy: 360),
                            pitch: reversed ? -pitch : pitch, roll: reversed ? -roll : roll, elevation: (front.elevation + back.elevation) / 2)
    }
    static func turned(_ from: Double, _ to: Double) -> Double { (to - from + 540).truncatingRemainder(dividingBy: 360) - 180 }
}

/// A live train as it is drawn. Its reports jump about; the train does not: it catches up by running faster
/// and lets time pass by slowing down, never backwards, and leaves only once its doors are shut.
public struct TrainGlide: Sendable {
    public private(set) var along: Double
    public private(set) var speed: Double
    public private(set) var date: Date
    private var doorway: Double
    private var stood: Double
    /// 0 shut, 1 open.
    public var doors: Double { TrainPhysics.eased(doorway) }
    public var doorsMoving: Bool { doorway > 0 && doorway < 1 }

    public init(_ target: TrainTarget, at date: Date) {
        along = target.along; speed = target.speed; self.date = date
        stood = target.atPlatform ? 60 : 0; doorway = target.atPlatform && target.untilDeparture > 4 ? 1 : 0
    }
    /// The same train on a different description of its track.
    public mutating func move(to along: Double) { self.along = along }
    public mutating func advance(toward target: TrainTarget, at date: Date) {
        let passed = date.timeIntervalSince(self.date)
        guard passed > 0 else { return }
        // Out of sight for a while, or somewhere else altogether.
        guard passed < 3, abs(target.along - along) < 900 else { self = TrainGlide(target, at: date); return }
        let steps = max(1, Int((passed * 30).rounded(.up))), h = passed / Double(steps), pull = 1.3
        for step in 1...steps {
            let gap = target.along - target.speed * (passed - Double(step) * h) - along
            // As fast as the report says, and a little over to close the gap: no more than can be shed again in time.
            let extra = min(8, 0.35 * abs(gap), (pull * abs(gap)).squareRoot())
            let wanted = doorway > 0 ? 0 : max(0, target.speed + (gap < 0 ? -extra : extra))
            speed = max(0, speed + max(-pull * h, min(pull * h, wanted - speed)))
            along += speed * h
            stood = speed < 0.05 ? stood + h : 0
            let open = target.atPlatform && abs(gap) < 6 && stood > 0.8 && target.untilDeparture > TrainPhysics.doorSeconds + 1
            doorway = max(0, min(1, doorway + (open ? h : -h) / TrainPhysics.doorSeconds))
        }
        self.date = date
    }
}

/// Where the reports put a live train at a moment.
public struct TrainTarget: Sendable {
    /// Metres along its track, and metres a second.
    public let along: Double, speed: Double
    public let atPlatform: Bool
    /// Endless while nobody knows when it leaves.
    public let untilDeparture: Double
    public init(along: Double, speed: Double, atPlatform: Bool, untilDeparture: Double) {
        self.along = along; self.speed = speed; self.atPlatform = atPlatform; self.untilDeparture = untilDeparture
    }
}

import SwiftUI
import simd

// Pose math and drawing for the Gyro pane's 3D view. The orientation itself is
// tracked in the daemon (OrientationTracker.h); this file only shows it.
//
// Body frame: +X out of the Joy-Con's right edge, +Y out of its top, +Z out of
// its face. World frame: +X to the user's right, +Y away from the user (towards
// the screen), +Z up. Both are right-handed.

enum JoyConPose {
    struct Angles {
        var pitch: Double   // top edge up is positive
        var roll: Double    // right edge down is positive
        var yaw: Double     // turned left is positive, like the gyro's Z axis
    }

    /// Degrees. Pitch runs the full ±180°, so holding the Joy-Con upright (90°)
    /// is an ordinary pose: turning it there is yaw, leaning it there is roll.
    static func angles(of q: simd_quatd) -> Angles {
        let right = q.act(SIMD3(1, 0, 0))
        let top = q.act(SIMD3(0, 1, 0))
        let face = q.act(SIMD3(0, 0, 1))
        let degrees = 180.0 / Double.pi
        return Angles(pitch: atan2(top.z, face.z) * degrees,
                      roll: asin(max(-1, min(1, -right.z))) * degrees,
                      yaw: heading(of: q) * degrees)
    }

    /// Radians, left positive.
    static func heading(of q: simd_quatd) -> Double {
        let right = q.act(SIMD3(1, 0, 0))
        if hypot(right.x, right.y) > 0.01 { return atan2(right.y, right.x) }
        // Standing on its long edge: the right edge has no heading, the top does.
        let top = q.act(SIMD3(0, 1, 0))
        return atan2(-top.x, top.y)
    }

    /// The same pose with `heading` treated as straight ahead. Tilt is kept,
    /// because gravity makes that absolute.
    static func recentered(_ q: simd_quatd, heading: Double) -> simd_quatd {
        simd_quatd(angle: -heading, axis: SIMD3(0, 0, 1)) * q
    }
}

/// The heading one Joy-Con counts as straight ahead. Nothing measures where the
/// screen is, so this starts as wherever the Joy-Con points when its data starts
/// and then follows small errors: held still close to straight ahead, it is
/// taken to be pointing straight ahead. One per Joy-Con, because each one's
/// heading starts and drifts on its own.
///
/// A class that views do not observe: it changes with every report, and the
/// report itself already redraws the view.
final class HeadingReference {
    static let stillAngle = 1.5 * Double.pi / 180   // stays within this of one pose...
    static let stillSeconds = 1.0                   // ...for this long to be still
    static let captureAngle = 15.0 * Double.pi / 180
    static let easeSeconds = 1.0
    /// Below this the right edge is close to vertical and has no steady heading.
    private static let minimumHorizontal = 0.3

    private var zero: Double?
    private var anchor: (pose: simd_quatd, time: Double)?
    private var lastTime = 0.0

    /// Wherever the next report points becomes straight ahead.
    func reset() {
        zero = nil
        anchor = nil
    }

    func apply(to q: simd_quatd) -> simd_quatd {
        JoyConPose.recentered(q, heading: zero ?? JoyConPose.heading(of: q))
    }

    /// Takes one report, nil when the Joy-Con stopped sending. `time` in seconds.
    func update(_ q: simd_quatd?, at time: Double) {
        guard let q else { return reset() }
        let heading = JoyConPose.heading(of: q)
        let step = min(max(time - lastTime, 0), 0.1)
        lastTime = time
        guard let zero, let anchor else {
            self.zero = zero ?? heading
            anchor = (q, time)
            return
        }
        let turned = 2 * acos(min(1, abs(simd_dot(anchor.pose.vector, q.vector))))
        guard turned <= Self.stillAngle else {
            self.anchor = (q, time)
            return
        }
        let right = q.act(SIMD3(1, 0, 0))
        guard time - anchor.time >= Self.stillSeconds,
              hypot(right.x, right.y) >= Self.minimumHorizontal else { return }
        let offset = remainder(heading - zero, 2 * .pi)
        if abs(offset) <= Self.captureAngle {
            self.zero = zero + offset * (1 - exp(-step / Self.easeSeconds))
        }
    }
}

/// Projects model points as seen by someone holding the Joy-Con in front of the
/// screen, looking forward and down at it. A Joy-Con lying flat therefore
/// recedes towards the screen and one held upright stands up, as in the hand.
struct OrientationCamera {
    static let elevation = 45.0 * Double.pi / 180
    static let distance = 900.0

    let orientation: simd_quatd
    let center: CGPoint

    func project(_ body: SIMD3<Double>) -> CGPoint {
        let p = orientation.act(body)
        let up = p.y * sin(Self.elevation) + p.z * cos(Self.elevation)
        let towardsViewer = -p.y * cos(Self.elevation) + p.z * sin(Self.elevation)
        let scale = Self.distance / (Self.distance - towardsViewer)
        return CGPoint(x: center.x + p.x * scale, y: center.y - up * scale)
    }
}

/// A rounded slab the proportions of a Joy-Con. It has thickness so that it
/// stays readable edge-on, and a plain dark back so that upside down does not
/// look like face up. Everything goes through one projection: chained
/// `rotation3DEffect`s flatten the view after each step, so they do not compose
/// into a 3D rotation.
struct JoyConModelView: View {
    let orientation: simd_quatd

    private static let halfWidth = 55.0
    private static let halfLength = 110.0
    private static let halfThickness = 16.0
    private static let cornerRadius = 24.0

    /// Outline of the face, counter-clockwise seen from the front.
    private static let outline: [SIMD2<Double>] = {
        let corners: [(x: Double, y: Double)] = [(1, 1), (-1, 1), (-1, -1), (1, -1)]
        return corners.enumerated().flatMap { index, corner in
            (0...8).map { step in
                let angle = (Double(index) + Double(step) / 8) * .pi / 2
                return SIMD2(corner.x * (halfWidth - cornerRadius) + cornerRadius * cos(angle),
                             corner.y * (halfLength - cornerRadius) + cornerRadius * sin(angle))
            }
        }
    }()

    var body: some View {
        Canvas { context, size in
            let camera = OrientationCamera(orientation: orientation,
                                           center: CGPoint(x: size.width / 2, y: size.height / 2))
            func project(_ p: SIMD2<Double>, _ z: Double) -> CGPoint {
                camera.project(SIMD3(p.x, p.y, z))
            }
            let front = Self.outline.map { project($0, Self.halfThickness) }
            let back = Self.outline.map { project($0, -Self.halfThickness) }

            // The slab is convex, so the parts facing the viewer never overlap
            // and need no depth sorting.
            var sides = Path()
            for i in front.indices {
                let j = (i + 1) % front.count
                let quad = [front[i], back[i], back[j], front[j]]
                if Self.facesViewer(quad) { sides.addLines(quad); sides.closeSubpath() }
            }
            context.fill(sides, with: .color(.blue))
            context.fill(sides, with: .color(.black.opacity(0.35)))

            if Self.facesViewer(front) {
                var face = Path()
                face.addLines(front)
                face.closeSubpath()
                context.fill(face, with: .color(.blue))
                context.fill(face, with: .linearGradient(
                    Gradient(colors: [.white.opacity(0), .white.opacity(0.3)]),
                    startPoint: project(SIMD2(-Self.halfWidth, Self.halfLength), Self.halfThickness),
                    endPoint: project(SIMD2(Self.halfWidth, -Self.halfLength), Self.halfThickness)))

                // Points out of the top of the controller.
                func mark(_ x: Double, _ y: Double) -> CGPoint { project(SIMD2(x, y), Self.halfThickness) }
                var arrow = Path()
                arrow.addLines([mark(0, 62), mark(0, 92)])
                arrow.addLines([mark(-12, 80), mark(0, 92), mark(12, 80)])
                context.stroke(arrow, with: .color(.white.opacity(0.9)),
                               style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            } else if Self.facesViewer(back.reversed()) {
                var rear = Path()
                rear.addLines(back)
                rear.closeSubpath()
                context.fill(rear, with: .color(.blue))
                context.fill(rear, with: .color(.black.opacity(0.55)))
            }
        }
        .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
        .accessibilityHidden(true)
    }

    /// Polygons are wound counter-clockwise seen from outside the slab, which is
    /// a negative area on screen, where y points down.
    private static func facesViewer(_ polygon: [CGPoint]) -> Bool {
        var area = 0.0
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            area += a.x * b.y - b.x * a.y
        }
        return area < 0
    }
}

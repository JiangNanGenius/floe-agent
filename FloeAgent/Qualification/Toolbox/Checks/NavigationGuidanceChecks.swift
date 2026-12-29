// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Offline. Compile with ToolboxNavigationSession, ToolboxRouteNavigationView
/// and ToolboxRouteProgress on macOS. Does not start a map or location manager.
@main
enum NavigationGuidanceChecks {
    @MainActor static func main() {
        typealias ViewMode = ToolboxNavigationViewMode
        typealias Estimate = ToolboxNavigationReadout
        typealias Turn = ToolboxNavigationTurn
        var count = 0
        func check(_ condition: Bool, _ message: String) {
            precondition(condition, message)
            count += 1
        }

        check(ViewMode.sidebar(width: 375, height: 770) == nil, "portrait phone")
        check(ViewMode.sidebar(width: 500, height: 800) == nil, "narrow split view")
        check(ViewMode.sidebar(width: 650, height: 295) == 286, "landscape phone")
        check(ViewMode.sidebar(width: 1024, height: 768) == 370, "tablet")
        check(ViewMode.following.acceptsUpdate(positionedByUser: false), "tracking")
        check(!ViewMode.following.acceptsUpdate(positionedByUser: true), "pan before change callback")
        check(!ViewMode.browsing.acceptsUpdate(positionedByUser: false), "free pan survives new fix")
        check(!ViewMode.overview.acceptsUpdate(positionedByUser: false), "overview survives new fix")
        var course = ToolboxDrivingCourse()
        course.observe(speed: 0.2, course: 114)
        check(course.degrees == nil && course.heading(northUp: false) == 0, "north fallback before first course")
        course.observe(speed: 8, course: 295)
        check(course.heading(northUp: false) == 295, "course up")
        course.observe(speed: 1.99, course: 87)
        check(course.heading(northUp: false) == 295, "slow stop retains course")
        course.observe(speed: 5, course: nil)
        course.observe(speed: 6, course: 360)
        check(course.heading(northUp: true) == 0 && course.degrees == 295, "north up does not clear course")
        check(ToolboxDrivingCourse.pointer(course: 295, mapHeading: 295) == 0, "pointer upright")
        check(ToolboxDrivingCourse.pointer(course: 295, mapHeading: 0) == -65, "pointer on north-up map")
        check(ToolboxDrivingCourse.pointer(course: 3, mapHeading: 359) == 4, "rotation crosses north")
        course.observe(speed: 2, course: 6)
        check(course.heading(northUp: false) == 6, "fresh course on return from overview")
        let id = UUID()
        check(ViewMode.canEnd(requested: id, active: id), "end the requested trip")
        check(!ViewMode.canEnd(requested: id, active: UUID()), "another trip")
        check(!ViewMode.canEnd(requested: id, active: nil), "finished already")
        check(!ViewMode.canEnd(requested: nil, active: nil), "no active confirmation")

        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        check(Estimate.fresh(now.addingTimeInterval(-15), now: now), "last valid fix")
        check(!Estimate.fresh(now.addingTimeInterval(-15.1), now: now), "expired fix")
        check(!Estimate.fresh(now.addingTimeInterval(3), now: now), "future fix")
        let trip = Estimate(sample: now, distance: 600, duration: 300, legDistance: 200, legDuration: 90)
        check(trip?.scope == .trip && trip?.distance == 600 && trip?.duration == 300, "whole route")
        check(trip?.arrival == now.addingTimeInterval(300), "ETA follows the sample")
        let leg = Estimate(sample: now, distance: 600, duration: nil, legDistance: 200, legDuration: 90)
        check(leg?.scope == .nextStop && leg?.distance == 200 && leg?.duration == 90, "leg, no mixed units or scope")
        check(Estimate(sample: now, distance: nil, duration: nil, legDistance: nil, legDuration: nil) == nil, "no estimate")
        check(Estimate(sample: now, distance: .nan, duration: 20, legDistance: 95, legDuration: 0) == nil, "invalid estimate")

        let en = Locale(identifier: "en_US"), zh = Locale(identifier: "zh_Hans_CN")
        check(Estimate.durationText(59, locale: en) == "<1 min", "short arrival English")
        check(Estimate.durationText(8, locale: zh) == "不足1分钟", "short arrival Chinese")
        check(Estimate.durationText(0, locale: en) == "No estimate", "zero ETA not an arrival")
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now)!
        for locale in [en, zh] {
            check(Estimate.arrivalText(tomorrow, now: now, locale: locale) !=
                  Estimate.arrivalText(now, now: now, locale: locale), "cross-midnight includes date")
        }

        let north = (x: 0.0, y: 12.0), east = (x: 5.0, y: 0.0)
        check(Turn.symbol(incoming: north, outgoing: east) == "arrow.turn.up.right", "turn right")
        check(Turn.symbol(incoming: east, outgoing: north) == "arrow.turn.up.left", "turn left")
        check(Turn.symbol(incoming: east, outgoing: nil) == "location.fill", "missing vector")
        check(Turn.symbol(incoming: east, outgoing: east) == "arrow.up", "straight")
        check(Turn.spokenText("向右转进入测试路", ahead: 85, locale: zh).hasSuffix("后，向右转进入测试路"), "verbatim road")
        check(Turn.spokenText("Turn left", ahead: 100, locale: en).hasPrefix("In "), "spoken distance")
        check(Turn.spokenText("Turn left", ahead: 0, locale: en) == "Turn left", "now")

        var progress = ToolboxRouteProgress(points: [.init(x: 0, y: 0), .init(x: 400, y: 0)])!
        var steps = ToolboxManeuverProgress(offsets: [100, 300], mode: .driving)
        func advance(_ x: Double, _ time: Double) -> ToolboxRouteProgress.Update {
            let stamp = now.addingTimeInterval(time)
            return progress.observe(point: .init(x: x, y: 0), accuracy: 5, speed: 10, timestamp: stamp, now: stamp)
        }
        check(advance(10, 0) == .onRoute, "first projection")
        let first = steps.observe(travelled: progress.travelled, speed: 10)
        check(first?.index == 0 && first?.distance == 90 && first?.prompt == .upcoming, "next step")
        check(advance(20, 1) == .onRoute && steps.observe(travelled: progress.travelled, speed: 10)?.prompt == nil,
              "fresh position, no repeated automatic prompt")
        check(advance(90, 8) == .onRoute && steps.observe(travelled: progress.travelled, speed: 10)?.prompt == .now,
              "immediate turn")
        check(advance(120, 11) == .onRoute, "passed turn")
        let second = steps.observe(travelled: progress.travelled, speed: 10)
        check(second?.index == 1 && second?.distance == 180, "next turn belongs to next step")
        check(advance(50, 10) == .waiting && progress.travelled == 120, "out-of-order sample")
        print("Navigation guidance checks passed: \(count)")
    }
}

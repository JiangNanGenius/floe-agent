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
        check(ViewMode.plannerWidth(width: 390, compactHeight: false, tablet: false) == nil, "portrait planner")
        check(ViewMode.plannerWidth(width: 480, compactHeight: true, tablet: false) == nil, "narrow planner")
        check(ViewMode.plannerWidth(width: 568, compactHeight: true, tablet: false) == 280, "small landscape planner")
        check(ViewMode.plannerWidth(width: 812, compactHeight: true, tablet: false) == 368, "wide landscape planner")
        check(ViewMode.plannerWidth(width: 812, compactHeight: false, tablet: true) == 350, "tablet planner")
        check(ViewMode.sidebar(width: 500, height: 800) == nil, "narrow split view")
        check(ViewMode.sidebar(width: 650, height: 295) == 286, "landscape phone")
        check(ViewMode.sidebar(width: 1024, height: 768) == 370, "tablet")
        check(ViewMode.sidebar(width: 520, height: 300) == 280, "short split window keeps full map height")
        check(ViewMode.compactMapActions(width: 375, height: 350), "compact portrait actions")
        check(ViewMode.compactMapActions(width: 500, height: 160), "short map actions")
        check(!ViewMode.compactMapActions(width: 600, height: 500), "room for labels")
        check(ViewMode.following.acceptsUpdate(positionedByUser: false), "tracking")
        check(!ViewMode.following.acceptsUpdate(positionedByUser: true), "pan before change callback")
        check(!ViewMode.browsing.acceptsUpdate(positionedByUser: false), "free pan survives new fix")
        check(!ViewMode.overview.acceptsUpdate(positionedByUser: false), "overview survives new fix")
        let previewID = UUID()
        let inspection = ViewMode.inspecting(route: previewID, step: 2)
        check(inspection.inspectedStep(route: previewID, count: 3) == 2, "step selected on this route")
        check(inspection.inspectedStep(route: previewID, count: 2) == nil, "removed step")
        check(inspection.inspectedStep(route: UUID(), count: 3) == nil, "reroute drops old marker")
        check(!inspection.acceptsUpdate(positionedByUser: false), "location updates leave step preview in place")
        check(ViewMode.following.inspectedStep(route: previewID, count: 3) == nil, "follow clears preview")
        check(ViewMode.overview.inspectedStep(route: previewID, count: 3) == nil, "overview clears preview")
        check(inspection.adjacentStep(route: previewID, count: 5, forward: true) { $0 != 3 } == 4,
              "skip an unlocated step without renumbering")
        check(inspection.adjacentStep(route: previewID, count: 5, forward: false) { _ in true } == 1,
              "previous located direction")
        check(inspection.adjacentStep(route: previewID, count: 3, forward: true) { _ in true } == nil,
              "no next step past end")
        check(inspection.adjacentStep(route: UUID(), count: 5, forward: true) { _ in true } == nil,
              "no step action for a different route")
        check(inspection.adjacentStep(route: previewID, count: 3, forward: false) { _ in false } == nil,
              "no earlier step with coordinates")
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
        var signal = ToolboxNavigationSignal()
        func receive(_ time: Double, usable: Bool) -> ToolboxNavigationSignal.Decision {
            signal.receive(now.addingTimeInterval(time), usable: usable, now: now)
        }
        check(receive(-6, usable: true) == .use, "initial fix")
        check(receive(-7, usable: false) == .ignore, "old weak sample does not erase a new fix")
        check(receive(-3, usable: false) == .suspend, "new weak sample invalidates guidance immediately")
        check(receive(-4, usable: true) == .ignore, "late fix does not revive a stale turn")
        check(receive(-3, usable: true) == .ignore, "same timestamp is not recovery")
        check(receive(6, usable: false) == .ignore, "invalid clock does not block recovery")
        check(receive(0, usable: true) == .use, "new good location recovers")
        check(receive(-18, usable: true) == .ignore, "expired fix")
        func status(fix: Bool = true, confirmed: Bool = true, calculating: Bool = false,
                    online: Bool = true, wait: Double = 0) -> ToolboxRerouteStatus {
            .resolve(hasFix: fix, needsRoute: confirmed, calculating: calculating, online: online,
                     retryAfter: now.addingTimeInterval(wait), now: now)
        }
        check(status(fix: false, calculating: true) == .locating, "signal loss during recalculation")
        check(status(confirmed: false, online: false) == .checking, "one outlier is not a confirmed deviation")
        check(status(calculating: true) == .calculating, "no second request in flight")
        check(status(online: false) == .offline, "no retry offline")
        check(status(wait: 0.1) == .coolingDown, "no dead retry button")
        check(status() == .ready, "retry at boundary")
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
        check(Turn.distanceText(0, locale: zh) == "现在", "at turn")
        check(Turn.distanceText(0.2, locale: zh).hasPrefix("1"), "positive distance never displays zero")
        check(Turn.distanceText(37.2, locale: zh).hasPrefix("37"), "fine-grained near distance")
        func continuation(_ ahead: Double, _ spacing: Double) -> Turn.FollowOn? {
            .init(ahead: ahead, current: 230, following: 230 + spacing, symbol: "arrow.turn.up.left", text: "左转")
        }
        let close = continuation(150, 45)
        check(close?.gap == 45 && close?.instruction(zh).contains("45") == true, "distance between turns, not from fix")
        check(continuation(151, 45) == nil && continuation(30, 101) == nil, "no early double prompt")
        check(continuation(0, 100) != nil && continuation(-1, 80) == nil, "never narrate a past interval")
        check(continuation(12, 0) == nil && continuation(12, -3) == nil, "no ambiguous spacing")
        check(continuation(.nan, 8) == nil && continuation(10, .infinity) == nil, "invalid interval")
        check(Turn.spokenText("右转", ahead: 60, locale: zh, followOn: close).contains("右转。随后再行45"),
              "explicit replay links real adjacent steps")
        check(close?.instruction(en).hasPrefix("Then in ") == true, "English second turn")
        check(!Turn.canSpeak(muted: true, onceWhileMuted: false, live: true), "automatic speech muted")
        check(Turn.canSpeak(muted: true, onceWhileMuted: true, live: true), "explicit one-off speech")
        check(!Turn.canSpeak(muted: true, onceWhileMuted: true, live: false), "no stale muted replay")
        check(!Turn.canSpeak(muted: false, onceWhileMuted: false, live: false), "no speech without guidance")
        check(Turn.canSpeak(muted: false, onceWhileMuted: false, live: true), "regular replay")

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

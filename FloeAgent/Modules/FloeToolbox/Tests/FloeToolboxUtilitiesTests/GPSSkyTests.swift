// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import FloeToolboxUtilities

struct GPSSkyTests {
    // CelesTrak GPS YUMA, 2026-12-30 UTC. PRNs 1 and 2, WN 2451.
    // https://celestrak.org/GPS/almanac/Yuma/almanac.yuma.txt
    private static let yuma = """
    ******** Week 403 almanac for PRN-01 ********
    ID:                         01
    Health:                     000
    Eccentricity:               0.2498626709E-002
    Time of Applicability(s):  503808.0000
    Orbital Inclination(rad):   0.9555166328
    Rate of Right Ascen(r/s):  -0.8183198006E-008
    SQRT(A)  (m 1/2):           5153.667969
    Right Ascen at Week(rad):  -0.2257161724E+001
    Argument of Perigee(rad):   0.171182294
    Mean Anom(rad):             0.5291110197E+000
    Af0(s):                     0.9536743164E-004
    Af1(s/s):                  -0.7275957614E-011
    week:                        403
    ******** Week 403 almanac for PRN-02 ********
    ID:                         02
    Health:                     000
    Eccentricity:               0.1751375198E-001
    Time of Applicability(s):  503808.0000
    Orbital Inclination(rad):   0.9601365515
    Rate of Right Ascen(r/s):  -0.8103194673E-008
    SQRT(A)  (m 1/2):           5153.618164
    Right Ascen at Week(rad):  -0.2418410594E+001
    Argument of Perigee(rad):  -0.638978274
    Mean Anom(rad):             0.1791835618E+001
    Af0(s):                     0.2384185791E-003
    Af1(s/s):                   0.7275957614E-011
    week:                        403
    """
    private static let epoch = Date(timeIntervalSince1970: 1_798_833_390)

    private func fix(_ date: Date, _ lat: Double = 0, _ lon: Double = 0) -> ToolboxLocationFix {
        ToolboxLocationFix(latitude: lat, longitude: lon, horizontalAccuracy: 5, timestamp: date)
    }

    @Test func realRecordsAndHorizon() throws {
        let now = Self.epoch
        let crlf = Self.yuma.replacingOccurrences(of: "\n", with: "\r\n")
        let sky = try GPSSky(yuma: Data(crlf.utf8), fetchedAt: now.addingTimeInterval(-250_000))
        #expect(sky.epoch == now)
        // Independent reference vectors from eccentric-plane coordinates and Newton's method.
        let items = try sky.aboveHorizon(for: fix(now), at: now)
        try #require(items.map(\.id) == [2, 1])
        #expect(abs(items[0].azimuth - 337.66447266) < 1e-5)
        #expect(abs(items[0].elevation - 21.97754533) < 1e-5)
        #expect(abs(items[1].azimuth - 309.80875594) < 1e-5)
        #expect(abs(items[1].elevation - 21.53092746) < 1e-5)
        let east = try sky.aboveHorizon(for: fix(now, 45, 90), at: now)
        try #require(east.map(\.id) == [2])
        #expect(abs(east[0].azimuth - 323.05208800) < 1e-5)
        #expect(abs(east[0].elevation - 4.67929754) < 1e-5)
        #expect(try sky.aboveHorizon(for: fix(now, 0, 180), at: now).isEmpty)
    }

    @Test func weekRolloverDoesNotRenewOldData() throws {
        let now = Self.epoch.addingTimeInterval(110_000)
        let sky = try GPSSky(yuma: Data(Self.yuma.utf8), fetchedAt: now)
        #expect(sky.epoch == Self.epoch)
        let items = try sky.aboveHorizon(for: fix(now), at: now)
        try #require(items.map(\.id) == [1])
        #expect(abs(items[0].azimuth - 142.03305160) < 1e-5)
        #expect(abs(items[0].elevation - 13.74036864) < 1e-5)
        for delta in [-302_399.0, 302_399] {
            #expect(sky.isCurrent(at: Self.epoch.addingTimeInterval(delta)))
        }
        for delta in [-302_400.0, 302_400, 604_800] {
            let outside = Self.epoch.addingTimeInterval(delta)
            #expect(throws: GPSSky.Issue.expired) { try sky.aboveHorizon(for: fix(outside), at: outside) }
        }
    }

    @Test func requiresFreshFixAndHealthyOrbit() throws {
        let now = Self.epoch
        let unhealthy = Self.yuma.replacingOccurrences(of: "000\nEccentricity:               0.249", with: "063\nEccentricity:               0.249")
        let sky = try GPSSky(yuma: Data(unhealthy.utf8), fetchedAt: now)
        #expect(try sky.aboveHorizon(for: fix(now), at: now).map(\.id) == [2])
        for invalid in [fix(now, 91), fix(now, 0, .nan), fix(now.addingTimeInterval(-16)), fix(now.addingTimeInterval(2))] {
            #expect(throws: GPSSky.Issue.noLocation) { try sky.aboveHorizon(for: invalid, at: now) }
        }
    }

    @Test func rejectsInvalidResponses() {
        let text = Self.yuma
        let cases = [
            "", "<html>unavailable</html>", text + "\n" + text, String(text.dropLast(8)),
            text.replacingOccurrences(of: "5153.667969", with: "NaN"),
            text.replacingOccurrences(of: "5153.667969", with: "0"),
            text.replacingOccurrences(of: "000\nEccentricity", with: "063\nEccentricity"),
            text.replacingOccurrences(of: "PRN-01", with: "PRN-03"),
            text.replacingOccurrences(of: "503808.0000\nOrbital Inclination(rad):   0.955", with: "499712.0000\nOrbital Inclination(rad):   0.955"),
            text + String(repeating: " ", count: GPSSky.maximumBytes)
        ]
        for item in cases {
            #expect(throws: GPSSky.Issue.invalidAlmanac) { try GPSSky(yuma: Data(item.utf8), fetchedAt: Self.epoch) }
        }
    }

    @Test func almanacOnlyEndpoint() {
        let url = GPSSkyStore.source
        #expect(url.absoluteString == "https://celestrak.org/GPS/almanac/Yuma/almanac.yuma.txt")
        #expect(GPSSkyStore.permits(url))
        #expect(GPSSkyStore.permits(URL(string: url.absoluteString.replacingOccurrences(of: "https://", with: "https://www."))))
        #expect(!GPSSkyStore.permits(URL(string: url.absoluteString + "?location=0")))
        #expect(!GPSSkyStore.permits(URL(string: url.absoluteString.replacingOccurrences(of: "https:", with: "http:"))))
        #expect(!GPSSkyStore.permits(URL(string: url.absoluteString.replacingOccurrences(of: "celestrak.org", with: "example.org"))))
        #expect(!GPSSkyStore.permits(url.deletingLastPathComponent()))
    }

    private actor Feed {
        var index = 0
        func next() throws -> Data {
            defer { index += 1 }
            switch index {
            case 0: return Data(GPSSkyTests.yuma.utf8)
            case 1: return Data("incomplete".utf8)
            case 2: return Data(GPSSkyTests.yuma.replacingOccurrences(of: "403", with: "402").utf8)
            default: throw GPSSky.Issue.unavailable
            }
        }
    }

    @Test func failedRefreshKeepsOnlyUsableCache() async throws {
        let feed = Feed()
        let store = GPSSkyStore(cache: nil, clock: { Self.epoch }, download: { try await feed.next() })
        #expect(await store.cached() == nil)
        _ = try await store.refresh()
        for issue: GPSSky.Issue in [.invalidAlmanac, .expired, .unavailable] {
            await #expect(throws: issue) { try await store.refresh() }
            let retained = try #require(await store.cached())
            #expect(retained.epoch == Self.epoch)
            #expect(!retained.isCurrent(at: Self.epoch.addingTimeInterval(302_400)))
        }
    }
}

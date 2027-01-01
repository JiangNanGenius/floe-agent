// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import FloeToolboxUtilities

struct ActiveSkyTests {
    @Test func constellationsAndPointing() {
        let names = ["NAVSTAR 43 (USA 132)", "COSMOS 2433 [GLONASS-M]", "BEIDOU-2 G1",
                     "GSAT0101 (GALILEO-PFM)", "Starlink-1", "ONEWEB-0001", "CSS (TIANHE)",
                     "ISS (ZARYA)", "QZS-1R", "IRNSS-1E", "GSAT-16", "ISS OBJECT YP", "COSMOS 1234"]
        let stars = names.enumerated().map { index, name in
            GPSSky.Satellite(id: index, name: name, azimuth: 1, elevation: index == 4 ? 44 : 45)
        }
        for (index, group) in [GPSSky.Filter.gps, .glonass, .beidou, .galileo, .starlink, .oneWeb].enumerated() {
            #expect(group.matches(stars, query: "") == [stars[index]])
        }
        #expect(GPSSky.Filter.stations.matches(stars, query: "") == Array(stars[6...7]))
        #expect(GPSSky.Filter.regional.matches(stars, query: "") == Array(stars[8...9]))
        #expect(GPSSky.Filter.starlink.matches(stars, query: "1", highOnly: true).isEmpty)
        #expect(GPSSky.Filter.glonass.matches(stars, query: "2433", highOnly: true) == [stars[1]])
        #expect(stars[0].turn(from: 359) == 2)
        #expect(stars[0].turn(from: 3) == -2)
        let prn = GPSSky.Satellite(id: 4, azimuth: 359.7, elevation: 65)
        #expect(prn.turn(from: 0) == 0)
        #expect(GPSSky.Filter.gps.matches([prn], query: "4") == [prn])
    }

    @Test func skyPlotAndListFilters() {
        let first = GPSSky.Satellite(id: 101, name: "STARLINK-94", azimuth: 337.5, elevation: 66)
        let second = GPSSky.Satellite(id: 102, name: "ISS (ZARYA)", azimuth: 22.5, elevation: 45)
        let third = GPSSky.Satellite(id: 103, name: "STARLINK-31", azimuth: 337.4, elevation: 44.99)
        let all = [first, second, third]
        #expect(GPSSky.Filter.high.matches(all, query: "") == [first, second])
        #expect(GPSSky.Filter.starlink.matches(all, query: "  ") == [first, third])
        #expect(GPSSky.Filter.other.matches(all, query: "iss ") == [second])
        #expect(GPSSky.Filter.all.matches(all, query: "103") == [third])
        #expect(GPSSky.Filter.starlink.matches(all, query: "iss").isEmpty)
        #expect(all.map(\.octant) == [0, 1, 7])
    }

    // CelesTrak GP records. Independent reference from python-sgp4 2.25
    // at 2026-12-31 12:00 UTC with WGS84, UTC as UT1 and zero observer height.
    let when = Date(timeIntervalSince1970: 1_798_718_400)
    let iss = "ISS (ZARYA),1998-067A,2026-12-31T04:23:06.121536,15.50074516,.00064033,51.6328,45.0254,186.8242,173.2661,0,U,25544,999,60229,.14231628E-3,.7698E-4,0"
    let beidou = "BEIDOU-2 G1,2010-001A,2026-12-31T01:29:45.733632,1.00271912,.00047408,4.7558,59.5749,261.7686,301.0577,0,U,36287,999,6214,0,-.275E-5,0"
    let six = "IRIDE NIMBUS SAR OBJECT F,2026-300F,2026-12-31T04:32:55.994208,15.08263758,.00046124,48.9919,173.4927,177.4606,182.6353,0,U,101840,999,41,.21873443E-3,.3157E-4,0"

    private func csv(_ rows: [String]) -> Data {
        Data((([ActiveSky.header] + rows).joined(separator: "\r\n") + "\r\n").utf8)
    }

    @Test func lowEarthAndGeosynchronous() async throws {
        let sky = try ActiveSky(csv: csv([iss, beidou, six]), fetchedAt: when)
        func items(_ lat: Double, _ lon: Double) async throws -> [GPSSky.Satellite] {
            try await sky.aboveHorizon(for: .init(latitude: lat, longitude: lon, horizontalAccuracy: 4, timestamp: when), at: when)
        }
        let a = try await items(-22, 105)
        #expect(a.map(\.id) == [25544, 36287])
        let i = try #require(a.first)
        #expect(abs(i.azimuth - 35.82935) < 0.002)
        #expect(abs(i.elevation - 87.61630) < 0.002)
        let b = try await items(31.23, 121.47)
        #expect(b.map(\.id) == [36287])
        let g = try #require(b.first)
        #expect(abs(g.azimuth - 146.23949) < 0.002)
        #expect(abs(g.elevation - 48.23877) < 0.002)
        let c = try await items(-44, 129)
        let f = try #require(c.first)
        #expect(f.id == 101840 && abs(f.azimuth - 127.65337) < 0.002 && abs(f.elevation - 84.59529) < 0.002)
    }

    @Test func rejectsBadInputsAndStaleSources() async throws {
        for bad in [csv([]), csv([iss, iss]), csv([iss, "bad"]), csv([iss.replacingOccurrences(of: "51.6328", with: "nan")]),
                    csv([iss]).dropLast(2), Data(repeating: 0, count: ActiveSky.maximumBytes + 1)] {
            #expect(throws: GPSSky.Issue.invalidAlmanac) { try ActiveSky(csv: bad, fetchedAt: when) }
        }
        #expect(throws: GPSSky.Issue.expired) { try ActiveSky(csv: csv([iss]), fetchedAt: when.addingTimeInterval(8 * 86400)) }
        let sky = try ActiveSky(csv: csv([iss]), fetchedAt: when)
        let fix = ToolboxLocationFix(latitude: 0, longitude: 0, horizontalAccuracy: 5, timestamp: when)
        #expect(!sky.isCurrent(at: when.addingTimeInterval(86400)))
        await #expect(throws: GPSSky.Issue.noLocation) { try await sky.aboveHorizon(for: fix, at: when.addingTimeInterval(20)) }
        #expect(GPSSkyStore.permits(ActiveSky.source, for: ActiveSky.source))
        #expect(!GPSSkyStore.permits(ActiveSky.source))
        #expect(!GPSSkyStore.permits(URL(string: ActiveSky.source.absoluteString + "&extra=1"), for: ActiveSky.source))
    }

    @Test func coalescesDownloads() async throws {
        actor Count {
            var total = 0
            func hit() { total += 1 }
        }
        let count = Count()
        let store = ActiveSkyStore(cache: nil, clock: { when }, download: { await count.hit(); return csv([iss]) })
        async let a = store.refresh()
        async let b = store.refresh()
        let (first, second) = try await (a, b)
        let third = try await store.refresh()
        #expect(first.count == 1 && second.count == 1 && third.count == 1)
        #expect(await count.total == 1)
    }
}

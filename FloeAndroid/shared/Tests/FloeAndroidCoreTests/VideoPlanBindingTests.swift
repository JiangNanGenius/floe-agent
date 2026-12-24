// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
@testable import FloeAndroidCore
import FloeCore
@testable import FloeProviders

final class VideoPlanBindingTests: XCTestCase {
    private let plan = ProviderBillingEndpoint.volcengineAgentPlan.rawValue

    private func profile() throws -> ProviderProfile {
        ProviderProfile(
            kind: .custom, wireProtocol: .openAIChatCompletions,
            baseURL: try XCTUnwrap(URL(string: "https://ark.cn-beijing.volces.com/api/plan/v3")),
            displayName: "Same name")
    }

    func testPlanNeedsLiveMatchingIdentityAndEndpoint() throws {
        let a = try profile(), b = try profile()
        func admitted(_ rows: [ProviderProfile], _ map: [UUID: String]) -> [UUID] {
            G09R2GenerationEnvironment.boundProviders(rows, bindings: map)
                .filter { VideoProviderAdapterFactory().adapter(for: $0) is VolcengineVideoAdapter }
                .map(\.id)
        }
        XCTAssertEqual(admitted([a, b], [a.id: plan]), [a.id])
        XCTAssertEqual(admitted([a, b], [b.id: plan]), [b.id])
        XCTAssertTrue(admitted([b], [a.id: plan]).isEmpty)
        let prior = G09R2GenerationEnvironment.boundProviders([a], bindings: [a.id: plan])
        XCTAssertTrue(admitted(prior, [:]).isEmpty)
        XCTAssertTrue(admitted([a], [a.id: "volcengine"]).isEmpty)
        for url in ["https://example.invalid/api/plan/v3", "https://ark.cn-beijing.volces.com/api/v3",
                    "https://ark.cn-beijing.volces.com/api/plan/v3?x=1"] {
            var changed = try XCTUnwrap(prior.first)
            changed.baseURL = try XCTUnwrap(URL(string: url))
            XCTAssertTrue(admitted([changed], [a.id: plan]).isEmpty)
        }
    }

    func testDottedPlanIDsKeepWireIdentityAndLimits() throws {
        let frame = try XCTUnwrap(URL(string: "https://example.invalid/image"))
        let profile = try profile()
        let bound = G09R2GenerationEnvironment.boundProviders([profile], bindings: [profile.id: plan])
        for (suffix, upper, maxQuality) in [
            ("2.0", 15, "4k"), ("2.0-fast", 15, "720p"), ("2.0-mini", 15, "720p"),
            ("2.5", 30, "4k"), ("2.5-flash", 30, "720p"),
        ] {
            let id = "doubao-seedance-" + suffix
            let model = ModelProfile(providerID: profile.id, remoteModelID: id, displayName: id,
                                     limits: .init(contextTokens: 128_000, maxOutputTokens: 8_192),
                                     capabilities: [.videoGeneration])
            let route = try XCTUnwrap(VideoModelRegistry.routes(
                models: [model], providers: bound, preferredModelID: nil).first)
            XCTAssertEqual(route.contract.supportedDurations, Array(4...upper))
            XCTAssertEqual(route.contract.resolutions.last, maxQuality)
            XCTAssertThrowsError(try VideoRequestValidator.validate(.init(durationSeconds: upper + 1), route: route))
            let request = RemoteVideoRequest(
                prompt: "A", modelRemoteID: id,
                options: .init(aspectRatio: "16:9", resolution: maxQuality, durationSeconds: upper),
                referenceAssetURLs: [frame])
            let body = try VolcengineVideoAdapter.requestBody(request)
            XCTAssertEqual(body["model"] as? String, id)
            XCTAssertEqual(body["ratio"] as? String, upper == 30 ? "adaptive" : "16:9")
            XCTAssertEqual(body["resolution"] as? String, maxQuality)
        }
    }

    func testVideoContractCannotBorrowAnotherFamily() throws {
        var google = try profile()
        google.kind = .googleGemini
        google.baseURL = try XCTUnwrap(URL(string: "https://generativelanguage.googleapis.com/v1"))
        let model = ModelProfile(providerID: google.id, remoteModelID: "doubao-seedance-2-6-261215",
                                 displayName: "Custom", limits: .init(contextTokens: 128_000, maxOutputTokens: 8_192),
                                 capabilities: [.videoGeneration])
        XCTAssertEqual(VideoModelRegistry.contract(model: model, provider: google),
                       VideoModelRegistry.familyContract(modelRemoteID: model.remoteModelID, providerKind: google.kind))
    }
}

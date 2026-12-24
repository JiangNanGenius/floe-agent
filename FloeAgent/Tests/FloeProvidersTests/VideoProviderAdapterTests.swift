import Foundation
import Testing
import FloeCore
@testable import FloeProviders

@Suite("FloeProviders.VideoAdapters")
struct VideoProviderAdapterTests {
    @Test func seedanceModesRetainTheirWireIDsAndLimits() throws {
        let image = URL(string: "https://example.invalid/frame.png")!
        let rows: [(String, [String], Int)] = [
            ("doubao-seedance-2-6-flash-261215", ["480p", "720p", "1080p"], 30),
            ("doubao-seedance-2-6-261215", ["720p", "1080p", "4k"], 30),
            ("doubao-seedance-2-5-flash-261115", ["480p", "720p"], 30),
            ("doubao-seedance-2-5-260628", ["480p", "720p", "1080p", "4k"], 30),
            ("doubao-seedance-2-0-260128", ["480p", "720p", "1080p", "4k"], 15),
            ("doubao-seedance-2-0-fast-260128", ["480p", "720p"], 15),
            ("doubao-seedance-2-0-mini-260615", ["480p", "720p"], 15),
            ("doubao-seedance-2.5-flash", ["480p", "720p"], 30),
            ("doubao-seedance-2.5", ["480p", "720p", "1080p", "4k"], 30),
            ("doubao-seedance-2.0-fast", ["480p", "720p"], 15),
            ("doubao-seedance-2.0-mini", ["480p", "720p"], 15),
            ("doubao-seedance-2.0", ["480p", "720p", "1080p", "4k"], 15)
        ]
        for (id, resolutions, maximum) in rows {
            let contract = VideoModelRegistry.familyContract(modelRemoteID: id, providerKind: .volcengineArk)
            #expect(contract.resolutions == resolutions)
            #expect(contract.supportedDurations == Array(4...maximum))
            for resolution in ["480p", "720p", "1080p", "4k"] {
                let options = VideoGenerationOptions(aspectRatio: "9:16", resolution: resolution.uppercased(),
                                                     durationSeconds: maximum, includeAudio: false, watermark: true)
                let request = RemoteVideoRequest(prompt: "sample", modelRemoteID: id, options: options, referenceAssetURLs: [image])
                if resolutions.contains(resolution) {
                    let body = try VolcengineVideoAdapter.requestBody(request)
                    #expect(body["model"] as? String == id)
                    #expect(body["ratio"] as? String == (maximum == 30 ? "adaptive" : "9:16"))
                    #expect(body["resolution"] as? String == resolution)
                    #expect(body["duration"] as? Int == maximum)
                    #expect(body["generate_audio"] as? Bool == false)
                } else {
                    #expect(throws: RemoteVideoError.self) { try VolcengineVideoAdapter.requestBody(request) }
                }
            }
            for bad in [3, maximum + 1] {
                #expect(throws: RemoteVideoError.self) {
                    try VolcengineVideoAdapter.requestBody(.init(prompt: "sample", modelRemoteID: id, options: .init(durationSeconds: bad)))
                }
            }
        }
    }

    @Test func latestVideoWireContracts() throws {
        let options = VideoGenerationOptions(aspectRatio: "9:16", resolution: "1080p", durationSeconds: 30, includeAudio: false, watermark: true)
        let ark = try VolcengineVideoAdapter.requestBody(.init(prompt: "test", modelRemoteID: "doubao-seedance-2-5-260628", options: options))
        #expect(ark["duration"] as? Int == 30)
        #expect(ark["generate_audio"] as? Bool == false)
        #expect(ark["resolution"] as? String == "1080p")
        #expect(ark["ratio"] as? String == "9:16")
        #expect(ark["seed"] == nil)
        let wan = try AlibabaVideoAdapter.requestBody(.init(prompt: "test", modelRemoteID: "wan3.0-video", options: options))
        let parameters = try #require(wan["parameters"] as? [String: Any])
        #expect(parameters["resolution"] as? String == "1080P")
        #expect(parameters["duration"] as? Int == 30)
        #expect(parameters["audio"] as? Bool == false)
        #expect(parameters["size"] == nil)
        #expect(JSONSerialization.isValidJSONObject(wan))
        #expect(JSONSerialization.isValidJSONObject(try AlibabaVideoAdapter.requestBody(.init(prompt: "test", modelRemoteID: "wan3.0-video"))))
        let image = URL(string: "https://example.com/reference.png")!
        let first = try VolcengineVideoAdapter.requestBody(.init(prompt: "test", modelRemoteID: "doubao-seedance-2-5-260628", options: options, referenceAssetURLs: [image]))
        #expect(first["ratio"] as? String == "adaptive")
        #expect((first["content"] as? [[String: Any]])?.last?["role"] as? String == "first_frame")
        #expect(throws: RemoteVideoError.self) {
            try VolcengineVideoAdapter.requestBody(.init(prompt: "test", modelRemoteID: "doubao-seedance-2-5-260628", options: .init(durationSeconds: 31)))
        }
        #expect(throws: RemoteVideoError.self) {
            try AlibabaVideoAdapter.requestBody(.init(prompt: "test", modelRemoteID: "wan3.0-video", options: .init(durationSeconds: 31)))
        }
    }

    @Test("Remote video failures expose readable descriptions instead of enum names")
    func remoteVideoErrorsAreReadable() {
        let values: [RemoteVideoError] = [
            .unsupportedProvider,
            .invalidRequest("unsupported size"),
            .invalidResponse("missing job id"),
            .requestFailed("HTTP 503")
        ]

        for value in values {
            let description = value.localizedDescription
            #expect(!description.isEmpty)
            #expect(!description.contains("RemoteVideoError"))
            #expect(!description.contains("FloeProviders"))
        }
    }
}

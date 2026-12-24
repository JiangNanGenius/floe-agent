// SPDX-License-Identifier: MPL-2.0
import XCTest
import FloeCore
@testable import FloeProviders

final class ProviderDiscoveryOutputTests: XCTestCase {
    private func map(_ outputs: String) throws -> ModelProfile {
        let data = Data("""
        {"data":[{"id":"unchanged","context_length":4096,"architecture":{
            "input_modalities":["text"],"output_modalities":\(outputs)}}]}
        """.utf8)
        let response = try JSONDecoder().decode(OpenAIModelListResponse.self, from: data)
        return try XCTUnwrap(ModelDiscovery.mapOpenAIItem(providerID: UUID(), item: response.data[0]))
    }

    func testExplicitNonTextKeepsAccountRow() throws {
        for output in ["audio","speech","transcription","image","video","embeddings","rerank","decisions"] {
            let model = try map("[\" \(output.uppercased()) \",\"image\"]")
            XCTAssertEqual(model.remoteModelID, "unchanged")
            XCTAssertEqual(model.limits.contextTokens, 4096)
            XCTAssertFalse(model.supportsChatAgentSurface)
            XCTAssertFalse(model.capabilities.contains(.tools))
        }
    }

    func testUnclearOrMixedMetadataKeepsText() throws {
        for outputs in ["null", "[]", "false", "1", "{}", "[\"text\",\"audio\"]",
                        "[\"image\",null]", "[\"image\",\"unknown\"]",
                        "[" + Array(repeating: "\"image\"", count: 17).joined(separator: ",") + "]"] {
            XCTAssertTrue(try map(outputs).supportsChatAgentSurface)
        }
    }
}

import Foundation
import Testing
import FloeToolboxCore
@testable import FloeToolboxUtilities

@Test func jsonRoundtripBoundsAndStringsContainingBrackets() throws {
    let source = #"{"中文":[1,true,null],"quoted":"[ { \\\" } ]"}"#
    let pretty = try ToolboxJSON.format(source)
    #expect(pretty.contains("\n"))
    #expect(try ToolboxJSON.format(pretty,style:.sorted) == ToolboxJSON.format(source,style:.sorted))
    #expect(try ToolboxJSON.format("null",style:.compact) == "null")
    #expect(throws:ToolboxError.self) { try ToolboxJSON.format(String(repeating:"[",count:1000)+String(repeating:"]",count:1000)) }
    #expect(throws:ToolboxError.self) { try ToolboxJSON.format("{invalid}") }
}
@Test func unicodeEncodingRoundtripAndInvalidPayloads() throws {
    let value = "中文 / a+b?x=1&y=2 🧭"
    #expect(try ToolboxTextEncoding.base64Decode(ToolboxTextEncoding.base64Encode(value)) == value)
    let escaped = try ToolboxTextEncoding.urlEncode(value)
    #expect(!escaped.contains("/") && !escaped.contains("+") && escaped.contains("%"))
    #expect(try ToolboxTextEncoding.urlDecode(escaped) == value)
    #expect(throws:ToolboxError.self) { try ToolboxTextEncoding.base64Decode("invalid!!") }
    #expect(throws:ToolboxError.self) { try ToolboxTextEncoding.base64Decode("/w==") }
    #expect(throws:ToolboxError.self) { try ToolboxTextEncoding.urlDecode("%FF%Z1") }
}
@Test func nativeQRImageRoundtripAndImageBounds() throws {
    let value = "https://example.test/工具箱"
    let image = try ToolboxQR.png(text:value,correction:.high)
    #expect(image.starts(with:[137,80,78,71]))
    #expect(try ToolboxQR.read(imageData:image).contains(value))
    #expect(throws:ToolboxError.self) { try ToolboxQR.png(text:"",scale:0) }
    #expect(throws:ToolboxError.self) { try ToolboxQR.read(imageData:Data([0,1])) }
}

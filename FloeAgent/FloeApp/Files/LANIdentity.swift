// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Foundation
import Network
import Security

/// A fresh, non-keychain TLS identity for one visit to the transfer panel.
/// The peer confirms the certificate digest, never a device or account identifier.
// The opaque SecIdentity and its private SecKey are immutable after construction.
struct LANIdentity: @unchecked Sendable {
    let identity: SecIdentity
    let fingerprint: String
    enum Failure: Error { case identity }

    init() throws {
        let attrs = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                     kSecAttrKeySizeInBits: 256] as CFDictionary
        guard let key = SecKeyCreateRandomKey(attrs, nil),
              let pub = SecKeyCopyPublicKey(key),
              let exported = SecKeyCopyExternalRepresentation(pub, nil) as Data?,
              exported.count == 65, exported.first == 4 else { throw Failure.identity }
        // Only the fixed X.509 envelope is encoded here. Security.framework
        // generates the P-256 key, signs the TBS bytes and checks the key pair.
        func der(_ tag: UInt8, _ body: Data) -> Data {
            let n = body.count
            if n < 128 { return Data([tag, UInt8(n)]) + body }
            if n < 256 { return Data([tag, 0x81, UInt8(n)]) + body }
            return Data([tag, 0x82, UInt8(n >> 8), UInt8(n & 255)]) + body
        }
        func sequence(_ body: Data) -> Data { der(0x30, body) }
        let algorithm = sequence(Data([6, 8, 42, 134, 72, 206, 61, 4, 3, 2])) // ecdsa-with-SHA256
        let cn = sequence(Data([6, 3, 85, 4, 3]) + der(12, Data("Floe Transfer".utf8)))
        let name = sequence(der(49, cn))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        let now = Date()
        func stamp(_ seconds: TimeInterval) -> Data {
            der(23, Data(formatter.string(from: now.addingTimeInterval(seconds)).utf8))
        }
        let validity = sequence(stamp(-3600) + stamp(86400))
        let curve = sequence(Data([6, 7, 42, 134, 72, 206, 61, 2, 1,
                                   6, 8, 42, 134, 72, 206, 61, 3, 1, 7]))
        let publicInfo = sequence(curve + der(3, Data([0]) + exported))
        let serial = der(2, Data([1]) + SHA256.hash(data: exported).prefix(15))
        let subject = sequence(Data([0xa0, 3, 2, 1, 2]) + serial + algorithm + name + validity + name + publicInfo)
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256,
                                                    subject as CFData, nil) as Data? else { throw Failure.identity }
        let encoded = sequence(subject + algorithm + der(3, Data([0]) + signature))
        guard let certificate = SecCertificateCreateWithData(nil, encoded as CFData),
              let pair = SecIdentityCreate(nil, certificate, key) else { throw Failure.identity }
        identity = pair
        fingerprint = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }

    func parameters() throws -> NWParameters {
        let options = NWProtocolTLS.Options()
        guard let local = sec_identity_create(identity) else { throw Failure.identity }
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, local)
        sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
        let parameters = NWParameters(tls: options, tcp: NWProtocolTCP.Options())
        parameters.prohibitedInterfaceTypes = [.cellular, .loopback, .other]
        return parameters
    }

    func info(port: Int) -> LANPeer {
        LANPeer(alias: "Floe " + fingerprint.prefix(6).uppercased(), version: "2.0",
                fingerprint: fingerprint, port: port, deviceModel: nil, deviceType: "mobile", protocol: "https")
    }
}

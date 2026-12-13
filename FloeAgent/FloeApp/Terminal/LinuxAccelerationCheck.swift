// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Inventory and renderer names alone cannot establish acceleration.
enum LinuxAccelerationCheck: String, CaseIterable, Sendable {
    case device, offscreen, compute, video, window, glx

    var needsScreen: Bool { self == .window || self == .glx }

    enum Outcome: Equatable {
        case verified, enumerated, software, unconfirmed, missing, screenUnavailable, unavailable, failed
    }

    struct Report: Decodable {
        struct Readback: Decodable { let match: Bool }
        let schemaVersion: Int?
        let probe, kind, device, renderer, backend, codec, error: String?
        let ok, hardware, software, rendered, presented, resized, available: Bool?
        let gpuSubmitted, gpuCompleted, gpuFailed, gpuDispatches, fallbackCpu, fallbackReference: Int?
        let frames, hardwareOutputs, softwareOutputs, failedFrames: Int?
        let readback: Readback?
    }

    struct Result: Identifiable {
        let id: LinuxAccelerationCheck
        let outcome: Outcome
        let summary: String?
        let details: String
    }

    func evaluate(exit: Int, stdout: String, details: String) -> Result {
        func result(_ outcome: Outcome, _ summary: String? = nil) -> Result {
            Result(id: self, outcome: outcome, summary: summary.map { String($0.prefix(160)) }, details: details)
        }
        if self == .device {
            guard exit == 0 else { return result(exit == 69 || exit == 127 ? .missing : .failed) }
            let device = stdout.split(separator: "\n").compactMap { line -> String? in
                let fields = line.split(separator: "=", maxSplits: 1)
                guard fields.count == 2, fields[0].trimmingCharacters(in: .whitespaces) == "deviceName" else { return nil }
                return fields[1].trimmingCharacters(in: .whitespaces)
            }.first
            return device?.isEmpty == false ? result(.enumerated, device) : result(.unconfirmed)
        }
        guard let r = try? JSONDecoder().decode(Report.self, from: Data(stdout.utf8)) else {
            if exit == 69 || exit == 127 { return result(.missing) }
            return result(exit == 0 ? .unconfirmed : .failed)
        }
        if self == .compute {
            guard r.kind == "floe-blas-probe" else { return result(.failed) }
            if r.error == "gpu-unavailable" { return result(.unavailable) }
            guard exit == 0, r.ok == true, (r.gpuCompleted ?? 0) > 0,
                  r.gpuSubmitted == r.gpuCompleted, (r.gpuDispatches ?? 0) > 0, r.gpuFailed == 0 else {
                return result(.failed)
            }
            if r.fallbackCpu != 0 || r.fallbackReference != 0 { return result(.unconfirmed) }
            return result(.verified, r.device)
        }
        guard r.schemaVersion == 1 else { return result(.unconfirmed) }
        if self == .video {
            guard r.probe == "video", r.codec == "h264" else { return result(.failed) }
            let counts = IDELanguageRunText.t("硬件 / 软件 / 失败", "Hardware / software / failed")
            let values = [r.hardwareOutputs, r.softwareOutputs, r.failedFrames].map { $0.map(String.init) ?? "–" }
            let subtitle = counts + "  " + values.joined(separator: " / ")
            guard exit == 0, r.ok == true, r.frames == 3, r.failedFrames == 0 else {
                return result(exit == 69 ? .unavailable : .failed, subtitle)
            }
            if r.hardwareOutputs == 0, r.softwareOutputs == 6 { return result(.software, subtitle) }
            let confirmed = r.hardware == true && r.hardwareOutputs == 6 && r.softwareOutputs == 0
            return result(confirmed ? .verified : .unconfirmed, subtitle)
        }
        guard r.probe == rawValue else { return result(.failed) }
        if exit == 69 || r.available == false { return result(.unavailable) }
        guard exit == 0, r.rendered == true, r.available == true else { return result(.failed) }
        if self == .window && (r.presented != true || r.resized != true || (r.frames ?? 0) < 2) {
            return result(.failed)
        }
        if self == .glx && r.readback?.match != true { return result(.failed) }
        if r.software == true { return result(.software, r.renderer) }
        return result(r.hardware == true ? .verified : .unconfirmed, r.device ?? r.renderer)
    }
}

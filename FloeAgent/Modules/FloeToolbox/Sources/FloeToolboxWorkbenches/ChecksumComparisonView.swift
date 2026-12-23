// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import FloeToolboxUtilities

public struct ChecksumComparisonView: View {
    @Environment(\.locale) private var locale
    @Binding private var candidate: String
    private let digest: ToolboxChecksum
    private let filename: String
    private let prefix: String
    private struct Request: Equatable {
        let text: String
        let digest: ToolboxChecksum
        let filename: String
    }
    @State private var compared: (Request, ChecksumComparison)?

    public init(_ digest: ToolboxChecksum, filename: String, candidate: Binding<String>, prefix: String) {
        self.digest = digest
        self.filename = filename
        self._candidate = candidate
        self.prefix = prefix
    }

    public var body: some View {
        let request = Request(text: candidate, digest: digest, filename: filename)
        let placeholder = digest.algorithm == .sha256
            ? workbenchText("粘贴 SHA-256 或校验清单", "Paste SHA-256 or checksum list", locale)
            : workbenchText("粘贴校验值", "Paste checksum", locale)
        TextField(placeholder, text: $candidate, axis: .vertical)
            .lineLimit(1...5).autocorrectionDisabled().font(.body.monospaced())
            .accessibilityIdentifier(prefix + ".comparison")
            .task(id: request) {
                compared = nil
                let input = request.text
                guard !input.isEmpty else { return }
                if input.utf8.count > 128 * 1024 {
                    compared = (request, .invalid)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                let result = await Task.detached(priority: .userInitiated) { [digest, filename] in
                    digest.compare(input, filename: filename)
                }.value
                guard !Task.isCancelled, input == candidate else { return }
                compared = (request, result)
            }
        if let (previous, result) = compared, previous == request {
            Label(result.title(locale), systemImage: result == .match ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(result == .match ? Color.green : Color.red)
                .accessibilityIdentifier(prefix + ".match")
        }
    }
}

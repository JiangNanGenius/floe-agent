public enum ToolboxError: Error, Equatable, Sendable {
    case invalid(String), truncated(String), unsupported(String), limit(String)
    case staleSession, denied, revisionConflict, corruptStore
}

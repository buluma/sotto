import Foundation

/// Display-only state. Never include recording names, provider messages or transcript content.
public struct BackgroundActivity: Sendable, Equatable {
    public enum Phase: String, Sendable {
        case idle = "Idle"
        case off = "Off"
        case queued = "Queued"
        case active = "Active"
        case paused = "Paused"
        case retrying = "Retrying"
        case blocked = "Blocked"
        case failed = "Failed"
    }

    public let phase: Phase
    public let detail: String

    public init(_ phase: Phase, _ detail: String) {
        self.phase = phase
        self.detail = detail
    }
}

public struct LibraryActivity: Sendable {
    public let transcription: BackgroundActivity
    public let recovery: BackgroundActivity
    public let retention: BackgroundActivity
    public let backup: BackgroundActivity

    public init(transcription: BackgroundActivity, recovery: BackgroundActivity,
                retention: BackgroundActivity, backup: BackgroundActivity) {
        self.transcription = transcription
        self.recovery = recovery
        self.retention = retention
        self.backup = backup
    }
}

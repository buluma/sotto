import Foundation
import GRDB
import os

/// A closed set of outcomes keeps paths, transcript content and raw errors out of history.
public struct MeetingRetentionEvent: Codable, Sendable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "meeting_retention_events"
    public static let limit = 100

    public enum Outcome: String, Codable, Sendable {
        case removed, missing, retained, locked, unmanaged, failed, partial, retryRemoved, retryFailed
        case scanFailed, manualRemoved, manualPartial, manualFailed, manualLocked, manualActive
    }

    public let id: UUID
    public let date: Date
    public let days: Int?
    public let meetingID: UUID?
    public let outcome: Outcome
    public let count: Int

    public init(date: Date, days: Int? = nil, meetingID: UUID? = nil, outcome: Outcome, count: Int = 1) {
        self.id = UUID()
        self.date = date
        self.days = days
        self.meetingID = meetingID
        self.outcome = outcome
        self.count = count
    }

    /// Drops events that repeat the latest recorded decision for the same meeting
    /// (or, for meeting-less events, the same outcome). Failed sweeps rerun on
    /// every foreground activation, so repeats would otherwise evict real history.
    static func changed(_ events: [Self], since history: [Self]) -> [Self] {
        events.filter { event in
            guard let latest = history.first(where: {
                event.meetingID == nil ? $0.meetingID == nil && $0.outcome == event.outcome
                    : $0.meetingID == event.meetingID
            }) else { return true }
            return (latest.outcome, latest.days, latest.count) != (event.outcome, event.days, event.count)
        }
    }

    // Audit storage must never change cleanup or retry decisions.
    public static func record(_ events: [Self], in repository: TranscriptionRepositoryProtocol) {
        guard !events.isEmpty else { return }
        do {
            try repository.recordRetentionAudit(events)
        } catch {
            Logger(subsystem: "com.sotto.core", category: "MeetingAudioRetention")
                .error("Could not persist meeting retention history")
        }
    }
}

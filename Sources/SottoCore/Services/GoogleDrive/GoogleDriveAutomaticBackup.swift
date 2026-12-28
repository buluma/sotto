import Foundation
import OSLog

/// Durable work and receipts for the explicitly selected account and destination.
/// Local meeting artifacts remain the source of truth and are staged on demand.
public actor GoogleDriveAutomaticBackup {
    public static let shared = GoogleDriveAutomaticBackup()

    public struct Candidate: Codable, Equatable, Sendable {
        public let id: UUID
        public let title: String
        public let revision: String
        public let changedAt: Date

        public init(id: UUID, title: String, revision: String, changedAt: Date) {
            self.id = id
            self.title = title
            self.revision = revision
            self.changedAt = changedAt
        }
    }

    public struct Configuration: Codable, Equatable, Sendable {
        let generation: UUID
        let enabledAt: Date
        public let identity: GoogleDriveIdentity
        public let destination: GoogleDriveFolder
        public fileprivate(set) var paused: Bool
    }

    public struct Entry: Codable, Identifiable, Equatable, Sendable {
        public enum Phase: String, Codable, Sendable {
            case pending, uploaded, signInRequired, failed
        }

        public var id: UUID { candidate.id }
        public let candidate: Candidate
        public fileprivate(set) var phase = Phase.pending
        public fileprivate(set) var message: String?
        var attempts = 0
        var retryAt: Date?
    }

    public struct Status: Codable, Equatable, Sendable {
        public fileprivate(set) var configuration: Configuration?
        var records: [UUID: Entry] = [:]
        public var entries: [Entry] {
            records.values.sorted { $0.candidate.changedAt > $1.candidate.changedAt }
        }
    }

    private static let logger = Logger(subsystem: "com.sotto", category: "GoogleDriveBackup")
    /// Unclassified failures (Keychain, staging I/O, local locks) are often
    /// short-lived, so they retry with backoff before needing an explicit Retry.
    static let maxUnclassifiedAttempts = 5

    private let queueURL: URL
    private let account: GoogleDriveAccount
    private let uploader: any GoogleDriveBackingUp
    private let preparer: MeetingDriveBackupPreparer
    private var active = false
    private var uploading: (generation: UUID, candidate: Candidate)?
    private var lastScan: (generation: UUID, token: TranscriptionRepository.BackupChangeToken, date: Date)?
    private var libraryWithMeetings: ObjectIdentifier?

    public init(
        queueURL: URL? = nil, account: GoogleDriveAccount = .shared,
        uploader: any GoogleDriveBackingUp = GoogleDriveBackupService.shared,
        preparer: MeetingDriveBackupPreparer = MeetingDriveBackupPreparer()
    ) {
        self.queueURL =
            queueURL
            ?? URL(fileURLWithPath: AppPaths.appSupportDir)
            .appendingPathComponent("google-drive-automatic-backup.json")
        self.account = account
        self.uploader = uploader
        self.preparer = preparer
    }

    /// Unlike status(), observing activity must never repair or rewrite a damaged queue.
    public func activity() async -> BackgroundActivity {
        let state: Status
        do {
            state = try read()
        } catch {
            return BackgroundActivity(.failed, "Could not read the automatic backup queue.")
        }
        guard let config = state.configuration else {
            return BackgroundActivity(.off, "Automatic Drive backup is disabled.")
        }
        let inFlight = uploading?.generation == config.generation
        var pending = 0
        var retries = 0
        var failures = 0
        var needsSignIn = false
        for entry in state.records.values {
            switch entry.phase {
            case .uploaded: continue
            case .failed: failures += 1
            case .signInRequired: needsSignIn = true
            case .pending:
                if inFlight, uploading?.candidate == entry.candidate { continue }
                pending += 1
                if entry.retryAt != nil { retries += 1 }
            }
        }
        var details: [String] = []
        if inFlight { details.append("Backing up a meeting.") }
        if config.paused { details.append("Queue paused.") }
        if pending > 0 { details.append("\(pending) pending.") }
        if retries > 0 { details.append("\(retries) awaiting retry.") }
        if failures > 0 { details.append("\(failures) failed. Review Google Drive backups.") }
        if !config.paused, !needsSignIn, !inFlight {
            needsSignIn = (try? await account.identity()) != config.identity
        }
        if needsSignIn { details.append("Check the connected account in Google Drive backups.") }
        let phase: BackgroundActivity.Phase
        if inFlight { phase = .active }
        else if config.paused { phase = .paused }
        else if needsSignIn { phase = .blocked }
        else if failures > 0 { phase = .failed }
        else if retries > 0 { phase = .retrying }
        else if pending > 0 { phase = .queued }
        else { return BackgroundActivity(.idle, "No pending automatic backups.") }
        return BackgroundActivity(phase, details.joined(separator: " "))
    }

    public func status() throws -> Status {
        do {
            return try read()
        } catch is DecodingError {
            let lock = try GoogleDriveFileLock(url: queueURL.appendingPathExtension("lock"), nonblocking: false)
            defer { lock.release() }
            return try readSettingAsideUndecodable()
        }
    }

    public func enable(identity: GoogleDriveIdentity, destination: GoogleDriveFolder, now: Date = Date()) throws {
        try update { state in
            if let config = state.configuration, config.identity == identity, config.destination.id == destination.id {
                state.configuration?.paused = false
                return
            }
            state = Status(
                configuration: Configuration(
                    generation: UUID(), enabledAt: now, identity: identity, destination: destination, paused: false))
        }
        lastScan = nil
    }

    public func setPaused(_ paused: Bool) throws {
        try update { $0.configuration?.paused = paused }
        lastScan = nil
    }

    public func disable() throws {
        try update { $0 = Status() }
    }

    public func retry(_ id: UUID) throws {
        try update { state in
            // Pending entries may be waiting out a backoff that Retry must not reset.
            guard let entry = state.records[id], entry.phase == .failed || entry.phase == .signInRequired
            else { return }
            state.records[id] = Entry(candidate: entry.candidate)
        }
    }

    /// Keep retry eligibility on the worker's short cadence. Even without
    /// database writes, a regenerated artifact manifest can change a revision.
    public func poll(
        repository: TranscriptionRepository, now: Date = Date()
    ) throws -> (scanned: Bool, hasWork: Bool) {
        var state = try status()
        guard let config = state.configuration, !config.paused else {
            lastScan = nil
            return (false, false)
        }

        // Sample before fetching so a concurrent write forces another scan.
        let token = try repository.backupChangeToken()
        // A missing database file is recreated empty at launch. No meetings
        // proves deletion only if this Library held some earlier in the session.
        // Otherwise hold the queue: an upload attempt would also drop its entry.
        if try repository.hasMeetings() {
            libraryWithMeetings = token.queue
        } else if libraryWithMeetings != token.queue {
            return (false, false)
        }
        let elapsed = lastScan.map { now.timeIntervalSince($0.date) } ?? 0
        let scan = lastScan?.generation != config.generation || lastScan?.token != token
            || elapsed < 0 || elapsed >= 60
        if scan {
            let candidates = try repository.fetchAutomaticDriveBackupCandidates()
            let unmatched = Set(state.records.keys).subtracting(candidates.map(\.id))
            let missing = try repository.missingTranscriptionIDs(unmatched)
            let removed = missing.compactMap { state.records[$0] }
            state = try reconcile(candidates, expected: config, removed: removed)
            guard state.configuration == config else {
                lastScan = nil
                return (true, false)
            }
            lastScan = (config.generation, token, now)
        }
        let hasWork = state.records.values.contains {
            $0.phase == .pending && ($0.retryAt ?? .distantPast) <= now
        }
        return (scan, hasWork)
    }

    /// Candidates alone cannot prove deletion. Only a Library poll can prune entries.
    public func discover(_ candidates: [Candidate]) throws {
        _ = try reconcile(candidates, expected: nil)
    }

    private func reconcile(
        _ candidates: [Candidate], expected: Configuration?, removed: [Entry] = []
    ) throws -> Status {
        try update { state in
            guard let config = state.configuration, expected == nil || expected == config else { return }
            // Another process can update the queue during discovery. Remove only
            // the exact entries whose absence was checked against the Library.
            for entry in removed where state.records[entry.id] == entry {
                state.records.removeValue(forKey: entry.id)
            }
            for candidate in candidates {
                let prior = state.records[candidate.id]
                guard (prior != nil || candidate.changedAt >= config.enabledAt),
                    prior?.candidate.revision != candidate.revision,
                    prior.map({ $0.candidate.changedAt <= candidate.changedAt }) ?? true
                else { continue }
                state.records[candidate.id] = Entry(candidate: candidate)
            }
        }
    }

    /// Attempts one eligible entry. A process exit leaves it pending, and the
    /// uploader reuses its Drive IDs when the worker restages it on restart.
    public func uploadNext(
        now: Date? = nil, source: @Sendable (UUID) async throws -> MeetingDriveBackupSource?
    ) async throws -> Bool {
        guard !active else { return false }
        active = true
        defer { active = false }
        let lease: GoogleDriveFileLock
        do {
            lease = try GoogleDriveFileLock(url: queueURL.appendingPathExtension("worker.lock"), nonblocking: true)
        } catch GoogleDriveError.busy {
            return false
        }
        defer { lease.release() }
        let state = try status()
        let eligibilityTime = now ?? Date()
        guard let config = state.configuration, !config.paused,
            var entry = state.entries.reversed().first(where: {
                $0.phase == .pending && ($0.retryAt ?? .distantPast) <= eligibilityTime
            })
        else { return false }
        // The account is shared by every entry. An unreadable Keychain or a
        // disconnected or different account holds the queue instead of
        // recording the same failure on each entry in turn.
        guard try await account.identity() == config.identity else { return false }
        uploading = (config.generation, entry.candidate)
        defer { uploading = nil }
        do {
            guard let current = try await source(entry.id) else {
                try save(nil, replacing: entry, configuration: config)
                return true
            }
            let snapshots = try await preparer.prepare([current])
            do {
                let latest = try status()
                // Pausing lets this staged upload finish; only a new generation
                // (turned off, or a different account or destination) drops it.
                guard latest.configuration?.generation == config.generation,
                    latest.records[entry.id]?.candidate == entry.candidate
                else {
                    await preparer.cleanup(snapshots)
                    return false
                }
                for snapshot in snapshots {
                    try await uploader.upload(snapshot, to: config.destination, identity: config.identity) { _ in }
                }
            } catch {
                await preparer.cleanup(snapshots)
                throw error
            }
            await preparer.cleanup(snapshots)
            entry.phase = .uploaded
            entry.message = nil
            entry.retryAt = nil
        } catch {
            try Task.checkCancellation()
            let failure =
                error is CancellationError
                ? GoogleDriveError.authenticationRequired("Reconnect the Google account selected for automatic backup.")
                : error
            Self.record(failure, on: &entry, now: now ?? Date())
        }
        try save(entry, replacing: entry, configuration: config)
        return true
    }

    private func save(_ entry: Entry?, replacing previous: Entry, configuration: Configuration) throws {
        try update { state in
            guard state.configuration?.generation == configuration.generation,
                state.records[previous.id]?.candidate == previous.candidate
            else { return }
            state.records[previous.id] = entry
        }
    }

    @discardableResult
    private func update(_ change: (inout Status) -> Void) throws -> Status {
        let lock = try GoogleDriveFileLock(url: queueURL.appendingPathExtension("lock"), nonblocking: false)
        defer { lock.release() }
        var state = try readSettingAsideUndecodable()
        let previous = state
        change(&state)
        guard state != previous else { return state }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(state)
        try data.write(to: queueURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: queueURL.path)
        return state
    }

    private func read() throws -> Status {
        guard FileManager.default.fileExists(atPath: queueURL.path) else { return Status() }
        return try JSONDecoder().decode(Status.self, from: Data(contentsOf: queueURL))
    }

    /// Callers hold the queue lock. An undecodable queue (truncated, or from an
    /// incompatible build) would otherwise block every control, including
    /// Turn off, so its bytes are kept aside and automatic backup reads as off.
    private func readSettingAsideUndecodable() throws -> Status {
        do {
            return try read()
        } catch is DecodingError {
            let aside = queueURL.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.removeItem(at: aside)
            try FileManager.default.moveItem(at: queueURL, to: aside)
            Self.logger.error("Set aside an unreadable automatic Drive backup queue; automatic backup is off.")
            return Status()
        }
    }

    private static func record(_ error: Error, on entry: inout Entry, now: Date) {
        entry.attempts += 1
        entry.message = (error as? GoogleDriveError)?.errorDescription ?? "The meeting backup could not be completed."
        switch error {
        case GoogleDriveError.authenticationRequired, GoogleDriveError.http(401), GoogleDriveError.api(401, _, _):
            entry.phase = .signInRequired
        case GoogleDriveError.busy:
            entry.retryAt = now.addingTimeInterval(30)
        case let error as URLError:
            if [
                .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed,
            ].contains(error.code) {
                entry.message = "Waiting for a connection to Google Drive."
                entry.retryAt = nextRetry(attempts: entry.attempts, now: now)
            } else {
                entry.phase = .failed
            }
        case GoogleDriveError.api(403, _, "rateLimitExceeded"), GoogleDriveError.api(403, _, "userRateLimitExceeded"):
            entry.retryAt = nextRetry(attempts: entry.attempts, now: now)
        case GoogleDriveError.http(let status), GoogleDriveError.api(let status, _, _):
            if status == 408 || status == 429 || (500..<600).contains(status) {
                entry.retryAt = nextRetry(attempts: entry.attempts, now: now)
            } else {
                entry.phase = .failed
            }
        default:
            if entry.attempts < maxUnclassifiedAttempts {
                entry.retryAt = nextRetry(attempts: entry.attempts, now: now)
            } else {
                entry.phase = .failed
            }
        }
    }

    private static func nextRetry(attempts: Int, now: Date) -> Date {
        now.addingTimeInterval(min(900, 15 * pow(2, Double(min(attempts - 1, 6)))))
    }
}

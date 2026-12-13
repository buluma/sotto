import Foundation
import os

public enum TranscriptionAssetCleanupError: Error, LocalizedError {
    case removalFailed(path: String, reason: String)
    case meetingAudioFinalizationInProgress

    public var errorDescription: String? {
        switch self {
        case .removalFailed(_, let reason):
            return "Could not remove app-owned audio: \(reason)"
        case .meetingAudioFinalizationInProgress:
            return TranscriptionAssetCleanup.meetingAudioFinalizationInProgressMessage
        }
    }
}

public struct MeetingAudioDetachResult: Sendable {
    public let removedOwnedAudio: Bool
    public let hadAudioPath: Bool

    public var detached: Bool {
        removedOwnedAudio || !hadAudioPath
    }
}

public struct MeetingAudioCleanupPreview: Equatable, Sendable {
    public struct Meeting: Equatable, Sendable, Identifiable {
        public var id: String { folder.path }
        public let title: String
        public var fileCount: Int { files.count }
        public var estimatedBytes: Int64 { files.reduce(0) { $0 + $1.size } }
        fileprivate let folder: URL
        fileprivate let references: [MeetingAudioReference]
        fileprivate let files: [AudioFile]
    }

    fileprivate struct AudioFile: Equatable, Sendable {
        let url: URL
        let size: Int64
        let modified: Date
        let device: UInt64
        let inode: UInt64

        init(_ url: URL, fileManager: FileManager) throws {
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                let size = attributes[.size] as? NSNumber,
                let modified = attributes[.modificationDate] as? Date,
                let device = attributes[.systemNumber] as? NSNumber,
                let inode = attributes[.systemFileNumber] as? NSNumber
            else { throw MeetingAudioCleanupPreview.changed }
            self.url = url
            self.size = size.int64Value
            self.modified = modified
            self.device = device.uint64Value
            self.inode = inode.uint64Value
        }
    }

    fileprivate static var changed: TranscriptionAssetCleanupError {
        .removalFailed(path: "", reason: "Meeting audio changed. Review the files again before clearing.")
    }

    public let meetings: [Meeting]
    public let lockedSessions: [String]
    public let excludedAudioCount: Int
    public var fileCount: Int { meetings.reduce(0) { $0 + $1.fileCount } }
    public var estimatedBytes: Int64 { meetings.reduce(0) { $0 + $1.estimatedBytes } }
    public var canClear: Bool { !meetings.isEmpty && lockedSessions.isEmpty }
    fileprivate let root: URL
}

public enum TranscriptionAssetCleanup {
    public static let unmanagedMeetingAudioMessage =
        "Meeting audio is not stored in Sotto's managed recordings folder."
    public static let meetingAudioFinalizationInProgressMessage =
        "Meeting audio can be removed after transcription finishes or stops."

    private static let logger = Logger(
        subsystem: "com.sotto.core",
        category: "TranscriptionAssetCleanup"
    )
    private static let standardMeetingAudioFileNames = MeetingArtifactAudioFileNames.managedReadCompatible
    private static let managedMeetingAudioExtensions: Set<String> = [
        "aac",
        "caf",
        "flac",
        "m4a",
        "mp3",
        "wav",
    ]

    public static func isStandardMeetingAudioFileName(_ fileName: String) -> Bool {
        standardMeetingAudioFileNames.contains(fileName)
    }

    public static func isManagedMeetingAudioFileName(_ fileName: String) -> Bool {
        managedMeetingAudioExtensions.contains(URL(fileURLWithPath: fileName).pathExtension.lowercased())
    }

    public static func removeOwnedAssets(
        for transcription: Transcription,
        fileManager: FileManager = .default
    ) throws {
        try withMeetingMediaMutationLease(for: transcription) {
            try removeOwnedAssetsUnlocked(for: transcription, fileManager: fileManager)
        }
    }

    /// Removes an owned asset and deletes its transcription row under a
    /// single meeting-media mutation lease, so a future split preparing or
    /// publishing media for the same recordings root cannot observe the two
    /// phases torn apart. Callers that already delete rows and files
    /// separately should migrate to this entry point rather than
    /// reintroducing an unlocked two-step sequence.
    @discardableResult
    public static func deleteTranscription(
        _ transcription: Transcription,
        repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager = .default
    ) throws -> Bool {
        try TranscriptionDeletionCoordinator.delete(transcription, repository: repository) {
            try removeOwnedAssetsUnlocked(for: $0, fileManager: fileManager)
        }
    }

    @discardableResult
    public static func removeOwnedMeetingAudio(
        for transcription: Transcription,
        fileManager: FileManager = .default
    ) throws -> Bool {
        try withMeetingMediaMutationLease(for: transcription) {
            try removeOwnedMeetingAudioUnlocked(for: transcription, fileManager: fileManager)
        }
    }

    @discardableResult
    public static func detachOwnedMeetingAudio(
        for transcription: Transcription,
        repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager = .default
    ) throws -> MeetingAudioDetachResult {
        try detachOwnedMeetingAudio(for: transcription, repository: repository, fileManager: fileManager) { _ in }
    }

    static func detachOwnedMeetingAudio(
        for transcription: Transcription,
        repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager,
        didRemove: (URL) -> Void
    ) throws -> MeetingAudioDetachResult {
        try withMeetingMediaMutationLease(for: transcription) {
            try detachOwnedMeetingAudioUnlocked(
                for: transcription, repository: repository, fileManager: fileManager, didRemove: didRemove)
        }
    }

    /// Runs `body` under an advisory mutation lease held on the meeting's
    /// recordings root (the session folder's parent, so the lease's identity
    /// survives the session folder itself being deleted mid-operation).
    /// Non-meeting sources and meeting rows with no resolvable folder have no
    /// shared root to protect against a future split, so `body` runs
    /// unlocked -- matching their unchanged, non-racing removal paths.
    static func withMeetingMediaMutationLease<T>(
        for transcription: Transcription,
        _ body: () throws -> T
    ) throws -> T {
        guard let rootURL = meetingMutationRootURL(for: transcription) else {
            return try body()
        }
        let lease = try MeetingMediaMutationLease.acquire(roots: [rootURL])
        defer { lease.release() }
        return try body()
    }

    private static func meetingMutationRootURL(for transcription: Transcription) -> URL? {
        guard transcription.sourceType == .meeting,
              let folderURL = MeetingArtifactStore.sessionFolderURL(for: transcription) else {
            return nil
        }
        return folderURL.standardizedFileURL.deletingLastPathComponent()
    }

    static func removeOwnedAssetsUnlocked(
        for transcription: Transcription,
        fileManager: FileManager
    ) throws {
        switch transcription.sourceType {
        case .youtube, .podcast:
            // Both downloaded-media sources store their audio under the shared
            // app-managed downloads directory; the same prefix guard applies.
            guard let filePath = transcription.filePath, !filePath.isEmpty else { return }
            try removeDownloadedMediaFile(at: URL(fileURLWithPath: filePath), fileManager: fileManager)
        case .meeting:
            _ = try removeOwnedMeetingAudioUnlocked(for: transcription, fileManager: fileManager)
        case .file:
            return
        }
    }

    @discardableResult
    private static func removeOwnedMeetingAudioUnlocked(
        for transcription: Transcription,
        fileManager: FileManager
    ) throws -> Bool {
        guard transcription.sourceType == .meeting,
              let folderURL = MeetingArtifactStore.sessionFolderURL(for: transcription)?.standardizedFileURL else {
            return false
        }

        return try removeMeetingFolder(at: folderURL, fileManager: fileManager)
    }

    private static func detachOwnedMeetingAudioUnlocked(
        for transcription: Transcription,
        repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager,
        didRemove: (URL) -> Void
    ) throws -> MeetingAudioDetachResult {
        let hasAudioPath = !(transcription.filePath?.isEmpty ?? true)
        guard hasAudioPath else {
            let result = MeetingAudioDetachResult(removedOwnedAudio: false, hadAudioPath: false)
            try repository.updateFilePath(id: transcription.id, filePath: nil)
            return result
        }
        guard !MeetingAudioFile.isFinalizationInProgress(for: transcription, fileManager: fileManager) else {
            throw TranscriptionAssetCleanupError.meetingAudioFinalizationInProgress
        }
        guard let removalPlan = try meetingAudioRemovalPlan(for: transcription, fileManager: fileManager) else {
            return MeetingAudioDetachResult(removedOwnedAudio: false, hadAudioPath: true)
        }

        try repository.updateMeetingArtifactFolderPath(
            id: transcription.id,
            folderPath: removalPlan.folderURL.path
        )
        do {
            try removeMeetingAudioFiles(removalPlan, fileManager: fileManager, didRemove: didRemove)
        } catch let removalError {
            // The candidate set is unordered, so a mid-loop failure can leave the
            // playback file (the one `filePath` points at) already deleted
            // while a source file removal throws. Keep the
            // DB pointer consistent with disk: if the mixed file is gone, clear
            // `filePath` so the row stops advertising playable audio and the
            // next retention sweep can retry the remaining sources independently.
            // Re-throw so callers still learn the removal was incomplete.
            if let mixedAudioURL = removalPlan.mixedAudioURL,
               !fileManager.fileExists(atPath: mixedAudioURL.path) {
                do {
                    try repository.detachMeetingPlayback(id: transcription.id, cleanupPending: true)
                } catch {
                    logger.warning(
                        "Failed to clear stranded meeting audio path after partial removal: \(String(describing: error), privacy: .private)"
                    )
                }
            }
            throw removalError
        }
        try repository.updateFilePath(id: transcription.id, filePath: nil)
        return MeetingAudioDetachResult(removedOwnedAudio: true, hadAudioPath: true)
    }

    /// Only retention candidates explicitly marked pending may enter this path.
    /// Returns false when the row changed or its folder cannot currently be
    /// proven to be a meeting folder (moved, deleted or on an unmounted
    /// volume). The pending flag stays set so a later sweep can retry, but
    /// the sweep reports a skip instead of a failure that would rerun it on
    /// every activation.
    static func retryMeetingAudioCleanup(
        for transcription: Transcription,
        repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager
    ) throws -> Bool {
        try withMeetingMediaMutationLease(for: transcription) {
            guard let current = try repository.fetch(id: transcription.id),
                current.status == .completed, current.filePath == nil,
                let folder = MeetingArtifactStore.sessionFolderURL(for: current)?.standardizedFileURL,
                folder == MeetingArtifactStore.sessionFolderURL(for: transcription)?.standardizedFileURL,
                isKnownMeetingFolder(folder, fileManager: fileManager)
            else {
                return false
            }
            try assertMeetingFolderUnlocked(folder, fileManager: fileManager, message: "Refusing locked cleanup retry")
            for name in standardMeetingAudioFileNames {
                let url = folder.appendingPathComponent(name)
                do {
                    let attributes = try fileManager.attributesOfItem(atPath: url.path)
                    guard attributes[.type] as? FileAttributeType == .typeRegular else {
                        throw TranscriptionAssetCleanupError.removalFailed(path: url.path, reason: "Unexpected audio file type")
                    }
                    try fileManager.removeItem(at: url)
                } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                    continue
                }
            }
            try repository.detachMeetingPlayback(id: current.id, cleanupPending: false)
            return true
        }
    }

    private static func meetingAudioRemovalPlan(
        for transcription: Transcription,
        fileManager: FileManager
    ) throws -> MeetingAudioRemovalPlan? {
        guard transcription.sourceType == .meeting,
              let filePath = transcription.filePath,
              !filePath.isEmpty else {
            return nil
        }

        let mixedAudioURL = URL(fileURLWithPath: filePath).standardizedFileURL
        let folderURL = (MeetingArtifactStore.sessionFolderURL(for: transcription)
            ?? mixedAudioURL.deletingLastPathComponent())
            .standardizedFileURL

        guard isKnownMeetingFolder(folderURL, fileManager: fileManager) else {
            logger.warning(
                "Refusing to remove meeting audio outside app support: \(folderURL.path, privacy: .private)"
            )
            return nil
        }
        try assertMeetingFolderUnlocked(
            folderURL,
            fileManager: fileManager,
            message: "Refusing to remove audio from locked meeting folder"
        )

        return MeetingAudioRemovalPlan(
            folderURL: folderURL,
            candidates: meetingAudioFileCandidates(mixedAudioURL: mixedAudioURL, folderURL: folderURL),
            mixedAudioURL: mixedAudioURL
        )
    }

    private static func removeMeetingAudioFiles(
        _ plan: MeetingAudioRemovalPlan,
        fileManager: FileManager,
        didRemove: (URL) -> Void = { _ in }
    ) throws {
        for candidate in plan.candidates {
            if try removeItem(at: candidate, fileManager: fileManager) {
                didRemove(candidate)
            }
        }
    }

    private static func meetingAudioFileCandidates(mixedAudioURL: URL, folderURL: URL) -> Set<URL> {
        var candidates = Set(
            standardMeetingAudioFileNames.map { folderURL.appendingPathComponent($0).standardizedFileURL }
        )
        if mixedAudioURL.deletingLastPathComponent().standardizedFileURL == folderURL,
           managedMeetingAudioExtensions.contains(mixedAudioURL.pathExtension.lowercased()) {
            candidates.insert(mixedAudioURL)
        }
        return candidates
    }

    /// Clears every managed meeting audio file under `directoryPath` and
    /// detaches the affected rows' stored audio paths under a single meeting
    /// media mutation lease held on that exact root, so a future split
    /// preparing/publishing media anywhere under the root cannot observe the
    /// file-removal and repository-detach phases torn apart. Callers that
    /// already do both steps unlocked should migrate to this entry point.
    @discardableResult
    public static func clearManagedMeetingAudio(
        under directoryPath: String,
        repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager = .default,
        reviewed: MeetingAudioCleanupPreview? = nil
    ) throws -> [UUID] {
        // Counts only files this call removed; confirmed-missing paths are
        // detached too but are not reported as removals.
        var removedFileCount = 0
        var completed = false
        defer {
            let outcome: MeetingRetentionEvent.Outcome = completed ? .manualRemoved :
                (removedFileCount == 0 ? .manualFailed : .manualPartial)
            MeetingRetentionEvent.record([MeetingRetentionEvent(
                date: Date(), outcome: outcome, count: removedFileCount)], in: repository)
        }
        let rootURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let lease = try MeetingMediaMutationLease.acquire(roots: [rootURL])
        defer { lease.release() }

        let references = try repository.meetingAudioReferences()
        let plan = try meetingAudioPlan(under: directoryPath, fileManager: fileManager,
            references: references, includeExclusions: reviewed != nil)
        if let reviewed, reviewed != plan { throw MeetingAudioCleanupPreview.changed }
        var removedPaths = Set<String>()
        do {
            try removePlannedAudio(plan, fileManager: fileManager) { removed in
                removedPaths.insert(removed.path)
                removedFileCount += 1
            }
        } catch let removalError {
            if !removedPaths.isEmpty {
                do {
                    try repository.clearStoredAudioPathsForMeetingTranscriptions(
                        under: directoryPath, matching: removedPaths)
                } catch {
                    logger.warning(
                        "Failed to clear audio paths after partial bulk removal: \(String(describing: error), privacy: .private)"
                    )
                }
            }
            throw removalError
        }
        // A reviewed cleanup must never detach a reference outside the confirmed file set.
        guard reviewed == nil else {
            let ids = try repository.clearStoredAudioPathsForMeetingTranscriptions(
                under: directoryPath, matching: removedPaths)
            completed = true
            return ids
        }
        // Unreviewed cleanup skips hidden, nested and unowned files. Only a
        // positive missing-file result is equivalent to having removed a stored path.
        let root = rootURL.standardizedFileURL
        let resolvedPrefix = root.resolvingSymlinksInPath().path + "/"
        var incomplete = false
        for path in references.map(\.filePath) where !path.isEmpty {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
            guard url.path.hasPrefix(root.path + "/") || (parent.path + "/").hasPrefix(resolvedPrefix) else { continue }
            do {
                _ = try fileManager.attributesOfItem(atPath: url.path)
                incomplete = true
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                removedPaths.insert(url.path)
            } catch {
                incomplete = true
            }
        }
        let cleared = try repository.clearStoredAudioPathsForMeetingTranscriptions(
            under: directoryPath, matching: removedPaths)
        if incomplete {
            throw TranscriptionAssetCleanupError.removalFailed(
                path: directoryPath, reason: "Some meeting audio remains or could not be verified.")
        }
        completed = true
        return cleared
    }

    public static func removeManagedMeetingAudioFiles(
        under directoryPath: String,
        fileManager: FileManager = .default
    ) throws {
        let rootURL = URL(fileURLWithPath: directoryPath, isDirectory: true).standardizedFileURL
        guard fileManager.fileExists(atPath: rootURL.path) else { return }

        let lease = try MeetingMediaMutationLease.acquire(roots: [rootURL])
        defer { lease.release() }
        let plan = try meetingAudioPlan(under: directoryPath, fileManager: fileManager,
            references: nil, includeExclusions: false)
        try removePlannedAudio(plan, fileManager: fileManager)
    }

    public static func previewMeetingAudio(
        under directoryPath: String, repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager = .default
    ) throws -> MeetingAudioCleanupPreview {
        try meetingAudioPlan(under: directoryPath, fileManager: fileManager,
            references: repository.meetingAudioReferences())
    }

    private static func meetingAudioPlan(
        under directoryPath: String, fileManager: FileManager, references: [MeetingAudioReference]?,
        includeExclusions: Bool = true
    ) throws -> MeetingAudioCleanupPreview {
        let root = URL(fileURLWithPath: directoryPath, isDirectory: true).standardizedFileURL
        let resolvedRoot = root.resolvingSymlinksInPath()
        let folders: [URL]
        do {
            folders = try fileManager.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsPackageDescendants])
        } catch CocoaError.fileReadNoSuchFile {
            return MeetingAudioCleanupPreview(meetings: [], lockedSessions: [], excludedAudioCount: 0, root: root)
        }
        let byFolder = Dictionary(grouping: (references ?? []).filter { !$0.filePath.isEmpty }) {
            URL(fileURLWithPath: $0.filePath).standardizedFileURL.deletingLastPathComponent()
                .resolvingSymlinksInPath().path
        }
        var meetings: [MeetingAudioCleanupPreview.Meeting] = []
        var locked: [String] = []
        var excluded = 0
        for folder in folders.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true,
                folder.resolvingSymlinksInPath().deletingLastPathComponent().path == resolvedRoot.path
            else { continue }
            let rows = (byFolder[folder.resolvingSymlinksInPath().path] ?? []).sorted { $0.id.uuidString < $1.id.uuidString }
            let title = rows.isEmpty ? folder.lastPathComponent : rows.map(\.fileName).joined(separator: ", ")
            if fileManager.fileExists(atPath: MeetingRecordingLockFileStore.lockFileURL(for: folder).path) {
                locked.append(title)
                continue
            }
            let storedNames = Set(rows.map { URL(fileURLWithPath: $0.filePath).lastPathComponent })
            // Settings and CLI supply Library paths. The file-only helper also
            // supports legacy sessions identified by their canonical playback.
            // Recording metadata covers untranscribed sessions and rows whose
            // playback was already detached by a partial cleanup.
            let owned = !storedNames.isEmpty || hasMeetingArtifactManifest(in: folder)
                || fileManager.fileExists(atPath: MeetingRecordingMetadataStore.metadataURL(for: folder).path)
                || (references == nil && MeetingArtifactAudioFileNames.resolvePlaybackURL(
                    in: folder, fileManager: fileManager).exists)
            guard owned || includeExclusions else { continue }
            let audio = try managedMeetingAudioFiles(in: folder, fileManager: fileManager)
            let selected = audio.filter {
                let name = $0.lastPathComponent
                return owned && (storedNames.contains(name) || isStandardMeetingAudioFileName(name) || name == "source-capture.wav")
            }
            excluded += audio.count - selected.count
            guard !selected.isEmpty else { continue }
            let files = try selected.sorted { $0.path < $1.path }.map {
                try MeetingAudioCleanupPreview.AudioFile($0, fileManager: fileManager)
            }
            meetings.append(.init(title: title, folder: folder, references: rows, files: files))
        }
        return MeetingAudioCleanupPreview(
            meetings: meetings, lockedSessions: locked, excludedAudioCount: excluded, root: root)
    }

    private static func removePlannedAudio(
        _ plan: MeetingAudioCleanupPreview, fileManager: FileManager,
        didRemove: (URL) -> Void = { _ in }
    ) throws {
        guard plan.lockedSessions.isEmpty else {
            throw TranscriptionAssetCleanupError.removalFailed(
                path: plan.root.path, reason: "meeting audio is still awaiting transcription or recovery")
        }
        for meeting in plan.meetings {
            for file in meeting.files {
                try assertMeetingFolderUnlocked(meeting.folder, fileManager: fileManager,
                    message: "Refusing bulk audio cleanup after meeting folder became locked")
                guard try MeetingAudioCleanupPreview.AudioFile(file.url, fileManager: fileManager) == file else {
                    throw MeetingAudioCleanupPreview.changed
                }
                if try removeItem(at: file.url, fileManager: fileManager) { didRemove(file.url) }
            }
        }
    }

    private static func removeDownloadedMediaFile(at fileURL: URL, fileManager: FileManager) throws {
        let downloadsRootURL = URL(fileURLWithPath: AppPaths.youtubeDownloadsDir, isDirectory: true)
            .standardizedFileURL
        let targetURL = fileURL.standardizedFileURL

        guard targetURL.path.hasPrefix(downloadsRootURL.path + "/") else {
            logger.warning(
                "Refusing to remove downloaded-media asset outside app support: \(targetURL.path, privacy: .private)"
            )
            return
        }

        try removeItem(at: targetURL, fileManager: fileManager)
    }

    @discardableResult
    private static func removeMeetingFolder(at folderURL: URL, fileManager: FileManager) throws -> Bool {
        guard isKnownMeetingFolder(folderURL, fileManager: fileManager) else {
            logger.warning(
                "Refusing to remove meeting folder outside app support: \(folderURL.path, privacy: .private)"
            )
            return false
        }
        try assertMeetingFolderUnlocked(
            folderURL,
            fileManager: fileManager,
            message: "Refusing to remove locked meeting folder"
        )
        try removeItem(at: folderURL, fileManager: fileManager)
        return true
    }

    private static func managedMeetingAudioFiles(in folderURL: URL, fileManager: FileManager) throws -> Set<URL> {
        let files = try fileManager.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )

        return Set(try files.compactMap { fileURL -> URL? in
            guard
                isManagedMeetingAudioFileName(fileURL.lastPathComponent),
                try fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else { return nil }
            return fileURL.standardizedFileURL
        })
    }

    private static func assertMeetingFolderUnlocked(
        _ folderURL: URL,
        fileManager: FileManager,
        message: String
    ) throws {
        let lockURL = MeetingRecordingLockFileStore.lockFileURL(for: folderURL)
        guard !fileManager.fileExists(atPath: lockURL.path) else {
            logger.warning("\(message, privacy: .public): \(folderURL.path, privacy: .private)")
            throw TranscriptionAssetCleanupError.removalFailed(
                path: folderURL.path,
                reason: "meeting audio is still awaiting transcription or recovery"
            )
        }
    }

    private static func isKnownMeetingFolder(_ folderURL: URL, fileManager: FileManager) -> Bool {
        let knownRoots = [
            AppPaths.defaultMeetingRecordingsDir,
            AppPaths.meetingRecordingsDir,
        ].map {
            URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
        }
        if knownRoots.contains(where: { folderURL.path.hasPrefix($0.path + "/") }) {
            return true
        }
        if fileManager.fileExists(atPath: MeetingRecordingMetadataStore.metadataURL(for: folderURL).path) {
            return true
        }
        return hasMeetingArtifactManifest(in: folderURL)
    }

    private static func hasMeetingArtifactManifest(in folderURL: URL) -> Bool {
        let manifestURL = folderURL.appendingPathComponent(MeetingArtifactStore.manifestFileName)
        guard let data = try? Data(contentsOf: manifestURL) else { return false }
        return ((try? JSONDecoder().decode(MeetingArtifactManifestProbe.self, from: data))?.schema) == MeetingArtifactStore.schema
    }

    @discardableResult
    private static func removeItem(at url: URL, fileManager: FileManager) throws -> Bool {
        guard fileManager.fileExists(atPath: url.path) else { return false }
        do {
            try fileManager.removeItem(at: url)
            return true
        } catch {
            logger.warning(
                "Failed to remove transcription asset at \(url.path, privacy: .private): \(String(describing: error), privacy: .private)"
            )
            throw TranscriptionAssetCleanupError.removalFailed(
                path: url.path,
                reason: error.localizedDescription
            )
        }
    }
}

private struct MeetingArtifactManifestProbe: Decodable {
    let schema: String
}

private struct MeetingAudioRemovalPlan {
    let folderURL: URL
    let candidates: Set<URL>
    /// The audio file `transcription.filePath` points at (the canonical mixed
    /// recording). `nil` for bulk folder cleanup, which has no single owning row.
    let mixedAudioURL: URL?
}

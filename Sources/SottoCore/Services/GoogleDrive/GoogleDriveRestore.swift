import CryptoKit
import Foundation

public struct DriveRestorePreview: Sendable {
    public let folder: String
    public let identity: GoogleDriveIdentity
    public var title: String { manifest.meeting.title }
    public var id: UUID { manifest.meeting.id }
    public var date: Date { manifest.meeting.createdAt }
    public var files: [String] { items.map(\.name) }
    public var bytes: Int64 { items.reduce(0) { $0 + $1.length } }
    public let legacy: Bool
    /// The meeting has a playback recording that the version that made this backup did not upload.
    public let playbackNotBackedUp: Bool
    fileprivate let manifest: MeetingArtifactManifest
    fileprivate let items: [DriveRestoreFile]
}

private struct DriveRestoreFile: Decodable, Sendable, Equatable {
    let id: String
    let name: String
    let size: String?
    let sha256Checksum: String?
    var length: Int64 { size.flatMap(Int64.init) ?? -1 }
}

extension GoogleDriveBackupService {
    private static let invalidBackup = GoogleDriveError.message(
        "This meeting backup is incomplete, damaged or changed. Finish the backup and preview it again.")

    public func previewRestore(folder: String, identity: GoogleDriveIdentity) async throws -> DriveRestorePreview {
        try Self.validateID(folder)
        let allowed = Set(MeetingDriveBackupPreparer.retainedNames + [
            "manifest.json", "meeting.md", "transcript.json", "notes.md", "prompt-results.json",
        ])
        struct Page: Decodable {
            let files: [DriveRestoreFile]
            let nextPageToken: String?
            let incompleteSearch: Bool?
        }
        var items: [String: DriveRestoreFile] = [:]
        var page: String?
        repeat {
            let response = try await request("GET", path: "files", query: [
                "q": "'\(folder)' in parents and trashed = false",
                "fields": "nextPageToken,incompleteSearch,files(id,name,size,sha256Checksum)",
                "pageSize": "1000", "pageToken": page ?? "",
            ], identity: identity)
            let listing = try JSONDecoder().decode(Page.self, from: response.data)
            guard listing.incompleteSearch != true else { throw Self.invalidBackup }
            for item in listing.files where allowed.contains(item.name) {
                try Self.validateID(item.id)
                let audio = item.name.hasSuffix(".m4a")
                guard items[item.name] == nil, item.sha256Checksum?.count == 64,
                    item.length > 0, item.length <= (audio ? 64 << 30 : 64 << 20)
                else { throw Self.invalidBackup }
                items[item.name] = item
            }
            page = listing.nextPageToken
        } while page != nil

        guard let file = items["manifest.json"], file.length <= 4 << 20 else { throw Self.invalidBackup }
        var data = Data()
        try await download(file, identity: identity) { data.append($0) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        struct Inventory: Decodable { let driveSHA256: [String: String]? }
        guard let manifest = try? decoder.decode(MeetingArtifactManifest.self, from: data),
            manifest.schema == MeetingArtifactStore.schema, manifest.schemaVersion == MeetingArtifactStore.schemaVersion,
            manifest.meeting.status == .completed, !manifest.meeting.title.isEmpty
        else { throw Self.invalidBackup }
        let inventory = try decoder.decode(Inventory.self, from: data).driveSHA256
        let paths = manifest.files
        var required: Set<String> = ["meeting.md", "transcript.json", "prompt-results.json"]
        func require(_ path: String?, names: Set<String>) throws {
            guard let path else { return }
            let name = (path as NSString).lastPathComponent
            guard names.contains(name) else { throw Self.invalidBackup }
            required.insert(name)
        }
        // Versions that did not upload meeting.m4a still named it in the manifest. Checksum
        // lists from those versions omit it, and backups without a list all predate its upload.
        // A listed file that is missing or altered is still damage.
        let legacyPlayback = MeetingArtifactAudioFileNames.legacyPlayback
        let playbackNotBackedUp = inventory?[legacyPlayback] == nil
            && paths.playbackAudioPath.map { ($0 as NSString).lastPathComponent } == legacyPlayback
        if !playbackNotBackedUp {
            try require(paths.playbackAudioPath, names: ["meeting-playback.m4a", legacyPlayback])
        }
        try require(paths.rawMicrophoneAudioPath, names: ["microphone-raw.m4a", "microphone.m4a"])
        try require(paths.rawSystemAudioPath, names: ["system-raw.m4a", "system.m4a"])
        try require(paths.cleanedMicrophoneAudioPath, names: ["microphone-cleaned.m4a"])
        try require(paths.metadataPath, names: ["meeting-recording-metadata.json"])
        try require(paths.notesPath, names: ["notes.md"])
        if let inventory {
            guard required.isSubset(of: inventory.keys), inventory["manifest.json"] == nil,
                inventory.allSatisfy({ items[$0.key]?.sha256Checksum == $0.value })
            else { throw Self.invalidBackup }
            required = Set(inventory.keys)
        }
        guard required.isSubset(of: items.keys), !required.contains("manifest.json") else { throw Self.invalidBackup }
        required.insert("manifest.json")
        return DriveRestorePreview(
            folder: folder, identity: identity, legacy: inventory == nil, playbackNotBackedUp: playbackNotBackedUp,
            manifest: manifest,
            items: required.sorted().compactMap { items[$0] })
    }

    // Keep large recordings out of memory and pin every chunk to the preview's digest.
    private func download(
        _ item: DriveRestoreFile, identity: GoogleDriveIdentity, consume: (Data) throws -> Void
    ) async throws {
        var digest = SHA256()
        var offset: Int64 = 0
        while offset < item.length {
            let end = min(item.length, offset + 4 * 1024 * 1024)
            let response = try await request("GET", path: "files/\(item.id)", query: ["alt": "media"],
                headers: ["Range": "bytes=\(offset)-\(end - 1)"], identity: identity)
            guard response.data.count == end - offset else { throw Self.invalidBackup }
            try Task.checkCancellation()
            digest.update(data: response.data)
            try consume(response.data)
            offset = end
        }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == item.sha256Checksum else {
            throw Self.invalidBackup
        }
    }

    public func restore(
        _ preview: DriveRestorePreview, repository: TranscriptionRepositoryProtocol,
        root: URL = URL(fileURLWithPath: AppPaths.meetingRecordingsDir, isDirectory: true)
    ) async throws {
        guard try repository.fetch(id: preview.id) == nil else {
            throw GoogleDriveError.message("This meeting is already in the Library. Nothing was replaced.")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.deletingLastPathComponent().appendingPathComponent(".drive-restore-\(UUID())")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var ownedFolder = staging
        var published = false
        defer { if !published { try? fm.removeItem(at: ownedFolder) } }

        for item in preview.items where item.name != "manifest.json" {
            let url = staging.appendingPathComponent(item.name)
            try Data().write(to: url, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try await download(item, identity: preview.identity) { try handle.write(contentsOf: $0) }
            try handle.synchronize()
        }
        let current = try await previewRestore(folder: preview.folder, identity: preview.identity)
        guard current.items == preview.items else { throw Self.invalidBackup }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let transcript = try decoder.decode(MeetingArtifactTranscript.self,
            from: Data(contentsOf: staging.appendingPathComponent("transcript.json")))
        let prompts = try decoder.decode([MeetingArtifactPromptResult].self,
            from: Data(contentsOf: staging.appendingPathComponent("prompt-results.json")))
        let segments = transcript.transcriptSegments ?? []
        let speakers = transcript.speakers ?? []
        guard transcript.id == preview.id, transcript.title == preview.title,
            Set(segments.map(\.id)).count == segments.count,
            Set(speakers.map(\.id)).count == speakers.count,
            segments.allSatisfy({
                $0.startMs >= 0 && $0.endMs >= $0.startMs && $0.wordRange.startIndex >= 0
                    && $0.wordRange.endIndexExclusive >= $0.wordRange.startIndex
                    && $0.wordRange.endIndexExclusive <= (transcript.wordTimestamps?.count ?? 0)
            }),
            transcript.sourceType == .meeting, transcript.status == .completed,
            transcript.updatedAt == preview.manifest.meeting.updatedAt, transcript.createdAt == preview.date,
            prompts.map(\.id) == preview.manifest.promptResults.map(\.id),
            Set(prompts.map(\.id)).count == prompts.count
        else { throw Self.invalidBackup }
        if preview.files.contains("meeting-recording-metadata.json") {
            _ = try MeetingRecordingMetadataStore.load(from: staging)
        }

        // Never resolve a remote path locally. Regenerate derived views from the decoded data.
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        // Preview accepted only allowlisted playback names, so the last component is safe to reuse.
        let playback = preview.playbackNotBackedUp ? nil : preview.manifest.files.playbackAudioPath.map {
            folder.appendingPathComponent(($0 as NSString).lastPathComponent).path
        }
        let row = Transcription(
            id: preview.id, createdAt: preview.date, fileName: preview.title, filePath: playback,
            meetingArtifactFolderPath: folder.path, durationMs: transcript.durationMs,
            rawTranscript: transcript.rawTranscript, cleanTranscript: transcript.cleanTranscript,
            wordTimestamps: transcript.wordTimestamps, language: transcript.language,
            speakerCount: transcript.speakerCount, speakers: transcript.speakers,
            diarizationSegments: transcript.diarizationSegments,
            transcriptSegments: transcript.transcriptSegments?.map {
                TranscriptSegmentRecord(id: $0.id, startMs: $0.startMs, endMs: $0.endMs,
                    speakerId: $0.speakerId, speakerLabel: $0.speakerLabel ?? "", text: $0.text,
                    wordRange: $0.wordRange, isTextEdited: $0.isTextEdited,
                    anchorTranscriptSegmentIDs: $0.anchorTranscriptSegmentIDs)
            },
            status: .completed, sourceType: .meeting, recoveredFromCrash: transcript.recoveredFromCrash,
            isTranscriptEdited: transcript.isTranscriptEdited, userNotes: transcript.userNotes,
            meetingStartContext: transcript.startContext, meetingCaptureReport: transcript.meetingCaptureReport,
            engine: transcript.engine, engineVariant: transcript.engineVariant,
            calendarEventSnapshot: transcript.calendarEventSnapshot, audioRetentionStartedAt: Date())
        let results = prompts.map {
            PromptResult(id: $0.id, transcriptionId: row.id, promptName: $0.name, promptContent: $0.promptContent,
                extraInstructions: $0.extraInstructions, content: $0.content, userNotesSnapshot: $0.userNotesSnapshot,
                includeMeetingNotesSnapshot: $0.includeMeetingNotesSnapshot,
                inferenceSettingsSnapshot: $0.inferenceSettingsSnapshot,
                outputLanguagePolicySnapshot: $0.outputLanguagePolicySnapshot, contentEditedAt: $0.contentEditedAt,
                createdAt: $0.createdAt, updatedAt: $0.updatedAt)
        }
        try Task.checkCancellation()
        let lease = try MeetingMediaMutationLease.acquire(roots: [root])
        defer { lease.release() }
        try fm.moveItem(at: staging, to: folder)
        ownedFolder = folder
        _ = try await MeetingArtifactStore().materialize(transcription: row, promptResults: results)
        try Task.checkCancellation()
        try repository.insertRestoredMeeting(row, results: results)
        published = true
    }
}

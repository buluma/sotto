import Foundation
import GRDB

/// A point-in-time diagnostic. Never materialize artifacts or acquire recording leases here.
public enum LibraryIntegrity {
    public struct Report: Encodable, Equatable, Sendable {
        public let meetingsChecked: Int
        public fileprivate(set) var detachedCount = 0
        public fileprivate(set) var protectedCount = 0
        public fileprivate(set) var findings: [Finding] = []
    }

    public struct Finding: Encodable, Equatable, Sendable {
        public enum Kind: String, Encodable, Sendable {
            case missingAudio, missingFolder, missingManifest, brokenManifest, orphanedSession
            case sharedFolder, sharedAudio, manifestMismatch, audioOutsideFolder, unreadable
        }

        public let kind: Kind
        public let meetingID: UUID?
        public let path: String?
    }

    private struct Meeting {
        let id: UUID
        let folder: URL?
        let audio: URL?
    }

    public static func check(databasePath: String, recordingsRoot: URL) throws -> Report {
        let manager = try DatabaseManager(readOnlyPath: databasePath)
        let meetings = try manager.dbQueue.read { db in
            try Row.fetchAll(
                db, sql: """
                    SELECT id, meetingArtifactFolderPath, filePath FROM transcriptions
                    WHERE sourceType = ? ORDER BY id
                    """, arguments: [Transcription.SourceType.meeting.rawValue]
            ).map { row in
                let audioPath: String? = row["filePath"]
                let folder = MeetingArtifactStore.sessionFolderURL(
                    artifactFolderPath: row["meetingArtifactFolderPath"], filePath: audioPath)
                return Meeting(
                    id: row["id"], folder: folder?.standardizedFileURL.resolvingSymlinksInPath(),
                    audio: audioPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).standardizedFileURL })
            }
        }

        var report = Report(meetingsChecked: meetings.count)
        let folders = Dictionary(grouping: meetings, by: { $0.folder?.path })
        let audioCounts = Dictionary(grouping: meetings, by: { $0.audio?.resolvingSymlinksInPath().path })
        var protectedFolders = Set<String>()
        for meeting in meetings {
            guard let folder = meeting.folder else {
                report.findings.append(Finding(kind: .missingFolder, meetingID: meeting.id, path: nil))
                continue
            }
            func add(_ kind: Finding.Kind, _ url: URL) {
                report.findings.append(Finding(kind: kind, meetingID: meeting.id, path: url.path))
            }
            // Decide protection first: a session being recorded or recovered gets no findings.
            // An unlocked meeting that shares its audio still reports its own saved paths.
            let protection = Result { try fileType(folder) == .typeDirectory && isProtected(folder) }
            if case .success(true) = protection {
                protectedFolders.insert(folder.path)
                continue
            }
            if folders[folder.path, default: []].count > 1 { add(.sharedFolder, folder) }
            if let audio = meeting.audio {
                if audioCounts[audio.resolvingSymlinksInPath().path, default: []].count > 1 {
                    add(.sharedAudio, audio)
                }
                if audio.deletingLastPathComponent().resolvingSymlinksInPath().path != folder.path {
                    add(.audioOutsideFolder, audio)
                }
            }
            do {
                guard try fileType(folder) == .typeDirectory else {
                    add(.missingFolder, folder)
                    continue
                }
                _ = try protection.get()
                if let audio = meeting.audio {
                    // fileType does not follow links, and linked audio is only missing if its target is.
                    if try fileType(audio.resolvingSymlinksInPath()) != .typeRegular { add(.missingAudio, audio) }
                } else {
                    // Retention and explicit audio removal preserve the artifact locator.
                    report.detachedCount += 1
                }
                let manifest = folder.appendingPathComponent(MeetingArtifactStore.manifestFileName)
                if let kind = try manifestIssue(manifest, owner: meeting.id) { add(kind, manifest) }
            } catch {
                add(.unreadable, folder)
            }
        }

        // Only inspect immediate session directories. A custom root can also
        // hold unrelated documents, so an audio extension alone is insufficient.
        let root = recordingsRoot.standardizedFileURL.resolvingSymlinksInPath()
        var children: [URL] = []
        do {
            // A root that does not exist yet is an empty library, not a problem.
            if try fileType(root) != nil {
                children = try FileManager.default.contentsOfDirectory(
                    at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            }
        } catch {
            report.findings.append(Finding(kind: .unreadable, meetingID: nil, path: root.path))
        }
        for child in children.sorted(by: { $0.path < $1.path }) {
            let folder = child.standardizedFileURL.resolvingSymlinksInPath()
            guard folders[folder.path] == nil else { continue }
            do {
                guard try fileType(child) == .typeDirectory else { continue }
                if try isProtected(folder) {
                    protectedFolders.insert(folder.path)
                    continue
                }
                let manifest = folder.appendingPathComponent(MeetingArtifactStore.manifestFileName)
                let metadata = MeetingRecordingMetadataStore.metadataURL(for: folder)
                let hasMetadata = try fileType(metadata) == .typeRegular
                // A lone generic legacy filename such as meeting.m4a can
                // belong to another app. Require a second legacy track.
                let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                let tracks = MeetingArtifactAudioFileNames.managedReadCompatible.intersection(names)
                let hasTracks = tracks.count > 1 || !MeetingArtifactAudioFileNames.managedCurrent.isDisjoint(with: tracks)
                let issue = try manifestIssue(manifest, owner: nil)
                guard hasMetadata || hasTracks || issue == nil else { continue }
                report.findings.append(Finding(kind: .orphanedSession, meetingID: nil, path: folder.path))
                if let issue {
                    report.findings.append(Finding(kind: issue, meetingID: nil, path: manifest.path))
                }
            } catch {
                report.findings.append(Finding(kind: .unreadable, meetingID: nil, path: folder.path))
            }
        }
        report.protectedCount = protectedFolders.count
        return report
    }

    private static func fileType(_ url: URL) throws -> FileAttributeType? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        }
    }

    private static func isProtected(_ folder: URL) throws -> Bool {
        try fileType(MeetingRecordingLockFileStore.lockFileURL(for: folder)) != nil
    }

    private static func manifestIssue(_ url: URL, owner: UUID?) throws -> Finding.Kind? {
        guard let type = try fileType(url) else { return .missingManifest }
        guard type == .typeRegular else { return .brokenManifest }
        let data = try Data(contentsOf: url)
        guard let id = MeetingArtifactStore.manifestMeetingID(data) else { return .brokenManifest }
        if let owner, owner != id { return .manifestMismatch }
        return nil
    }
}

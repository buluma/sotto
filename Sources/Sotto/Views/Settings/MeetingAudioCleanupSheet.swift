import SottoCore
import SottoViewModels
import SwiftUI

struct MeetingAudioCleanupSheet: View {
    let viewModel: SettingsViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            Text("Review meeting audio").font(.title2.weight(.semibold))
            if viewModel.isClearingMeetingAudio {
                ProgressView("Clearing meeting audio…")
            } else if let preview = viewModel.meetingAudioCleanupPreview {
                summary(preview)
            } else if let error = viewModel.storageCleanupError {
                Text(error).foregroundStyle(.secondary)
            } else {
                ProgressView("Checking meeting audio…")
            }
            Spacer(minLength: 0)
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .sottoAction(.secondary)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Clear Audio", role: .destructive) {
                    Task {
                        await viewModel.clearMeetingAudio()
                        dismiss()
                    }
                }
                .sottoAction(.destructiveProminent)
                .disabled(viewModel.meetingAudioCleanupPreview?.canClear != true || viewModel.isMeetingRecordingActive)
            }
            .disabled(viewModel.isClearingMeetingAudio)
        }
        .padding(24)
        .frame(width: 540, height: 440)
        .interactiveDismissDisabled(viewModel.isClearingMeetingAudio)
        .task { await viewModel.previewMeetingAudioCleanup() }
        .onDisappear { viewModel.cancelMeetingAudioCleanup() }
    }

    @ViewBuilder
    private func summary(_ preview: MeetingAudioCleanupPreview) -> some View {
        if !preview.lockedSessions.isEmpty {
            Text("Cleanup is blocked until recording or recovery finishes. No files will be removed.")
                .font(.headline)
        } else if preview.meetings.isEmpty {
            Text("No meeting audio is eligible for removal.").font(.headline)
        } else {
            Text("Estimated space to reclaim · \(size(preview.estimatedBytes))").font(.headline)
            Text("Meetings · \(preview.meetings.count)     Audio files · \(preview.fileCount)")
            Text("Audio deletion is permanent. Transcripts and notes stay. Meetings without transcripts will lose their retry audio.")
        }
        if preview.excludedAudioCount > 0 {
            Text("Excluded audio files outside Sotto’s ownership · \(preview.excludedAudioCount)")
                .font(.caption).foregroundStyle(.secondary)
        }
        List {
            ForEach(preview.lockedSessions.indices, id: \.self) { index in
                Label(preview.lockedSessions[index], systemImage: "lock")
            }
            ForEach(preview.meetings) { meeting in
                HStack {
                    Text(meeting.title)
                    Spacer()
                    Text("\(meeting.fileCount) \(meeting.fileCount == 1 ? "file" : "files") · \(size(meeting.estimatedBytes))")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

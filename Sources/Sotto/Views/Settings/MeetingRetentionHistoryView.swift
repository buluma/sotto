import SottoCore
import SottoViewModels
import SwiftUI

struct MeetingRetentionHistoryView: View {
    let viewModel: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [MeetingRetentionEvent]?
    @State private var failed = false
    @State private var refresh = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            Text("Meeting audio retention history").font(.headline)
            Text("The last \(MeetingRetentionEvent.limit) decisions stay on this Mac. Meeting IDs identify recordings without storing titles or transcript text.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Group {
                if failed {
                    Text("Couldn’t load retention history. Try refreshing.")
                } else if let entries {
                    if entries.isEmpty {
                        Text("No retention decisions recorded yet.")
                    } else {
                        List(entries) { entry in
                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                                Text(description(for: entry))
                                HStack {
                                    Text(entry.date, format: .dateTime.year().month().day().hour().minute().second())
                                    if let days = entry.days {
                                        Text(days == 1 ? "1 day" : "\(days) days")
                                    } else {
                                        Text("Manual cleanup")
                                    }
                                }
                                .foregroundStyle(.secondary)
                                if let id = entry.meetingID {
                                    Text(id.uuidString).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                            .padding(.vertical, DesignSystem.Spacing.xs)
                        }
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Button("Refresh") { refresh = UUID() }.sottoAction(.secondary)
                Spacer()
                Button("Done") { dismiss() }.sottoAction(.primaryProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 550, height: 450)
        .task(id: refresh) {
            failed = false
            entries = nil
            do {
                let history = try await viewModel.meetingRetentionHistory()
                if !Task.isCancelled { entries = history }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func description(for entry: MeetingRetentionEvent) -> String {
        let files = entry.count == 1 ? "1 audio file" : "\(entry.count) audio files"
        let meetings = entry.count == 1 ? "1 meeting" : "\(entry.count) meetings"
        return switch entry.outcome {
        case .removed: "Expired · \(files) removed"
        case .missing: "Expired · cleared playback reference for missing audio"
        case .retained: "Kept \(meetings) within the retention window"
        case .locked: "Skipped · recording or recovery lock present"
        case .unmanaged: "Skipped · audio outside managed storage"
        case .failed: "Cleanup failed · playback still present"
        case .partial: "Cleanup incomplete · \(files) removed before failure"
        case .retryRemoved: "Retry succeeded · remaining source cleanup complete"
        case .retryFailed: "Retry failed · source cleanup still pending"
        case .scanFailed: "Couldn’t check for expired recordings"
        case .manualRemoved: "Cleanup complete · \(files) removed"
        case .manualPartial: "Cleanup incomplete · \(files) removed"
        case .manualFailed: "Couldn’t complete manual cleanup"
        case .manualLocked: "Skipped · recording recovery pending"
        case .manualActive: "Skipped · recording in progress"
        }
    }
}

# Google Drive meeting backup

SOT-9 adds explicit Google Drive uploads from the Library. Choose **Back up to Google Drive…** from a saved meeting’s menu, or select multiple saved meetings and choose **Google Drive…**. Review the complete file list and destination, then click **Upload**. Drive for desktop is not required.

## Connect this personal fork

This fork does not ship someone else’s Google OAuth credentials. In your Google Cloud project, enable the Google Drive API, configure the OAuth consent screen, and create an OAuth client of type **Desktop app**. Download its client JSON and import it in the backup sheet. If the OAuth project is in Testing, add your Google account as a test user; Google may expire testing-mode refresh tokens after seven days, requiring another connection. The client configuration, access token, and refresh token are stored in a dedicated, non-synchronizing, device-only Keychain service, `com.sotto.google-drive`. If the sheet reports that saved credential access is blocked (for example after installing a differently signed build), choose **Allow Keychain access…** and approve the macOS prompt with **Always Allow**.

Click **Connect Google account…** and finish authorization in your default browser. Sotto requests only `https://www.googleapis.com/auth/drive.file`. It uses authorization-code exchange with PKCE and a short-lived listener bound to `127.0.0.1` on a dynamically assigned port. Authorization times out after three minutes. Neither the client secret nor access/refresh tokens are included in backup files or logs.

The native destination browser shows My Drive and folders available under `drive.file`: folders created by Sotto or explicitly granted to this OAuth application. It does not enumerate every pre-existing folder in your account. Use **Create and use folder** to create a dedicated destination without granting access to your whole Drive. No Google Picker browser integration or broader Drive permission is used.

## What leaves this Mac

The sheet stages a private copy before previewing it. It regenerates the standard meeting artifact views from saved transcript corrections, notes, classification, and prompt results, preserving the local originals. If an older meeting has no saved artifact-folder path, Sotto checks its standard UUID-based recording location and can still stage the saved transcript and metadata without audio. It includes retained raw/cleaned/playback audio and `meeting-recording-metadata.json` when present. It excludes recovery locks, scratch files, database files, downloaded models, unrelated folder contents, and symbolic links. Audio already removed by local retention is not reconstructed.

These are full meeting artifacts, not a redacted share: transcripts, notes, prompt results, calendar attendees/organizer information when saved, and artifact paths may be present. Google stores the selected copy under your account’s normal Drive permissions. Sotto does not create public links, modify sharing permissions, or add application-level encryption. The local Library remains authoritative. The staging copy is removed on ordinary sheet dismissal; an abrupt process termination can leave private temporary files for the operating system to clean up.

## Retry and update behavior

The account shown in the preview is bound to every folder and upload request; an account change in another app instance is rejected. Root creates omit an explicit parent so Drive places them in My Drive under the limited `drive.file` scope; existing root-level backup items are checked against the scoped root listing before updates or cleanup. Each meeting gets a folder named with its title and UUID. Per-account, per-destination Drive IDs are reserved in `google-drive-backup-ids.json` under Sotto’s Application Support directory before remote creates. Ledger reservation transactions reload and merge under an OS file lock across app instances; a separate nonblocking lease permits only one active upload batch in this app state directory. Keep this local ledger to preserve the identity of existing backups across app restarts. It contains opaque remote IDs, not tokens or transcript content. Deleting the ledger or using another Mac can create a separate backup copy.

Uploads send one-megabyte chunks, probe the confirmed position after an interrupted response, and keep active resumable sessions for retries in the same preview. A newly prepared preview starts a new upload session so bytes from different snapshots cannot be mixed. A retry after app restart reuses reserved remote IDs and starts the affected file again. Progress is per meeting; **Retry failed uploads** skips meetings already confirmed complete in this sheet.

Repeating a backup updates the existing Sotto-managed files in the chosen destination. Once its current files are uploaded, obsolete files tracked by Sotto are moved to Drive’s Trash; unrelated remote files remain untouched. Remote updates are not atomic: cancelling or losing a connection can leave a partial remote copy. The sheet marks a meeting uploaded only when the entire operation succeeds. Move a backup item back if it was manually moved in Drive before retrying; a permanently deleted reserved ID can require a new destination. All failure/cancellation/disconnect outcomes preserve local meetings and audio.

**Disconnect** clears local tokens before attempting Google revocation. If revocation cannot be confirmed, the sheet directs you to remove Sotto access in Google account settings. Disconnecting preserves existing Drive files and the local ID ledger.

## Automatic backup (SOT-10)

Automatic backup starts off. From the Library header, open **Google Drive backups**, connect your Google account, choose a folder, and confirm **Enable for this folder…**. The confirmation covers the same full meeting data as manual backup, including retained audio. Meetings finalized or changed after opt-in are eligible. While the app is running, Sotto checks for database changes and due uploads roughly every 15 seconds, even with the Library window closed. It also checks for edits made only to artifact manifests about once a minute. Pausing stops scheduled discovery and new uploads. The first check after resume or restart scans the Library again.

The local queue remembers the selected account and folder, pending revisions, and upload results. Sotto stages files when work is attempted, reuses existing Drive IDs, and restarts an interrupted file when a new staging snapshot is needed. Connectivity and rate-limit failures retry with bounded backoff, and other unclassified failures (such as local staging or Keychain errors) retry a few times before showing **Failed**. While the configured account is disconnected, switched, or its Keychain item is unreadable, the queue holds without marking meetings. After resolving a failure or an expired sign-in, choose **Retry**. Uploaded receipts for meetings removed from the Library are dropped from the list. If the local queue file cannot be read, Sotto sets it aside as `google-drive-automatic-backup.json.corrupt-*` and automatic backup reads as off until you enable it again. Pause lets an in-progress upload finish and holds new uploads. Turning off or switching the configured account or destination clears local automatic status and queued work.

Local recording, transcription, deletion, and retention retain their existing behavior. Removing a local meeting does not delete its existing Drive folder. Updating an existing Drive copy follows the same file reconciliation as a manual upload. If that revision excludes audio removed by local retention, the previously managed remote audio can move to Drive Trash. Google Drive backup does not provide restore or database synchronization.

## Check background activity

Open **Background activity** in the Library header to see whether automatic Drive backup is off, idle, queued, active, paused, retrying, blocked or failed. An upload already in progress can finish while the queue is paused. Use **Google Drive backups** to reconnect, resume or retry. The activity panel only reads local queue and account state. It never stages a meeting or sends a Drive request.

## Verification

Manual uploads still run through the preview sheet and are cancelled when it closes.

Focused tests cover preview isolation and allowlisting, OAuth state/PKCE/scope, credential clearing, ID reuse after reopening or uncertain creates, and confirmed-offset resumable uploads. Live acceptance requires the owner’s Google Cloud client and account: connect, create/select a destination, upload one and several meetings including retained audio, inspect the files in Drive, interrupt/retry a large upload, repeat without duplicate folders, and disconnect. For automatic backup, also verify the default-off state, finalize and edit a meeting, pause and resume, and restart while offline with work queued. Reconnect and inspect Library status and the single updated meeting folder in Drive. Source and unit evidence do not establish live account acceptance.

Google references: [native application OAuth](https://developers.google.com/identity/protocols/oauth2/native-app), [Drive authorization scopes](https://developers.google.com/workspace/drive/api/guides/api-specific-auth), and [resumable uploads](https://developers.google.com/workspace/drive/api/guides/manage-uploads).

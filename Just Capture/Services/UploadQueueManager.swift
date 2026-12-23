import Foundation
import Observation

@Observable
class UploadQueueManager {
    /// Set when a Drive upload fails because the account's storage quota is
    /// exhausted. Observed by the UI to stop recording and alert the user.
    var storageExceeded = false
    /// Set when the signed-in account can't share folders publicly (usually a
    /// Workspace admin policy), so alert-email links won't open for
    /// recipients. Observed by the UI to warn the user ahead of time.
    private(set) var publicSharingBlocked = false
    weak var sessionStore: SessionStore?
    /// Called once a session's Drive folder exists, so alert emails that went
    /// out without a link can send it.
    var onFolderCreated: ((RecordingSession) -> Void)?
    /// Called after each chunk lands in Drive, so the storage figure can be
    /// updated without waiting for a quota refresh.
    var onChunkUploaded: ((VideoChunk) -> Void)?
    /// Called when clips stop being held by iOS and need the app again, so a
    /// wake-up can be queued if the phone is about to be left alone.
    var onWorkChanged: (() -> Void)?
    /// Runs the actual uploads, so they carry on when the app isn't running.
    var transfers: BackgroundTransfers?
    weak var authManager: GoogleAuthManager?
    /// Clips the app is working on: getting an upload link, or waiting to retry.
    private var uploadTasks: [UUID: Task<Void, Never>] = [:]
    /// Clips iOS is holding. It may still be waiting for a connection.
    private var liveUploads: Set<UUID> = []
    /// Non-nil while asking iOS which uploads it holds.
    private var finishedWhileReconnecting: Set<UUID>?
    /// Clips being deleted, whose cancelled uploads shouldn't be retried.
    private var cancelledUploads: Set<UUID> = []
    /// Busy or failing replies from Google in a row, per clip, for backoff.
    /// These don't use up the clip's tries, so they're counted separately.
    private var serverErrorStreaks: [UUID: Int] = [:]
    /// Sessions with a `prepareFolder` loop running, so repeated calls don't
    /// each start their own.
    private var folderPreparers: Set<String> = []
    /// One in-flight Drive folder creation per session. Without this, the
    /// recording start and the first chunk uploads each create their own
    /// folder and the session's clips end up split across several folders.
    private var folderTasks: [String: Task<String, Error>] = [:]
    /// Drive folders known to still accept clips. Each is checked once before
    /// its first upload, and again after anything suggests it may be gone.
    private var usableFolders: Set<String> = []
    /// One in-flight folder-sharing request per session, so parallel uploads
    /// don't each send their own permission request.
    private var shareTasks: [String: Task<Void, Never>] = [:]
    /// Tail of each session's playlist-write chain, so concurrent uploads
    /// don't race to create duplicate playlist.m3u8 files.
    private var playlistTasks: [String: Task<Void, Never>] = [:]
    
    /// Caps simultaneous file uploads at `AppConfig.maxConcurrentUploads`.
    /// After an outage dozens of chunks may be queued; pushing them all at once
    /// on a weak connection makes every one of them slower to land.
    private var activeUploads = 0
    private var slotWaiters: [CheckedContinuation<Void, Never>] = []
    
    /// While Drive is full, one shared check re-reads the free space on the
    /// same schedule as other retries (`RetryPolicy`: 5 s, doubling to 20 min).
    /// Every waiting clip waits on that check, so a backlog makes one request
    /// per step rather than one per clip: at most one every 20 min once it
    /// has settled. A returning connection cuts a wait short.
    private var storageCheckTask: Task<Int64?, Error>?
    /// Checks since Drive was last seen with room, for the backoff.
    private var storageChecksWhileFull = 0

    /// Waits for the next shared check and returns the free space it found
    /// (nil means unlimited).
    private func nextStorageCheck(authManager: GoogleAuthManager) async throws -> Int64? {
        if let storageCheckTask { return try await storageCheckTask.value }
        storageChecksWhileFull += 1
        let delay = RetryPolicy.delay(forAttempt: storageChecksWhileFull)
        let task = Task { @MainActor in
            defer { self.storageCheckTask = nil }
            await NetworkMonitor.shared.waitForRestoredConnection(upTo: delay)
            let token = try await authManager.validAccessToken()
            return try await GoogleDriveService.getStorageQuota(accessToken: token).availableBytes
        }
        storageCheckTask = task
        return try await task.value
    }

    /// Returns once the clip fits in Drive: a clip that can't fit would only
    /// be rejected again. Also returns if a check fails (e.g. offline), so the
    /// upload attempt itself surfaces whatever the real error is.
    private func waitForStorage(for chunk: VideoChunk, authManager: GoogleAuthManager) async {
        while !Task.isCancelled {
            do {
                let available = try await nextStorageCheck(authManager: authManager)
                if (available ?? .max) >= max(chunk.fileSize, 1) { return }
            } catch {
                return
            }
        }
    }

    private func acquireUploadSlot() async {
        if activeUploads < AppConfig.maxConcurrentUploads {
            activeUploads += 1
            return
        }
        await withCheckedContinuation { slotWaiters.append($0) }
    }
    
    private func releaseUploadSlot() {
        if slotWaiters.isEmpty {
            activeUploads -= 1
        } else {
            // Hand the slot straight to the next waiter.
            slotWaiters.removeFirst().resume()
        }
    }
    
    /// Returns the session's Drive folder id, creating the folder if needed.
    /// Concurrent callers share a single creation request.
    func ensureFolder(for session: RecordingSession, authManager: GoogleAuthManager) async throws -> String {
        if let id = session.driveFolderId {
            if session.driveFolderShared == false {
                await shareFolder(for: session, authManager: authManager)
            }
            return id
        }
        if let pending = folderTasks[session.id] { return try await pending.value }
        let task = Task { @MainActor in
            let token = try await authManager.validAccessToken()
            let result = try await GoogleDriveService.createFolder(name: session.folderName, accessToken: token)
            self.usableFolders.insert(result.folderId)
            session.driveFolderId = result.folderId
            session.driveFolderLink = result.webViewLink
            self.sessionStore?.save()
            if session.driveFolderShared == false {
                await self.shareFolder(for: session, authManager: authManager)
            }
            // After sharing, so a follow-up link works when it's opened.
            self.onFolderCreated?(session)
            return result.folderId
        }
        folderTasks[session.id] = task
        defer { folderTasks.removeValue(forKey: session.id) }
        return try await task.value
    }

    /// Like `ensureFolder`, but replaces a folder that was deleted in Drive or
    /// belongs to an account that has since signed out. Clips would otherwise
    /// retry it forever. Only used for clips: a location update alone
    /// shouldn't bring back a folder someone deleted.
    private func ensureUsableFolder(for session: RecordingSession, authManager: GoogleAuthManager) async throws -> String {
        while let id = session.driveFolderId, !usableFolders.contains(id) {
            let token = try await authManager.validAccessToken()
            if try await GoogleDriveService.folderAcceptsFiles(folderId: id, accessToken: token) {
                usableFolders.insert(id)
            } else if session.driveFolderId == id {
                // Otherwise another clip replaced it while this one was checking.
                print("The Drive folder for \(session.id) is gone; making a new one")
                session.forgetDriveFolder()
                sessionStore?.save()
            }
        }
        return try await ensureFolder(for: session, authManager: authManager)
    }

    /// After Drive refuses a clip, possibly because of its folder, has the
    /// folder checked before the next try.
    private func recheckFolder(of session: RecordingSession, afterStatus status: Int?) {
        guard status == 403 || status == 404, let id = session.driveFolderId else { return }
        usableFolders.remove(id)
    }

    /// Marks the session's folder for link sharing because an email is about to
    /// link to it. Folders stay private until this is called. If the folder
    /// doesn't exist yet, it's shared when `ensureFolder` creates it.
    func requestLinkSharing(for session: RecordingSession, authManager: GoogleAuthManager) {
        guard session.driveFolderShared == nil else { return }
        session.driveFolderShared = false
        sessionStore?.save()
        guard session.driveFolderId != nil else { return }
        Task { @MainActor in
            await shareFolder(for: session, authManager: authManager)
        }
    }

    /// Shares the session's folder with anyone who has the link. Best-effort:
    /// a failure (outage, or a Workspace policy that forbids public links)
    /// must never block uploads, so it's logged and retried on the next
    /// `ensureFolder` call instead of thrown.
    private func shareFolder(for session: RecordingSession, authManager: GoogleAuthManager) async {
        if let pending = shareTasks[session.id] { return await pending.value }
        let task = Task { @MainActor in
            guard let folderId = session.driveFolderId else { return }
            do {
                let token = try await authManager.validAccessToken()
                try await GoogleDriveService.shareWithAnyoneWithLink(fileId: folderId, accessToken: token)
                session.driveFolderShared = true
                self.sessionStore?.save()
            } catch DriveError.publicSharingNotAllowed {
                // Retrying can't succeed; stop and leave the folder private.
                self.publicSharingBlocked = true
                session.driveFolderShared = nil
                self.sessionStore?.save()
            } catch {
                print("Failed to share Drive folder: \(error.localizedDescription)")
            }
        }
        shareTasks[session.id] = task
        defer { shareTasks.removeValue(forKey: session.id) }
        await task.value
    }
    
    /// Finds out at sign-in whether this account may share publicly, so the
    /// user is warned before an emergency rather than during one. Drive has no
    /// way to ask, so this shares a throwaway folder and deletes it. A network
    /// failure leaves the previous answer in place.
    func checkPublicSharing(authManager: GoogleAuthManager) async {
        do {
            let token = try await authManager.validAccessToken()
            let probe = try await GoogleDriveService.createFolder(name: "Just sharing check", accessToken: token)
            defer {
                Task { try? await GoogleDriveService.deleteFile(fileId: probe.folderId, accessToken: token) }
            }
            do {
                try await GoogleDriveService.shareWithAnyoneWithLink(fileId: probe.folderId, accessToken: token)
                publicSharingBlocked = false
            } catch DriveError.publicSharingNotAllowed {
                publicSharingBlocked = true
            }
        } catch {
            print("Public sharing check failed: \(error.localizedDescription)")
        }
    }

    /// Clears per-account state when the user signs out.
    func resetAccountState() {
        publicSharingBlocked = false
        storageChecksWhileFull = 0
        usableFolders = []
    }

    /// Creates the session's Drive folder right away (so the alert email can
    /// carry the link), retrying with backoff until it exists
    /// or the session is deleted.
    func prepareFolder(for session: RecordingSession, authManager: GoogleAuthManager) {
        guard session.driveFolderId == nil, folderPreparers.insert(session.id).inserted else { return }
        Task { @MainActor in
            defer { folderPreparers.remove(session.id) }
            var attempt = 0
            while session.driveFolderId == nil,
                  sessionStore?.sessions.contains(where: { $0.id == session.id }) == true {
                do {
                    _ = try await ensureFolder(for: session, authManager: authManager)
                } catch {
                    if RetryPolicy.isOffline(error) {
                        await NetworkMonitor.shared.waitForRestoredConnection(upTo: RetryPolicy.maxDelay)
                        continue
                    }
                    attempt += 1
                    let delay = RetryPolicy.delay(forAttempt: attempt)
                    print("Drive folder attempt \(attempt) failed, retrying in \(Int(delay))s: \(error.localizedDescription)")
                    await NetworkMonitor.shared.waitForRestoredConnection(upTo: delay)
                }
            }
        }
    }

    /// Gets a clip to where iOS is uploading it. The app only has to get an
    /// upload link, which needs a connection and a token; once it has one, the
    /// clip no longer depends on the app running. `delay` is backoff owed from
    /// a background upload that failed.
    func enqueue(chunk: VideoChunk, session: RecordingSession, authManager: GoogleAuthManager, after delay: TimeInterval = 0, waitsForStorage: Bool = false) {
        guard !liveUploads.contains(chunk.id) else { return }
        uploadTasks[chunk.id]?.cancel()
        chunk.status = .pending
        chunk.uploadProgress = 0
        let task = Task { @MainActor in
            let background = BackgroundActivity(name: "Upload chunk")
            defer { background.end() }
            if delay > 0 {
                await NetworkMonitor.shared.waitForRestoredConnection(upTo: delay)
            }
            if waitsForStorage {
                await self.waitForStorage(for: chunk, authManager: authManager)
            }
            while true {
                guard !Task.isCancelled else { return }
                await acquireUploadSlot()
                guard !Task.isCancelled else {
                    releaseUploadSlot()
                    return
                }
                do {
                    let alreadyUploaded: String?
                    do {
                        defer { releaseUploadSlot() }
                        alreadyUploaded = try await handOffToBackgroundSession(chunk: chunk, session: session, authManager: authManager)
                    }
                    guard !Task.isCancelled else { return }
                    uploadTasks.removeValue(forKey: chunk.id)
                    if let alreadyUploaded {
                        await completeUpload(of: chunk, in: session, fileId: alreadyUploaded, authManager: authManager)
                    }
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    if case DriveError.storageQuotaExceeded = error {
                        // Recording keeps going; the chunk stays queued. Rather
                        // than pushing the whole file into a 403 again, wait on
                        // the (cheap) shared quota check until it fits.
                        chunk.status = .pending
                        chunk.uploadProgress = 0
                        storageExceeded = true
                        sessionStore?.save()
                        print("Chunk \(chunk.index + 1) can't upload: Google Drive storage is full. Waiting for space.")
                        await waitForStorage(for: chunk, authManager: authManager)
                        continue
                    }
                    if RetryPolicy.isOffline(error) {
                        // Doesn't use up a try. The wake-up request gets the
                        // app running again if iOS suspends it during this.
                        chunk.status = .pending
                        chunk.uploadProgress = 0
                        print("Chunk \(chunk.index + 1) is waiting for a connection.")
                        onWorkChanged?()
                        await NetworkMonitor.shared.waitForRestoredConnection(upTo: RetryPolicy.maxDelay)
                        continue
                    }
                    if (error as? DriveError)?.isTransientServerError == true {
                        chunk.status = .pending
                        chunk.uploadProgress = 0
                        let delay = serverErrorDelay(for: chunk)
                        print("Google was busy preparing chunk \(chunk.index + 1), retrying in \(Int(delay))s: \(Self.describe(error))")
                        await NetworkMonitor.shared.waitForRestoredConnection(upTo: delay)
                        continue
                    }
                    if case DriveError.uploadFailed(let status, _) = error {
                        recheckFolder(of: session, afterStatus: status)
                    }
                    let attempt = recordFailedAttempt(for: chunk, error: Self.describe(error))
                    chunk.status = .pending
                    chunk.uploadProgress = 0
                    let delay = RetryPolicy.delay(forAttempt: attempt)
                    print("Upload attempt \(attempt) for chunk \(chunk.index + 1) failed, retrying in \(Int(delay))s: \(error.localizedDescription)")
                    await NetworkMonitor.shared.waitForRestoredConnection(upTo: delay)
                }
            }
        }
        uploadTasks[chunk.id] = task
    }

    /// Starts the background upload, continuing an earlier one if there is one.
    /// Returns the file's id if Drive turns out to have the whole clip already.
    private func handOffToBackgroundSession(chunk: VideoChunk, session: RecordingSession, authManager: GoogleAuthManager) async throws -> String? {
        guard let transfers else { throw URLError(.cannotConnectToHost) }
        let folderId = try await ensureUsableFolder(for: session, authManager: authManager)
        let attributes = try FileManager.default.attributesOfItem(atPath: chunk.localURL.path)
        let fileSize = (attributes[.size] as? Int64) ?? chunk.fileSize

        var offset: Int64 = 0
        if let existing = chunk.uploadSessionURL {
            switch try await GoogleDriveService.resumableUploadState(sessionURL: existing, fileSize: fileSize) {
            case .complete(let fileId):
                return fileId
            case .incomplete(let nextOffset):
                offset = nextOffset
            case .expired:
                chunk.uploadSessionURL = nil
            }
        }
        let sessionURL: URL
        if let existing = chunk.uploadSessionURL {
            sessionURL = existing
        } else {
            let token = try await authManager.validAccessToken()
            sessionURL = try await GoogleDriveService.createUploadSession(fileName: chunk.fileName, fileSize: fileSize, folderId: folderId, accessToken: token)
            chunk.uploadSessionURL = sessionURL
            sessionStore?.save()
        }
        try Task.checkCancellation()

        let fileURL = offset > 0
            ? try Self.writeRemainder(of: chunk, from: offset)
            : chunk.localURL
        transfers.startUpload(chunkId: chunk.id, fileURL: fileURL, sessionURL: sessionURL, offset: offset, fileSize: fileSize)
        liveUploads.insert(chunk.id)
        // Stays "Queued" until bytes actually move, which may be much later.
        chunk.uploadProgress = fileSize > 0 ? Double(offset) / Double(fileSize) : 0
        return nil
    }

    /// Background uploads must come from a file, so continuing partway through
    /// a clip needs a file holding just the part Drive doesn't have.
    private static func writeRemainder(of chunk: VideoChunk, from offset: Int64) throws -> URL {
        let url = remainderURL(for: chunk.id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let handle = try FileHandle(forReadingFrom: chunk.localURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let remainder = try handle.readToEnd() ?? Data()
        try remainder.write(to: url, options: .atomic)
        return url
    }

    private static func remainderURL(for chunkId: UUID) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UploadRemainders/\(chunkId.uuidString)")
    }

    /// Counts a failed try. Tries are never used up: past
    /// `RetryPolicy.maxAttempts` the clip retries every `RetryPolicy.maxDelay`
    /// and shows as still trying.
    private func recordFailedAttempt(for chunk: VideoChunk, error: String) -> Int {
        let attempt = (chunk.uploadAttempts ?? 0) + 1
        chunk.uploadAttempts = attempt
        chunk.lastUploadError = error
        sessionStore?.save()
        return attempt
    }

    /// Backoff for the next retry after Google answered busy or with a server
    /// error, growing with each one in a row.
    private func serverErrorDelay(for chunk: VideoChunk) -> TimeInterval {
        let streak = (serverErrorStreaks[chunk.id] ?? 0) + 1
        serverErrorStreaks[chunk.id] = streak
        return RetryPolicy.delay(forAttempt: streak)
    }

    /// An error as shown on a clip: specific enough to act on, short enough to read.
    nonisolated private static func describe(_ error: Error) -> String {
        if let urlError = error as? URLError {
            return "\(urlError.localizedDescription) (code \(urlError.code.rawValue))"
        }
        return error.localizedDescription
    }

    private func completeUpload(of chunk: VideoChunk, in session: RecordingSession, fileId: String, authManager: GoogleAuthManager) async {
        chunk.status = .uploaded
        chunk.driveFileId = fileId
        chunk.uploadProgress = 1
        chunk.uploadSessionURL = nil
        chunk.uploadAttempts = nil
        chunk.lastUploadError = nil
        serverErrorStreaks.removeValue(forKey: chunk.id)
        storageExceeded = false
        storageChecksWhileFull = 0
        sessionStore?.save()
        onChunkUploaded?(chunk)
        await updatePlaylist(session: session, authManager: authManager)
    }

    private func findChunk(id: UUID) -> (chunk: VideoChunk, session: RecordingSession)? {
        for session in sessionStore?.sessions ?? [] {
            if let chunk = session.chunks.first(where: { $0.id == id }) { return (chunk, session) }
        }
        return nil
    }

    func handleUploadProgress(chunkId: UUID, fraction: Double) {
        guard let chunk = findChunk(id: chunkId)?.chunk, chunk.status != .uploaded else { return }
        chunk.status = .uploading
        chunk.uploadProgress = fraction
    }

    /// iOS has finished with a clip. This can arrive long after the upload
    /// began, in a later launch of the app. It can also repeat something the
    /// app already worked out for itself, so a clip marked uploaded is left alone.
    func handleUploadFinished(_ finished: FinishedBackgroundUpload) {
        liveUploads.remove(finished.chunkId)
        finishedWhileReconnecting?.insert(finished.chunkId)
        try? FileManager.default.removeItem(at: Self.remainderURL(for: finished.chunkId))
        if cancelledUploads.remove(finished.chunkId) != nil { return }
        guard let (chunk, session) = findChunk(id: finished.chunkId), chunk.status != .uploaded, let authManager else { return }
        defer { onWorkChanged?() }

        if let status = finished.statusCode, (200...299).contains(status),
           let fileId = GoogleDriveService.uploadedFileId(from: finished.body) {
            // Its link was dropped with a Drive folder that's gone, so it went
            // to the old folder.
            if chunk.uploadSessionURL == nil {
                enqueue(chunk: chunk, session: session, authManager: authManager)
                return
            }
            Task { await completeUpload(of: chunk, in: session, fileId: fileId, authManager: authManager) }
            return
        }
        // A force-quit cancels uploads. Nothing went wrong with the clip, and
        // the next attempt asks Drive how much of it arrived.
        if finished.wasCancelled {
            enqueue(chunk: chunk, session: session, authManager: authManager)
            return
        }
        if let status = finished.statusCode, (try? GoogleDriveService.throwIfQuotaExceeded(data: finished.body, statusCode: status)) == nil {
            storageExceeded = true
            sessionStore?.save()
            enqueue(chunk: chunk, session: session, authManager: authManager, waitsForStorage: true)
            return
        }
        // A reply with no connection problem behind it still counts, so a
        // permanent rejection can't turn into a loop of full uploads.
        let reason: String
        if let status = finished.statusCode {
            reason = DriveError.describe(status: status, reason: GoogleDriveService.errorReason(from: finished.body))
        } else {
            reason = finished.error.map(Self.describe) ?? "No reply from Google"
        }
        if finished.statusCode == nil, let error = finished.error, RetryPolicy.isOffline(error) {
            enqueue(chunk: chunk, session: session, authManager: authManager)
            return
        }
        // Google was busy or had a hiccup. The retry asks Drive how much
        // arrived and sends only the rest, so waiting costs nothing.
        if let status = finished.statusCode, DriveError.uploadFailed(status: status, reason: nil).isTransientServerError {
            let delay = serverErrorDelay(for: chunk)
            print("Google was busy uploading chunk \(chunk.index + 1), continuing in \(Int(delay))s: \(reason)")
            enqueue(chunk: chunk, session: session, authManager: authManager, after: delay)
            return
        }
        recheckFolder(of: session, afterStatus: finished.statusCode)
        let attempt = recordFailedAttempt(for: chunk, error: reason)
        let delay = RetryPolicy.delay(forAttempt: attempt)
        print("Background upload of chunk \(chunk.index + 1) failed, retrying in \(Int(delay))s: \(reason)")
        enqueue(chunk: chunk, session: session, authManager: authManager, after: delay)
    }

    /// Learns which clips iOS kept hold of while the app wasn't running. Must
    /// finish before the first sweep, which would otherwise upload them again.
    func reconnectBackgroundUploads() async {
        guard let transfers else { return }
        finishedWhileReconnecting = []
        let live = await transfers.liveUploadIDs()
        // One may have finished after that list was made. Counting it as live
        // would leave it waiting on an upload that's already over.
        liveUploads.formUnion(live.subtracting(finishedWhileReconnecting ?? []))
        finishedWhileReconnecting = nil
    }

    func retryChunk(_ chunk: VideoChunk, session: RecordingSession, authManager: GoogleAuthManager) {
        chunk.uploadAttempts = nil
        chunk.lastUploadError = nil
        enqueue(chunk: chunk, session: session, authManager: authManager)
    }

    /// Cancels every in-flight upload belonging to a session. Used when the
    /// session is being deleted so a late upload can't resurrect it.
    func cancelUploads(for session: RecordingSession) {
        var live: Set<UUID> = []
        for chunk in session.chunks {
            uploadTasks[chunk.id]?.cancel()
            uploadTasks.removeValue(forKey: chunk.id)
            if liveUploads.remove(chunk.id) != nil { live.insert(chunk.id) }
        }
        guard !live.isEmpty, let transfers else { return }
        cancelledUploads.formUnion(live)
        Task { await transfers.cancelUploads(chunkIds: live) }
    }

    /// Sweeps up every chunk that wasn't confirmed uploaded and that neither the
    /// app nor iOS is working on, so a kill or outage can't strand it. Chunks
    /// whose local file is already gone (e.g. `.uploaded` after a
    /// save-Chunks-locally-off clean-up) are skipped; `.pending`/`.uploading`
    /// chunks with no file are marked `.failed` so the user sees the truth.
    /// `retryFailed` also gives clips that ran out of tries a fresh set, and
    /// retries location files. The caller limits how often that happens.
    func resumePendingUploads(authManager: GoogleAuthManager, retryFailed: Bool) {
        guard let sessions = sessionStore?.sessions else { return }
        // Folders may have been deleted in Drive since they were checked.
        if retryFailed { usableFolders = [] }
        var changed = false
        for session in sessions {
            for chunk in session.chunks where chunk.status != .uploaded && uploadTasks[chunk.id] == nil && !liveUploads.contains(chunk.id) {
                if FileManager.default.fileExists(atPath: chunk.localURL.path) {
                    if chunk.status == .failed {
                        guard retryFailed else { continue }
                        chunk.uploadAttempts = nil
                    }
                    enqueue(chunk: chunk, session: session, authManager: authManager)
                } else if chunk.status == .pending || chunk.status == .uploading {
                    chunk.status = .failed
                    changed = true
                }
            }
        }
        if changed { sessionStore?.save() }
        guard retryFailed else { return }
        // Clips may all be up already, leaving nothing else to retry this.
        for session in sessions where session.locationText != session.uploadedLocationText {
            Task { await updateLocationFile(session: session, authManager: authManager) }
        }
    }

    /// The app is working on something right now.
    var hasActiveWork: Bool {
        !uploadTasks.isEmpty || !playlistTasks.isEmpty
    }

    /// Clips that need the app to run before they can upload.
    var hasClipsNeedingApp: Bool {
        (sessionStore?.sessions ?? []).contains { session in
            session.chunks.contains { chunk in
                chunk.status != .uploaded && !liveUploads.contains(chunk.id)
                    && FileManager.default.fileExists(atPath: chunk.localURL.path)
            }
        }
    }

    /// Clips not yet on Drive, including those iOS is holding.
    var hasUnfinishedClips: Bool {
        hasClipsNeedingApp || !liveUploads.isEmpty
    }

    /// Rewrites the session's playlist on Drive. Calls for the same session
    /// run one after another so only one playlist file is ever created.
    /// Also retries the location file, so a failed upload of it is picked up
    /// the next time any clip finishes uploading.
    func updatePlaylist(session: RecordingSession, authManager: GoogleAuthManager) async {
        await runInOrder(for: session) {
            await self.writePlaylist(session: session, authManager: authManager)
            await self.writeLocationFile(session: session, authManager: authManager)
        }
    }

    /// Uploads the session's location as soon as it's known, without waiting
    /// for the first clip, in case the phone is lost before that clip uploads.
    func updateLocationFile(session: RecordingSession, authManager: GoogleAuthManager) async {
        _ = try? await ensureFolder(for: session, authManager: authManager)
        await runInOrder(for: session) {
            await self.writeLocationFile(session: session, authManager: authManager)
        }
    }

    private func runInOrder(for session: RecordingSession, _ work: @escaping @MainActor () async -> Void) async {
        let previous = playlistTasks[session.id]
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        playlistTasks[session.id] = task
        await task.value
        if playlistTasks[session.id] == task {
            playlistTasks.removeValue(forKey: session.id)
        }
    }
    
    private func writePlaylist(session: RecordingSession, authManager: GoogleAuthManager) async {
        do {
            let token = try await authManager.validAccessToken()
            guard let folderId = session.driveFolderId else { return }
            
            let content = generatePlaylistContent(for: session)
            let fileId = try await GoogleDriveService.uploadOrUpdatePlaylist(content: content, folderId: folderId, existingFileId: session.playlistFileId, accessToken: token)
            guard session.driveFolderId == folderId else { return }
            session.playlistFileId = fileId
            sessionStore?.save()
        } catch {
            print("Failed to update playlist: \(error)")
        }
    }
    
    private func writeLocationFile(session: RecordingSession, authManager: GoogleAuthManager) async {
        guard let content = session.locationText,
              content != session.uploadedLocationText,
              let folderId = session.driveFolderId else { return }
        do {
            let token = try await authManager.validAccessToken()
            let fileId = try await GoogleDriveService.uploadOrUpdateTextFile(name: "location.txt", mimeType: "text/plain", content: content, folderId: folderId, existingFileId: session.locationFileId, accessToken: token)
            guard session.driveFolderId == folderId else { return }
            session.locationFileId = fileId
            session.uploadedLocationText = content
            sessionStore?.save()
        } catch {
            print("Failed to upload location: \(error)")
        }
    }

    private func generatePlaylistContent(for session: RecordingSession) -> String {
        var m3u8 = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:\(Int(ceil(session.chunkDuration)))
        #EXT-X-MEDIA-SEQUENCE:0
        """
        
        for chunk in session.chunks where chunk.status == .uploaded {
            if let fileId = chunk.driveFileId {
                m3u8 += "\n#EXTINF:\(chunk.duration),\n"
                m3u8 += "\(GoogleDriveService.getDirectDownloadURL(fileId: fileId))"
            }
        }
        
        if !session.isActive {
            m3u8 += "\n#EXT-X-ENDLIST"
        }
        
        return m3u8
    }
}

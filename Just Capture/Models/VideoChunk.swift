import Foundation

@Observable
class VideoChunk: Identifiable, Codable {
    let id: UUID
    let index: Int
    /// Absolute path as of the last save. iOS can move the app's container
    /// between launches (e.g. after an update), so SessionStore rebases this
    /// onto the current Documents directory when loading.
    var localURL: URL
    let createdAt: Date
    var duration: TimeInterval
    var fileSize: Int64
    var status: UploadStatus
    var uploadProgress: Double
    var driveFileId: String?
    /// Drive's resumable upload link for this clip. Kept so a retry can pick up
    /// the same upload instead of starting another. Optional so clips saved
    /// before this existed still load.
    var uploadSessionURL: URL?
    /// Failed tries while online since the last success or manual retry. Saved
    /// because a failed background upload may not be noticed until a later launch.
    var uploadAttempts: Int?
    /// Why the last counted try failed, shown once the clip is still trying.
    var lastUploadError: String?

    /// Has used up `RetryPolicy.maxAttempts` tries without landing. Uploads
    /// never give up, but past that point a lasting problem (signed out, a
    /// folder deleted in Drive) is likely, so the clip is flagged.
    var isStillTrying: Bool {
        (status == .pending || status == .uploading) && (uploadAttempts ?? 0) >= RetryPolicy.maxAttempts
    }

    /// Failed for good (its file is gone) or still trying: worth a look.
    var needsAttention: Bool {
        status == .failed || isStillTrying
    }

    init(index: Int, localURL: URL, duration: TimeInterval = 0, fileSize: Int64 = 0) {
        self.id = UUID()
        self.index = index
        self.localURL = localURL
        self.createdAt = Date()
        self.duration = duration
        self.fileSize = fileSize
        self.status = .pending
        self.uploadProgress = 0.0
    }
    
    var fileName: String {
        localURL.lastPathComponent
    }
    
    var formattedFileSize: String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: fileSize)
    }
}

import Foundation

@Observable
class SessionStore {
    var sessions: [RecordingSession] = []
    /// Sessions still marked as recording when they were loaded, meaning the
    /// app died mid-recording, or every session if the list had to come from
    /// the backup. They may have clips that were never listed.
    private(set) var interruptedSessionIDs: Set<String> = []
    /// The saved sessions couldn't be read, so saving now would overwrite them.
    private(set) var saveIsBlocked = false

    private static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private static var storageURL: URL { documentsURL.appendingPathComponent("sessions.json") }
    /// Same contents, written second, so one of the two is always whole.
    private static var backupURL: URL { documentsURL.appendingPathComponent("sessions.backup.json") }
    
    init() {
        load()
    }
    
    var currentSession: RecordingSession? {
        sessions.first(where: { $0.isActive }) ?? sessions.first
    }
    
    func add(_ session: RecordingSession) {
        sessions.insert(session, at: 0)
        save()
    }
    
    /// Removes a session from disk: deletes its local recording directory and
    /// drops it from the in-memory list. Callers are responsible for cancelling
    /// any in-flight uploads and removing related email jobs before calling
    /// this so nothing races back in and re-creates state.
    func delete(_ session: RecordingSession) {
        try? FileManager.default.removeItem(at: session.directoryURL)
        sessions.removeAll(where: { $0.id == session.id })
        save()
    }
    
    /// Loads the saved sessions if a launch before the first unlock couldn't.
    func reloadIfNeeded() {
        if saveIsBlocked { load() }
    }

    func clearInterruptedSessions() {
        interruptedSessionIDs = []
    }

    func save() {
        guard !saveIsBlocked else { return }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(sessions)
            try Self.write(data, to: Self.storageURL)
            try Self.write(data, to: Self.backupURL)
        } catch {
            print("Failed to save sessions: \(error)")
        }
    }

    /// Writes then renames, so a kill mid-write can't leave a torn file. Synced
    /// first, or losing power could still leave the renamed file empty.
    private static func write(_ data: Data, to url: URL) throws {
        let temporary = url.appendingPathExtension("tmp")
        try data.write(to: temporary)
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        try handle.synchronize()
        guard rename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    
    private enum SavedList {
        case sessions([RecordingSession])
        /// There's no such file, or what's in it isn't a clip list.
        case unusable
        /// The file exists but can't be opened, as before the first unlock.
        case locked
    }

    private func load() {
        var usedBackup = false
        var saved = Self.read(Self.storageURL)
        if case .unusable = saved {
            saved = Self.read(Self.backupURL)
            usedBackup = true
        }
        // Saving while the list is locked would replace real sessions with an
        // empty list.
        if case .locked = saved {
            saveIsBlocked = true
            return
        }
        saveIsBlocked = false
        guard case .sessions(let loaded) = saved else { return }
        if usedBackup { print("Loaded \(loaded.count) sessions from the backup") }
        sessions = loaded
        // Any session flagged active on disk was interrupted by a kill/relaunch;
        // finalize it so it stops appearing as "in progress". Chunk paths
        // are rebuilt because the container path may have changed.
        for session in sessions {
            if session.isActive || usedBackup { interruptedSessionIDs.insert(session.id) }
            session.isActive = false
            for chunk in session.chunks {
                chunk.localURL = session.directoryURL.appendingPathComponent(chunk.fileName)
            }
        }
        if !sessions.isEmpty {
            save()
        }
    }

    private static func read(_ url: URL) -> SavedList {
        guard FileManager.default.fileExists(atPath: url.path) else { return .unusable }
        guard let data = try? Data(contentsOf: url) else { return .locked }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return .sessions(try decoder.decode([RecordingSession].self, from: data))
        } catch {
            print("Failed to read \(url.lastPathComponent): \(error)")
            // The next save replaces it, so keep a copy to recover by hand.
            let copy = url.deletingPathExtension().appendingPathExtension("unreadable.json")
            try? FileManager.default.removeItem(at: copy)
            try? FileManager.default.copyItem(at: url, to: copy)
            return .unusable
        }
    }
}

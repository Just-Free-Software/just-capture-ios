import Foundation

enum AppConfig {
    static let googleClientID = "1003597781614-l45439l3m6is4lcn2bmhhhj67292inmg.apps.googleusercontent.com"
    static let redirectURI = "com.googleusercontent.apps.1003597781614-l45439l3m6is4lcn2bmhhhj67292inmg:/oauthredirect"
    static let callbackURLScheme = "com.googleusercontent.apps.1003597781614-l45439l3m6is4lcn2bmhhhj67292inmg"
    static let oauthScopes: [String] = [
        "https://www.googleapis.com/auth/drive.file",
        "https://www.googleapis.com/auth/gmail.send",
        "https://www.googleapis.com/auth/userinfo.email",
        "https://www.googleapis.com/auth/userinfo.profile"
    ]
    /// Without these the app can't do its job, and the consent screen lets
    /// people untick them.
    static let requiredScopes: Set<String> = [
        "https://www.googleapis.com/auth/drive.file",
        "https://www.googleapis.com/auth/gmail.send"
    ]
    /// Google Cloud API key used to read folders other people shared as
    /// "anyone with the link". Set as `DRIVE_API_KEY` in Secrets.xcconfig,
    /// which isn't committed, and passed in through Info.plist. Restrict it to
    /// the Drive API and this app's bundle ID in Cloud Console; it ships in
    /// the app, so treat it as public.
    static let driveAPIKey = (Bundle.main.object(forInfoDictionaryKey: "DriveAPIKey") as? String)?
        .trimmingCharacters(in: .whitespaces) ?? ""
    static let defaultChunkDuration: TimeInterval = 10
    static let maxConcurrentUploads: Int = 2
    static let videoWidth: Int = 1920
    static let videoHeight: Int = 1080
    // ~6 Mbps HEVC 1080p; used until real chunk data is available
    static let estimatedVideoBytesPerSecond: Double = 750_000

    static let homepageURL = URL(string: "https://justfreesoftware.fyi/just-capture/info")!
    static let privacyPolicyURL = URL(string: "https://justfreesoftware.fyi/just-capture/privacy-policy")!
    static let termsURL = URL(string: "https://justfreesoftware.fyi/just-capture/terms")!
}

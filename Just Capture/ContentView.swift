//  ContentView.swift

import SwiftUI
import UIKit
import GoogleSignIn

enum AppTab: Hashable {
    case record, clips, watch, settings
}

struct ContentView: View {
    @Environment(GoogleAuthManager.self) private var authManager
    @Environment(CameraManager.self) private var cameraManager
    @Environment(UploadQueueManager.self) private var uploadManager
    @Environment(SessionStore.self) private var sessionStore
    @Environment(EmailQueueManager.self) private var emailQueueManager
    @Environment(LocationManager.self) private var locationManager
    @Environment(\.scenePhase) private var scenePhase
    
    @State private var signInError: String?
    @State private var selectedTab: AppTab = .record
    @AppStorage("emailAlertsEnabled") private var emailAlertsEnabled: Bool = true
    @AppStorage("emailRecipients") private var emailRecipients: String = ""
    @State private var settingsScrollTarget: SettingsSection?

    private static let offlineSignInMessage =
        "You're offline. Connect to Wi-Fi or mobile data to sign in with Google."
    /// URL errors that mean there's no usable connection, as opposed to a
    /// problem with Google or the app.
    private static let offlineErrorCodes: Set<Int> = [
        URLError.notConnectedToInternet.rawValue,
        URLError.networkConnectionLost.rawValue,
        URLError.dataNotAllowed.rawValue,
        URLError.internationalRoamingOff.rawValue,
    ]
    
    var body: some View {
        content
            .onChange(of: cameraManager.isRecording) { wasRecording, isRecording in
                // Auto-lock would background the app, which suspends the camera
                // and ends the recording, so the screen stays on while recording.
                UIApplication.shared.isIdleTimerDisabled = isRecording
                // Single place that finalizes a session, whichever path stopped
                // recording (stop button, backgrounding, sign-out, camera failure).
                guard wasRecording, !isRecording else { return }
                locationManager.stopTracking()
                if let session = sessionStore.currentSession, session.isActive {
                    session.isActive = false
                    sessionStore.save()
                    Task { await uploadManager.updatePlaylist(session: session, authManager: authManager) }
                }
            }
            .onChange(of: authManager.isSignedIn, initial: true) { _, signedIn in
                if signedIn {
                    // Drain anything left over from a previous launch or a
                    // previous sign-in: pending chunk uploads and unsent emails.
                    AppServices.shared.sweep()
                    Task { await uploadManager.checkPublicSharing(authManager: authManager) }
                } else {
                    // Signing out hides the camera; don't keep recording unseen.
                    cameraManager.stopRecording()
                    uploadManager.resetAccountState()
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    AppServices.shared.didBecomeActive()
                } else {
                    AppServices.shared.willLeaveForeground()
                }
            }
    }
    
    /// Notifications are on but there's nobody to send them to. Switching
    /// notifications off is a choice, so that doesn't get a badge.
    private var needsContacts: Bool {
        emailAlertsEnabled && EmailSettings.parseRecipients(emailRecipients).isEmpty
    }

    @ViewBuilder
    private var content: some View {
        if authManager.isSignedIn {
            TabView(selection: $selectedTab) {
                RecordingView(openSettings: { section in
                    settingsScrollTarget = section
                    selectedTab = .settings
                })
                    .tabItem {
                        Label("Record", systemImage: "video.fill")
                    }
                    .tag(AppTab.record)
                
                DashboardView()
                    .tabItem {
                        Label("My Clips", systemImage: "square.stack.fill")
                    }
                    .tag(AppTab.clips)

                SharedView()
                    .tabItem {
                        Label("Watch", systemImage: "play.rectangle.fill")
                    }
                    .tag(AppTab.watch)

                SettingsView(scrollTarget: $settingsScrollTarget)
                    .tabItem {
                        Label("Settings", systemImage: "gearshape.fill")
                    }
                    .badge(needsContacts ? Text("!") : nil)
                    .tag(AppTab.settings)
            }
            .tint(Theme.accent)
            .onChange(of: scenePhase) { _, newPhase in
                // When the user switches away from the app, iOS suspends the camera
                // capture session, so any further chunks would be empty. Stop
                // recording cleanly; the isRecording observer finalizes the session.
                guard newPhase == .background else { return }
                cameraManager.stopRecording()
            }
        } else {
            SignInView(isAuthenticating: authManager.isAuthenticating) {
                // Offline, Google's sign-in page can't load, and closing it
                // reads as a cancel, so say why before it opens.
                guard NetworkMonitor.shared.isOnline else {
                    signInError = Self.offlineSignInMessage
                    return
                }
                Task {
                    do {
                        try await authManager.signIn()
                    } catch {
                        let error = error as NSError
                        let isOfflineError = error.domain == NSURLErrorDomain
                            && Self.offlineErrorCodes.contains(error.code)
                        if isOfflineError || !NetworkMonitor.shared.isOnline {
                            // Includes a connection lost while the page was open.
                            signInError = Self.offlineSignInMessage
                        } else if error.domain == kGIDSignInErrorDomain,
                                  error.code == GIDSignInError.canceled.rawValue {
                            // User-cancelled sign-in isn't worth an alert.
                        } else {
                            signInError = error.localizedDescription
                        }
                    }
                }
            }
            .alert("Couldn't Sign In", isPresented: Binding(
                get: { signInError != nil },
                set: { if !$0 { signInError = nil } }
            )) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(signInError ?? "")
            }
        }
    }
}

private struct SignInView: View {
    let isAuthenticating: Bool
    let onSignIn: () -> Void

    /// Shared by the feature list and the button, so their edges line up.
    private static let sideMargin: CGFloat = 36
    
    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            
            // Soft orange glow behind the logo, like the icon's.
            Circle()
                .fill(Theme.accent)
                .frame(width: 360, height: 360)
                .blur(radius: 120)
                .opacity(0.3)
                .offset(y: -220)
                .ignoresSafeArea()
            
            VStack(spacing: 0) {
                Spacer()
                
                Image("Logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 112, height: 112)
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .strokeBorder(.white.opacity(0.08), lineWidth: 1)
                    )
                    .shadow(color: Theme.accent.opacity(0.35), radius: 24, y: 8)
                    .accessibilityHidden(true)
                    .padding(.bottom, 24)
                
                Text("Just Capture")
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 24)
                Text("Record. Back up. Notify.")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.top, 4)
                
                VStack(alignment: .leading, spacing: 18) {
                    feature("icloud.and.arrow.up.fill", "Uploads to Google Drive as you record")
                    feature("wifi.slash", "No connection? Saves your recording and tries again later")
                    feature("envelope.badge.fill", "Emails your recipients a link to the Drive folder")
                }
                .padding(.top, 40)
                .padding(.horizontal, Self.sideMargin)
                
                Spacer()
                
                // Right above the button, so signing in clearly means agreeing
                // to the terms; a link off to the side may not hold up.
                Text(agreementText)
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                    .tint(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                    .padding(.bottom, 14)
                
                Button(action: onSignIn) {
                    HStack(spacing: 10) {
                        if isAuthenticating {
                            ProgressView().tint(.black)
                        } else {
                            // Google's "G" logo, which its branding rules require
                            // on a sign-in button. Decorative: the text says it all.
                            Image("GoogleG")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 20, height: 20)
                                .accessibilityHidden(true)
                        }
                        Text(isAuthenticating ? "Signing in…" : "Continue with Google")
                    }
                    .font(.headline)
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(.white, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isAuthenticating)
                .padding(.horizontal, Self.sideMargin)
                .padding(.bottom, 24)
            }
        }
    }
    
    private var agreementText: AttributedString {
        var text = AttributedString("By continuing, you agree to the ")
        var terms = AttributedString("Terms of Service")
        terms.link = AppConfig.termsURL
        terms.underlineStyle = .single
        var privacy = AttributedString("Privacy Policy")
        privacy.link = AppConfig.privacyPolicyURL
        privacy.underlineStyle = .single
        text += terms + AttributedString(" and ") + privacy + AttributedString(".")
        return text
    }
    
    private func feature(_ systemImage: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(Theme.accent)
                .frame(width: 28)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

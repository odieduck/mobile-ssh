import SwiftUI
import UIKit
import LocalAuthentication

extension Notification.Name {
    /// Posted after a successful unlock so the terminal can take keyboard focus back.
    static let appLockDidUnlock = Notification.Name("appLockDidUnlock")
}

@MainActor
final class AppLockController: ObservableObject {
    @Published var isLocked: Bool {
        didSet { syncLockWindow() }
    }
    @Published var errorMessage: String?

    /// The lock screen lives in its own window above everything else. An overlay
    /// in the root view is NOT enough: the terminal is a fullScreenCover, which
    /// UIKit presents above the root view — so a root-level overlay sat *behind*
    /// a live SSH session and the "locked" app showed the terminal anyway.
    private var lockWindow: UIWindow?
    private var isAuthenticating = false

    init() {
        let enabled = UserDefaults.standard.bool(forKey: "biometricLock")
        isLocked = enabled
    }

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: "biometricLock")
    }

    /// What this device actually offers, so the unlock button can name it
    /// correctly instead of always saying "Face ID".
    var biometryType: LABiometryType {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return context.biometryType
    }

    var biometryLabel: String {
        switch biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "Passcode"
        }
    }

    var biometrySymbol: String {
        switch biometryType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        default: return "lock"
        }
    }

    func handleScenePhase(_ phase: ScenePhase) {
        guard isEnabled else { return }
        if phase == .background {
            isLocked = true
            errorMessage = nil
        } else if phase == .active, isLocked {
            syncLockWindow()   // cold launch: no scene existed yet when init ran
            authenticate(sceneIsActive: true)
        }
    }

    /// Shows or removes the lock window to match `isLocked`. Safe to call repeatedly.
    func syncLockWindow() {
        if isLocked { showLockWindow() } else { hideLockWindow() }
    }

    private func showLockWindow() {
        guard lockWindow == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState != .unattached }) ?? scenes.first
        else { return }

        let host = UIHostingController(rootView: AppLockView(lock: self))
        host.view.backgroundColor = AppTheme.uiBg
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = host
        // Key, not just visible: otherwise a hardware keyboard keeps typing into
        // the SSH session hidden underneath.
        window.makeKeyAndVisible()
        lockWindow = window
    }

    private func hideLockWindow() {
        guard let window = lockWindow else { return }
        let scene = window.windowScene
        window.isHidden = true
        window.rootViewController = nil
        lockWindow = nil
        scene?.windows
            .first { $0.windowLevel == .normal && !$0.isHidden }?
            .makeKey()
        NotificationCenter.default.post(name: .appLockDidUnlock, object: nil)
    }

    /// `sceneIsActive` is passed by the scene-phase handler: SwiftUI reports
    /// `.active` before `UIApplication.applicationState` catches up, so that
    /// path must not be second-guessed by the applicationState check below.
    func authenticate(sceneIsActive: Bool = false) {
        // The lock window appears the moment the app backgrounds, so its onAppear
        // lands here while inactive — iOS would reject that with .notInteractive.
        // Scene .active calls us again once there is someone to look at the prompt.
        guard isLocked, !isAuthenticating,
              sceneIsActive || UIApplication.shared.applicationState == .active else { return }
        isAuthenticating = true
        // Ask for BIOMETRICS first. `.deviceOwnerAuthentication` would let the
        // system jump straight to the passcode sheet, which is what made this
        // lock feel like a passcode prompt rather than a Face ID one.
        let context = LAContext()
        context.localizedFallbackTitle = "Use Passcode"

        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            // No enrolled biometrics on this device — fall back to whatever the
            // device does have rather than trapping the user behind a lock screen.
            isAuthenticating = false
            authenticateWithPasscode()
            return
        }

        context.evaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics,
            localizedReason: "Unlock MobileSSH"
        ) { success, evalError in
            DispatchQueue.main.async {
                self.isAuthenticating = false
                if success {
                    self.unlock()
                    return
                }

                switch (evalError as? LAError)?.code {
                case .userFallback, .biometryLockout, .biometryNotAvailable, .biometryNotEnrolled:
                    // Biometrics can't decide this one — let the passcode settle it.
                    self.authenticateWithPasscode()
                case .userCancel, .appCancel, .systemCancel, .notInteractive:
                    // Deliberate dismissal is not an error; stay locked, stay quiet.
                    self.errorMessage = nil
                default:
                    self.errorMessage = evalError?.localizedDescription
                }
            }
        }
    }

    /// Explicit passcode path — used when biometrics are unavailable, locked out,
    /// or the user taps "Use Passcode".
    private func authenticateWithPasscode() {
        guard !isAuthenticating else { return }
        isAuthenticating = true
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            // Device has neither biometrics nor a passcode — don't lock them out.
            isAuthenticating = false
            unlock()
            return
        }

        context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: "Unlock MobileSSH"
        ) { success, evalError in
            DispatchQueue.main.async {
                self.isAuthenticating = false
                if success {
                    self.unlock()
                } else if let code = (evalError as? LAError)?.code,
                          [.userCancel, .appCancel, .systemCancel, .notInteractive].contains(code) {
                    self.errorMessage = nil
                } else {
                    self.errorMessage = evalError?.localizedDescription
                }
            }
        }
    }

    private func unlock() {
        isLocked = false
        errorMessage = nil
    }
}

struct AppLockView: View {
    @ObservedObject var lock: AppLockController

    var body: some View {
        ZStack {
            AppTheme.bg.ignoresSafeArea()

            VStack(spacing: 28) {
                VStack(spacing: 10) {
                    Text("$")
                        .font(.system(size: 36, weight: .bold, design: .monospaced))
                        .foregroundColor(AppTheme.green)
                    Text("MobileSSH")
                        .font(.system(size: 22, weight: .semibold, design: .monospaced))
                        .foregroundColor(AppTheme.white)
                    Text("locked")
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(AppTheme.muted)
                }

                Button {
                    lock.authenticate()
                } label: {
                    Label("Unlock with \(lock.biometryLabel)", systemImage: lock.biometrySymbol)
                        .font(.system(size: 16, weight: .semibold, design: .monospaced))
                        .foregroundColor(.black)
                        .frame(maxWidth: 240)
                        .padding(.vertical, 14)
                        .background(AppTheme.green)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                if let error = lock.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(AppTheme.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            }
        }
        .onAppear { lock.authenticate() }
    }
}

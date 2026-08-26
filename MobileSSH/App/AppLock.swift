import SwiftUI
import LocalAuthentication

@MainActor
final class AppLockController: ObservableObject {
    @Published var isLocked: Bool
    @Published var errorMessage: String?

    init() {
        let enabled = UserDefaults.standard.bool(forKey: "biometricLock")
        isLocked = enabled
    }

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: "biometricLock")
    }

    func handleScenePhase(_ phase: ScenePhase) {
        guard isEnabled else { return }
        if phase == .background {
            isLocked = true
            errorMessage = nil
        } else if phase == .active, isLocked {
            authenticate()
        }
    }

    func authenticate() {
        let context = LAContext()
        var error: NSError?
        let policy = LAPolicy.deviceOwnerAuthentication

        guard context.canEvaluatePolicy(policy, error: &error) else {
            // No biometrics/passcode — don't trap the user behind a lock screen.
            isLocked = false
            return
        }

        context.evaluatePolicy(policy, localizedReason: "Unlock MobileSSH") { success, evalError in
            DispatchQueue.main.async {
                if success {
                    self.isLocked = false
                    self.errorMessage = nil
                } else if let evalError {
                    self.errorMessage = evalError.localizedDescription
                }
            }
        }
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
                    Label("Unlock", systemImage: "faceid")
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

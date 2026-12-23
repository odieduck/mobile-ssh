import SwiftUI
import UIKit

struct TerminalContainerView: UIViewControllerRepresentable {
    let hostTitle: String
    let sshTerminalChannel: SSHTerminalChannel
    let sshConnection: SSHConnection
    let uploadPath: String
    let defaultDirectory: String?
    let loginCommands: String?
    var onConnectionClosed: (() -> Void)?
    var onReconnect: ((_ cols: Int, _ rows: Int) async throws -> (SSHTerminalChannel, SSHConnection))?

    func makeUIViewController(context: Context) -> TerminalViewController {
        TerminalViewController()
    }

    func updateUIViewController(_ uiViewController: TerminalViewController, context: Context) {
        uiViewController.hostTitle = hostTitle
        uiViewController.sshConnection = sshConnection
        uiViewController.uploadPath = uploadPath
        uiViewController.defaultDirectory = defaultDirectory
        uiViewController.loginCommands = loginCommands
        uiViewController.onReconnect = onReconnect
        if uiViewController.sshTerminalChannel == nil {
            uiViewController.onConnectionClosed = onConnectionClosed
            uiViewController.onDisconnect = onConnectionClosed
            uiViewController.startSession(sshTerminalChannel)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject {
        // Future delegate callbacks can be bridged here
    }
}

// MARK: - Debug terminal (no SSH, triple-tap to inject test sequences)

#if DEBUG
struct DebugTerminalContainerView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> TerminalViewController {
        TerminalViewController()
    }
    func updateUIViewController(_ uiViewController: TerminalViewController, context: Context) {}
}
#endif

// MARK: - Full-screen terminal presentation wrapper

struct TerminalPresentationView: View {
    let host: SSHHost
    let sshTerminalChannel: SSHTerminalChannel
    let sshConnection: SSHConnection
    var onReconnect: ((_ cols: Int, _ rows: Int) async throws -> (SSHTerminalChannel, SSHConnection))? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TerminalContainerView(
            hostTitle: host.displayName,
            sshTerminalChannel: sshTerminalChannel,
            sshConnection: sshConnection,
            uploadPath: host.effectiveUploadPath,
            defaultDirectory: host.defaultDirectory,
            loginCommands: host.loginCommands,
            onConnectionClosed: { dismiss() },
            onReconnect: onReconnect
        )
        .toolbar(.hidden, for: .navigationBar)
    }
}

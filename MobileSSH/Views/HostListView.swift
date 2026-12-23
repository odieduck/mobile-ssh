import SwiftUI
import SwiftData
import UIKit

/// A host whose saved credential is missing from the Keychain (never entered, or the
/// app data came from a backup — Keychain items here are this-device-only).
private enum CredentialError: LocalizedError {
    case passwordMissing(hostID: UUID, name: String)
    case keyMissing(name: String)

    var errorDescription: String? {
        switch self {
        case .passwordMissing(_, let name):
            return "No password is saved for \(name). Edit the host and enter it."
        case .keyMissing(let name):
            return "No private key is saved for \(name). Edit the host and add its key."
        }
    }
}

private struct PasswordPrompt {
    /// The host the password belongs to (the jump host, when that is the one missing it).
    let hostID: UUID
    let name: String
    /// The host the user was connecting to.
    let target: SSHHost
}

struct HostListView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: [SortDescriptor(\SSHHost.lastConnected, order: .reverse)]) private var hosts: [SSHHost]

    @State private var searchText = ""
    @State private var showingAddHost = false
    @State private var editingHost: SSHHost?
    @State private var connectingHost: SSHHost?
    @State private var connectionError: String?
    @State private var showingConnectionError = false
    @State private var activeTerminalChannel: SSHTerminalChannel?
    @State private var activeHost: SSHHost?
    @State private var activeConnection: SSHConnection?
    @State private var showingTerminal = false
    @State private var showingSettings = false
    @State private var copiedBanner: String?
    /// Identifies the in-flight connect so a cancelled attempt that finishes late is ignored.
    @State private var connectAttempt: UUID?
    /// Passwords typed at the prompt, kept in memory until a sign-in with them succeeds
    /// (then they move to the Keychain) or fails (then they are dropped).
    @State private var sessionPasswords: [UUID: String] = [:]
    @State private var passwordPrompt: PasswordPrompt?
    @State private var showingPasswordPrompt = false
    @State private var passwordEntry = ""
    @State private var hostPendingDelete: SSHHost?
    @State private var showingDeleteConfirm = false
    #if DEBUG
    @State private var showingDebugTerminal = false
    #endif

    private var filteredHosts: [SSHHost] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return hosts }
        return hosts.filter { host in
            host.displayName.localizedCaseInsensitiveContains(q)
            || host.hostname.localizedCaseInsensitiveContains(q)
            || host.username.localizedCaseInsensitiveContains(q)
            || (host.tailscaleAddress ?? "").localizedCaseInsensitiveContains(q)
        }
    }

    private var favoriteHosts: [SSHHost] {
        filteredHosts.filter(\.isFavorite)
    }

    private var recentHosts: [SSHHost] {
        Array(
            filteredHosts
                .filter { !$0.isFavorite && $0.lastConnected != nil }
                .prefix(5)
        )
    }

    private var remainingHosts: [SSHHost] {
        let recentIDs = Set(recentHosts.map(\.id))
        return filteredHosts
            .filter { !$0.isFavorite && !recentIDs.contains($0.id) }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppTheme.bg.ignoresSafeArea()

                Group {
                    if hosts.isEmpty {
                        emptyStateView
                    } else if filteredHosts.isEmpty {
                        searchEmptyView
                    } else {
                        hostsList
                    }
                }

                if let host = connectingHost, let conn = activeConnection {
                    ConnectionStatusOverlay(host: host, connection: conn, onCancel: cancelConnect)
                }
            }
            .navigationTitle("MobileSSH")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $searchText, prompt: "Search hosts")
            .toolbarBackground(AppTheme.bg, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
                #if DEBUG
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showingDebugTerminal = true
                    } label: {
                        Image(systemName: "ladybug")
                    }
                }
                #endif
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showingAddHost = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showingAddHost) {
                AddHostView()
            }
            .sheet(item: $editingHost) { host in
                AddHostView(editingHost: host)
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView()
            }
            .alert("Connection Error", isPresented: $showingConnectionError) {
                Button("OK") {}
            } message: {
                Text(connectionError ?? "Unknown error")
            }
            .alert(
                "Password for \(passwordPrompt?.name ?? "host")",
                isPresented: $showingPasswordPrompt
            ) {
                SecureField("Password", text: $passwordEntry)
                Button("Connect") { submitPasswordPrompt() }
                Button("Cancel", role: .cancel) {
                    passwordEntry = ""
                    passwordPrompt = nil
                }
            } message: {
                Text("No password is saved on this device for this host. It will be stored in the Keychain after a successful sign-in.")
            }
            .alert(
                "Delete \(hostPendingDelete?.displayName ?? "host")?",
                isPresented: $showingDeleteConfirm
            ) {
                Button("Delete", role: .destructive) {
                    if let host = hostPendingDelete { deleteHost(host) }
                    hostPendingDelete = nil
                }
                Button("Cancel", role: .cancel) { hostPendingDelete = nil }
            } message: {
                Text(deleteConfirmationMessage)
            }
            .background {
                // While the terminal cover is up (reconnect), the bridge inside the cover
                // presents the alert instead — this view can't present over it.
                if let conn = activeConnection, !showingTerminal {
                    HostKeyAlertBridge(connection: conn)
                }
            }
            #if DEBUG
            .fullScreenCover(isPresented: $showingDebugTerminal) {
                NavigationStack {
                    DebugTerminalContainerView()
                        .navigationTitle("Debug Terminal")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .navigationBarTrailing) {
                                Button("Close") { showingDebugTerminal = false }
                            }
                        }
                }
            }
            #endif
            .fullScreenCover(isPresented: $showingTerminal, onDismiss: {
                // Clear the state right away (not after the async teardown) so a quick
                // tap on another host can't have its new connection wiped by this one.
                let conn = activeConnection
                activeConnection = nil
                activeTerminalChannel = nil
                activeHost = nil
                conn?.cancel()
                Task { await conn?.disconnect() }
            }) {
                if let channel = activeTerminalChannel, let host = activeHost, let conn = activeConnection {
                    NavigationStack {
                        TerminalPresentationView(
                            host: host,
                            sshTerminalChannel: channel,
                            sshConnection: conn,
                            onReconnect: { cols, rows in
                                try await reconnectActiveHost(cols: cols, rows: rows)
                            }
                        )
                    }
                    .background { HostKeyAlertBridge(connection: conn) }
                }
            }
            .overlay(alignment: .top) {
                if let copiedBanner {
                    Text(copiedBanner)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(AppTheme.green)
                        .clipShape(Capsule())
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: copiedBanner)
        }
    }

    // MARK: - Hosts List

    private var hostsList: some View {
        List {
            if !favoriteHosts.isEmpty {
                Section {
                    ForEach(favoriteHosts) { host in
                        hostRow(host)
                    }
                } header: {
                    sectionHeader("Favorites")
                }
            }

            if !recentHosts.isEmpty {
                Section {
                    ForEach(recentHosts) { host in
                        hostRow(host)
                    }
                } header: {
                    sectionHeader("Recent")
                }
            }

            if !remainingHosts.isEmpty {
                Section {
                    ForEach(remainingHosts) { host in
                        hostRow(host)
                    }
                } header: {
                    sectionHeader("All Hosts")
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .listRowSeparatorTint(AppTheme.border)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundColor(AppTheme.muted)
            .tracking(1.2)
    }

    @ViewBuilder
    private func hostRow(_ host: SSHHost) -> some View {
        Button {
            connect(to: host)
        } label: {
            HostRowView(host: host, isConnecting: connectingHost?.id == host.id)
        }
        .buttonStyle(.plain)
        .listRowBackground(AppTheme.bg2)
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        .contextMenu {
            Button {
                connect(to: host)
            } label: {
                Label("Connect", systemImage: "terminal")
            }
            Button {
                editingHost = host
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            Button {
                toggleFavorite(host)
            } label: {
                Label(host.isFavorite ? "Unfavorite" : "Favorite",
                      systemImage: host.isFavorite ? "star.slash" : "star.fill")
            }
            Button {
                duplicateHost(host)
            } label: {
                Label("Duplicate", systemImage: "plus.square.on.square")
            }
            Button {
                copyEndpoint(host)
            } label: {
                Label("Copy user@host", systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive) {
                confirmDelete(host)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // No destructive role: that animates the row away before the user confirms.
            Button {
                confirmDelete(host)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .tint(.red)

            Button {
                editingHost = host
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            .tint(.blue)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                toggleFavorite(host)
            } label: {
                Label(host.isFavorite ? "Unfavorite" : "Favorite",
                      systemImage: host.isFavorite ? "star.slash" : "star.fill")
            }
            .tint(.yellow)
        }
    }

    // MARK: - Empty / connecting

    private var emptyStateView: some View {
        VStack(spacing: 18) {
            Text("$ ssh")
                .font(.system(size: 28, weight: .bold, design: .monospaced))
                .foregroundColor(AppTheme.green)

            Text("No hosts yet")
                .font(.title2.weight(.semibold))
                .foregroundColor(AppTheme.white)

            Text("Add a server to connect over LAN, Tailscale, or a jump host.")
                .multilineTextAlignment(.center)
                .foregroundColor(AppTheme.muted)
                .padding(.horizontal, 36)

            Button {
                showingAddHost = true
            } label: {
                Label("Add Host", systemImage: "plus")
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundColor(.black)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(AppTheme.green)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .padding(.top, 8)
        }
        .padding()
    }

    private var searchEmptyView: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 28))
                .foregroundColor(AppTheme.muted)
            Text("No hosts match “\(searchText)”")
                .foregroundColor(AppTheme.muted)
                .font(.system(size: 14, design: .monospaced))
        }
    }



    // MARK: - Actions

    private func connect(to host: SSHHost) {
        guard connectingHost == nil, !showingTerminal else { return }
        let attempt = UUID()
        connectAttempt = attempt
        connectingHost = host
        let conn = SSHConnection()
        activeConnection = conn

        Task { @MainActor in
            do {
                let target = try loadEndpoint(for: host)
                let jump = try loadJumpEndpoint(for: host)
                try await conn.connect(to: target, via: jump)

                let (cols, rows) = estimatedTerminalDimensions()
                let channel = try await conn.openShell(cols: cols, rows: rows)

                // Cancelled while we were waiting: drop the result quietly.
                guard connectAttempt == attempt else {
                    await conn.disconnect()
                    return
                }
                persistSessionPasswords(for: host)
                host.lastConnected = Date()

                activeTerminalChannel = channel
                activeHost = host
                connectAttempt = nil
                connectingHost = nil
                showingTerminal = true
            } catch {
                await conn.disconnect()
                guard connectAttempt == attempt else { return }
                connectAttempt = nil
                connectingHost = nil
                activeConnection = nil

                switch error {
                case SSHConnectionError.cancelled:
                    break
                case CredentialError.passwordMissing(let hostID, let name):
                    passwordEntry = ""
                    passwordPrompt = PasswordPrompt(hostID: hostID, name: name, target: host)
                    showingPasswordPrompt = true
                default:
                    if case SSHConnectionError.authFailed = error {
                        // Don't keep retrying a mistyped password from the prompt.
                        forgetSessionPasswords(for: host)
                    }
                    connectionError = error.localizedDescription
                    showingConnectionError = true
                }
            }
        }
    }

    /// Stops waiting on the in-flight connect. The attempt itself unwinds in the
    /// background (a TCP connect can't be interrupted) and its result is ignored.
    private func cancelConnect() {
        connectAttempt = nil
        connectingHost = nil
        let conn = activeConnection
        activeConnection = nil
        conn?.cancel()
    }

    /// Opens a fresh connection + shell for the host shown in the terminal cover and
    /// hands them to the terminal, which keeps its scrollback. The cover stays up, so
    /// `activeConnection` must never go nil in here.
    private func reconnectActiveHost(cols: Int, rows: Int) async throws -> (SSHTerminalChannel, SSHConnection) {
        guard let host = activeHost else { throw SSHConnectionError.notConnected }
        let old = activeConnection
        let conn = SSHConnection()
        activeConnection = conn
        await old?.disconnect()
        do {
            let target = try loadEndpoint(for: host)
            let jump = try loadJumpEndpoint(for: host)
            try await conn.connect(to: target, via: jump)
            let channel = try await conn.openShell(cols: cols, rows: rows)
            // The user may have closed the terminal while this was in flight.
            guard showingTerminal, activeConnection === conn else {
                throw SSHConnectionError.cancelled
            }
            activeTerminalChannel = channel
            host.lastConnected = Date()
            return (channel, conn)
        } catch {
            await conn.disconnect()
            throw error
        }
    }

    private func submitPasswordPrompt() {
        guard let prompt = passwordPrompt else { return }
        let password = passwordEntry
        passwordEntry = ""
        passwordPrompt = nil
        guard !password.isEmpty else { return }
        sessionPasswords[prompt.hostID] = password
        connect(to: prompt.target)
    }

    /// The host itself plus its jump host, if any.
    private func hostChain(for host: SSHHost) -> [SSHHost] {
        guard host.connectionType == .jumpHost,
              let jump = hosts.first(where: { $0.id == host.jumpHostId }) else { return [host] }
        return [host, jump]
    }

    /// A password typed at the prompt just worked — keep it for next time.
    private func persistSessionPasswords(for host: SSHHost) {
        for member in hostChain(for: host) {
            guard let password = sessionPasswords.removeValue(forKey: member.id) else { continue }
            try? KeychainStore.savePassword(password, for: member.id)
        }
    }

    private func forgetSessionPasswords(for host: SSHHost) {
        for member in hostChain(for: host) {
            sessionPasswords[member.id] = nil
        }
    }

    private func loadEndpoint(for host: SSHHost) throws -> SSHEndpoint {
        SSHEndpoint(
            host: host.effectiveHostname,
            port: host.port,
            username: host.username,
            authMethod: try loadAuthMethod(for: host)
        )
    }

    private func loadJumpEndpoint(for host: SSHHost) throws -> SSHEndpoint? {
        guard host.connectionType == .jumpHost else { return nil }
        guard let jumpId = host.jumpHostId,
              let jump = hosts.first(where: { $0.id == jumpId }) else {
            throw SSHConnectionError.jumpHostRequired
        }
        return try loadEndpoint(for: jump)
    }

    private func loadAuthMethod(for host: SSHHost) throws -> SSHAuthMethod {
        switch host.authType {
        case .password:
            if let typed = sessionPasswords[host.id] { return .password(typed) }
            do {
                return .password(try KeychainStore.getPassword(for: host.id))
            } catch KeychainError.itemNotFound {
                throw CredentialError.passwordMissing(hostID: host.id, name: host.displayName)
            }
        case .privateKey:
            do {
                return .privateKey(try KeychainStore.getPrivateKey(for: host.id))
            } catch KeychainError.itemNotFound {
                throw CredentialError.keyMissing(name: host.displayName)
            }
        }
    }

    private func confirmDelete(_ host: SSHHost) {
        hostPendingDelete = host
        showingDeleteConfirm = true
    }

    private var deleteConfirmationMessage: String {
        var message = "Its saved password or key is removed from this device."
        if let host = hostPendingDelete {
            let dependents = hosts.filter { $0.connectionType == .jumpHost && $0.jumpHostId == host.id }
            if !dependents.isEmpty {
                let names = dependents.map(\.displayName).joined(separator: ", ")
                message += "\n\n\(names) connect\(dependents.count == 1 ? "s" : "") through it as a jump host and will stop working."
            }
        }
        return message
    }

    private func deleteHost(_ host: SSHHost) {
        KeychainStore.delete(for: host.id)
        sessionPasswords[host.id] = nil
        modelContext.delete(host)
    }

    /// Copies a host (settings and saved credentials) and opens the copy for editing.
    private func duplicateHost(_ host: SSHHost) {
        let copy = SSHHost(
            name: host.displayName + " copy",
            hostname: host.hostname,
            port: host.port,
            username: host.username,
            authType: host.authType,
            connectionType: host.connectionType,
            tailscaleAddress: host.tailscaleAddress,
            jumpHostId: host.jumpHostId,
            notes: host.notes,
            uploadPath: host.uploadPath,
            defaultDirectory: host.defaultDirectory,
            loginCommands: host.loginCommands
        )
        if let password = try? KeychainStore.getPassword(for: host.id) {
            try? KeychainStore.savePassword(password, for: copy.id)
        }
        if let key = try? KeychainStore.getPrivateKey(for: host.id) {
            try? KeychainStore.savePrivateKey(key, for: copy.id)
        }
        modelContext.insert(copy)
        editingHost = copy
    }

    private func toggleFavorite(_ host: SSHHost) {
        host.isFavorite.toggle()
    }

    private func copyEndpoint(_ host: SSHHost) {
        UIPasteboard.general.string = "\(host.username)@\(host.effectiveHostname)"
        copiedBanner = "copied \(host.username)@\(host.effectiveHostname)"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if copiedBanner != nil { copiedBanner = nil }
        }
    }

    /// Estimates terminal cols/rows from the screen size and monospaced font metrics.
    /// Do not floor at 80×24 — a phone in portrait is often ~40 columns, and forcing 80
    /// makes the first PTY size wrong until SwiftTerm lays out.
    private func estimatedTerminalDimensions() -> (cols: Int, rows: Int) {
        let fontSize: CGFloat = UserDefaults.standard.double(forKey: "terminalFontSize") > 0
            ? CGFloat(UserDefaults.standard.double(forKey: "terminalFontSize")) : 13
        let font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let cellWidth  = ("W" as NSString).size(withAttributes: [.font: font]).width
        let cellHeight = font.lineHeight

        let screen = UIScreen.main.bounds
        let usableWidth  = max(1, screen.width - 20)
        let usableHeight = max(1, screen.height - 150)

        let cols = max(20, Int(floor(usableWidth  / max(cellWidth, 1))))
        let rows = max(8,  Int(floor(usableHeight / max(cellHeight, 1))))
        return (cols, rows)
    }
}

// MARK: - Host Row View

struct HostRowView: View {
    let host: SSHHost
    let isConnecting: Bool

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(connectionTypeColor.opacity(0.16))
                    .frame(width: 44, height: 44)
                Image(systemName: connectionTypeIcon)
                    .foregroundColor(connectionTypeColor)
                    .font(.system(size: 18))
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(host.displayName)
                        .font(.system(size: 16, weight: .semibold, design: .monospaced))
                        .foregroundColor(AppTheme.white)
                        .lineLimit(1)
                    if host.isFavorite {
                        Image(systemName: "star.fill")
                            .foregroundColor(AppTheme.amber)
                            .font(.caption2)
                    }
                }

                // verbatim: a localized Text would print port 2222 as "2,222".
                Text(verbatim: "\(host.username)@\(host.effectiveHostname):\(host.port)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(AppTheme.muted)
                    .lineLimit(1)

                if let lastConnected = host.lastConnected {
                    Text("last \(lastConnected.formatted(.relative(presentation: .named)))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(AppTheme.muted.opacity(0.85))
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 6) {
                ConnectionTypeBadge(connectionType: host.connectionType)

                if isConnecting {
                    ProgressView()
                        .scaleEffect(0.7)
                        .tint(AppTheme.green)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var connectionTypeColor: Color {
        switch host.connectionType {
        case .direct: return AppTheme.blue
        case .tailscale: return Color(hex: "A78BFA")
        case .jumpHost: return AppTheme.amber
        }
    }

    private var connectionTypeIcon: String {
        switch host.connectionType {
        case .direct: return "network"
        case .tailscale: return "shield.lefthalf.filled"
        case .jumpHost: return "arrow.triangle.branch"
        }
    }
}

private struct ConnectionStatusOverlay: View {
    let host: SSHHost
    @ObservedObject var connection: SSHConnection
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView()
                    .tint(AppTheme.green)
                Text("ssh \(host.username)@\(host.effectiveHostname)")
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundColor(AppTheme.white)
                Text(connection.statusMessage.isEmpty ? "Connecting…" : connection.statusMessage)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(AppTheme.muted)
                    .multilineTextAlignment(.center)
                Button("Cancel", action: onCancel)
                    .font(.system(size: 14, weight: .medium, design: .monospaced))
                    .foregroundColor(AppTheme.red)
                    .padding(.top, 4)
            }
            .padding(28)
            .frame(maxWidth: 320)
            .background(AppTheme.bg2)
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(AppTheme.border, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
        .allowsHitTesting(true)
    }
}

private struct HostKeyAlertBridge: View {
    @ObservedObject var connection: SSHConnection

    var body: some View {
        Color.clear
            .alert("Host key changed", isPresented: Binding(
                get: { connection.hostKeyPrompt != nil },
                set: { if !$0 { connection.answerHostKeyChange(false) } }
            )) {
                Button("Trust New Key", role: .destructive) {
                    connection.answerHostKeyChange(true)
                }
                Button("Abort", role: .cancel) {
                    connection.answerHostKeyChange(false)
                }
            } message: {
                if let prompt = connection.hostKeyPrompt {
                    Text("The key for \(prompt.identity) does not match the one saved on this device.\n\nPrevious:\n\(prompt.previous)\n\nNew:\n\(prompt.current)\n\nThis can mean the server was reinstalled — or a man-in-the-middle attack.")
                }
            }
    }
}

struct ConnectionTypeBadge: View {
    let connectionType: SSHConnectionType

    var body: some View {
        Text(connectionType.displayName)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(badgeColor.opacity(0.16))
            .foregroundColor(badgeColor)
            .clipShape(Capsule())
    }

    private var badgeColor: Color {
        switch connectionType {
        case .direct: return AppTheme.blue
        case .tailscale: return Color(hex: "A78BFA")
        case .jumpHost: return AppTheme.amber
        }
    }
}

#Preview {
    HostListView()
        .modelContainer(for: SSHHost.self, inMemory: true)
        .preferredColorScheme(.dark)
}

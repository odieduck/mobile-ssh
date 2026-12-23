import SwiftUI
import SwiftData

struct AddHostView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query private var allHosts: [SSHHost]

    // Editing existing host or creating new
    var editingHost: SSHHost?

    // Form fields
    @State private var name: String = ""
    @State private var hostname: String = ""
    @State private var portString: String = "22"
    @State private var username: String = ""
    @State private var authType: SSHAuthType = .password
    @State private var password: String = ""
    @State private var privateKeyPEM: String = ""
    @State private var connectionType: SSHConnectionType = .direct
    @State private var tailscaleAddress: String = ""
    @State private var selectedJumpHostId: UUID? = nil
    @State private var notes: String = ""
    @State private var isFavorite: Bool = false
    @State private var uploadPath: String = "uploads"
    @State private var defaultDirectory: String = ""
    @State private var loginCommands: String = ""

    // UI state
    @State private var showingTestResult = false
    @State private var testResultMessage = ""
    @State private var testResultSuccess = false
    @State private var isTesting = false
    @State private var showingPrivateKeyInfo = false
    @State private var saveError: String?
    @State private var showingSaveError = false
    @State private var testConnection_conn: SSHConnection?  // retained for test duration
    @AppStorage("defaultUsername") private var defaultUsername: String = ""

    var port: Int {
        let p = Int(portString.trimmingCharacters(in: .whitespaces)) ?? 22
        return (1...65535).contains(p) ? p : 22
    }

    /// An empty field means the default port, 22.
    var portIsValid: Bool {
        let trimmed = portString.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return true }
        if let p = Int(trimmed) { return (1...65535).contains(p) }
        return false
    }

    /// Hosts that can act as the jump. Chained jumps aren't supported, so hosts that
    /// themselves need a jump host are left out (unless already selected).
    var jumpHosts: [SSHHost] {
        allHosts.filter {
            $0.id != editingHost?.id
                && ($0.connectionType != .jumpHost || $0.id == selectedJumpHostId)
        }
    }

    private var trimmedHostname: String { hostname.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedUsername: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedTailscale: String { tailscaleAddress.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The address that will actually be dialed, mirroring SSHHost.effectiveHostname.
    private var effectiveAddress: String {
        connectionType == .tailscale && !trimmedTailscale.isEmpty ? trimmedTailscale : trimmedHostname
    }

    private var formIsComplete: Bool {
        guard !effectiveAddress.isEmpty, !trimmedUsername.isEmpty, portIsValid else { return false }
        if connectionType == .jumpHost {
            return jumpHosts.contains { $0.id == selectedJumpHostId }
        }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                // MARK: Basic Info
                Section("Connection") {
                    LabeledContent("Name") {
                        TextField("My Mac (optional)", text: $name)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Hostname / IP") {
                        TextField("192.168.1.100 or hostname", text: $hostname)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                    }
                    LabeledContent("Port") {
                        TextField("22", text: $portString)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                    }
                    if !portIsValid {
                        Text("Port must be a number from 1 to 65535.")
                            .font(.caption)
                            .foregroundColor(AppTheme.red)
                    }
                    LabeledContent("Username") {
                        TextField("username", text: $username)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                }

                // MARK: Auth
                Section("Authentication") {
                    Picker("Auth Type", selection: $authType) {
                        ForEach(SSHAuthType.allCases, id: \.self) { type in
                            Text(type.displayName).tag(type)
                        }
                    }

                    if authType == .password {
                        LabeledContent("Password") {
                            SecureField("password", text: $password)
                                .multilineTextAlignment(.trailing)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Private Key (PEM)")
                                    .font(.subheadline)
                                Spacer()
                                Button {
                                    showingPrivateKeyInfo = true
                                } label: {
                                    Image(systemName: "questionmark.circle")
                                        .foregroundColor(.secondary)
                                }
                            }
                            TextEditor(text: $privateKeyPEM)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(minHeight: 120)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                                )

                            HStack {
                                if privateKeyPEM.isEmpty {
                                    Text("Paste your Ed25519 private key (-----BEGIN OPENSSH PRIVATE KEY-----)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if let deviceKey = try? KeychainStore.getPrivateKey(for: SettingsView.deviceKeyID) {
                                    Button("Use Device Key") {
                                        privateKeyPEM = deviceKey
                                    }
                                    .font(.caption)
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                    }
                }

                // MARK: Connection Type
                Section {
                    Picker("Connection Type", selection: $connectionType) {
                        ForEach(SSHConnectionType.allCases, id: \.self) { type in
                            Text(type.displayName).tag(type)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch connectionType {
                    case .direct:
                        Text("Connect directly via the hostname above. Works on the same LAN or with port forwarding.")
                            .font(.caption)
                            .foregroundColor(.secondary)

                    case .tailscale:
                        VStack(alignment: .leading, spacing: 8) {
                            LabeledContent("Tailscale Address") {
                                TextField("100.x.x.x or name", text: $tailscaleAddress)
                                    .multilineTextAlignment(.trailing)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                                    .keyboardType(.URL)
                            }
                            Text("Install Tailscale on your Mac and iPhone. Use your Mac's Tailscale IP (starts with 100.x) or its MagicDNS name, both shown in the Tailscale app.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                    case .jumpHost:
                        if jumpHosts.isEmpty {
                            Text("No hosts available. Add a jump host first.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            Picker("Jump Host", selection: $selectedJumpHostId) {
                                Text("None").tag(Optional<UUID>.none)
                                ForEach(jumpHosts) { host in
                                    Text(host.name.isEmpty ? host.hostname : host.name)
                                        .tag(Optional(host.id))
                                }
                            }
                        }
                        Text("SSH through a VPS or bastion host to reach this server.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Connection Type")
                }

                // MARK: Options
                Section("Options") {
                    Toggle("Favorite", isOn: $isFavorite)

                    LabeledContent("Default Directory") {
                        TextField("~/projects", text: $defaultDirectory)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    Text("Automatically cd into this directory after connecting.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    LabeledContent("Upload Path") {
                        TextField("uploads", text: $uploadPath)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    Text("Remote directory for file uploads. Relative to home directory, or use an absolute path (e.g. /tmp/uploads).")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Login Commands")
                            .font(.subheadline)
                        TextEditor(text: $loginCommands)
                            .font(.system(size: 13, design: .monospaced))
                            .frame(minHeight: 60)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                            )
                    }
                    Text("Commands to run automatically after login (one per line). Runs after Default Directory cd.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Notes")
                            .font(.subheadline)
                        TextEditor(text: $notes)
                            .frame(minHeight: 60)
                            .font(.body)
                    }
                }

                // MARK: Test Connection
                Section {
                    Button {
                        testConnection()
                    } label: {
                        if isTesting {
                            HStack {
                                ProgressView()
                                    .scaleEffect(0.8)
                                Text("Testing...")
                            }
                        } else {
                            Label("Test Connection", systemImage: "network")
                        }
                    }
                    .disabled(isTesting || !formIsComplete)
                }
            }
            .navigationTitle(editingHost == nil ? "Add Host" : "Edit Host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!formIsComplete)
                }
            }
            .alert(testResultSuccess ? "Connection Successful" : "Connection Failed",
                   isPresented: $showingTestResult) {
                Button("OK") {}
            } message: {
                Text(testResultMessage)
            }
            .alert("Can't Save Host", isPresented: $showingSaveError) {
                Button("OK") {}
            } message: {
                Text(saveError ?? "Unknown error")
            }
            .alert("Private Key Help", isPresented: $showingPrivateKeyInfo) {
                Button("OK") {}
            } message: {
                Text("On your Mac, run:\n\ncat ~/.ssh/id_ed25519\n\nCopy the entire output (including the BEGIN/END lines) and paste it here.\n\nIf you don't have a key, go to Settings > Generate SSH Key.")
            }
            .onAppear {
                loadExistingHost()
                if editingHost == nil, username.isEmpty, !defaultUsername.isEmpty {
                    username = defaultUsername
                }
            }
            .preferredColorScheme(.dark)
        }
    }

    // MARK: - Load Existing

    private func loadExistingHost() {
        guard let host = editingHost else { return }
        name = host.name
        hostname = host.hostname
        portString = String(host.port)
        username = host.username
        authType = host.authType
        connectionType = host.connectionType
        tailscaleAddress = host.tailscaleAddress ?? ""
        selectedJumpHostId = host.jumpHostId
        notes = host.notes
        isFavorite = host.isFavorite
        uploadPath = host.effectiveUploadPath
        defaultDirectory = host.defaultDirectory ?? ""
        loginCommands = host.loginCommands ?? ""

        // Load from Keychain
        if authType == .password {
            password = (try? KeychainStore.getPassword(for: host.id)) ?? ""
        } else {
            privateKeyPEM = (try? KeychainStore.getPrivateKey(for: host.id)) ?? ""
        }
    }

    // MARK: - Save

    private func save() {
        // A key that can't be parsed will never connect — say why now rather than
        // at the first connection attempt.
        let pem = privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines)
        if authType == .privateKey {
            do {
                guard !pem.isEmpty else {
                    throw SSHConnectionError.failed("Paste a private key, or switch to password authentication.")
                }
                _ = try parseOpenSSHEd25519PrivateKey(pem: pem)
            } catch {
                saveError = error.localizedDescription
                showingSaveError = true
                return
            }
        }

        // Store credentials first so a Keychain failure doesn't leave a host that
        // looks saved but can't sign in.
        let hostID = editingHost?.id ?? UUID()
        do {
            if authType == .password && !password.isEmpty {
                try KeychainStore.savePassword(password, for: hostID)
            } else if authType == .privateKey {
                try KeychainStore.savePrivateKey(pem, for: hostID)
            }
        } catch {
            saveError = "Couldn't store the credentials in the Keychain. \(error.localizedDescription)"
            showingSaveError = true
            return
        }

        let host: SSHHost
        if let existing = editingHost {
            host = existing
        } else {
            host = SSHHost(id: hostID)
            modelContext.insert(host)
        }

        // Stray spaces (autocomplete adds a trailing one) break DNS lookups and logins.
        host.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        host.hostname = trimmedHostname.isEmpty ? effectiveAddress : trimmedHostname
        host.port = port
        host.username = trimmedUsername
        host.authType = authType
        host.connectionType = connectionType
        host.tailscaleAddress = trimmedTailscale.isEmpty ? nil : trimmedTailscale
        host.jumpHostId = connectionType == .jumpHost ? selectedJumpHostId : nil
        host.notes = notes
        host.isFavorite = isFavorite
        let trimmedUploadPath = uploadPath.trimmingCharacters(in: .whitespacesAndNewlines)
        host.uploadPath = trimmedUploadPath.isEmpty ? nil : trimmedUploadPath
        let trimmedDirectory = defaultDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        host.defaultDirectory = trimmedDirectory.isEmpty ? nil : trimmedDirectory
        host.loginCommands = loginCommands.isEmpty ? nil : loginCommands

        // The password is in the app's own Keychain item now. Emptying the field before
        // the form goes away keeps iOS from also offering "Save Password?" for iCloud Keychain.
        password = ""
        DispatchQueue.main.async { dismiss() }
    }

    // MARK: - Test Connection

    private func testConnection() {
        guard !isTesting else { return }
        isTesting = true
        let conn = SSHConnection()
        testConnection_conn = conn  // retain strongly so NIO group isn't torn down mid-test
        Task {
            do {
                let testHost = buildTestHost()
                let target = SSHEndpoint(
                    host: testHost.effectiveHostname,
                    port: testHost.port,
                    username: testHost.username,
                    authMethod: try buildAuthMethod()
                )
                let jump = try buildJumpEndpoint()
                try await conn.connect(to: target, via: jump)
                await conn.disconnect()
                testConnection_conn = nil
                testResultSuccess = true
                let via = jump.map { " via \($0.host)" } ?? ""
                testResultMessage = "Signed in to \(testHost.effectiveHostname):\(testHost.port) as \(testHost.username)\(via)."
                showingTestResult = true
                isTesting = false
            } catch {
                testConnection_conn = nil
                testResultSuccess = false
                testResultMessage = error.localizedDescription
                showingTestResult = true
                isTesting = false
            }
        }
    }

    private func buildTestHost() -> SSHHost {
        let h = SSHHost(
            name: name,
            hostname: trimmedHostname,
            port: port,
            username: trimmedUsername,
            authType: authType,
            connectionType: connectionType,
            tailscaleAddress: trimmedTailscale.isEmpty ? nil : trimmedTailscale
        )
        return h
    }

    private func buildAuthMethod() throws -> SSHAuthMethod {
        switch authType {
        case .password:
            return .password(password)
        case .privateKey:
            return .privateKey(privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func buildJumpEndpoint() throws -> SSHEndpoint? {
        guard connectionType == .jumpHost else { return nil }
        guard let jumpId = selectedJumpHostId,
              let jump = allHosts.first(where: { $0.id == jumpId }) else {
            throw SSHConnectionError.jumpHostRequired
        }
        let method: SSHAuthMethod
        do {
            switch jump.authType {
            case .password:
                method = .password(try KeychainStore.getPassword(for: jump.id))
            case .privateKey:
                method = .privateKey(try KeychainStore.getPrivateKey(for: jump.id))
            }
        } catch KeychainError.itemNotFound {
            throw SSHConnectionError.failed(
                "No saved password or key for the jump host \(jump.displayName). Edit that host first."
            )
        }
        return SSHEndpoint(
            host: jump.effectiveHostname,
            port: jump.port,
            username: jump.username,
            authMethod: method
        )
    }
}

#Preview {
    AddHostView()
        .modelContainer(for: SSHHost.self, inMemory: true)
}

import Foundation
import NIOCore
import NIOPosix
import NIOSSH

// MARK: - Errors

enum SSHConnectionError: LocalizedError {
    case notConnected
    case authFailed
    case channelCreationFailed
    case handlerNotFound
    case connectionTimeout
    case hostKeyRejected
    case hostKeyChanged(expected: String, actual: String)
    case jumpHostRequired
    case authMethodNotOffered(String)
    case connectionClosed
    case cancelled
    case failed(String)
    case unknown(Error)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected to SSH server"
        case .authFailed:
            return "Authentication failed. Check the username and the password or key."
        case .channelCreationFailed: return "Failed to create SSH channel"
        case .handlerNotFound: return "SSH handler not found in pipeline"
        case .connectionTimeout: return "Connection timed out"
        case .hostKeyRejected: return "Host key rejected"
        case .hostKeyChanged(let expected, let actual):
            return "Host key changed — possible MITM.\nExpected \(expected)\nGot \(actual)"
        case .jumpHostRequired: return "Jump host is missing or incomplete"
        case .authMethodNotOffered(let method):
            return "The server doesn't accept \(method) sign-in for this user."
        case .connectionClosed: return "The server closed the connection"
        case .cancelled: return "Cancelled"
        case .failed(let message): return message
        case .unknown(let error): return "SSH error: \(error.localizedDescription)"
        }
    }
}

struct SSHEndpoint {
    var host: String
    var port: Int
    var username: String
    var authMethod: SSHAuthMethod

    var identity: String { "\(host):\(port)" }
}

struct HostKeyChangePrompt: Identifiable {
    let id = UUID()
    let identity: String
    let previous: String
    let current: String
}

// MARK: - Auth Delegates

final class SSHClientAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
    private let username: String
    private let authMethod: SSHAuthMethod
    private var authAttempted = false

    init(username: String, authMethod: SSHAuthMethod) {
        self.username = username
        self.authMethod = authMethod
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        // NIOSSH just goes quiet when we run out of methods to offer, so fail the
        // promise instead: the error reaches SSHAuthStateHandler and ends the attempt.
        guard !authAttempted else {
            switch authMethod {
            case .password where !availableMethods.contains(.password):
                nextChallengePromise.fail(SSHConnectionError.authMethodNotOffered("password"))
            case .privateKey where !availableMethods.contains(.publicKey):
                nextChallengePromise.fail(SSHConnectionError.authMethodNotOffered("public key"))
            default:
                nextChallengePromise.fail(SSHConnectionError.authFailed)
            }
            return
        }
        authAttempted = true

        switch authMethod {
        case .password(let password):
            guard availableMethods.contains(.password) else {
                nextChallengePromise.fail(SSHConnectionError.authMethodNotOffered("password"))
                return
            }
            nextChallengePromise.succeed(
                NIOSSHUserAuthenticationOffer(
                    username: username,
                    serviceName: "ssh-connection",
                    offer: .password(.init(password: password))
                )
            )

        case .privateKey(let pem):
            guard availableMethods.contains(.publicKey) else {
                nextChallengePromise.fail(SSHConnectionError.authMethodNotOffered("public key"))
                return
            }
            do {
                let nioKey = try parseOpenSSHEd25519PrivateKey(pem: pem)
                nextChallengePromise.succeed(
                    NIOSSHUserAuthenticationOffer(
                        username: username,
                        serviceName: "ssh-connection",
                        offer: .privateKey(.init(privateKey: nioKey))
                    )
                )
            } catch {
                nextChallengePromise.fail(error)
            }
        }
    }
}

final class SSHServerAuthDelegate: NIOSSHClientServerAuthenticationDelegate {
    private let identity: String
    private let onChanged: (@Sendable (String, String, String) async -> Bool)?

    init(identity: String, onChanged: (@Sendable (String, String, String) async -> Bool)?) {
        self.identity = identity
        self.onChanged = onChanged
    }

    func validateHostKey(
        hostKey: NIOSSHPublicKey,
        validationCompletePromise: EventLoopPromise<Void>
    ) {
        let fingerprint = KnownHostsStore.fingerprint(hostKey)
        if let known = KnownHostsStore.knownFingerprint(for: identity) {
            if known == fingerprint {
                validationCompletePromise.succeed(())
                return
            }
            let identity = self.identity
            let onChanged = self.onChanged
            Task {
                let accept = await onChanged?(identity, known, fingerprint) ?? false
                if accept {
                    KnownHostsStore.save(fingerprint: fingerprint, for: identity)
                    validationCompletePromise.succeed(())
                } else {
                    validationCompletePromise.fail(
                        SSHConnectionError.hostKeyChanged(expected: known, actual: fingerprint)
                    )
                }
            }
        } else {
            KnownHostsStore.save(fingerprint: fingerprint, for: identity)
            validationCompletePromise.succeed(())
        }
    }
}

/// Translates NIOSSH child-channel `SSHChannelData` to raw `ByteBuffer` so a nested
/// `NIOSSHHandler` can speak SSH over a jump-host DirectTCPIP tunnel.
final class SSHChannelDataCodec: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard channelData.type == .channel,
              case .byteBuffer(let buf) = channelData.data else { return }
        context.fireChannelRead(wrapInboundOut(buf))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buf = unwrapOutboundIn(data)
        context.write(
            wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buf))),
            promise: promise
        )
    }
}

/// Sits behind a client `NIOSSHHandler` and reports when user authentication finishes.
/// A TCP connect (or tunnel open) succeeding says nothing about the login, so callers
/// wait on `authenticationFuture` before treating the connection as usable.
final class SSHAuthStateHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    private var context: ChannelHandlerContext?
    private var promise: EventLoopPromise<Void>?
    private var result: Result<Void, Error>?

    /// Event loop only.
    func authenticationFuture(on eventLoop: EventLoop) -> EventLoopFuture<Void> {
        if let result { return eventLoop.makeCompletedFuture(result) }
        if let promise { return promise.futureResult }
        let promise = eventLoop.makePromise(of: Void.self)
        self.promise = promise
        return promise.futureResult
    }

    /// Event loop only. Abandons a still-pending authentication and closes the channel.
    func fail(_ error: Error) {
        guard result == nil else { return }
        complete(.failure(error))
        context?.close(promise: nil)
    }

    private func complete(_ outcome: Result<Void, Error>) {
        guard result == nil else { return }
        result = outcome
        promise?.completeWith(outcome)
        promise = nil
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        complete(.failure(SSHConnectionError.connectionClosed))
        self.context = nil
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            complete(.success(()))
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        complete(.failure(SSHConnectionError.connectionClosed))
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        complete(.failure(error))
        context.close(promise: nil)
    }
}

// MARK: - Connection Manager

@MainActor
final class SSHConnection: ObservableObject {
    @Published var isConnected = false
    @Published var statusMessage = ""
    @Published var hostKeyPrompt: HostKeyChangePrompt?

    private var channel: Channel?
    private var jumpChannel: Channel?
    private let group: MultiThreadedEventLoopGroup
    private var hostKeyContinuation: CheckedContinuation<Bool, Never>?
    private var isCancelled = false

    /// How long the SSH handshake + login may take once the socket is open.
    /// Time spent waiting on the host-key prompt doesn't count.
    private static let authTimeoutSeconds = 20

    init() {
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    deinit {
        let g = group
        DispatchQueue.global(qos: .utility).async {
            try? g.syncShutdownGracefully()
        }
    }

    func connect(
        host: String,
        port: Int,
        username: String,
        authMethod: SSHAuthMethod
    ) async throws {
        try await connect(
            to: SSHEndpoint(host: host, port: port, username: username, authMethod: authMethod),
            via: nil
        )
    }

    func connect(to target: SSHEndpoint, via jump: SSHEndpoint?) async throws {
        do {
            if let jump {
                let jumped = try await connectDirect(jump, label: "jump host \(jump.host)")
                jumpChannel = jumped

                statusMessage = "Opening tunnel to \(target.host)…"
                channel = try await openDirectTCPIP(to: target, through: jumped)
                statusMessage = "Connected via jump host"
            } else {
                channel = try await connectDirect(target, label: "\(target.host):\(target.port)")
                statusMessage = "Connected"
            }
            try checkCancelled()
            isConnected = true
        } catch {
            let described: SSHConnectionError = isCancelled ? .cancelled : Self.describe(error)
            await closeChannels()
            statusMessage = described.localizedDescription
            throw described
        }
    }

    /// Abandons an in-flight `connect` (or tears down an established connection).
    /// The pending `connect` call throws `SSHConnectionError.cancelled`.
    func cancel() {
        isCancelled = true
        answerHostKeyChange(false)
        channel?.close(promise: nil)
        jumpChannel?.close(promise: nil)
    }

    private func checkCancelled() throws {
        if isCancelled { throw SSHConnectionError.cancelled }
    }

    func answerHostKeyChange(_ accept: Bool) {
        guard let continuation = hostKeyContinuation else { return }
        hostKeyContinuation = nil
        hostKeyPrompt = nil
        continuation.resume(returning: accept)
    }

    func openShell(cols: Int = 80, rows: Int = 24) async throws -> SSHTerminalChannel {
        guard let channel = channel else {
            throw SSHConnectionError.notConnected
        }

        let sshHandler: NIOSSHHandler = try await withCheckedThrowingContinuation { cont in
            channel.pipeline.handler(type: NIOSSHHandler.self).whenComplete { result in
                switch result {
                case .success(let handler):
                    cont.resume(returning: handler)
                case .failure:
                    cont.resume(throwing: SSHConnectionError.handlerNotFound)
                }
            }
        }

        let termHandler = SSHTerminalChannelHandler(cols: cols, rows: rows)
        let sessionChannel: Channel = try await withCheckedThrowingContinuation { cont in
            channel.eventLoop.execute {
                let promise = channel.eventLoop.makePromise(of: Channel.self)
                promise.futureResult.whenComplete { result in
                    switch result {
                    case .success(let ch):
                        cont.resume(returning: ch)
                    case .failure(let err):
                        cont.resume(throwing: err)
                    }
                }
                sshHandler.createChannel(promise) { childChannel, channelType in
                    guard channelType == .session else {
                        return childChannel.eventLoop.makeFailedFuture(SSHConnectionError.channelCreationFailed)
                    }
                    return childChannel.pipeline.addHandler(termHandler)
                }
            }
        }

        return SSHTerminalChannel(channel: sessionChannel, handler: termHandler)
    }

    func openSFTP() async throws -> SFTPClient {
        guard let channel = channel else {
            throw SSHConnectionError.notConnected
        }

        let sshHandler: NIOSSHHandler = try await withCheckedThrowingContinuation { cont in
            channel.pipeline.handler(type: NIOSSHHandler.self).whenComplete { result in
                switch result {
                case .success(let handler):
                    cont.resume(returning: handler)
                case .failure:
                    cont.resume(throwing: SSHConnectionError.handlerNotFound)
                }
            }
        }

        let sftpHandler = SFTPChannelHandler()
        let sessionChannel: Channel = try await withCheckedThrowingContinuation { cont in
            channel.eventLoop.execute {
                let promise = channel.eventLoop.makePromise(of: Channel.self)
                promise.futureResult.whenComplete { result in
                    switch result {
                    case .success(let ch):
                        cont.resume(returning: ch)
                    case .failure(let err):
                        cont.resume(throwing: err)
                    }
                }
                sshHandler.createChannel(promise) { childChannel, channelType in
                    guard channelType == .session else {
                        return childChannel.eventLoop.makeFailedFuture(SSHConnectionError.channelCreationFailed)
                    }
                    return childChannel.pipeline.addHandler(sftpHandler)
                }
            }
        }

        let client = SFTPClient(channel: sessionChannel, handler: sftpHandler)
        try await client.waitForReady()
        return client
    }

    func disconnect() async {
        await closeChannels()
        statusMessage = "Disconnected"
    }

    private func closeChannels() async {
        let open = [channel, jumpChannel].compactMap { $0 }
        channel = nil
        jumpChannel = nil
        isConnected = false
        for ch in open {
            try? await ch.close()
        }
    }

    // MARK: - Direct connect

    private func connectDirect(_ endpoint: SSHEndpoint, label: String) async throws -> Channel {
        statusMessage = "Connecting to \(label)…"

        let authDelegate = SSHClientAuthDelegate(username: endpoint.username, authMethod: endpoint.authMethod)
        let onChanged: @Sendable (String, String, String) async -> Bool = { [weak self] identity, previous, current in
            guard let self else { return false }
            return await self.confirmHostKeyChange(identity: identity, previous: previous, current: current)
        }
        let serverAuthDelegate = SSHServerAuthDelegate(identity: endpoint.identity, onChanged: onChanged)

        // Probe an idle link after 30s, then every 10s; give up after 3 misses. Keeps NAT
        // mappings alive and notices a dead peer in about a minute instead of never.
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socket(SOL_SOCKET, SO_KEEPALIVE), value: 1)
            .channelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_KEEPALIVE), value: 30)
            .channelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_KEEPINTVL), value: 10)
            .channelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_KEEPCNT), value: 3)
            .channelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_NODELAY), value: 1)
            .channelInitializer { channel in
                let sshHandler = NIOSSHHandler(
                    role: .client(.init(
                        userAuthDelegate: authDelegate,
                        serverAuthDelegate: serverAuthDelegate
                    )),
                    allocator: channel.allocator,
                    inboundChildChannelInitializer: nil
                )
                return channel.pipeline.addHandlers([sshHandler, SSHAuthStateHandler()])
            }
            .connectTimeout(.seconds(15))

        let connected = try await bootstrap.connect(host: endpoint.host, port: endpoint.port).get()
        if isCancelled {
            connected.close(promise: nil)
            throw SSHConnectionError.cancelled
        }
        // Tracked right away so `cancel()` can close it mid-handshake.
        channel = connected

        statusMessage = "Signing in as \(endpoint.username)…"
        try await awaitAuthentication(on: connected)
        return connected
    }

    private func openDirectTCPIP(to target: SSHEndpoint, through jump: Channel) async throws -> Channel {
        let sshHandler: NIOSSHHandler = try await withCheckedThrowingContinuation { cont in
            jump.pipeline.handler(type: NIOSSHHandler.self).whenComplete { result in
                switch result {
                case .success(let handler):
                    cont.resume(returning: handler)
                case .failure:
                    cont.resume(throwing: SSHConnectionError.handlerNotFound)
                }
            }
        }

        let origin: SocketAddress
        do {
            origin = try SocketAddress(ipAddress: "127.0.0.1", port: 22)
        } catch {
            throw SSHConnectionError.unknown(error)
        }

        let authDelegate = SSHClientAuthDelegate(username: target.username, authMethod: target.authMethod)
        let onChanged: @Sendable (String, String, String) async -> Bool = { [weak self] identity, previous, current in
            guard let self else { return false }
            return await self.confirmHostKeyChange(identity: identity, previous: previous, current: current)
        }
        let serverAuthDelegate = SSHServerAuthDelegate(identity: target.identity, onChanged: onChanged)

        let tunneled: Channel
        do {
            tunneled = try await withCheckedThrowingContinuation { cont in
                jump.eventLoop.execute {
                    let promise = jump.eventLoop.makePromise(of: Channel.self)
                    promise.futureResult.whenComplete { result in
                        switch result {
                        case .success(let ch):
                            cont.resume(returning: ch)
                        case .failure(let err):
                            cont.resume(throwing: err)
                        }
                    }
                    sshHandler.createChannel(
                        promise,
                        channelType: .directTCPIP(.init(
                            targetHost: target.host,
                            targetPort: target.port,
                            originatorAddress: origin
                        ))
                    ) { childChannel, _ in
                        let nested = NIOSSHHandler(
                            role: .client(.init(
                                userAuthDelegate: authDelegate,
                                serverAuthDelegate: serverAuthDelegate
                            )),
                            allocator: childChannel.allocator,
                            inboundChildChannelInitializer: nil
                        )
                        return childChannel.pipeline.addHandlers(
                            [SSHChannelDataCodec(), nested, SSHAuthStateHandler()]
                        )
                    }
                }
            }
        } catch let error as NIOSSHError where error.type == .channelSetupRejected {
            throw SSHConnectionError.failed(
                "The jump host couldn't reach \(target.host):\(target.port)."
            )
        }
        if isCancelled {
            tunneled.close(promise: nil)
            throw SSHConnectionError.cancelled
        }
        channel = tunneled

        statusMessage = "Signing in as \(target.username)…"
        try await awaitAuthentication(on: tunneled)
        return tunneled
    }

    /// Suspends until the SSH handshake and login on `channel` succeed; throws otherwise.
    private func awaitAuthentication(on channel: Channel) async throws {
        let watchdog = Task { [weak self] in
            var remaining = Self.authTimeoutSeconds
            while remaining > 0 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                // The clock is paused while the user reads the host-key prompt.
                if self?.hostKeyPrompt == nil { remaining -= 1 }
            }
            channel.pipeline.handler(type: SSHAuthStateHandler.self).whenSuccess {
                $0.fail(SSHConnectionError.connectionTimeout)
            }
        }
        defer { watchdog.cancel() }

        try await channel.pipeline.handler(type: SSHAuthStateHandler.self)
            .flatMap { $0.authenticationFuture(on: channel.eventLoop) }
            .get()
    }

    /// Turns NIO / NIOSSH errors into something a person can act on.
    static func describe(_ error: Error) -> SSHConnectionError {
        if let error = error as? SSHConnectionError { return error }
        if let error = error as? OpenSSHKeyParseError {
            return .failed(error.localizedDescription)
        }
        if let error = error as? NIOConnectionError {
            if let failure = error.connectionErrors.first {
                return describe(failure.error)
            }
            if error.dnsAError != nil || error.dnsAAAAError != nil {
                return .failed("Couldn't find \(error.host). Check the hostname and your network.")
            }
            return .failed("Couldn't connect to \(error.host):\(error.port).")
        }
        if let error = error as? IOError {
            switch error.errnoCode {
            case ECONNREFUSED:
                return .failed("Connection refused. Is SSH running on that port?")
            case ETIMEDOUT:
                return .connectionTimeout
            case EHOSTUNREACH, ENETUNREACH, ENETDOWN, EHOSTDOWN:
                return .failed("Host unreachable. Check Wi-Fi, VPN or Tailscale.")
            case ECONNRESET, EPIPE, ENOTCONN:
                return .connectionClosed
            default:
                return .failed(String(cString: strerror(error.errnoCode)))
            }
        }
        if let error = error as? ChannelError {
            switch error {
            case .connectTimeout: return .connectionTimeout
            case .ioOnClosedChannel, .alreadyClosed, .eof, .outputClosed, .inputClosed:
                return .connectionClosed
            default: return .unknown(error)
            }
        }
        if let error = error as? NIOSSHError {
            switch error.type {
            case .keyExchangeNegotiationFailure:
                return .failed("Couldn't agree on encryption with the server (no shared key exchange or host key algorithm).")
            case .unsupportedVersion:
                return .failed("That server isn't speaking a supported SSH version. Is this the SSH port?")
            case .tcpShutdown:
                return .connectionClosed
            case .channelSetupRejected:
                return .failed("The server refused to open the session.")
            default:
                return .failed("SSH protocol error: \(error)")
            }
        }
        return .unknown(error)
    }

    private func confirmHostKeyChange(identity: String, previous: String, current: String) async -> Bool {
        await withCheckedContinuation { cont in
            self.hostKeyContinuation = cont
            self.hostKeyPrompt = HostKeyChangePrompt(
                identity: identity,
                previous: previous,
                current: current
            )
        }
    }
}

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
    case unknown(Error)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected to SSH server"
        case .authFailed: return "Authentication failed"
        case .channelCreationFailed: return "Failed to create SSH channel"
        case .handlerNotFound: return "SSH handler not found in pipeline"
        case .connectionTimeout: return "Connection timed out"
        case .hostKeyRejected: return "Host key rejected"
        case .hostKeyChanged(let expected, let actual):
            return "Host key changed — possible MITM.\nExpected \(expected)\nGot \(actual)"
        case .jumpHostRequired: return "Jump host is missing or incomplete"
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
        guard !authAttempted else {
            nextChallengePromise.succeed(nil)
            return
        }
        authAttempted = true

        switch authMethod {
        case .password(let password):
            guard availableMethods.contains(.password) else {
                nextChallengePromise.succeed(nil)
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
                nextChallengePromise.succeed(nil)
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
        if let jump {
            statusMessage = "Connecting to jump host \(jump.host)…"
            try await connectDirect(jump)
            jumpChannel = channel

            statusMessage = "Opening tunnel to \(target.host)…"
            let tunneled = try await openDirectTCPIP(to: target)
            channel = tunneled
            isConnected = true
            statusMessage = "Connected via jump host"
        } else {
            try await connectDirect(target)
        }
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
        try? await channel?.close()
        try? await jumpChannel?.close()
        channel = nil
        jumpChannel = nil
        isConnected = false
        statusMessage = "Disconnected"
    }

    // MARK: - Direct connect

    private func connectDirect(_ endpoint: SSHEndpoint) async throws {
        statusMessage = "Connecting to \(endpoint.host):\(endpoint.port)…"

        let authDelegate = SSHClientAuthDelegate(username: endpoint.username, authMethod: endpoint.authMethod)
        let onChanged: @Sendable (String, String, String) async -> Bool = { [weak self] identity, previous, current in
            guard let self else { return false }
            return await self.confirmHostKeyChange(identity: identity, previous: previous, current: current)
        }
        let serverAuthDelegate = SSHServerAuthDelegate(identity: endpoint.identity, onChanged: onChanged)

        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socket(SOL_SOCKET, SO_KEEPALIVE), value: 1)
            .channelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_KEEPALIVE), value: 1)
            .channelInitializer { channel in
                let sshHandler = NIOSSHHandler(
                    role: .client(.init(
                        userAuthDelegate: authDelegate,
                        serverAuthDelegate: serverAuthDelegate
                    )),
                    allocator: channel.allocator,
                    inboundChildChannelInitializer: nil
                )
                return channel.pipeline.addHandler(sshHandler)
            }
            .connectTimeout(.seconds(30))

        do {
            let connectedChannel = try await bootstrap.connect(host: endpoint.host, port: endpoint.port).get()
            self.channel = connectedChannel
            self.isConnected = true
            self.statusMessage = "Connected"
        } catch let error as SSHConnectionError {
            self.statusMessage = error.localizedDescription
            throw error
        } catch {
            self.statusMessage = "Connection failed: \(error.localizedDescription)"
            throw SSHConnectionError.unknown(error)
        }
    }

    private func openDirectTCPIP(to target: SSHEndpoint) async throws -> Channel {
        guard let jump = jumpChannel ?? channel else {
            throw SSHConnectionError.notConnected
        }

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

        let tunneled: Channel = try await withCheckedThrowingContinuation { cont in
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
                    return childChannel.pipeline.addHandlers(SSHChannelDataCodec(), nested)
                }
            }
        }

        return tunneled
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

import Foundation
import NIOCore
import NIOSSH

// MARK: - SFTP Errors

enum SFTPError: LocalizedError {
    case notReady
    case subsystemFailed
    case protocolError(String)
    case serverError(UInt32, String)
    case fileReadError(String)
    case unexpectedResponse

    var errorDescription: String? {
        switch self {
        case .notReady:
            return "SFTP session not ready"
        case .subsystemFailed:
            return "Server rejected SFTP subsystem request"
        case .protocolError(let msg):
            return "SFTP protocol error: \(msg)"
        case .serverError(let code, let msg):
            let desc = SFTPStatusDescription(code)
            return msg.isEmpty ? "SFTP error: \(desc)" : "SFTP error: \(msg)"
        case .fileReadError(let msg):
            return "Cannot read file: \(msg)"
        case .unexpectedResponse:
            return "Unexpected SFTP response"
        }
    }
}

private func SFTPStatusDescription(_ code: UInt32) -> String {
    switch code {
    case 0: return "OK"
    case 1: return "EOF"
    case 2: return "No such file or directory"
    case 3: return "Permission denied"
    case 4: return "Failure"
    case 5: return "Bad message"
    case 6: return "No connection"
    case 7: return "Connection lost"
    case 8: return "Unsupported operation"
    default: return "Unknown error (\(code))"
    }
}

// MARK: - SFTP Response (internal)

fileprivate enum SFTPResponse {
    case handle(Data)
    case status(UInt32, String)
}

// MARK: - SFTP Channel Handler
//
// NIO ChannelDuplexHandler that:
//   1. Sends a SubsystemRequest("sftp") on channel activation
//   2. Sends SSH_FXP_INIT (v3) after subsystem success
//   3. Parses incoming SFTP packets and resumes async continuations
//   4. Wraps outbound ByteBuffers as SSHChannelData

final class SFTPChannelHandler: ChannelDuplexHandler {
    typealias InboundIn  = SSHChannelData
    typealias InboundOut = Never
    typealias OutboundIn  = ByteBuffer
    typealias OutboundOut = SSHChannelData

    enum State {
        case initializing
        case ready
        case failed(Error)
    }

    private(set) var state: State = .initializing
    private var channelContext: ChannelHandlerContext?
    private var inBuffer = ByteBufferAllocator().buffer(capacity: 4096)
    private var nextRequestId: UInt32 = 1
    private var pendingResponses: [UInt32: CheckedContinuation<SFTPResponse, Error>] = [:]
    var readyContinuation: CheckedContinuation<Void, Error>?
    private var subsystemConfirmed = false

    // MARK: - NIO Lifecycle

    func channelActive(context: ChannelHandlerContext) {
        channelContext = context
        context.triggerUserOutboundEvent(
            SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true),
            promise: nil
        )
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            if !subsystemConfirmed {
                subsystemConfirmed = true
                sendInit(context: context)
            }
        case is ChannelFailureEvent:
            state = .failed(SFTPError.subsystemFailed)
            readyContinuation?.resume(throwing: SFTPError.subsystemFailed)
            readyContinuation = nil
            context.close(promise: nil)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard channelData.type == .channel,
              case .byteBuffer(var buf) = channelData.data else { return }
        inBuffer.writeBuffer(&buf)
        processIncoming()
    }

    func channelInactive(context: ChannelHandlerContext) {
        channelContext = nil
        failAll(SFTPError.protocolError("Channel closed"))
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        failAll(error)
        context.close(promise: nil)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buf = unwrapOutboundIn(data)
        context.write(
            wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buf))),
            promise: promise
        )
    }

    // MARK: - INIT Handshake

    private func sendInit(context: ChannelHandlerContext) {
        // SSH_FXP_INIT: length(4) + type(1) + version(4)
        var buf = context.channel.allocator.buffer(capacity: 9)
        buf.writeInteger(UInt32(5))   // payload length = type(1) + version(4)
        buf.writeInteger(UInt8(1))    // SSH_FXP_INIT
        buf.writeInteger(UInt32(3))   // SFTP version 3
        context.writeAndFlush(
            wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buf))),
            promise: nil
        )
    }

    // MARK: - Incoming Packet Parser

    private func processIncoming() {
        while inBuffer.readableBytes >= 5 {
            guard let length = inBuffer.getInteger(at: inBuffer.readerIndex, as: UInt32.self) else { break }
            // A packet can't be empty, and nothing we request produces a huge reply.
            guard length >= 1, length <= 1_048_576 else {
                failAll(SFTPError.protocolError("Bad packet length \(length)"))
                channelContext?.close(promise: nil)
                return
            }
            guard inBuffer.readableBytes >= Int(length) + 4 else {
                break // incomplete packet
            }

            // Parse from a slice so a short or odd packet can never eat into the next one.
            inBuffer.moveReaderIndex(forwardBy: 4)
            guard var packet = inBuffer.readSlice(length: Int(length)),
                  let typeByte = packet.readInteger(as: UInt8.self) else { break }

            if typeByte == 2 { // SSH_FXP_VERSION (version + extensions, all ignored)
                state = .ready
                readyContinuation?.resume()
                readyContinuation = nil
                continue
            }

            // All other types have a request-id after the type byte
            guard let requestId = packet.readInteger(as: UInt32.self) else { continue }

            switch typeByte {
            case 102: // SSH_FXP_HANDLE
                if let handleData = Self.readSFTPString(&packet) {
                    pendingResponses.removeValue(forKey: requestId)?.resume(returning: .handle(handleData))
                } else {
                    pendingResponses.removeValue(forKey: requestId)?
                        .resume(throwing: SFTPError.unexpectedResponse)
                }

            case 101: // SSH_FXP_STATUS
                if let code = packet.readInteger(as: UInt32.self) {
                    let message: String
                    if let msgData = Self.readSFTPString(&packet) {
                        message = String(data: msgData, encoding: .utf8) ?? ""
                    } else {
                        message = ""
                    }
                    pendingResponses.removeValue(forKey: requestId)?
                        .resume(returning: .status(code, message))
                } else {
                    pendingResponses.removeValue(forKey: requestId)?
                        .resume(throwing: SFTPError.unexpectedResponse)
                }

            default:
                // A reply type we never ask for — don't leave the caller hanging.
                pendingResponses.removeValue(forKey: requestId)?
                    .resume(throwing: SFTPError.unexpectedResponse)
            }
        }
        inBuffer.discardReadBytes()
    }

    private static func readSFTPString(_ buffer: inout ByteBuffer) -> Data? {
        guard let length = buffer.readInteger(as: UInt32.self),
              length <= buffer.readableBytes,
              let bytes = buffer.readBytes(length: Int(length)) else {
            return nil
        }
        return Data(bytes)
    }

    // MARK: - Request helpers (called from event loop)

    func allocateRequestId() -> UInt32 {
        let id = nextRequestId
        nextRequestId += 1
        return id
    }

    fileprivate func registerContinuation(requestId: UInt32, continuation: CheckedContinuation<SFTPResponse, Error>) {
        // After the channel has gone away nothing would ever resume this.
        if case .failed(let error) = state {
            continuation.resume(throwing: error)
            return
        }
        pendingResponses[requestId] = continuation
    }

    // MARK: - Cleanup

    private func failAll(_ error: Error) {
        state = .failed(error)
        for (_, cont) in pendingResponses {
            cont.resume(throwing: error)
        }
        pendingResponses.removeAll()
        readyContinuation?.resume(throwing: error)
        readyContinuation = nil
    }
}

// MARK: - SFTPClient
//
// High-level async/await API for SFTP file uploads.
// Thread model: public methods can be called from any context;
// all NIO operations are dispatched to the channel's event loop.

final class SFTPClient {

    private let channel: Channel
    private let handler: SFTPChannelHandler

    init(channel: Channel, handler: SFTPChannelHandler) {
        self.channel = channel
        self.handler = handler
    }

    /// Blocks until the SFTP subsystem handshake completes (INIT→VERSION).
    func waitForReady() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            channel.eventLoop.execute {
                switch self.handler.state {
                case .ready:
                    cont.resume()
                case .failed(let error):
                    cont.resume(throwing: error)
                case .initializing:
                    self.handler.readyContinuation = cont
                }
            }
        }
    }

    /// Upload a local file to the remote server.
    ///
    /// - Parameters:
    ///   - localURL: File URL on the iOS device (may be security-scoped).
    ///   - remotePath: Full remote path including filename (e.g. "uploads/photo.jpg").
    ///   - progress: Called on the main thread with values 0.0…1.0.
    func upload(
        localURL: URL,
        remotePath: String,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws {
        // Gain access to security-scoped resources (document picker files)
        let scoped = localURL.startAccessingSecurityScopedResource()
        defer { if scoped { localURL.stopAccessingSecurityScopedResource() } }

        guard let fileHandle = FileHandle(forReadingAtPath: localURL.path) else {
            throw SFTPError.fileReadError("Cannot open \(localURL.lastPathComponent)")
        }
        defer { fileHandle.closeFile() }

        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let totalBytes = (attrs[.size] as? UInt64) ?? 0

        // SFTP OPEN (create + write + truncate)
        let handle = try await openFile(remotePath: remotePath)

        // SFTP WRITE in 32 KB chunks
        let chunkSize = 32_768
        var offset: UInt64 = 0

        while true {
            let chunk = fileHandle.readData(ofLength: chunkSize)
            if chunk.isEmpty { break }

            try await writeChunk(handle: handle, offset: offset, data: chunk)
            offset += UInt64(chunk.count)

            let fraction = totalBytes > 0 ? min(1.0, Double(offset) / Double(totalBytes)) : 1.0
            await MainActor.run { progress(fraction) }
        }
        if totalBytes == 0 {
            await MainActor.run { progress(1.0) }
        }

        // SFTP CLOSE
        try await closeHandle(handle)
    }

    /// Normalizes a user-entered upload folder for SFTP, which starts in the home directory
    /// and doesn't expand "~": "~/uploads/" → "uploads", "~" → "", "/srv//x/" → "/srv/x".
    static func normalizedRemoteDirectory(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path == "~" { return "" }
        if path.hasPrefix("~/") { path.removeFirst(2) }
        let isAbsolute = path.hasPrefix("/")
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        let joined = parts.joined(separator: "/")
        return isAbsolute ? "/" + joined : joined
    }

    /// Joins a normalized directory and a filename into a remote path.
    static func remotePath(directory: String, filename: String) -> String {
        if directory.isEmpty { return filename }
        return directory.hasSuffix("/") ? directory + filename : directory + "/" + filename
    }

    /// `mkdir -p`: creates each missing component of `path`. Failures on the way down
    /// (usually "already exists") are ignored; the last component is checked.
    func makeDirectories(_ path: String) async throws {
        let isAbsolute = path.hasPrefix("/")
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return }
        var current: String? = isAbsolute ? "" : nil
        for (index, part) in parts.enumerated() {
            current = current.map { $0 + "/" + part } ?? part
            if index == parts.count - 1 {
                try await mkdir(current!)
            } else {
                try? await mkdir(current!)
            }
        }
    }

    /// Create a directory on the remote server. Ignores "already exists" errors.
    func mkdir(_ path: String) async throws {
        let response = try await sendRequest { alloc, reqId in
            let pathBytes = Array(path.utf8)
            // SSH_FXP_MKDIR: type(1) + reqId(4) + string(4+N) + attrs(4, flags=0)
            let payloadLen = 1 + 4 + 4 + pathBytes.count + 4
            var buf = alloc.buffer(capacity: 4 + payloadLen)
            buf.writeInteger(UInt32(payloadLen))
            buf.writeInteger(UInt8(14))                   // SSH_FXP_MKDIR
            buf.writeInteger(reqId)
            buf.writeInteger(UInt32(pathBytes.count))
            buf.writeBytes(pathBytes)
            buf.writeInteger(UInt32(0))                   // ATTRS flags = 0 (no attrs)
            return buf
        }
        switch response {
        case .status(let code, _):
            // 0 = OK, 4 = Failure (often "already exists") — both acceptable
            if code != 0 && code != 4 {
                throw SFTPError.serverError(code, "Cannot create directory: \(path)")
            }
        case .handle:
            throw SFTPError.unexpectedResponse
        }
    }

    func close() async {
        try? await channel.close()
    }

    // MARK: - Private SFTP Operations

    private func openFile(remotePath: String) async throws -> Data {
        let response = try await sendRequest { alloc, reqId in
            let pathBytes = Array(remotePath.utf8)
            // SSH_FXP_OPEN: type(1) + reqId(4) + string(4+N) + pflags(4) + attrs(4+4)
            let payloadLen = 1 + 4 + 4 + pathBytes.count + 4 + 4 + 4
            var buf = alloc.buffer(capacity: 4 + payloadLen)
            buf.writeInteger(UInt32(payloadLen))
            buf.writeInteger(UInt8(3))                    // SSH_FXP_OPEN
            buf.writeInteger(reqId)
            buf.writeInteger(UInt32(pathBytes.count))
            buf.writeBytes(pathBytes)
            buf.writeInteger(UInt32(0x0000_001A))         // WRITE | CREAT | TRUNC
            buf.writeInteger(UInt32(0x0000_0004))         // ATTRS flags: SSH_FILEXFER_ATTR_PERMISSIONS
            buf.writeInteger(UInt32(0o644))               // permissions
            return buf
        }
        switch response {
        case .handle(let h):
            return h
        case .status(let code, let msg):
            throw SFTPError.serverError(code, msg.isEmpty ? "Cannot open remote file" : msg)
        }
    }

    private func writeChunk(handle: Data, offset: UInt64, data: Data) async throws {
        let response = try await sendRequest { alloc, reqId in
            let handleBytes = Array(handle)
            let dataBytes = Array(data)
            // SSH_FXP_WRITE: type(1) + reqId(4) + handle(4+N) + offset(8) + data(4+N)
            let payloadLen = 1 + 4 + 4 + handleBytes.count + 8 + 4 + dataBytes.count
            var buf = alloc.buffer(capacity: 4 + payloadLen)
            buf.writeInteger(UInt32(payloadLen))
            buf.writeInteger(UInt8(6))                    // SSH_FXP_WRITE
            buf.writeInteger(reqId)
            buf.writeInteger(UInt32(handleBytes.count))
            buf.writeBytes(handleBytes)
            buf.writeInteger(offset)                      // uint64 offset
            buf.writeInteger(UInt32(dataBytes.count))
            buf.writeBytes(dataBytes)
            return buf
        }
        switch response {
        case .status(let code, let msg):
            if code != 0 { throw SFTPError.serverError(code, msg) }
        case .handle:
            throw SFTPError.unexpectedResponse
        }
    }

    private func closeHandle(_ handle: Data) async throws {
        let response = try await sendRequest { alloc, reqId in
            let handleBytes = Array(handle)
            // SSH_FXP_CLOSE: type(1) + reqId(4) + handle(4+N)
            let payloadLen = 1 + 4 + 4 + handleBytes.count
            var buf = alloc.buffer(capacity: 4 + payloadLen)
            buf.writeInteger(UInt32(payloadLen))
            buf.writeInteger(UInt8(4))                    // SSH_FXP_CLOSE
            buf.writeInteger(reqId)
            buf.writeInteger(UInt32(handleBytes.count))
            buf.writeBytes(handleBytes)
            return buf
        }
        switch response {
        case .status(let code, let msg):
            if code != 0 { throw SFTPError.serverError(code, msg) }
        case .handle:
            throw SFTPError.unexpectedResponse
        }
    }

    // MARK: - Request/Response Bridge

    /// Builds an SFTP packet on the caller's context, then sends it on the NIO
    /// event loop and awaits the server response via a CheckedContinuation.
    /// The `build` closure receives a ByteBufferAllocator and the allocated request-id.
    private func sendRequest(
        build: @escaping @Sendable (ByteBufferAllocator, UInt32) -> ByteBuffer
    ) async throws -> SFTPResponse {
        try await withCheckedThrowingContinuation { cont in
            channel.eventLoop.execute {
                let requestId = self.handler.allocateRequestId()
                self.handler.registerContinuation(requestId: requestId, continuation: cont)
                let buf = build(self.channel.allocator, requestId)
                self.channel.writeAndFlush(buf, promise: nil)
            }
        }
    }
}

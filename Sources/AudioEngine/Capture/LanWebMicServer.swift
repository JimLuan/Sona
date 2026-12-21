import AcousticDSP
import Foundation
import CryptoKit
import Network
import Security
import os

/// Errors thrown by the local LAN HTTPS web-microphone server.
public enum LanWebMicServerError: Error, LocalizedError, Sendable, Equatable {
    case alreadyRunning
    case notRunning
    case listenerFailed(String)
    case clientConnectionTimedOut
    case audioReceiveTimedOut(LanMicPhase)
    case sessionStopped
    case invalidHTTPRequest(String)
    case payloadTooLarge(Int)

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning: return "局域网网页麦克风服务已在运行中"
        case .notRunning: return "局域网网页麦克风服务尚未启动"
        case .listenerFailed(let reason): return "局域网 HTTPS 服务启动失败：\(reason)"
        case .clientConnectionTimedOut: return "等待手机扫码连接超时，请确认手机与电脑在同一 Wi-Fi"
        case .audioReceiveTimedOut(let phase): return "等待手机回传声音超时（阶段：\(phase.rawValue)）"
        case .sessionStopped: return "局域网测音会话已停止"
        case .invalidHTTPRequest(let detail): return "收到无效的 HTTP 请求：\(detail)"
        case .payloadTooLarge(let size): return "上传音频体积超出限制（\(size) 字节）"
        }
    }
}

/// Parsed HTTP/1.1 request assembled from arbitrarily fragmented TCP/TLS segments.
public struct HTTPRequest: Sendable, Equatable {
    public let method: String
    public let target: String
    public let path: String
    public let queryItems: [String: String]
    public let headers: [String: String]
    public let body: Data
}

/// Incremental HTTP/1.1 parser supporting Content-Length body reassembly across
/// arbitrarily many TCP/TLS chunks (including >= 1 MB PCM uploads).
public struct HTTPRequestAssembler: Sendable {
    public static let maxBodyBytes: Int = 32 * 1024 * 1024
    private static let headerTerminator = Data("\r\n\r\n".utf8)

    private var buffer = Data()
    private var headerEndOffset: Int?
    private var parsedMethod: String = ""
    private var parsedTarget: String = ""
    private var parsedHeaders: [String: String] = [:]
    private var expectedBodyLength: Int = 0
    public private(set) var expects100Continue: Bool = false

    public init() {}

    public mutating func append(_ chunk: Data) throws -> HTTPRequest? {
        buffer.append(chunk)

        if headerEndOffset == nil {
            guard let range = buffer.range(of: Self.headerTerminator) else {
                if buffer.count > 64 * 1024 {
                    throw LanWebMicServerError.invalidHTTPRequest("HTTP header exceeds 64 KB")
                }
                return nil
            }
            let headerData = buffer[buffer.startIndex..<range.lowerBound]
            guard let headerString = String(data: headerData, encoding: .utf8) else {
                throw LanWebMicServerError.invalidHTTPRequest("HTTP header is not valid UTF-8")
            }
            let lines = headerString.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                throw LanWebMicServerError.invalidHTTPRequest("Missing request line")
            }
            let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else {
                throw LanWebMicServerError.invalidHTTPRequest("Malformed request line")
            }
            parsedMethod = String(parts[0]).uppercased()
            parsedTarget = String(parts[1])

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            parsedHeaders = headers

            if let clText = headers["content-length"] {
                guard let length = Int(clText), length >= 0 else {
                    throw LanWebMicServerError.invalidHTTPRequest("Invalid Content-Length: \(clText)")
                }
                if length > Self.maxBodyBytes { throw LanWebMicServerError.payloadTooLarge(length) }
                expectedBodyLength = length
            } else {
                expectedBodyLength = 0
            }

            expects100Continue = (headers["expect"]?.lowercased() == "100-continue")
            headerEndOffset = buffer.distance(from: buffer.startIndex, to: range.upperBound)
        }

        guard let bodyStartOffset = headerEndOffset, buffer.count - bodyStartOffset >= expectedBodyLength else {
            return nil
        }
        let bodyStart = buffer.index(buffer.startIndex, offsetBy: bodyStartOffset)
        let body = Data(buffer[bodyStart..<buffer.index(bodyStart, offsetBy: expectedBodyLength)])
        let (path, queryItems) = Self.parseTarget(parsedTarget)
        return HTTPRequest(
            method: parsedMethod, target: parsedTarget, path: path,
            queryItems: queryItems, headers: parsedHeaders, body: body
        )
    }

    private static func parseTarget(_ target: String) -> (String, [String: String]) {
        guard let components = URLComponents(string: "https://localhost" + target) else { return (target, [:]) }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return (components.path.isEmpty ? "/" : components.path, query)
    }
}

/// Local Network.framework HTTPS server for QR-code mobile browser microphone capture.
public actor LanWebMicServer: LanMicSessionProviding {
    private let hostIP: String
    private let preferredPort: UInt16
    private let useTLS: Bool
    private let tlsStorageDirectory: URL?
    private let networkQueue = DispatchQueue(label: "com.a3acoustic.calibrator.lan-web-mic", qos: .userInitiated)

    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var token: String = ""
    private var sessionURL: URL?
    private var currentPhase: LanMicPhase = .idle
    private var phaseSequence: UInt64 = 0
    private var phaseDurationSeconds: Double = 4.5
    private var isClientConnected: Bool = false
    private var lastClientPing: Date?
    private var connectionWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var audioWaiters: [LanMicPhase: [(UUID, CheckedContinuation<CapturedAudioBuffer, Error>)]] = [:]
    private var bufferedAudio: [LanMicPhase: CapturedAudioBuffer] = [:]

    public init(
        hostIP: String = LANIPAddressResolver.primaryLANIPv4(),
        preferredPort: UInt16 = 0,
        useTLS: Bool = true,
        tlsStorageDirectory: URL? = nil
    ) {
        self.hostIP = hostIP
        self.preferredPort = preferredPort
        self.useTLS = useTLS
        self.tlsStorageDirectory = tlsStorageDirectory
    }

    public func startSession() async throws -> LanMicSessionInfo {
        if listener != nil { throw LanWebMicServerError.alreadyRunning }

        let sessionToken = Self.generateToken()
        let parameters: NWParameters
        if useTLS {
            let tlsIdentity = try SelfSignedTLSIdentity.loadOrGenerate(hostIP: hostIP, storageDirectory: tlsStorageDirectory)
            parameters = NWParameters(tls: tlsIdentity.makeServerTLSOptions(), tcp: NWProtocolTCP.Options())
        } else {
            parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        }
        parameters.allowLocalEndpointReuse = true

        let nwListener = try (preferredPort > 0 ? NWEndpoint.Port(rawValue: preferredPort) : nil)
            .map { try NWListener(using: parameters, on: $0) } ?? NWListener(using: parameters)

        self.token = sessionToken
        self.currentPhase = .idle
        self.phaseSequence = 0
        self.isClientConnected = false
        self.lastClientPing = nil
        self.bufferedAudio.removeAll()

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            nwListener.stateUpdateHandler = { [weak self] newState in
                func claimOnce() -> Bool {
                    resumed.withLock { flag in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                }
                switch newState {
                case .ready:
                    if claimOnce() { continuation.resume(returning: nwListener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if claimOnce() { continuation.resume(throwing: LanWebMicServerError.listenerFailed(error.localizedDescription)) }
                    Task { await self?.handleListenerFailure() }
                case .cancelled:
                    if claimOnce() { continuation.resume(throwing: LanWebMicServerError.sessionStopped) }
                default:
                    break
                }
            }
            nwListener.newConnectionHandler = { [weak self] conn in
                Task { await self?.acceptConnection(conn) }
            }
            nwListener.start(queue: networkQueue)
        }

        self.listener = nwListener
        let scheme = useTLS ? "https" : "http"
        let url = URL(string: "\(scheme)://\(hostIP):\(boundPort)/?t=\(sessionToken)")!
        self.sessionURL = url
        return LanMicSessionInfo(url: url, token: sessionToken, isClientConnected: false, lastClientPing: nil)
    }

    public func setPhase(_ phase: LanMicPhase) async {
        await setPhase(phase, durationSeconds: Self.defaultDuration(for: phase))
    }

    public func setPhase(_ phase: LanMicPhase, durationSeconds: Double) async {
        currentPhase = phase
        phaseSequence &+= 1
        phaseDurationSeconds = max(0.2, durationSeconds)
        bufferedAudio.removeValue(forKey: phase)
    }

    public func waitForClientConnection(timeoutSeconds: Double) async throws {
        if isClientConnected { return }
        let waiterID = UUID()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { cont in
                    Task { await self.registerConnectionWaiter(id: waiterID, continuation: cont) }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0.05, timeoutSeconds) * 1_000_000_000))
                await self.failConnectionWaiter(id: waiterID, error: LanWebMicServerError.clientConnectionTimedOut)
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    public func receiveAudioBuffer(for phase: LanMicPhase, timeoutSeconds: Double) async throws -> CapturedAudioBuffer {
        if let buffered = bufferedAudio.removeValue(forKey: phase) { return buffered }
        let waiterID = UUID()
        return try await withThrowingTaskGroup(of: CapturedAudioBuffer.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { cont in
                    Task { await self.registerAudioWaiter(phase: phase, id: waiterID, continuation: cont) }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0.05, timeoutSeconds) * 1_000_000_000))
                await self.failAudioWaiter(phase: phase, id: waiterID, error: LanWebMicServerError.audioReceiveTimedOut(phase))
                throw LanWebMicServerError.audioReceiveTimedOut(phase)
            }
            defer { group.cancelAll() }
            guard let buffer = try await group.next() else { throw LanWebMicServerError.audioReceiveTimedOut(phase) }
            return buffer
        }
    }

    public func stopSession() async {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        activeConnections.values.forEach { $0.cancel() }
        activeConnections.removeAll()

        let connWaiters = connectionWaiters; connectionWaiters.removeAll()
        connWaiters.values.forEach { $0.resume(throwing: LanWebMicServerError.sessionStopped) }
        let allAudioWaiters = audioWaiters; audioWaiters.removeAll()
        allAudioWaiters.values.forEach { $0.forEach { $0.1.resume(throwing: LanWebMicServerError.sessionStopped) } }
        bufferedAudio.removeAll()
        isClientConnected = false
        sessionURL = nil
    }

    public func sessionSnapshot() -> LanMicSessionInfo? {
        sessionURL.map { LanMicSessionInfo(url: $0, token: token, isClientConnected: isClientConnected, lastClientPing: lastClientPing) }
    }

    private func handleListenerFailure() { listener = nil }
    private func removeConnection(_ key: ObjectIdentifier) { activeConnections.removeValue(forKey: key) }

    private func registerConnectionWaiter(id: UUID, continuation: CheckedContinuation<Void, Error>) {
        if isClientConnected { continuation.resume(); return }
        connectionWaiters[id] = continuation
    }

    private func failConnectionWaiter(id: UUID, error: Error) {
        connectionWaiters.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func registerAudioWaiter(phase: LanMicPhase, id: UUID, continuation: CheckedContinuation<CapturedAudioBuffer, Error>) {
        if let buffered = bufferedAudio.removeValue(forKey: phase) { continuation.resume(returning: buffered); return }
        audioWaiters[phase, default: []].append((id, continuation))
    }

    private func failAudioWaiter(phase: LanMicPhase, id: UUID, error: Error) {
        guard var list = audioWaiters[phase], let idx = list.firstIndex(where: { $0.0 == id }) else { return }
        let (_, cont) = list.remove(at: idx)
        audioWaiters[phase] = list.isEmpty ? nil : list
        cont.resume(throwing: error)
    }

    private func acceptConnection(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        activeConnections[key] = connection
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { await self?.removeConnection(key) } }
            else if case .cancelled = state { Task { await self?.removeConnection(key) } }
        }
        connection.start(queue: networkQueue)
        readNextChunk(on: connection, assembler: HTTPRequestAssembler(), sentContinue: false)
    }

    private nonisolated func readNextChunk(on connection: NWConnection, assembler: HTTPRequestAssembler, sentContinue: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var updated = assembler
            var didContinue = sentContinue
            if let data, !data.isEmpty {
                do {
                    if let request = try updated.append(data) {
                        Task { await self.handleHTTPRequest(request, on: connection) }
                        return
                    }
                    if updated.expects100Continue && !didContinue {
                        didContinue = true
                        connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                    }
                } catch {
                    self.sendResponse(on: connection, status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data(error.localizedDescription.utf8))
                    return
                }
            }
            if isComplete { connection.cancel(); return }
            self.readNextChunk(on: connection, assembler: updated, sentContinue: didContinue)
        }
    }

    private func handleHTTPRequest(_ request: HTTPRequest, on connection: NWConnection) {
        if request.method == "OPTIONS" {
            sendResponse(on: connection, status: "204 No Content", contentType: "text/plain", body: Data()); return
        }
        guard request.queryItems["t"] == token else {
            sendResponse(on: connection, status: "403 Forbidden", contentType: "text/plain; charset=utf-8", body: Data("Invalid session token".utf8)); return
        }
        switch (request.method, request.path) {
        case ("GET", "/"):
            markClientConnected()
            sendResponse(on: connection, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(LanWebMicPage.renderHTML(token: token).utf8))
        case ("GET", "/api/state"), ("GET", "/status"):
            markClientConnected()
            let json = "{\"phase\":\"\(currentPhase.rawValue)\",\"sequence\":\(phaseSequence),\"durationSeconds\":\(phaseDurationSeconds)}"
            sendResponse(on: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: Data(json.utf8))
        case ("POST", "/api/audio"):
            markClientConnected()
            let phase = request.queryItems["phase"].flatMap(LanMicPhase.init(rawValue:)) ?? currentPhase
            let sr = Double(request.queryItems["sr"] ?? "") ?? 48_000.0
            let samples = Self.decodeLittleEndianFloat32PCM(request.body)
            let buffer = CapturedAudioBuffer(samples: samples, sampleRate: sr > 0 ? sr : 48_000.0, sourceKind: .lanPhoneWeb, compensationApplied: false)
            deliverAudioBuffer(buffer, for: phase)
            let byteLen = samples.count * MemoryLayout<UInt32>.size
            let digest = SHA256.hash(data: request.body.prefix(byteLen))
            let sha256Hex = digest.map { String(format: "%02x", $0) }.joined()
            let ack = "{\"ok\":true,\"samples\":\(samples.count),\"phase\":\"\(phase.rawValue)\",\"sha256\":\"\(sha256Hex)\"}"
            sendResponse(on: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: Data(ack.utf8))
        default:
            sendResponse(on: connection, status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8))
        }
    }

    private func markClientConnected() {
        isClientConnected = true
        lastClientPing = Date()
        let waiters = connectionWaiters; connectionWaiters.removeAll()
        waiters.values.forEach { $0.resume() }
    }

    private func deliverAudioBuffer(_ buffer: CapturedAudioBuffer, for phase: LanMicPhase) {
        if var waiters = audioWaiters[phase], !waiters.isEmpty {
            let (_, cont) = waiters.removeFirst()
            audioWaiters[phase] = waiters.isEmpty ? nil : waiters
            cont.resume(returning: buffer)
        } else {
            bufferedAudio[phase] = buffer
        }
    }

    private nonisolated func sendResponse(on connection: NWConnection, status: String, contentType: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }

    public static func decodeLittleEndianFloat32PCM(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<UInt32>.size
        guard count > 0 else { return [] }
        var samples = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            for i in 0..<count {
                let o = i * 4
                let bits = UInt32(raw[o]) | (UInt32(raw[o + 1]) << 8) | (UInt32(raw[o + 2]) << 16) | (UInt32(raw[o + 3]) << 24)
                samples[i] = Float(bitPattern: bits)
            }
        }
        return samples
    }

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func defaultDuration(for phase: LanMicPhase) -> Double {
        switch phase {
        case .noiseCheck, .levelCheck: return A3Constants.levelCheckDurationSeconds
        case .recordingCenter, .recordingLeft, .recordingRight, .verifyingB: return 4.5
        case .idle, .done: return 1.0
        }
    }
}

/// Adapts any `LanMicSessionProviding` to `AudioCaptureProvider` for uniform orchestration.
public final class LanWebMicCaptureProvider: AudioCaptureProvider, @unchecked Sendable {
    public let sourceKind: MicSourceKind = .lanPhoneWeb
    public let displayName: String

    private let session: any LanMicSessionProviding
    private let connectionTimeoutSeconds: Double
    private let uploadTimeoutPaddingSeconds: Double
    private let latestLevelLock = OSAllocatedUnfairLock(initialState: -120.0)

    public init(
        session: any LanMicSessionProviding,
        displayName: String = MicSourceKind.lanPhoneWeb.displayName,
        connectionTimeoutSeconds: Double = 60.0,
        uploadTimeoutPaddingSeconds: Double = 15.0
    ) {
        self.session = session
        self.displayName = displayName
        self.connectionTimeoutSeconds = connectionTimeoutSeconds
        self.uploadTimeoutPaddingSeconds = uploadTimeoutPaddingSeconds
    }

    public func prepare() async throws {
        try await session.waitForClientConnection(timeoutSeconds: connectionTimeoutSeconds)
    }

    public func record(durationSeconds: Double, phase: LanMicPhase) async throws -> CapturedAudioBuffer {
        await session.setPhase(phase)
        let buffer = try await session.receiveAudioBuffer(for: phase, timeoutSeconds: max(5.0, durationSeconds + uploadTimeoutPaddingSeconds))
        let sum = buffer.samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        let rms = buffer.samples.isEmpty ? 0.0 : sqrt(sum / Double(buffer.samples.count))
        latestLevelLock.withLock { $0 = rms > 1e-9 ? 20.0 * log10(rms) : -120.0 }
        return buffer
    }

    public func currentInputLevelDBFS() async -> Double { latestLevelLock.withLock { $0 } }
    public func stop() async { await session.setPhase(.done) }
}

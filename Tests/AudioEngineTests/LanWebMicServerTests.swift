import AcousticDSP
@testable import AudioEngine
import CoreAudio
import Foundation
import Network
import Security
import Testing

@Suite("LanWebMicServerTests")
struct LanWebMicServerTests {
    @Test("LocalMicDeviceEnumerator distinguishes Continuity, USB, and Built-in Mac mics")
    func localMicDeviceClassification() {
        #expect(
            LocalMicDeviceEnumerator.classifyMicSource(
                transportType: UInt32(kAudioDeviceTransportTypeContinuityCaptureWireless),
                name: "Jim 的 iPhone 麦克风"
            ) == .continuityCamera
        )
        #expect(
            LocalMicDeviceEnumerator.classifyMicSource(
                transportType: UInt32(kAudioDeviceTransportTypeContinuityCaptureWired),
                name: "Continuity Mic"
            ) == .continuityCamera
        )
        #expect(
            LocalMicDeviceEnumerator.classifyMicSource(
                transportType: 0,
                name: "iPhone 16 Pro Microphone"
            ) == .continuityCamera
        )

        let usbKind = LocalMicDeviceEnumerator.classifyMicSource(
            transportType: UInt32(kAudioDeviceTransportTypeUSB),
            name: "miniDSP UMIK-1"
        )
        #expect(usbKind == .usbMeasurement)
        #expect(!usbKind.requiresBuiltInCompensation)

        let builtInKind = LocalMicDeviceEnumerator.classifyMicSource(
            transportType: UInt32(kAudioDeviceTransportTypeBuiltIn),
            name: "MacBook Air 麦克风"
        )
        #expect(builtInKind == .builtInMac)
        #expect(builtInKind.requiresBuiltInCompensation)

        let localCapture = LocalMicCapture(
            deviceID: kAudioObjectUnknown,
            deviceUID: "builtin-test",
            displayName: "MacBook Air 麦克风",
            sourceKind: .builtInMac
        )
        #expect(localCapture.requiresLowFrequencyCompensation)
    }

    @Test("SelfSignedTLSIdentity prioritizes /usr/bin/openssl and caches identity")
    func selfSignedTLSIdentityUsesSystemOpenSSLAndCaches() throws {
        let resolved = SelfSignedTLSIdentity.resolveOpenSSLPath()
        #expect(resolved == "/usr/bin/openssl")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("a3-tls-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let first = try SelfSignedTLSIdentity.loadOrGenerate(
            hostIP: "127.0.0.1",
            storageDirectory: tempDir
        )
        #expect(first.opensslExecutablePath == "/usr/bin/openssl")
        #expect(!first.certificateDER.isEmpty)

        let second = try SelfSignedTLSIdentity.loadOrGenerate(
            hostIP: "127.0.0.1",
            storageDirectory: tempDir
        )
        #expect(first.certificateDER == second.certificateDER)
    }

    @Test("SelfSignedTLSIdentity handles concurrent PKCS#12 imports without Keychain -26276")
    func selfSignedTLSIdentityConcurrentImportsSucceed() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("a3-tls-concurrent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        try await withThrowingTaskGroup(of: Data.self) { group in
            for idx in 0..<4 {
                let subDir = baseDir.appendingPathComponent("worker-\(idx)", isDirectory: true)
                group.addTask {
                    let identity = try SelfSignedTLSIdentity.loadOrGenerate(
                        hostIP: "127.0.0.1",
                        storageDirectory: subDir
                    )
                    return identity.certificateDER
                }
            }
            var count = 0
            for try await der in group {
                #expect(!der.isEmpty)
                count += 1
            }
            #expect(count == 4)
        }
    }

    @Test("LanWebMicPage renders mobile-friendly companion HTML with raw PCM constraints")
    func lanWebMicPageContainsMobileCaptureEssentials() {
        let html = LanWebMicPage.renderHTML(token: "abc123token")
        #expect(html.contains("abc123token"))
        #expect(html.contains("echoCancellation: false"))
        #expect(html.contains("noiseSuppression: false"))
        #expect(html.contains("autoGainControl: false"))
        #expect(html.contains("/api/state"))
        #expect(html.contains("/api/audio"))
        #expect(html.contains("点一下开启手机麦克风"))
        #expect(html.contains("<title>手机测音助手</title>"))
        #expect(!html.contains("A3 手机测音助手"))
    }

    @Test("HTTPRequestAssembler reassembles fragmented >= 1 MB Content-Length upload")
    func httpRequestAssemblerReassemblesFragmentedOverOneMegabytePayload() throws {
        let sampleCount = 300_000 // 1,200,000 bytes (> 1 MB)
        let body = makeFloat32Payload(sampleCount: sampleCount)
        #expect(body.count > 1_048_576)

        let header = "POST /api/audio?t=tok99&phase=recordingCenter&sr=48000 HTTP/1.1\r\n"
            + "Host: 127.0.0.1:8443\r\n"
            + "Content-Type: application/octet-stream\r\n"
            + "Expect: 100-continue\r\n"
            + "Content-Length: \(body.count)\r\n\r\n"
        var wire = Data(header.utf8)
        wire.append(body)

        var assembler = HTTPRequestAssembler()
        var parsed: HTTPRequest?

        var offset = 0
        var chunkIndex = 0
        while offset < wire.count {
            let chunkSize = offset < header.utf8.count ? 19 : 4097
            let end = min(wire.count, offset + chunkSize)
            let slice = wire.subdata(in: offset..<end)
            parsed = try assembler.append(slice)
            offset = end
            chunkIndex += 1
            if offset < wire.count {
                #expect(parsed == nil)
            }
        }

        #expect(chunkIndex > 250)
        #expect(assembler.expects100Continue)
        let req = try #require(parsed)
        #expect(req.method == "POST")
        #expect(req.path == "/api/audio")
        #expect(req.queryItems["t"] == "tok99")
        #expect(req.queryItems["phase"] == "recordingCenter")
        #expect(req.queryItems["sr"] == "48000")
        #expect(req.body.count == body.count)
        #expect(req.body == body)
    }

    @Test("LanWebMicServer handles end-to-end TLS auth, state sync, and >= 1 MB fragmented upload")
    func lanWebMicServerEndToEndTLSFragmentedOneMegabyteUpload() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("a3-server-tls-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = LanWebMicServer(
            hostIP: "127.0.0.1",
            preferredPort: 0,
            useTLS: true,
            tlsStorageDirectory: tempDir
        )
        let session = try await server.startSession()
        defer { Task { await server.stopSession() } }

        #expect(session.url.scheme == "https")
        let port = try #require(session.url.port)

        // 1. Invalid token must be rejected with 403.
        let forbiddenResp = try await sendTLSHTTPRequest(
            port: UInt16(port),
            rawHeader: "GET /api/state?t=wrong-token HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            body: Data(),
            chunkSize: 1024
        )
        #expect(forbiddenResp.hasPrefix("HTTP/1.1 403 Forbidden"))

        // 2. GET /api/state unlocks waitForClientConnection and reflects phase.
        await server.setPhase(.recordingCenter)
        async let connected: Void = server.waitForClientConnection(timeoutSeconds: 5.0)
        let stateResp = try await sendTLSHTTPRequest(
            port: UInt16(port),
            rawHeader: "GET /api/state?t=\(session.token) HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            body: Data(),
            chunkSize: 1024
        )
        try await connected
        #expect(stateResp.contains("HTTP/1.1 200 OK"))
        #expect(stateResp.contains("\"phase\":\"recordingCenter\""))

        // 3. Fragmented >= 1 MB Float32 PCM upload over TLS (288,000 samples = 1,152,000 bytes).
        let sampleCount = 288_000
        let payload = makeFloat32Payload(sampleCount: sampleCount)
        #expect(payload.count == 1_152_000)

        async let receivedBufferTask = server.receiveAudioBuffer(for: .recordingCenter, timeoutSeconds: 10.0)
        let uploadHeader = "POST /api/audio?t=\(session.token)&phase=recordingCenter&sr=48000 HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
            + "Content-Type: application/octet-stream\r\n"
            + "Content-Length: \(payload.count)\r\n"
            + "Connection: close\r\n\r\n"
        let uploadResp = try await sendTLSHTTPRequest(
            port: UInt16(port),
            rawHeader: uploadHeader,
            body: payload,
            chunkSize: 16_384
        )
        #expect(uploadResp.contains("HTTP/1.1 200 OK"))
        #expect(uploadResp.contains("\"samples\":\(sampleCount)"))

        let received = try await receivedBufferTask
        #expect(received.sourceKind == .lanPhoneWeb)
        #expect(abs(received.sampleRate - 48_000.0) < 0.01)
        #expect(received.samples.count == sampleCount)
        #expect(abs(received.samples[0] - 0.0) < 1e-6)
        #expect(abs(received.samples[12_345] - expectedSampleValue(at: 12_345)) < 1e-6)
        #expect(abs(received.samples[sampleCount - 1] - expectedSampleValue(at: sampleCount - 1)) < 1e-6)
    }

    // MARK: - Helpers

    private func expectedSampleValue(at index: Int) -> Float {
        sin(Float(index) * 0.013) * 0.5
    }

    private func makeFloat32Payload(sampleCount: Int) -> Data {
        var data = Data(count: sampleCount * 4)
        data.withUnsafeMutableBytes { raw in
            for i in 0..<sampleCount {
                let bits = expectedSampleValue(at: i).bitPattern.littleEndian
                let offset = i * 4
                raw[offset] = UInt8(bits & 0xFF)
                raw[offset + 1] = UInt8((bits >> 8) & 0xFF)
                raw[offset + 2] = UInt8((bits >> 16) & 0xFF)
                raw[offset + 3] = UInt8((bits >> 24) & 0xFF)
            }
        }
        return data
    }

    private func sendTLSHTTPRequest(
        port: UInt16,
        rawHeader: String,
        body: Data,
        chunkSize: Int
    ) async throws -> String {
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, _, complete in
                complete(true)
            },
            DispatchQueue(label: "com.a3acoustic.calibrator.test-tls-verify")
        )
        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        let endpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: port)!
        )
        let connection = NWConnection(to: endpoint, using: params)
        let queue = DispatchQueue(label: "com.a3acoustic.calibrator.test-tls-client")

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.stateUpdateHandler = nil
                    cont.resume()
                case .failed(let error):
                    connection.stateUpdateHandler = nil
                    cont.resume(throwing: error)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
        defer { connection.cancel() }

        var payload = Data(rawHeader.utf8)
        payload.append(body)

        var offset = 0
        while offset < payload.count {
            let end = min(payload.count, offset + chunkSize)
            let chunk = payload.subdata(in: offset..<end)
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                connection.send(content: chunk, completion: .contentProcessed { error in
                    if let error {
                        cont.resume(throwing: error)
                    } else {
                        cont.resume()
                    }
                })
            }
            offset = end
        }

        var responseData = Data()
        while true {
            let (chunk, isComplete) = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data?, Bool), Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                    if let error {
                        cont.resume(throwing: error)
                    } else {
                        cont.resume(returning: (data, complete))
                    }
                }
            }
            if let chunk, !chunk.isEmpty {
                responseData.append(chunk)
            }
            if isComplete || responseData.range(of: Data("\r\n\r\n".utf8)) != nil {
                break
            }
        }
        return String(data: responseData, encoding: .utf8) ?? ""
    }
}

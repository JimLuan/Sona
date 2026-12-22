import AcousticDSP
import Darwin
import Foundation
import Network
import Security

/// Errors encountered while generating or loading the local LAN HTTPS identity.
public enum SelfSignedTLSError: Error, LocalizedError, Sendable, Equatable {
    case opensslNotFound
    case opensslFailed(exitCode: Int32, stderr: String)
    case pkcs12ImportFailed(OSStatus)
    case identityMissingInPKCS12

    public var errorDescription: String? {
        switch self {
        case .opensslNotFound:
            return "未找到系统 OpenSSL 工具，无法生成局域网 HTTPS 证书"
        case .opensslFailed(let code, let stderr):
            return "生成局域网证书失败（退出码 \(code)）：\(stderr)"
        case .pkcs12ImportFailed(let status):
            return "导入局域网 TLS 证书失败（OSStatus: \(status)）"
        case .identityMissingInPKCS12:
            return "PKCS#12 证书包中缺少有效 TLS 身份"
        }
    }
}

/// Resolves the primary non-loopback IPv4 LAN address of this Mac.
public enum LANIPAddressResolver {
    public static func primaryLANIPv4() -> String {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let first = ifaddrPointer else {
            return "127.0.0.1"
        }
        defer { freeifaddrs(ifaddrPointer) }

        var preferredEn0: String?
        var preferredEn1: String?
        var fallbackOther: String?

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(decoding: hostname.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard !ip.hasPrefix("169.254.") else { continue }

            let name = String(cString: current.pointee.ifa_name)
            if name == "en0" {
                preferredEn0 = ip
            } else if name == "en1" {
                preferredEn1 = ip
            } else if fallbackOther == nil {
                fallbackOther = ip
            }
        }

        return preferredEn0 ?? preferredEn1 ?? fallbackOther ?? "127.0.0.1"
    }
}

/// Generates and caches a local self-signed TLS identity (PKCS#12 + SecIdentity)
/// for LAN HTTPS web-mic sessions, prioritizing macOS built-in `/usr/bin/openssl` (LibreSSL).
public struct SelfSignedTLSIdentity: @unchecked Sendable {
    public let identity: SecIdentity
    public let certificateDER: Data
    public let hostIP: String
    public let opensslExecutablePath: String

    private static let defaultPassphrase = "a3-lan-mic-local-tls"

    /// Resolves the OpenSSL binary path, strictly preferring macOS built-in `/usr/bin/openssl`.
    public static func resolveOpenSSLPath(
        fileManager: FileManager = .default
    ) -> String? {
        let candidates = [
            "/usr/bin/openssl",
            "/opt/homebrew/bin/openssl",
            "/usr/local/bin/openssl",
        ]
        return candidates.first { fileManager.isExecutableFile(atPath: $0) }
    }

    /// Loads or generates a self-signed TLS identity with SAN covering `hostIP` and `127.0.0.1`.
    public static func loadOrGenerate(
        hostIP: String = LANIPAddressResolver.primaryLANIPv4(),
        storageDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> SelfSignedTLSIdentity {
        guard let opensslPath = resolveOpenSSLPath(fileManager: fileManager) else {
            throw SelfSignedTLSError.opensslNotFound
        }

        let directory = storageDirectory ?? defaultStorageDirectory(fileManager: fileManager)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let sanitizedIP = hostIP.replacingOccurrences(of: ":", with: "_")
        let p12URL = directory.appendingPathComponent("lan-mic-\(sanitizedIP).p12")
        let certDERURL = directory.appendingPathComponent("lan-mic-\(sanitizedIP).der")

        if fileManager.fileExists(atPath: p12URL.path),
           fileManager.fileExists(atPath: certDERURL.path),
           let cachedP12 = try? Data(contentsOf: p12URL),
           let cachedDER = try? Data(contentsOf: certDERURL),
           let identity = try? importIdentity(fromPKCS12: cachedP12, passphrase: defaultPassphrase)
        {
            return SelfSignedTLSIdentity(
                identity: identity,
                certificateDER: cachedDER,
                hostIP: hostIP,
                opensslExecutablePath: opensslPath
            )
        }

        let workDir = directory.appendingPathComponent("tmp-\(UUID().uuidString)")
        try fileManager.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: workDir) }

        let configURL = workDir.appendingPathComponent("openssl.cnf")
        let keyURL = workDir.appendingPathComponent("server.key")
        let certPEMURL = workDir.appendingPathComponent("server.crt")

        let sanLine = hostIP == "127.0.0.1"
            ? "DNS:localhost,IP:127.0.0.1"
            : "IP:\(hostIP),DNS:localhost,IP:127.0.0.1"

        let configContent = """
        [req]
        default_bits = 2048
        prompt = no
        default_md = sha256
        distinguished_name = dn
        x509_extensions = v3_req

        [dn]
        CN = A3 Acoustic Calibrator Local Mic

        [v3_req]
        basicConstraints = CA:FALSE
        keyUsage = digitalSignature, keyEncipherment
        extendedKeyUsage = serverAuth
        subjectAltName = \(sanLine)
        """
        try configContent.write(to: configURL, atomically: true, encoding: .utf8)

        try runProcess(
            executablePath: opensslPath,
            arguments: [
                "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", keyURL.path,
                "-out", certPEMURL.path,
                "-days", "365",
                "-config", configURL.path,
                "-extensions", "v3_req",
            ]
        )

        try runProcess(
            executablePath: opensslPath,
            arguments: [
                "x509", "-in", certPEMURL.path,
                "-outform", "DER",
                "-out", certDERURL.path,
            ]
        )

        // LibreSSL (/usr/bin/openssl) exports legacy-compatible PKCS#12 directly.
        // If falling back to OpenSSL 3.x, pass -legacy so macOS SecPKCS12Import accepts it.
        var pkcs12Args = [
            "pkcs12", "-export",
            "-out", p12URL.path,
            "-inkey", keyURL.path,
            "-in", certPEMURL.path,
            "-passout", "pass:\(defaultPassphrase)",
        ]
        if isOpenSSL3(executablePath: opensslPath) {
            pkcs12Args.insert("-legacy", at: 2)
        }
        try runProcess(executablePath: opensslPath, arguments: pkcs12Args)

        let p12Data = try Data(contentsOf: p12URL)
        let derData = try Data(contentsOf: certDERURL)
        let identity = try importIdentity(fromPKCS12: p12Data, passphrase: defaultPassphrase)

        return SelfSignedTLSIdentity(
            identity: identity,
            certificateDER: derData,
            hostIP: hostIP,
            opensslExecutablePath: opensslPath
        )
    }

    /// Builds `NWProtocolTLS.Options` configured with this local server identity.
    public func makeServerTLSOptions() -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        if let secIdentity = sec_identity_create(identity) {
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, secIdentity)
        }
        sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
        return options
    }

    private static func defaultStorageDirectory(fileManager: FileManager) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport
            .appendingPathComponent(A3Constants.appSupportFolderName, isDirectory: true)
            .appendingPathComponent("tls", isDirectory: true)
    }

    /// Serializes Security.framework `SecPKCS12Import` calls within the process.
    /// On macOS, concurrent `SecPKCS12Import` invocations race on legacy CSSM/Keychain
    /// state and fail with `errSecInternalComponent` (`-26276`).
    private static let pkcs12ImportLock = NSLock()

    private static func importIdentity(fromPKCS12 data: Data, passphrase: String) throws -> SecIdentity {
        pkcs12ImportLock.lock()
        defer { pkcs12ImportLock.unlock() }

        let options: [String: Any] = [
            kSecImportExportPassphrase as String: passphrase,
        ]
        let maxAttempts = 5
        var lastStatus: OSStatus = errSecSuccess
        var importedItems: CFArray?

        for attempt in 1...maxAttempts {
            var rawItems: CFArray?
            let status = SecPKCS12Import(data as CFData, options as CFDictionary, &rawItems)
            if status == errSecSuccess {
                importedItems = rawItems
                lastStatus = errSecSuccess
                break
            }
            lastStatus = status
            if status == errSecInternalComponent && attempt < maxAttempts {
                Thread.sleep(forTimeInterval: 0.05 * Double(attempt))
                continue
            }
            throw SelfSignedTLSError.pkcs12ImportFailed(status)
        }

        guard lastStatus == errSecSuccess else {
            throw SelfSignedTLSError.pkcs12ImportFailed(lastStatus)
        }
        guard let items = importedItems as? [[String: Any]],
              let first = items.first,
              let identityAny = first[kSecImportItemIdentity as String]
        else {
            throw SelfSignedTLSError.identityMissingInPKCS12
        }
        // SecIdentity is a CoreFoundation type stored directly in the import dictionary.
        return identityAny as! SecIdentity
    }

    private static func isOpenSSL3(executablePath: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = ["version"]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            let output = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return output.contains("OpenSSL 3.")
        } catch {
            return false
        }
    }

    private static func runProcess(executablePath: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let errPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw SelfSignedTLSError.opensslFailed(
                exitCode: process.terminationStatus,
                stderr: stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }
}

//
//  HookServer.swift
//  Subghost
//
//  設計書 追補: フック方式
//
//  Claude Codeのフックから接続を受けるUnixドメインソケットサーバ。
//  TCPポートを開かないためネットワークに露出せず、ファイル権限(0700)で保護できる。
//
//  プロトコルは最小限のHTTP/1.1。curlがそのまま話せるため、
//  ブリッジ側に専用バイナリを用意しなくてよい。
//    リクエスト: POST /hook?source=claude  ボディ=フックのJSON
//    レスポンス: 200 + JSON（空オブジェクトなら「介入しない」の意味）
//

import Foundation

// MARK: - リクエスト

nonisolated struct HookRequest: Sendable {
    /// リクエストの宛先パス（"/hook" か "/usage"）
    let path: String
    let source: String          // "claude" 等
    let tty: String?            // ブリッジが付けるヘッダ由来。取れないこともある。
    let pid: Int32?             // CLI本体のpid。ttyより確実にセッションを特定できる。
    let body: Data
    let fallbackEvent: String?
    let termProgram: String?
    let bundleID: String?
    let entrypoint: String?
    let fallbackCwd: String?
    let fallbackSessionID: String?

    init(
        path: String,
        source: String,
        tty: String?,
        pid: Int32?,
        body: Data,
        fallbackEvent: String? = nil,
        termProgram: String? = nil,
        bundleID: String? = nil,
        entrypoint: String? = nil,
        fallbackCwd: String? = nil,
        fallbackSessionID: String? = nil
    ) {
        self.path = path
        self.source = source
        self.tty = tty
        self.pid = pid
        self.body = body
        self.fallbackEvent = fallbackEvent
        self.termProgram = termProgram
        self.bundleID = bundleID
        self.entrypoint = entrypoint
        self.fallbackCwd = fallbackCwd
        self.fallbackSessionID = fallbackSessionID
    }

    /// ttyの表記ゆれを吸収する（"ttys003" → "/dev/ttys003"）
    static func normalizeTTY(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "??", trimmed != "unknown" else { return nil }
        let device = trimmed.hasPrefix("/dev/") ? String(trimmed.dropFirst(5)) : trimmed
        guard !device.isEmpty, device.count <= 32,
              device.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains)
        else { return nil }
        return "/dev/" + device
    }

    /// ブリッジヘッダの制御文字・過度な長さを防ぐ
    static func sanitizeHeader(_ raw: String?, maxLength: Int = 128) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "unknown", trimmed.count <= maxLength else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        return trimmed
    }
}

// MARK: - サーバ

/// フック接続を待ち受ける。監視専用のため、受信後は直ちに空応答を返す。
final class HookServer: @unchecked Sendable {

    /// 接続1本を表す。
    final class Connection: @unchecked Sendable {
        private let fd: Int32
        private let lock = NSLock()
        private var responded = false

        init(fd: Int32) { self.fd = fd }

        /// JSONを返して接続を閉じる。二重呼び出しは無視する。
        func respond(json: String) {
            lock.lock()
            defer { lock.unlock() }
            guard !responded else { return }
            responded = true
            defer { close(fd) }

            let body = Array(json.utf8)
            let header = """
            HTTP/1.1 200 OK\r
            Content-Type: application/json\r
            Content-Length: \(body.count)\r
            Connection: close\r
            \r

            """
            guard Self.writeAll(Array(header.utf8), to: fd) else { return }
            _ = Self.writeAll(body, to: fd)
        }

        private static func writeAll(_ bytes: [UInt8], to fd: Int32) -> Bool {
            bytes.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return true }
                var offset = 0
                while offset < buffer.count {
                    let written = write(fd, base.advanced(by: offset), buffer.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written < 0, errno == EINTR {
                        continue
                    } else {
                        return false
                    }
                }
                return true
            }
        }

        /// 介入しない（CLI本来の挙動に任せる）
        func respondPassthrough() { respond(json: "{}") }
    }

    /// 受信ハンドラ。応答は Connection 経由で任意のタイミングに返す。
    var onRequest: ((HookRequest, Connection) -> Void)?

    private static let maxConnections = 32

    private var listenFD: Int32 = -1
    private var thread: Thread?
    private let socketPath: String
    private let connectionLock = NSLock()
    private var connectionCount = 0

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    // MARK: - 起動/停止

    func start() throws {
        stop()

        // ソケットは親ディレクトリごと本人のみアクセス可にする
        let directory = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(directory, 0o700)
        // 前回のソケットファイルが残っていると bind に失敗する
        try? FileManager.default.removeItem(atPath: socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HookServerError.socketFailed(errno) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            throw HookServerError.pathTooLong
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
        }

        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        guard bindResult == 0 else {
            close(fd)
            throw HookServerError.bindFailed(errno)
        }
        // ソケット自体も本人のみ
        chmod(socketPath, 0o600)

        guard listen(fd, 16) == 0 else {
            close(fd)
            throw HookServerError.listenFailed(errno)
        }

        listenFD = fd
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.name = "com.subghost.hookserver"
        thread.start()
        self.thread = thread
    }

    func stop() {
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        try? FileManager.default.removeItem(atPath: socketPath)
        thread = nil
    }

    // MARK: - 受信ループ

    private func acceptLoop() {
        while listenFD >= 0 {
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else {
                // stop() でリスナを閉じた場合もここに来る。
                // 一時的なエラーでサーバを恒久停止させない。
                if listenFD < 0 { return }
                let err = errno
                if err == EBADF || err == EINVAL || err == ENOTSOCK { return }
                if err != EINTR && err != ECONNABORTED { usleep(100_000) }
                continue
            }
            // 同一ユーザからの接続のみ許可する（getpeereid）
            var euid: uid_t = 0
            var egid: gid_t = 0
            guard getpeereid(clientFD, &euid, &egid) == 0, euid == getuid() else {
                close(clientFD)
                continue
            }
            // 同時接続数の上限を超えてスレッドを増やさない
            connectionLock.lock()
            let currentCount = connectionCount
            if currentCount < Self.maxConnections { connectionCount += 1 }
            connectionLock.unlock()
            guard currentCount < Self.maxConnections else {
                close(clientFD)
                continue
            }
            // 相手が途中で切断してもSIGPIPEでアプリ全体を終了させない。
            var enabled: Int32 = 1
            setsockopt(
                clientFD, SOL_SOCKET, SO_NOSIGPIPE,
                &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))
            )
            // 不完全なローカル接続が読み取りスレッドを永久に保持しないようにする。
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(
                clientFD, SOL_SOCKET, SO_RCVTIMEO,
                &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))
            )
            // 接続ごとに独立して読み、遅いクライアントが他のイベントを妨げないようにする
            Thread.detachNewThread { [weak self] in
                self?.handle(clientFD: clientFD)
            }
        }
    }

    private func handle(clientFD: Int32) {
        defer {
            connectionLock.lock()
            connectionCount = max(connectionCount - 1, 0)
            connectionLock.unlock()
        }
        let connection = Connection(fd: clientFD)
        guard let raw = Self.readRequest(fd: clientFD) else {
            connection.respondPassthrough()
            return
        }
        guard let parsed = HTTPRequestParser.parse(raw) else {
            connection.respondPassthrough()
            return
        }
        let request = HookRequest(
            path: parsed.path,
            source: parsed.query["source"] ?? "unknown",
            tty: HookRequest.normalizeTTY(parsed.headers["x-subghost-tty"]),
            pid: parsed.headers["x-subghost-pid"].flatMap { Int32($0) }.flatMap { $0 > 0 ? $0 : nil },
            body: parsed.body,
            fallbackEvent: HookRequest.sanitizeHeader(parsed.headers["x-subghost-event"]),
            termProgram: HookRequest.sanitizeHeader(parsed.headers["x-subghost-term-program"]),
            bundleID: HookRequest.sanitizeHeader(parsed.headers["x-subghost-bundle-id"]),
            entrypoint: HookRequest.sanitizeHeader(parsed.headers["x-subghost-entrypoint"]),
            fallbackCwd: HookRequest.sanitizeHeader(parsed.headers["x-subghost-cwd"], maxLength: 512),
            fallbackSessionID: HookRequest.sanitizeHeader(parsed.headers["x-subghost-session-id"])
        )
        guard let onRequest else {
            connection.respondPassthrough()
            return
        }
        onRequest(request, connection)
    }

    /// ヘッダを読み、Content-Length分の本文まで読み切る
    private static func readRequest(fd: Int32) -> Data? {
        let maximumHeaderSize = 65_536
        let maximumBodySize = 1_048_576
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        // ヘッダ終端まで
        while buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = read(fd, &chunk, chunk.count)
            guard n > 0 else { return buffer.isEmpty ? nil : buffer }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.count > maximumHeaderSize { return nil }
        }
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return buffer }

        let headerText = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
        var contentLength = 0
        for line in headerText.split(separator: "\r\n") {
            let fields = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.first?.lowercased() == "content-length" else { continue }
            guard fields.count == 2,
                  let parsed = Int(fields[1].trimmingCharacters(in: .whitespaces))
            else { return nil }
            contentLength = parsed
            break
        }
        guard contentLength >= 0, contentLength <= maximumBodySize else { return nil }

        var bodyCount = buffer.count - headerEnd.upperBound
        while bodyCount < contentLength {
            let n = read(fd, &chunk, chunk.count)
            guard n > 0 else { break }
            buffer.append(contentsOf: chunk[0..<n])
            bodyCount += n
            if bodyCount > maximumBodySize { return nil }
        }
        guard bodyCount >= contentLength else { return nil }
        return Data(buffer.prefix(headerEnd.upperBound + contentLength))
    }
}

// MARK: - エラー

nonisolated enum HookServerError: Error, LocalizedError {
    case socketFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case pathTooLong

    var errorDescription: String? {
        switch self {
        case .socketFailed(let code): return "ソケットを作成できませんでした (errno \(code))"
        case .bindFailed(let code): return "ソケットをbindできませんでした (errno \(code))"
        case .listenFailed(let code): return "ソケットをlistenできませんでした (errno \(code))"
        case .pathTooLong: return "ソケットのパスが長すぎます"
        }
    }
}

// MARK: - 最小HTTPパーサ

nonisolated enum HTTPRequestParser {

    struct Parsed: Equatable {
        var path: String
        var query: [String: String]
        var headers: [String: String]   // キーは小文字
        var body: Data
    }

    static func parse(_ raw: Data) -> Parsed? {
        guard let headerEnd = raw.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headerText = String(decoding: raw[..<headerEnd.lowerBound], as: UTF8.self)
        var lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard !lines.isEmpty else { return nil }

        // リクエスト行: "POST /hook?source=claude HTTP/1.1"
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count == 3,
              requestLine[0] == "POST",
              requestLine[2].hasPrefix("HTTP/1.")
        else { return nil }
        let target = String(requestLine[1])

        let parts = target.split(separator: "?", maxSplits: 1)
        let path = String(parts.first ?? "/")
        var query: [String: String] = [:]
        if parts.count == 2 {
            for pair in parts[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                query[String(kv[0])] = String(kv[1]).removingPercentEncoding ?? String(kv[1])
            }
        }

        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            let kv = line.split(separator: ":", maxSplits: 1)
            guard kv.count == 2 else { continue }
            headers[kv[0].lowercased()] = kv[1].trimmingCharacters(in: .whitespaces)
        }

        return Parsed(
            path: path,
            query: query,
            headers: headers,
            body: Data(raw[headerEnd.upperBound...])
        )
    }
}

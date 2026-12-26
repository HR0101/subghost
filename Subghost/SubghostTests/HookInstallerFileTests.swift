//
//  HookInstallerFileTests.swift
//  SubghostTests
//
//  フックの導入・解除とブリッジの実行を、一時フォルダ上の実ファイルで確かめる。
//  利用者の設定ファイルと ~/.subghost には触れない。
//

import Foundation
import Testing
@testable import Subghost

/// ホームに見立てた一時フォルダ。
/// ソケットのパスは104バイト未満に収める必要があるため、短い名前にする。
private func withTemporaryHome(_ body: (URL) throws -> Void) throws {
    let home = URL(fileURLWithPath: "/tmp/sg-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    try HookInstaller.$homeDirectory.withValue(home) { try body(home) }
}

struct HookInstallerFileTests {

    /// 利用者が自分で書いたフックと、フック以外の設定を含む内容
    private func userSettings(for target: HookTarget) -> [String: Any] {
        let hook: [String: Any] = ["type": "command", "command": "/usr/local/bin/user-hook"]
        switch target {
        case .antigravity: return ["mine": ["Stop": [hook]]]
        case .copilot: return ["version": 1, "hooks": ["preToolUse": [["type": "command", "bash": "user-hook"]]]]
        case .claude, .codex, .gemini:
            return ["model": "user-choice", "hooks": [target.events[0]: [["hooks": [hook]]]]]
        }
    }

    private func write(_ settings: [String: Any], for target: HookTarget) throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        try FileManager.default.createDirectory(
            at: target.settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target.settingsURL)
        return data
    }

    private func backups(of target: HookTarget) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: target.settingsURL.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(HookInstaller.backupFileName(for: target.settingsURL)) }
    }

    @Test(arguments: HookTarget.allCases)
    func 導入前の内容を控え解除すると元へ戻る(target: HookTarget) throws {
        try withTemporaryHome { _ in
            let original = userSettings(for: target)
            let originalData = try write(original, for: target)

            try HookInstaller.install(target)
            #expect(HookInstaller.isInstalled(target))
            #expect(HookInstaller.isUpToDate(target))
            let installed = try String(contentsOf: target.settingsURL, encoding: .utf8)
            #expect(installed.contains("user-hook"))
            let backup = try #require(try backups(of: target).first)
            #expect(try Data(contentsOf: backup) == originalData)

            try HookInstaller.uninstall(target)
            #expect(!HookInstaller.isInstalled(target))
            #expect(NSDictionary(dictionary: try HookInstaller.loadSettings(target)).isEqual(to: original))
        }
    }

    @Test func 専用の設定ファイルは解除すると残さない() throws {
        try withTemporaryHome { _ in
            for target in HookTarget.allCases where target.isDedicatedFile {
                try HookInstaller.install(target)
                try HookInstaller.uninstall(target)
                #expect(!FileManager.default.fileExists(atPath: target.settingsURL.path))
            }
        }
    }

    @Test func 共有するブリッジは最後のCLIを解除するまで残す() throws {
        try withTemporaryHome { _ in
            try HookInstaller.install(.claude)
            try HookInstaller.install(.gemini)
            try HookInstaller.uninstall(.claude)
            #expect(FileManager.default.isExecutableFile(atPath: HookInstaller.bridgeScriptPath))
            try HookInstaller.uninstall(.gemini)
            #expect(!FileManager.default.fileExists(atPath: HookInstaller.bridgeScriptPath))
        }
    }

    @Test func 壊れた設定ファイルは書き換えない() throws {
        try withTemporaryHome { _ in
            _ = try write([:], for: .claude)
            let broken = Data("{ \"hooks\": ".utf8)
            try broken.write(to: HookTarget.claude.settingsURL)
            #expect(throws: (any Error).self) { try HookInstaller.install(.claude) }
            #expect(try Data(contentsOf: HookTarget.claude.settingsURL) == broken)
        }
    }

    @Test func 控えは新しいものから決まった数だけ残す() throws {
        try withTemporaryHome { _ in
            _ = try write(userSettings(for: .claude), for: .claude)
            let url = HookTarget.claude.settingsURL
            let prefix = HookInstaller.backupFileName(for: url)
            for day in 1...4 {
                try Data().write(to: url.deletingLastPathComponent()
                    .appendingPathComponent("\(prefix)2020010\(day)-000000"))
            }
            try HookInstaller.install(.claude)
            let names = try backups(of: .claude).map(\.lastPathComponent)
            #expect(names.count == HookInstaller.backupsToKeep)
            #expect(!names.contains("\(prefix)20200101-000000"))
        }
    }

    @Test func シンボリックリンクと権限を保つ() throws {
        try withTemporaryHome { home in
            let manager = FileManager.default
            _ = try write(userSettings(for: .claude), for: .claude)
            let link = HookTarget.claude.settingsURL
            let real = home.appendingPathComponent("dotfiles.json")
            try manager.moveItem(at: link, to: real)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: real.path)
            try manager.createSymbolicLink(at: link, withDestinationURL: real)

            try HookInstaller.install(.claude)
            #expect(try manager.destinationOfSymbolicLink(atPath: link.path) == real.path)
            let permissions = try manager.attributesOfItem(atPath: real.path)[.posixPermissions] as? Int
            #expect(permissions == 0o600)
        }
    }
}

// MARK: - ブリッジの実行

struct BridgeExecutionTests {

    private struct Result {
        let status: Int32
        let output: String
        let seconds: TimeInterval
    }

    /// CLIと同じように、登録したコマンドを `/bin/sh -c` で実行する
    private func runHook(source: HookTarget, event: String) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", HookInstaller.hookCommand(
            scriptPath: HookInstaller.bridgeScriptPath, source: source.rawValue, event: event)]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let start = Date()
        try process.run()
        // 相手が読まずに終了してもテストごと落ちないよう、パイプに収まる短い本文だけを渡す
        try? input.fileHandleForWriting.write(contentsOf: Data(#"{"session_id":"s"}"#.utf8))
        try? input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(
            status: process.terminationStatus,
            output: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            seconds: Date().timeIntervalSince(start))
    }

    /// 接続を受け付けるだけで応答しないソケット。`listening` が false なら待ち受けもしない。
    private func makeSilentSocket(listening: Bool) throws -> Int32 {
        let path = HookInstaller.socketPath
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        try #require(bound == 0)
        if listening { try #require(listen(fd, 1) == 0) }
        return fd
    }

    /// 判断を返さない応答。Claude CodeとCodexは何も出力しないことが素通しになる。
    private func passthrough(for target: HookTarget) -> String {
        switch target {
        case .claude, .codex: return ""
        case .antigravity, .gemini, .copilot: return "{}"
        }
    }

    @Test(arguments: HookTarget.allCases)
    func アプリが未起動でも判断を返さず正常終了する(target: HookTarget) throws {
        try withTemporaryHome { _ in
            // ブリッジ自体が無い場合
            let missing = try runHook(source: target, event: "PreToolUse")
            #expect(missing.status == 0)
            #expect(missing.output == passthrough(for: target))

            // ブリッジはあるがソケットが無い場合
            try HookInstaller.installBridgeScript()
            let noSocket = try runHook(source: target, event: "PreToolUse")
            #expect(noSocket.status == 0)
            #expect(noSocket.output == passthrough(for: target))
        }
    }

    @Test func 異常終了で残ったソケットがあっても正常終了する() throws {
        try withTemporaryHome { _ in
            try HookInstaller.installBridgeScript()
            close(try makeSilentSocket(listening: false))
            let result = try runHook(source: .gemini, event: "PreToolUse")
            #expect(result.status == 0)
            #expect(result.output == "{}")
        }
    }

    @Test func アプリが応答しなくてもCLIを待たせ続けない() throws {
        try withTemporaryHome { _ in
            try HookInstaller.installBridgeScript()
            let fd = try makeSilentSocket(listening: true)
            defer { close(fd) }
            let result = try runHook(source: .gemini, event: "PreToolUse")
            #expect(result.status == 0)
            #expect(result.output == "{}")
            // 上限は1秒。混雑したCIでも誤って失敗しないよう余裕を持たせる。
            #expect(result.seconds < 10)
        }
    }

    @Test func イベントと起動元のプロセスを受信サーバへ届ける() throws {
        try withTemporaryHome { _ in
            try HookInstaller.installBridgeScript()
            let received = ReceivedRequests()
            let server = HookServer(socketPath: HookInstaller.socketPath)
            server.onRequest = { request, connection in
                received.append(request)
                connection.respondPassthrough()
            }
            try server.start()
            defer { server.stop() }

            _ = try runHook(source: .copilot, event: "preToolUse")
            let request = try #require(received.all.first)
            #expect(request.source == "copilot")
            #expect(request.fallbackEvent == "preToolUse")
            #expect(request.body == Data(#"{"session_id":"s"}"#.utf8))
            // 間にあるシェルではなく、フックを起動したプロセスを指す
            #expect(request.pid == ProcessInfo.processInfo.processIdentifier)
        }
    }
}

private final class ReceivedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [HookRequest] = []
    func append(_ request: HookRequest) { lock.withLock { requests.append(request) } }
    var all: [HookRequest] { lock.withLock { requests } }
}

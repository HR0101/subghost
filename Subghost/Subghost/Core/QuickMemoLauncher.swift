//
//  QuickMemoLauncher.swift
//  Subghost
//
//  セッションが動いているタブのメモを、別アプリのQuickMemoで開く（詳細設計書 10）。
//
//  `quick-memo` を引数なしで起動するだけで、会話本文やメモの内容は受け渡さない。
//  QuickMemoにはターミナルへの送信機能もあるが、ここからは呼び出さない。
//

import Foundation

nonisolated enum QuickMemoPreferences {
    static let enabledKey = "quickMemoEnabled"

    static var isEnabled: Bool {
        NotchPreferences.bool(forKey: enabledKey, default: false)
    }
}

nonisolated enum QuickMemoLauncher {

    enum LaunchError: LocalizedError, Equatable {
        case notInstalled
        case unsupportedVersion
        case tabNotVerified
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                return "quick-memoコマンドが見つかりません。QuickMemoをインストールしてください。"
            case .unsupportedVersion:
                return "QuickMemo \(QuickMemoLauncher.minimumVersion) 以降が必要です。"
            case .tabNotVerified:
                return "セッションが動いているタブを確認できませんでした。"
                    + "CLIが終了している場合や、tmuxの中で動いている場合は開けません。"
            case .failed(let detail):
                return detail.isEmpty ? "QuickMemoがエラーで終了しました。" : detail
            }
        }
    }

    /// 起動する `quick-memo` の環境変数と作業フォルダ
    struct Request: Equatable, Sendable {
        let environment: [String: String]
        let workingDirectory: String
    }

    /// これより前の版は、指定したタブではなく前面のタブのメモを開く。
    static let minimumVersion = "0.4.0"

    // MARK: - コマンドの場所

    /// GUIアプリのPATHには利用者のbinが含まれないため、QuickMemoの導入先を直接調べる。
    static func candidatePaths(home: String = NSHomeDirectory()) -> [String] {
        [
            home + "/.local/bin/quick-memo",
            "/opt/homebrew/bin/quick-memo",
            "/usr/local/bin/quick-memo",
        ]
    }

    static func executablePath(candidates: [String] = candidatePaths()) -> String? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: - 対象の判定（純粋ロジック）

    /// QuickMemoへ渡す `TERM_PROGRAM`。TTYだけでタブを特定できるターミナルに限る。
    ///
    /// iTerm2、WezTerm、OrcaはTTYとは別のIDでタブを識別するため、TTYを渡しても
    /// 別のタブのメモが開く。
    static func termProgram(for app: TerminalApp) -> String? {
        switch app {
        case .ghostty: return "ghostty"
        case .terminal: return "Apple_Terminal"
        default: return nil
        }
    }

    /// セッションを表示しているターミナル。
    /// フックが届く前のセッションには、プロセスから調べた名前だけが入っている。
    static func terminal(for info: SessionInfo) -> TerminalApp? {
        if let bundleID = info.hostBundleID, !bundleID.isEmpty {
            return TerminalApp.resolve(bundleID: bundleID, termProgram: nil, entrypoint: nil)
        }
        return TerminalApp.allCases.first { $0.displayName == info.terminalName }
    }

    /// 起動内容を組み立てる。タブを特定できないセッションでは nil。
    static func request(
        for info: SessionInfo,
        home: String = NSHomeDirectory(),
        directoryExists: (String) -> Bool = isDirectory
    ) -> Request? {
        guard info.pid > 0, TerminalActivator.isValidTTY(info.tty),
              let app = terminal(for: info), let termProgram = termProgram(for: app)
        else { return nil }

        // Terminal.appのメモには、quick-memoの作業フォルダの名前がそのまま付く。
        // タブの中で `!memo` を実行したときと同じ名前になるよう、フォルダを合わせる。
        // Ghosttyではタブの名前が付くため、フォルダは伝えない。
        var directory = home
        if app == .terminal, let folder = info.workingDirectory, directoryExists(folder) {
            directory = folder
        }
        // 自分の環境は引き継がない。別のタブを指す変数が混ざると、対象が変わるためである。
        return Request(
            environment: [
                "HOME": home,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "TTY": info.tty,
                "TERM_PROGRAM": termProgram,
            ],
            workingDirectory: directory
        )
    }

    static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// `quick-memo 0.5.1` の形式の出力から、対応している版かを判定する。
    static func isSupportedVersion(_ output: String) -> Bool {
        guard let version = output.split(whereSeparator: \.isWhitespace).last,
              version.first?.isNumber == true else { return false }
        return version.compare(minimumVersion, options: .numeric) != .orderedAscending
    }

    // MARK: - 起動

    /// セッションのタブのメモを開く。
    static func open(_ info: SessionInfo) async throws {
        guard let expected = terminal(for: info), let request = request(for: info) else {
            throw LaunchError.tabNotVerified
        }
        let terminals = await TerminalActivator.runningTerminals()

        try await Task.detached(priority: .userInitiated) {
            guard let executable = executablePath() else { throw LaunchError.notInstalled }

            // quick-memoは、見つからないTTYを渡されると前面のタブのメモを開く。
            // 終了後に再利用されたTTYや、tmuxの中のTTYを渡さないよう、直前に確かめる。
            guard !hasControllingTerminal(),
                  ProcessTree.pids(onTTY: info.tty).contains(info.pid),
                  ProcessTree.host(ofTTY: info.tty, in: terminals) == expected
            else { throw LaunchError.tabNotVerified }

            let version = try run(executable, arguments: ["--version"], request: request)
            guard version.status == 0, isSupportedVersion(version.output) else {
                throw LaunchError.unsupportedVersion
            }
            let result = try run(executable, arguments: [], request: request)
            guard result.status == 0 else {
                throw LaunchError.failed(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }.value
    }

    /// 自分が端末から起動されているか。
    /// quick-memoは環境変数よりも、親プロセスの端末を優先してタブを決める。
    private static func hasControllingTerminal() -> Bool {
        let descriptor = Darwin.open("/dev/tty", O_RDONLY | O_NOCTTY)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    /// シェルを介さずに実行する。
    private static func run(
        _ executable: String,
        arguments: [String],
        request: Request
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = request.environment
        process.currentDirectoryURL = URL(fileURLWithPath: request.workingDirectory, isDirectory: true)

        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

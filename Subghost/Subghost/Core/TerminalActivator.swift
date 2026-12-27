//
//  TerminalActivator.swift
//  Subghost
//
//  設計書 4.2: クリックでターミナルを最前面化
//  設計書 追補: Jump（AI CLIが動いている「タブ」まで正確に移動する）
//
//  CLIプロセスのttyを手がかりに、どのターミナルのどのタブかを特定する。
//  ターミナル.appはAppleScriptでタブを直接選択できる。
//  GhosttyはAppleScript非対応のため、アプリの前面化までを行う。
//

import AppKit
import ApplicationServices

// MARK: - 対応ターミナル

nonisolated enum TerminalApp: String, CaseIterable, Identifiable, Sendable {
    case ghostty
    case terminal
    case iterm2
    case warp
    case kitty
    case alacritty
    case wezterm
    case hyper
    case vscode
    case vscodeInsiders
    case cursor
    case windsurf
    case zed
    case cmux
    case orca
    case conductor
    case t3code
    case claudeDesktop

    var id: String { rawValue }

    var bundleID: String {
        switch self {
        case .ghostty: return "com.mitchellh.ghostty"
        case .terminal: return "com.apple.Terminal"
        case .iterm2: return "com.googlecode.iterm2"
        case .warp: return "dev.warp.Warp-Stable"
        case .kitty: return "net.kovidgoyal.kitty"
        case .alacritty: return "org.alacritty"
        case .wezterm: return "com.github.wez.wezterm"
        case .hyper: return "co.zeit.hyper"
        case .vscode: return "com.microsoft.VSCode"
        case .vscodeInsiders: return "com.microsoft.VSCodeInsiders"
        case .cursor: return "com.todesktop.230313mzl4w4u92"
        case .windsurf: return "com.exafunction.windsurf"
        case .zed: return "dev.zed.Zed"
        case .cmux: return "com.cmuxterm.app"
        case .orca: return "com.stablyai.orca"
        case .conductor: return "com.conductor.app"
        case .t3code: return "com.t3tools.t3code"
        case .claudeDesktop: return "com.anthropic.claudefordesktop"
        }
    }

    var displayName: String {
        switch self {
        case .ghostty: return "Ghostty"
        case .terminal: return "ターミナル.app"
        case .iterm2: return "iTerm2"
        case .warp: return "Warp"
        case .kitty: return "kitty"
        case .alacritty: return "Alacritty"
        case .wezterm: return "WezTerm"
        case .hyper: return "Hyper"
        case .vscode: return "VS Code"
        case .vscodeInsiders: return "VS Code Insiders"
        case .cursor: return "Cursor"
        case .windsurf: return "Windsurf"
        case .zed: return "Zed"
        case .cmux: return "cmux"
        case .orca: return "Orca"
        case .conductor: return "Conductor"
        case .t3code: return "T3 Code"
        case .claudeDesktop: return "Claude Desktop"
        }
    }

    /// タブ単位の正確な移動ができるか（AppleScript対応の有無）
    var supportsTabJump: Bool {
        self == .terminal
    }

    /// 「移動先のターミナル」として選択・起動してよいか。
    ///
    /// エディタの内蔵ターミナルは、セッションの所在を特定するためだけに扱う。
    /// セッションと無関係にエディタを起動しても、そこにCLIは居ない。
    var isLaunchable: Bool {
        switch self {
        case .ghostty, .terminal, .iterm2, .warp, .kitty, .alacritty, .wezterm, .hyper:
            return true
        case .vscode, .vscodeInsiders, .cursor, .windsurf, .zed,
             .cmux, .orca, .conductor, .t3code, .claudeDesktop:
            return false
        }
    }

    /// フックから届いた環境情報（__CFBundleIdentifier / TERM_PROGRAM / entrypoint）から
    /// セッションが動いているアプリを特定する。
    ///
    /// cmux は TERM_PROGRAM=ghostty を設定するため、bundleID を常に優先する。
    static func resolve(bundleID: String?, termProgram: String?, entrypoint: String?) -> TerminalApp? {
        if let rawBundle = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawBundle.isEmpty {
            let lower = rawBundle.lowercased()
            switch lower {
            case "dev.warp.warp-preview", "dev.warp.warp-stable": return .warp
            case "com.anthropic.claude", "com.anthropic.claudefordesktop": return .claudeDesktop
            default:
                if let match = allCases.first(where: { $0.bundleID.lowercased() == lower }) {
                    return match
                }
            }
        }

        if let rawTerm = termProgram?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTerm.isEmpty {
            let lower = rawTerm.lowercased()
            switch lower {
            case "warpterminal": return .warp
            case "apple_terminal": return .terminal
            case "iterm.app": return .iterm2
            case "ghostty": return .ghostty
            case "kitty": return .kitty
            case "alacritty": return .alacritty
            case "wezterm": return .wezterm
            case "hyper": return .hyper
            case "zed": return .zed
            default:
                if lower.contains("vscode") { return .vscode }
            }
        }

        if let rawEntry = entrypoint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawEntry.isEmpty {
            switch rawEntry.lowercased() {
            case "claude-desktop": return .claudeDesktop
            case "claude-vscode": return .vscode
            default: break
            }
        }

        return nil
    }

    /// 起動中のインスタンスがあるか
    @MainActor
    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }
}

// MARK: - アクティベータ

@MainActor
enum TerminalActivator {

    /// 設定で指定された優先ターミナル。未設定なら自動判定。
    static var preferred: TerminalApp? {
        guard let raw = UserDefaults.standard.string(forKey: "preferredTerminal"),
              let app = TerminalApp(rawValue: raw), app.isLaunchable
        else { return nil }
        return app
    }

    // MARK: - Jump

    /// 指定セッションが動いているターミナルのタブへ移動する。
    /// タブを特定できない場合はアプリの前面化にとどめる。
    static func jump(to session: SessionInfo) async {
        let envHost = TerminalApp.resolve(
            bundleID: session.hostBundleID,
            termProgram: nil,
            entrypoint: nil
        )

        guard isValidTTY(session.tty) else {
            if let envHost {
                activate(envHost)
            } else if let bundleID = session.hostBundleID, !bundleID.isEmpty {
                activate(bundleID: bundleID)
            } else {
                activate()
            }
            return
        }
        let tty = session.tty

        let app = envHost ?? hostingTerminal(tty: tty) ?? preferred ?? firstRunning() ?? .ghostty

        // タブの選択とアクティベートはAppleScript側で完了する
        if app.supportsTabJump, selectTerminalTab(tty: tty) { return }
        if envHost == nil, let bundleID = session.hostBundleID, !bundleID.isEmpty {
            activate(bundleID: bundleID)
            return
        }
        activate(app)
    }

    /// セッションを問わずターミナルを前面化する
    static func activate() {
        guard let app = preferred ?? firstRunning() else {
            // どれも起動していなければ優先ターミナル（既定はGhostty）を起動する
            launch(preferred ?? .ghostty)
            return
        }
        activate(app)
    }

    static func activate(_ app: TerminalApp) {
        activate(bundleID: app.bundleID, displayName: app.displayName)
    }

    /// Launch Services 経由でアプリを前面化する。
    /// macOS 14以降は非アクティブなパネルからの NSRunningApplication.activate() が
    /// 無視されることがあるため、openApplication を使う。
    static func activate(bundleID: String, displayName: String? = nil) {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let url = running?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        guard let url else {
            NSLog("Subghost: \(displayName ?? bundleID) が見つかりません")
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                NSLog("Subghost: \(displayName ?? bundleID) の起動に失敗しました: \(error.localizedDescription)")
            }
        }
    }

    /// 指定セッションを表示しているターミナルタブが、いま実際に前面にあるか。
    ///
    /// 完了通知をユーザーがすでに見ている画面へ重ねないために使う。
    /// 判定材料が足りない場合は、通知を見逃させないよう false を返す。
    static func isSessionFrontmost(_ session: SessionInfo) async -> Bool {
        let terminalTTY = session.tty
        let envHost = TerminalApp.resolve(
            bundleID: session.hostBundleID,
            termProgram: nil,
            entrypoint: nil
        )

        guard let app = envHost ?? (isValidTTY(terminalTTY) ? hostingTerminal(tty: terminalTTY) : nil),
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == app.bundleID
        else { return false }

        switch app {
        case .terminal:
            return isValidTTY(terminalTTY) && frontmostTTY() == terminalTTY
        case .ghostty:
            guard let title = frontmostGhosttyTitle() else { return false }
            return titleMatches(title, session: session)
        case .vscode, .vscodeInsiders, .cursor, .windsurf, .zed:
            // エディタが前面でも、内蔵ターミナルのどのタブが見えているかは分からない。
            // 別のタブやエディタ画面を見ている可能性があるため、通知を見逃させない側に倒す。
            return false
        case .iterm2, .warp, .kitty, .alacritty, .wezterm, .hyper,
             .cmux, .orca, .conductor, .t3code, .claudeDesktop:
            return true
        }
    }

    private static func launch(_ app: TerminalApp) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleID) else {
            NSLog("Subghost: \(app.displayName) が見つかりません")
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                NSLog("Subghost: \(app.displayName) の起動に失敗しました: \(error.localizedDescription)")
            }
        }
    }

    private static func firstRunning() -> TerminalApp? {
        TerminalApp.allCases.first { $0.isLaunchable && $0.isRunning }
    }

    // MARK: - tty からホストのターミナルを特定する

    /// ttyを使っているプロセスの祖先をたどり、どのターミナルの配下かを判定する
    static func hostingTerminal(tty: String) -> TerminalApp? {
        ProcessTree.host(ofTTY: tty, in: runningTerminals())
    }

    /// 表示用のターミナル名。`ps` を伴う照会はメインアクターの外で行う。
    static func hostingTerminalName(tty: String) async -> String? {
        let terminals = runningTerminals()
        return await Task.detached(priority: .utility) {
            ProcessTree.host(ofTTY: tty, in: terminals)?.displayName
        }.value
    }

    /// 起動中ターミナルの pid → 種別 の対応表
    private static func runningTerminals() -> [Int32: TerminalApp] {
        var terminalsByPID: [Int32: TerminalApp] = [:]
        for app in TerminalApp.allCases {
            for instance in NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID) {
                terminalsByPID[instance.processIdentifier] = app
            }
        }
        return terminalsByPID
    }

    // MARK: - ターミナル.app のタブ選択 (AppleScript)

    /// ttyの一致するタブを選択して前面化する。成功したら true。
    static func selectTerminalTab(tty: String) -> Bool {
        guard isValidTTY(tty), TerminalApp.terminal.isRunning else { return false }

        let source = """
        tell application "Terminal"
            repeat with theWindow in windows
                repeat with theTab in tabs of theWindow
                    try
                        if tty of theTab is "\(tty)" then
                            set selected of theTab to true
                            set index of theWindow to 1
                            activate
                            return "ok"
                        end if
                    end try
                end repeat
            end repeat
        end tell
        return "notfound"
        """

        guard let script = NSAppleScript(source: source) else { return false }
        var errorInfo: NSDictionary?
        let result = script.executeAndReturnError(&errorInfo)

        if let errorInfo {
            // 「システム設定 > プライバシーとセキュリティ > 自動化」が未許可の場合もここに来る
            NSLog("Subghost: ターミナルのタブ選択に失敗しました: \(errorInfo)")
            return false
        }
        return result.stringValue == "ok"
    }

    /// 現在前面にあるタブのtty。特定できない場合は nil。
    /// 完了通知を抑制してよいかの判定に使う。
    static func frontmostTTY() -> String? {
        guard TerminalApp.terminal.isRunning else { return nil }

        let source = """
        tell application "Terminal"
            if (count of windows) is 0 then return ""
            return tty of selected tab of window 1
        end tell
        """
        guard let script = NSAppleScript(source: source) else { return nil }
        var errorInfo: NSDictionary?
        let result = script.executeAndReturnError(&errorInfo)
        if errorInfo != nil { return nil }

        guard let tty = result.stringValue, isValidTTY(tty) else { return nil }
        return tty
    }

    /// ウインドウタイトルが対象セッションを指しているか（純粋ロジック）
    nonisolated static func titleMatches(_ title: String, session: SessionInfo) -> Bool {
        // セッションIDの先頭（Ghosttyはタイトルを短縮するため前方一致で見る）
        if let id = session.hookSessionID, id.count >= 8 {
            let prefix = String(id.prefix(8))
            if title.contains(prefix) { return true }
        }
        // 作業ディレクトリのフォルダ名
        if let cwd = session.workingDirectory {
            let folder = (cwd as NSString).lastPathComponent
            if !folder.isEmpty, title.contains(folder) { return true }
        }
        return false
    }

    /// Ghosttyの前面ウインドウのタイトル（Accessibility経由）
    static func frontmostGhosttyTitle() -> String? {
        guard TerminalApp.ghostty.isRunning,
              let app = NSRunningApplication.runningApplications(
                withBundleIdentifier: TerminalApp.ghostty.bundleID).first
        else { return nil }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            axApp, kAXFocusedWindowAttribute as CFString, &focused) == .success,
            let window = focused
        else { return nil }

        var title: CFTypeRef?
        guard CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        let axWindow = unsafeBitCast(window, to: AXUIElement.self)
        guard AXUIElementCopyAttributeValue(
            axWindow, kAXTitleAttribute as CFString, &title) == .success
        else { return nil }
        return title as? String
    }

    /// AppleScriptへ埋め込む前にttyの形式を検証する（スクリプト注入の防止）
    nonisolated static func isValidTTY(_ tty: String) -> Bool {
        guard tty.hasPrefix("/dev/"), tty.count <= 32 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/"))
        return tty.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

// MARK: - プロセスツリーの照会

/// `ps` の出力からプロセスの親子関係を読む小さなヘルパー
nonisolated enum ProcessTree {

    /// 祖先をたどる最大段数（循環や異常系での暴走を防ぐ）
    private static let maxHops = 40

    /// pid → 親pid の対応表を作る
    static func parentMap() -> [Int32: Int32] {
        guard let output = runPS(["-A", "-o", "pid=,ppid="]) else { return [:] }
        return parseParentMap(output)
    }

    /// 指定ttyを使っているプロセスのpidを列挙する
    static func pids(onTTY tty: String) -> [Int32] {
        // psの -t にはデバイス名だけを渡す（"/dev/ttys004" → "ttys004"）
        let device = tty.hasPrefix("/dev/") ? String(tty.dropFirst(5)) : tty
        guard !device.isEmpty, let output = runPS(["-t", device, "-o", "pid="]) else { return [] }
        return parsePIDs(output)
    }

    /// ttyを使っているプロセスの祖先から、対応表に載っているプロセスを探す
    static func host<T>(ofTTY tty: String, in table: [Int32: T]) -> T? {
        guard !table.isEmpty else { return nil }
        let parents = parentMap()
        return pids(onTTY: tty).lazy.compactMap { findAncestor(of: $0, in: table, parents: parents) }.first
    }

    /// pidの祖先をたどり、対応表に載っているプロセスを探す
    static func findAncestor<T>(
        of pid: Int32,
        in table: [Int32: T],
        parents: [Int32: Int32]
    ) -> T? {
        var current = pid
        var hops = 0
        while current > 1, hops < maxHops {
            if let found = table[current] { return found }
            guard let parent = parents[current] else { return nil }
            current = parent
            hops += 1
        }
        return nil
    }

    // MARK: - 出力の解析（テスト対象の純粋ロジック）

    static func parseParentMap(_ output: String) -> [Int32: Int32] {
        var map: [Int32: Int32] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2,
                  let pid = Int32(fields[0]),
                  let ppid = Int32(fields[1]) else { continue }
            map[pid] = ppid
        }
        return map
    }

    static func parsePIDs(_ output: String) -> [Int32] {
        output
            .split(separator: "\n")
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// `/bin/ps` を引数配列で実行する（シェルを介さない: 設計書 9）
    private static func runPS(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = arguments

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(data: data, encoding: .utf8)
        } catch {
            NSLog("Subghost: psの実行に失敗しました: \(error.localizedDescription)")
            return nil
        }
    }
}

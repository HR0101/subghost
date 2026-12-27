//
//  QuickMemoLauncherTests.swift
//  SubghostTests
//
//  QuickMemo連携で、別のタブのメモを開かないことと、余分な情報を渡さないことのテスト。
//  実際の `quick-memo` は起動しない。
//

import Foundation
import Testing
@testable import Subghost

struct QuickMemoLauncherTests {

    private func makeInfo(
        pid: Int32? = 101,
        tty: String? = "/dev/ttys004",
        cwd: String? = "/work/project",
        host: TerminalApp? = .ghostty,
        terminalName: String? = nil
    ) -> SessionInfo {
        SessionInfo(
            hookSource: "claude", sessionID: "A", pid: pid, tty: tty, cwd: cwd,
            hostBundleID: host?.bundleID, terminalName: terminalName)
    }

    private func request(_ info: SessionInfo, folderExists: Bool = true) -> QuickMemoLauncher.Request? {
        QuickMemoLauncher.request(for: info, home: "/Users/me", directoryExists: { _ in folderExists })
    }

    @Test("渡す環境変数は、起動に必要なものとタブの指定だけ")
    func environmentIsMinimal() {
        #expect(request(makeInfo())?.environment == [
            "HOME": "/Users/me",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TTY": "/dev/ttys004",
            "TERM_PROGRAM": "ghostty",
        ])
    }

    @Test("作業フォルダは、メモの名前に使うターミナル.appにだけ伝える")
    func workingDirectoryIsOnlyForTerminalApp() {
        #expect(request(makeInfo(host: .ghostty))?.workingDirectory == "/Users/me")
        #expect(request(makeInfo(host: .terminal))?.workingDirectory == "/work/project")
        #expect(request(makeInfo(host: .terminal))?.environment["TERM_PROGRAM"] == "Apple_Terminal")
        #expect(request(makeInfo(host: .terminal), folderExists: false)?.workingDirectory == "/Users/me")
    }

    @Test("TTYだけでタブを特定できないターミナルは対象にしない", arguments: TerminalApp.allCases)
    func onlyTTYBasedTerminalsAreSupported(app: TerminalApp) {
        #expect((request(makeInfo(host: app)) != nil) == [.ghostty, .terminal].contains(app))
    }

    @Test("タブを特定できないセッションは対象にしない")
    func unidentifiedSessionsAreRejected() {
        #expect(request(makeInfo(tty: nil)) == nil)
        #expect(request(makeInfo(tty: "/dev/ttys004; rm")) == nil)
        #expect(request(makeInfo(pid: nil)) == nil)
        #expect(request(makeInfo(host: nil)) == nil)
    }

    @Test("フックが届く前は、プロセスから調べたターミナル名で判定する")
    func terminalNameIsUsedBeforeFirstHook() {
        #expect(request(makeInfo(host: nil, terminalName: "Ghostty")) != nil)
        #expect(request(makeInfo(host: nil, terminalName: "iTerm2")) == nil)
        // バンドルIDが分かっている場合は、名前より優先する
        #expect(request(makeInfo(host: .cmux, terminalName: "Ghostty")) == nil)
    }

    @Test("前面のタブを開いてしまう古い版を拒否する", arguments: [
        ("quick-memo 0.3.0\n", false), ("quick-memo 0.4.0\n", true), ("quick-memo 0.5.1\n", true),
        ("quick-memo 0.10.0\n", true), ("quick-memo 1.0.0\n", true), ("", false), ("unknown", false),
    ])
    func versionCheck(output: String, isSupported: Bool) {
        #expect(QuickMemoLauncher.isSupportedVersion(output) == isSupported)
    }

    @Test("実行できるコマンドだけを選ぶ")
    func executableLookup() {
        #expect(QuickMemoLauncher.executablePath(candidates: ["/nonexistent/quick-memo", "/bin/echo"]) == "/bin/echo")
        #expect(QuickMemoLauncher.executablePath(candidates: ["/etc/hosts"]) == nil)
    }

    @Test("タブを特定できないセッションでは、何も起動せずエラーにする")
    func openRejectsUnidentifiedSession() async {
        await #expect(throws: QuickMemoLauncher.LaunchError.tabNotVerified) {
            try await QuickMemoLauncher.open(makeInfo(tty: nil))
        }
    }

    @Test("設定の書き出しに含める")
    func settingIsPortable() {
        #expect(SettingsStore.isPortableKey(QuickMemoPreferences.enabledKey))
    }
}

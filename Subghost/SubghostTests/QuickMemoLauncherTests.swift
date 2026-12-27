//
//  QuickMemoLauncherTests.swift
//  SubghostTests
//
//  QuickMemo連携で、別のタブのメモを開かないことと、余分な情報を渡さないことのテスト。
//  実際の `quick-memo` は起動せず、必要な場合は一時フォルダの代役を使う。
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
        #expect(SettingsStore.isPortableKey(QuickMemoPreferences.showsContentKey))
    }

    // MARK: - メモの読み取り

    /// 代役の `quick-memo` でメモを読む
    private func readMemo(script: String) throws -> String? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SubghostTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let executable = directory.appendingPathComponent("quick-memo")
        try "#!/bin/sh\n\(script)\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let request = try #require(QuickMemoLauncher.request(
            for: makeInfo(cwd: "/usr", host: .terminal), home: "/private/tmp"))
        #expect(request.workingDirectory == "/usr")
        return QuickMemoLauncher.readMemo(executable: executable.path, request: request)
    }

    @Test("読むときは表示の指定だけを渡し、作業フォルダは伝えない")
    func readingPassesOnlyPrint() throws {
        let output = try readMemo(script: #"echo "$#|$*|$TTY|$TERM_PROGRAM|$(pwd -P)""#)
        #expect(output == "1|--print|/dev/ttys004|Apple_Terminal|/private/tmp")
    }

    @Test("エラーの文言や、失敗したときの出力をメモとして扱わない")
    func failureIsNotMemo() throws {
        #expect(try readMemo(script: "echo メモ; echo 警告 >&2") == "メモ")
        #expect(try readMemo(script: "echo エラー >&2") == nil)
        #expect(try readMemo(script: "echo 途中まで; exit 1") == nil)
    }

    @Test("空白だけのメモは、無いものとして扱う")
    func blankMemoIsIgnored() throws {
        #expect(try readMemo(script: "") == nil)
        #expect(try readMemo(script: #"printf ' \n\n '"#) == nil)
    }

    @Test("長いメモは上限で切る")
    func longMemoIsTruncated() throws {
        let limit = QuickMemoLauncher.maximumMemoLength
        let memo = try readMemo(script: "printf '%0\(limit + 500)d' 0")
        #expect(memo == String(repeating: "0", count: limit) + "…")
    }

    @Test("一覧には空でない最初の行を出し、伏せる設定では有無だけを示す")
    func summary() {
        #expect(TabMemo.text("\n  \n  明日やること\n- 確認").summary == "明日やること")
        #expect(TabMemo.hidden.summary == "メモあり")
    }

    @Test("メモの行のぶんだけ一覧を高くし、上限は超えない")
    func memoLinesExtendList() {
        #expect(NotchLayout.sessionsListHeight(count: 1, memoCount: 1)
            == NotchLayout.sessionRowEstimatedHeight + NotchLayout.sessionMemoLineHeight)
        #expect(NotchLayout.sessionsListHeight(count: 100, memoCount: 100) == NotchLayout.sessionsListMaxHeight)
    }
}

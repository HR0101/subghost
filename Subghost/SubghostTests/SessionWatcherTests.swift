//
//  SessionWatcherTests.swift
//  SubghostTests
//
//  フックの重複・順序逆転・欠落・再起動と、複数タブの識別に対するテスト。
//  実環境のプロセス・設定・音には触れない。
//

import Foundation
import Testing
@testable import Subghost

/// 実環境に触れない SessionWatcher と、送られたイベントの記録
@MainActor
final class WatcherHarness {
    let watcher: SessionWatcher
    let source: String
    var livingPIDs: Set<Int32> = [101, 102]
    private(set) var completions: [String] = []
    private(set) var sounds: [AlertSound] = []
    private let suiteName = "SubghostTests.\(UUID().uuidString)"

    init(source: String = "claude") {
        self.source = source
        watcher = SessionWatcher(defaults: UserDefaults(suiteName: suiteName) ?? .standard)
        watcher.terminalNameResolver = { _ in nil }
        watcher.isProcessAlive = { [weak self] in self?.livingPIDs.contains($0) ?? false }
        watcher.playSound = { [weak self] sound, _ in self?.sounds.append(sound) }
        watcher.onEvent = { [weak self] session, event in
            if case .becameCompleted = event { self?.completions.append(session.id) }
        }
    }

    deinit { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

    func send(
        _ event: String,
        sessionID: String = "A",
        pid: Int32? = 101,
        tty: String? = "/dev/ttys101",
        cwd: String = "/tmp/project",
        _ fields: [String: Any] = [:]
    ) async {
        var payload: [String: Any] = ["hook_event_name": event, "session_id": sessionID, "cwd": cwd]
        payload.merge(fields) { $1 }
        await send(payload: payload, pid: pid, tty: tty)
    }

    func send(
        payload: [String: Any],
        pid: Int32? = 101,
        tty: String? = "/dev/ttys101",
        fallbackEvent: String? = nil
    ) async {
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            Issue.record("ペイロードをJSONにできない")
            return
        }
        await watcher.handleHook(request: HookRequest(
            path: "/hook", source: source, tty: tty, pid: pid, body: body, fallbackEvent: fallbackEvent))
    }

    func session(pid: Int32) -> MonitoredSession? {
        watcher.sessions.first { $0.info.pid == pid }
    }

    var state: AIState? { watcher.sessions.first?.state }
}

@MainActor
struct SessionTransitionTests {

    @Test(arguments: ["idle_prompt", "auth_success", "agent_idle", "shell_completed"])
    func 完了後の案内通知で作業中へ戻らない(type: String) async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit")
        await harness.send("Stop")
        await harness.send("Notification", ["notification_type": type, "message": "waiting"])
        #expect(harness.state == .completed)
    }

    @Test func 作業途中の圧縮では完了にならず開始音も鳴らさない() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit")
        await harness.send("SessionStart", ["source": "compact"])
        #expect(harness.state == .thinking)
        #expect(harness.sounds.isEmpty)
    }

    @Test func 待機中の手動圧縮で作業中にならない() async {
        let harness = WatcherHarness(source: "codex")
        await harness.send("SessionStart", ["source": "resume"])
        await harness.send("PreCompact", ["trigger": "manual"])
        await harness.send("PostCompact", ["trigger": "manual"])
        #expect(harness.state == .completed)
    }

    @Test func 重複した完了は一度だけ知らせる() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit", ["prompt_id": "p1"])
        await harness.send("Stop", ["prompt_id": "p1"])
        await harness.send("Stop", ["prompt_id": "p1"])
        #expect(harness.completions.count == 1)
    }

    @Test func 開始イベントが欠落しても次の完了を知らせる() async {
        let harness = WatcherHarness()
        await harness.send("SessionStart", ["source": "startup"])
        await harness.send("Stop", ["prompt_id": "p1"])
        await harness.send("Stop", ["prompt_id": "p2"])
        #expect(harness.completions.count == 2)
    }

    @Test(arguments: ["PostToolUse", "PostToolUseFailure", "SubagentStop"])
    func 完了に追い越されたイベントで作業中へ戻らない(event: String) async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit")
        await harness.send("Stop")
        await harness.send(event, ["tool_name": "Bash"])
        #expect(harness.state == .completed)
        #expect(harness.watcher.sessions.first?.currentStep == nil)
    }

    @Test func Stopフックが継続させた同じタスクは作業中へ戻り再び完了を知らせる() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit", ["prompt_id": "p1"])
        await harness.send("Stop", ["prompt_id": "p1"])
        await harness.send("PreToolUse", ["prompt_id": "p1", "tool_name": "Bash"])
        #expect(harness.state == .thinking)
        await harness.send("Stop", ["prompt_id": "p1"])
        #expect(harness.completions.count == 2)
    }

    @Test func 終了イベントが無ければ作業中を維持する() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit")
        harness.watcher.reconcile(agents: [])
        #expect(harness.state == .thinking)
    }

    @Test func 中断すると完了通知なしで作業中を抜ける() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit", ["prompt_id": "p1"])
        await harness.send("Interrupt", ["prompt_id": "p1"])
        await harness.send("PostToolUse", ["prompt_id": "p1"])
        #expect(harness.state == .idle)
        #expect(harness.completions.isEmpty)
    }

    @Test func 次の指示の後に届いた前のタスクの中断では止まらない() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit", ["prompt_id": "p1"])
        await harness.send("UserPromptSubmit", ["prompt_id": "p2"])
        await harness.send("Interrupt", ["prompt_id": "p1"])
        #expect(harness.state == .thinking)
        await harness.send("Interrupt", ["prompt_id": "p2"])
        #expect(harness.state == .idle)
    }

    @Test func 異常終了したプロセスは作業中のまま残らない() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit")
        harness.livingPIDs = []
        harness.watcher.reconcile(agents: [])
        #expect(harness.state == .idle)
        #expect(harness.watcher.sessions.first?.hookSessionEndedAt != nil)
    }

    @Test func 終了後に遅れて届いたイベントで復活しない() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit")
        await harness.send("SessionEnd")
        await harness.send("PostToolUse")
        #expect(harness.state == .completed)
        #expect(harness.watcher.sessions.first?.hookSessionEndedAt != nil)
    }

    @Test func 会話を切り替えた後に届いた古い終了で新しい会話を閉じない() async {
        let harness = WatcherHarness()
        await harness.send("SessionStart", sessionID: "old", ["source": "startup"])
        await harness.send("SessionStart", sessionID: "new", ["source": "clear"])
        await harness.send("UserPromptSubmit", sessionID: "new")
        await harness.send("SessionEnd", sessionID: "old", ["reason": "clear"])
        #expect(harness.watcher.sessions.count == 1)
        #expect(harness.state == .thinking)
        #expect(harness.watcher.sessions.first?.hookSessionEndedAt == nil)
    }

    @Test func Subghostを再起動した後も途中のイベントから作業中を復元する() async {
        let harness = WatcherHarness()
        await harness.send("PostToolUse", ["tool_name": "Bash"])
        #expect(harness.state == .thinking)
    }
}

@MainActor
struct SessionIdentityTests {

    @Test func 同じフォルダの別タブを取り違えない() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit", sessionID: "A", pid: 101, tty: "/dev/ttys101")
        await harness.send("UserPromptSubmit", sessionID: "B", pid: 102, tty: "/dev/ttys102")
        await harness.send("Stop", sessionID: "B", pid: 102, tty: "/dev/ttys102")
        #expect(harness.watcher.sessions.count == 2)
        #expect(harness.session(pid: 101)?.state == .thinking)
        #expect(harness.session(pid: 101)?.info.tty == "/dev/ttys101")
        #expect(harness.session(pid: 102)?.state == .completed)
        #expect(harness.completions == ["claude:pid:102"])
    }

    @Test func PIDもTTYも無い別会話を同じフォルダだけで合流させない() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit", sessionID: "A", pid: nil, tty: nil)
        await harness.send("Stop", sessionID: "B", pid: nil, tty: nil)
        #expect(harness.watcher.sessions.count == 2)
    }

    @Test func 終了した会話を別タブで再開すると新しいプロセスへ引き継ぐ() async {
        let harness = WatcherHarness()
        await harness.send("Stop", pid: 101, tty: "/dev/ttys101")
        harness.watcher.chooseActiveSession("claude:pid:101")
        harness.livingPIDs = [102]
        await harness.send("UserPromptSubmit", pid: 102, tty: "/dev/ttys102")
        harness.watcher.reconcile(agents: [])
        #expect(harness.watcher.sessions.count == 1)
        #expect(harness.session(pid: 102)?.info.tty == "/dev/ttys102")
        #expect(harness.state == .thinking)
        #expect(harness.watcher.activeSessionName == "claude:pid:102")
    }

    @Test func 同じ会話を2つのタブで開いたら別セッションにする() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit", pid: 101, tty: "/dev/ttys101")
        await harness.send("Stop", pid: 102, tty: "/dev/ttys102")
        #expect(harness.session(pid: 101)?.state == .thinking)
        #expect(harness.session(pid: 102)?.state == .completed)
    }

    @Test func 同じプロセスで会話を切り替えても1つのセッションとして扱う() async {
        let harness = WatcherHarness()
        await harness.send("Stop", sessionID: "A")
        await harness.send("SessionStart", sessionID: "B", ["source": "clear"])
        #expect(harness.watcher.sessions.count == 1)
        #expect(harness.watcher.sessions.first?.info.hookSessionID == "B")
    }

    @Test func PID不明で作ったセッションは後から届いたPIDで補完する() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit", pid: nil, tty: nil)
        await harness.send("PreToolUse", pid: 101, tty: "/dev/ttys101")
        #expect(harness.watcher.sessions.map(\.id) == ["claude:pid:101"])
    }

    @Test func CLIの中から起動した別のCLIの完了で外側を完了にしない() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit", sessionID: "outer", pid: 101)
        await harness.send("UserPromptSubmit", sessionID: "inner", pid: 102)
        await harness.send("Stop", sessionID: "inner", pid: 102)
        #expect(harness.session(pid: 101)?.state == .thinking)
        #expect(harness.session(pid: 102)?.state == .completed)
    }

    @Test func PIDを持たないCodexの会話はsession_idだけで区別する() async {
        let harness = WatcherHarness(source: "codex")
        await harness.send("UserPromptSubmit", sessionID: "A", pid: nil, tty: nil)
        await harness.send("UserPromptSubmit", sessionID: "B", pid: nil, tty: nil)
        await harness.send("Stop", sessionID: "A", pid: nil, tty: nil)
        #expect(harness.watcher.sessions.count == 2)
        #expect(harness.watcher.sessions.first { $0.info.hookSessionID == "B" }?.state == .thinking)
    }

    @Test func 別のCLIは同じ端末とフォルダでも合流させない() async {
        let harness = WatcherHarness()
        await harness.send("UserPromptSubmit", pid: nil)
        let query = SessionMatcher.Query(
            source: "codex", sessionID: "", pid: nil, tty: "/dev/ttys101", workingDirectory: "/tmp/project")
        #expect(SessionMatcher.match(
            query, in: harness.watcher.sessions.map(\.info), isProcessAlive: { _ in true }) == nil)
    }
}

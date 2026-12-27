//
//  SessionWatcher.swift
//  Subghost
//
//  設計書 3.3: SessionWatcher（CLIフックの監視、状態遷移の判定）
//            SessionManager（監視対象セッションの選択・切替）
//
//  監視の中枢。フック受信セッションを MonitoredSession として保持し、
//  一定間隔の pollOnce() で補助情報を更新し、状態はCLIフックで更新する。
//
//  状態監視はCLIフックだけを正とする。端末画面の解析と入力送信は行わない。
//

import Darwin
import Foundation
import Observation

// MARK: - セッション生存・整理の純粋ルール

/// 終了フックを取りこぼして消えたプロセスや、長時間の無通信セッションを安全に整理する。
///
/// 生きているプロセスが `Working` のまま時間経過だけで誤って `Done` にならないよう、
/// 強制終了や完了扱いへの自動遷移は行わず、`proc_pidinfo` でプロセス消滅が確定した場合のみ扱う。
nonisolated enum SessionLifecycle {
    static let endedGraceInterval: TimeInterval = 60
    static let maxSilenceInterval: TimeInterval = 12 * 3600

    enum Action: Equatable {
        case keep
        case markDead
        case remove
    }

    static func evaluate(
        endedAt: Date?,
        pid: Int32,
        isProcessAlive: Bool,
        lastActivityAt: Date,
        at now: Date
    ) -> Action {
        if let endedAt, now.timeIntervalSince(endedAt) >= endedGraceInterval {
            return .remove
        }
        if endedAt == nil, pid > 0, !isProcessAlive {
            return .markDead
        }
        if endedAt == nil, pid <= 0, now.timeIntervalSince(lastActivityAt) >= maxSilenceInterval {
            return .remove
        }
        return .keep
    }
}

/// フック監視からUIへ渡す状態遷移。CLIへの回答・送信イベントは持たない。
nonisolated enum DetectorEvent: Equatable, Sendable {
    case none
    case becameThinking
    case becameCompleted(preview: [String])
    case becameIdle
    case becameError(preview: [String])
}

// MARK: - 一覧に出すかどうかの判断 (純粋ロジック)

/// 「もう使っていないセッション」を一覧から外すための判断。
///
/// 使い終わった CLI はプロセスとしては生き続けるため、放っておくと一覧が
/// 過去のセッションで埋まる。ただし**隠すのは表示だけ**で監視は続けており、
/// I/O を持たない純粋な判断にしてあるので、固定の `Date` で単体テストできる。
nonisolated enum SessionVisibility {

    /// 判断に使うセッション側の状態
    struct Input {
        /// 現在ユーザーが選択しているセッションか
        var isActiveTarget: Bool
        /// 最後に動きがあった時刻
        var activityAt: Date
        /// 手動で一覧から外したときの活動時刻。以降に動きがあれば自動で戻す。
        var hiddenAtActivity: Date?
    }

    /// 判断に使う設定側の値
    struct Rules {
        /// 「すべて表示」中は絞り込みを行わない
        var revealAll: Bool
        var hideInactive: Bool
        var inactiveThreshold: TimeInterval
    }

    static func isVisible(_ input: Input, rules: Rules, at now: Date) -> Bool {
        if rules.revealAll { return true }
        // 選択中のセッションが一覧から突然消えないようにする
        if input.isActiveTarget { return true }

        // 手動で外したもの。外した後に新しい動きがあれば自動で戻る。
        if let hiddenAt = input.hiddenAtActivity, input.activityAt <= hiddenAt {
            return false
        }
        if rules.hideInactive,
           now.timeIntervalSince(input.activityAt) >= rules.inactiveThreshold {
            return false
        }
        return true
    }
}

/// 会話記録をどこまで読んだか。記録は追記だけされるため、大きさで変化を判断できる。
nonisolated struct TranscriptCheckpoint: Equatable {
    let path: String
    let size: UInt64
    /// 応答途中かどうかで取り出す内容が変わるため、状態も含める
    let state: AIState
}

/// 監視中のセッション1つ分の可観測状態
@Observable
final class MonitoredSession: Identifiable {
    private(set) var info: SessionInfo
    var state: AIState = .idle
    var preview: [String] = []
    var lastCompletedAt: Date?
    /// 直近のユーザー発言（一覧に出す）
    var lastUserPrompt: String?
    /// 直近のAIの返信（一覧に出す。監視できなくても記録から読む）
    var lastReply: String?
    /// CLIセッション記録の場所。端末画面ではなく、ローカルJSONLを読むために保持する。
    var transcriptPath: String?
    /// CLIが管理している直近のタスクリスト
    var taskList: [AITaskItem] = []
    /// タブのメモ（QuickMemo連携で許可した場合だけ、一覧を開いたときに読む）
    var memo: TabMemo?
    /// 解決済みの作業ディレクトリ（表示用）
    var workingDirectory: String?
    /// 現在実行中のステップ（例: "編集 · HookEvent.swift"）
    var currentStep: String?
    /// セッション開始時のディレクトリ名（サブディレクトリ移動で揺れないように保持）
    var sessionRoot: String?
    /// 最後に何か動きがあった時刻（経過時間の表示に使う）
    var lastActivityAt: Date = Date()
    /// ユーザーが一覧から手動で外したときの、その時点での活動時刻。
    /// これより新しい動きがあれば「また使い始めた」とみなして自動的に戻す。
    var hiddenAtActivity: Date?
    /// CLIセッション終了フックを受けた時刻。完了を少し見せた後、一覧から掃除する。
    var hookSessionEndedAt: Date?

    /// ターミナル名を調べ終えたtty。見つからなくても繰り返し調べないために持つ。
    @ObservationIgnored var terminalLookupTTY: String?
    /// 最後に読んだ会話記録の位置。変化が無ければ読み直しを省く。
    @ObservationIgnored var transcriptCheckpoint: TranscriptCheckpoint?
    /// 往復が進むたびに増やす番号。解析中に古くなった結果を捨てるために使う。
    @ObservationIgnored var transcriptRevision = 0
    @ObservationIgnored var transcriptRefreshTask: Task<Void, Never>?

    /// 直近のタスクが終了イベントを受け取り済みか（重複・遅延イベントの判定に使う）
    private(set) var isTurnFinished = false
    /// 終了済みタスクのID。CLIが渡さない場合は nil。
    private(set) var finishedTurnID: String?
    /// 直近に送信されたタスクのID。
    /// 裏で続くサブエージェントは以前のIDを名乗りうるため、送信イベントだけで更新する。
    private(set) var activeTurnID: String?

    func beginTurn(submittedID: String? = nil) {
        isTurnFinished = false
        finishedTurnID = nil
        if let submittedID { activeTurnID = submittedID }
    }

    func finishTurn(id: String?) {
        isTurnFinished = true
        finishedTurnID = id
    }

    /// 表示・放置判定に使う、最も新しい活動時刻
    var effectiveActivityAt: Date {
        lastActivityAt
    }
    init(info: SessionInfo) {
        self.info = info
    }

    var id: String { info.id }

    /// 同じtty上でCLIが起動し直された場合などに、状態ごと作り直す
    func replaceInfo(_ newInfo: SessionInfo) {
        // フック由来の情報は ps では得られないため引き継ぐ
        var merged = newInfo
        merged.hookSessionID = info.hookSessionID
        merged.sessionTitle = info.sessionTitle
        merged.projectName = info.projectName
        merged.hostBundleID = info.hostBundleID
        if merged.terminalName == nil { merged.terminalName = info.terminalName }

        info = merged
        state = .idle
        preview = []
        lastCompletedAt = nil
        transcriptPath = nil
        taskList = []
        currentStep = nil
        sessionRoot = nil
    }

    /// 識別情報だけを差し替える（状態は維持する）
    func replaceInfoPreservingState(_ newInfo: SessionInfo) {
        info = newInfo
    }

}

/// フック受信セッションのポーリング・状態遷移イベントの発火を担う。
@MainActor
@Observable
final class SessionWatcher {

    private(set) var sessions: [MonitoredSession] = []

    // 実環境に触れる処理。テストでは差し替える。
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored var isProcessAlive: (Int32) -> Bool
    @ObservationIgnored var terminalNameResolver: @MainActor (String) async -> String?
    @ObservationIgnored var discoverAgents: ([CLIProfile]) async -> [DiscoveredAgent]
    @ObservationIgnored var readTranscript: @Sendable (TranscriptQuery) -> TranscriptSnapshot
    @ObservationIgnored var playSound: @MainActor (AlertSound, SessionInfo) -> Void

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // プロパティの初期値に書くと、Xcode 16.4ではActor分離違反になる
        isProcessAlive = { SessionWatcher.isProcessAlive(pid: $0) }
        terminalNameResolver = { await TerminalActivator.hostingTerminalName(tty: $0) }
        discoverAgents = { profiles in
            await Task.detached(priority: .utility) {
                await AgentDiscovery.discover(profiles: profiles)
            }.value
        }
        readTranscript = { TranscriptReader.snapshot($0) }
        playSound = { SoundAlerts.shared.play($0, session: $1) }
    }

    var activeSessionName: String? {
        didSet {
            guard oldValue != activeSessionName else { return }
            defaults.set(activeSessionName, forKey: "activeSessionName")
        }
    }
    /// 表示対象をユーザーが明示的に選んだか。
    private(set) var isActiveSessionUserChosen = false

    /// ユーザー操作による表示対象の指定
    func chooseActiveSession(_ id: String) {
        activeSessionName = id
        isActiveSessionUserChosen = true
    }

    /// CLIごとの使用量。Claudeはstatusline経由、Codexはセッション記録から取得する。
    private(set) var usageByAgent: [String: UsageStats] = [:]

    /// 取得済みの全AIの使用量（アイコン順に並べる）
    var allUsage: [UsageStats] {
        let order = ["claude", "codex", "antigravity", "gemini", "copilot"]
        return usageByAgent.values.sorted {
            (order.firstIndex(of: $0.agentID) ?? 99) < (order.firstIndex(of: $1.agentID) ?? 99)
        }
    }

    /// 最後に使ったAIの使用量。無ければ取得済みのうち最も新しいもの。
    var usage: UsageStats? {
        let lastUsed = sessions
            .max { $0.lastActivityAt < $1.lastActivityAt }?
            .info.profile.id
        if let lastUsed, let stats = usageByAgent[lastUsed] { return stats }
        return usageByAgent.values.max { $0.updatedAt < $1.updatedAt }
    }

    /// フック受信サーバが動いているか
    private(set) var hookServerRunning = false
    /// CLIから最後にHookイベントを実受信した時刻。登録済み表示だけでは分からない疎通確認に使う。
    private(set) var lastHookEventAt: Date?
    /// CLI種別ごとの最終受信。設定画面で「登録済み」と「実際に動作」を区別する。
    private(set) var lastHookEventAtBySource: [String: Date] = [:]
    /// セッションへ結び付けられなかったイベント件数。
    private(set) var unmatchedHookEventCount = 0
    /// 設定画面からローカル受信サーバまでの疎通を最後に確認した時刻。
    private(set) var lastHealthCheckAt: Date?
    @ObservationIgnored private var hookServer: HookServer?

    /// 状態遷移イベントの通知先（AppCoordinatorが設定）
    @ObservationIgnored var onEvent: ((MonitoredSession, DetectorEvent) -> Void)?

    @ObservationIgnored private var pollTask: Task<Void, Never>?

    var activeSession: MonitoredSession? {
        sessions.first { $0.info.id == activeSessionName } ?? sessions.first
    }

    // MARK: - 一覧に出すセッションの絞り込み

    /// 一覧に出すセッション。
    ///
    /// 絞り込みは**表示だけ**の話で、監視は全セッションに対して続ける。
    /// 現在選択しているセッションは、どの条件よりも優先して必ず出す。
    var visibleSessions: [MonitoredSession] {
        let now = Date()
        return sessions.filter { isVisible($0, at: now) }
    }

    /// 一覧から外されているセッションの件数（「他に N 件」の表示に使う）
    var hiddenSessionCount: Int { sessions.count - visibleSessions.count }

    /// 「すべて表示」を押している間だけ、絞り込みを一時的に解除する。
    /// 設定を変えに行かなくても、隠れているものをその場で確認できるようにする。
    var revealsHiddenSessions = false

    func isVisible(_ session: MonitoredSession, at now: Date = Date()) -> Bool {
        SessionVisibility.isVisible(
            SessionVisibility.Input(
                isActiveTarget: session.info.id == activeSessionName,
                activityAt: session.effectiveActivityAt,
                hiddenAtActivity: session.hiddenAtActivity
            ),
            rules: SessionVisibility.Rules(
                revealAll: revealsHiddenSessions,
                hideInactive: NotchPreferences.hideInactiveSessions,
                inactiveThreshold: NotchPreferences.inactiveSessionThreshold
            ),
            at: now
        )
    }

    /// 一覧から手動で外す（プロセスはそのまま）
    func hide(_ session: MonitoredSession) {
        session.hiddenAtActivity = session.effectiveActivityAt
    }

    /// 手動で外したセッションをすべて戻す
    func unhideAll() {
        for session in sessions { session.hiddenAtActivity = nil }
    }

    /// いずれかのセッションが生成中か（アイコンのパルス用）
    var anyThinking: Bool { sessions.contains { $0.state == .thinking } }

    // MARK: - ポーリング (設計書 5.1)

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce()
                // idle時は間隔を延ばして負荷軽減 (設計書 12)
                let base = GeneralPreferences.pollInterval
                let hasActiveWork = self.sessions.contains { $0.state == .thinking }
                let interval = hasActiveWork ? base : max(base, 8.0)
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// ユーザー登録のカスタムエイリアス（AppCoordinatorが変更のたびに同期する）
    var customAliases: [CustomAlias] = []

    func pollOnce() async {
        // フック済みセッションのPID・TTY情報を更新する。ここで新規セッションは作らない。
        let profiles = CLIProfile.withCustomAliases(customAliases)
        // `ps` は全プロセスを列挙する重い処理なので、PIDを補完する相手がいるときだけ実行する。
        // 生存確認は reconcile がPIDごとに行うため、`ps` は要らない。
        let needsScan = sessions.contains { $0.info.pid <= 0 && !$0.info.tty.isEmpty }
        reconcile(agents: needsScan ? await discoverAgents(profiles) : [])

        refreshCodexUsageIfNeeded()
        await refreshWorkingDirectories()
        await refreshTranscriptContent()
        writeStateDumpIfEnabled()
    }

    /// プライバシー設定を有効にした瞬間に、メモリ上の本文も消す。
    /// 次のフックからは設定を戻すまで再取得しない。
    func redactPreviewContent() {
        for session in sessions {
            session.preview = []
            session.lastUserPrompt = nil
            session.lastReply = nil
            session.transcriptPath = nil
            session.transcriptCheckpoint = nil
            session.transcriptRevision += 1
            session.taskList = []
            session.currentStep = nil
            if session.memo != nil { session.memo = .hidden }
            var info = session.info
            info.sessionTitle = nil
            session.replaceInfoPreservingState(info)
        }
    }

    /// フックで得た記録末尾から、送信内容・返信・タスク・セッションタイトルを更新する。
    /// 端末画面の状態には依存しない。
    private func refreshTranscriptContent() async {
        for session in sessions { await refreshTranscriptInBackground(for: session) }
    }

    /// ツール実行のたびに読み直すと、最大256KBの解析がイベントの数だけ走る。
    /// 続けて届いた分を1回にまとめ、メインアクターの外で解析する。
    private func scheduleTranscriptRefresh(for session: MonitoredSession) {
        guard session.transcriptRefreshTask == nil else { return }
        session.transcriptRefreshTask = Task { [weak self, weak session] in
            try? await Task.sleep(for: Self.transcriptRefreshDelay)
            guard let self, let session else { return }
            session.transcriptRefreshTask = nil
            await self.refreshTranscriptInBackground(for: session)
        }
    }

    private static let transcriptRefreshDelay: Duration = .milliseconds(500)

    private func refreshTranscriptInBackground(for session: MonitoredSession) async {
        guard let (query, checkpoint) = nextTranscriptQuery(for: session) else { return }
        let revision = session.transcriptRevision
        let read = readTranscript
        let snapshot = await Task.detached(priority: .utility) { read(query) }.value
        // 解析中に往復が進んでいたら、古い内容で上書きしない。
        // 読み取り済みの記録も進めず、次の機会に読み直す。
        guard session.transcriptRevision == revision else { return }
        apply(snapshot, to: session)
        session.transcriptCheckpoint = checkpoint
    }

    /// 完了時など、直後の処理が最新の本文を必要とする場合に使う。
    private func refreshTranscriptNow(for session: MonitoredSession) {
        guard let (query, checkpoint) = nextTranscriptQuery(for: session) else { return }
        apply(readTranscript(query), to: session)
        session.transcriptCheckpoint = checkpoint
    }

    /// 前回から変化があれば、読み取る内容と、読み終えたときに記録する位置を返す。
    private func nextTranscriptQuery(
        for session: MonitoredSession
    ) -> (query: TranscriptQuery, checkpoint: TranscriptCheckpoint?)? {
        guard !AppearancePreferences.hidePreviewText else { return nil }
        var checkpoint: TranscriptCheckpoint?
        if let path = session.transcriptPath, let size = TranscriptReader.fileSize(path: path) {
            checkpoint = TranscriptCheckpoint(path: path, size: size, state: session.state)
            guard checkpoint != session.transcriptCheckpoint else { return nil }
        }
        let query = TranscriptQuery(
            path: session.transcriptPath,
            claudeSessionID: session.info.profile.id == CLIProfile.claude.id
                ? session.info.hookSessionID : nil,
            readsTasksFromTranscript: session.info.profile.id != CLIProfile.claude.id,
            needsSessionRoot: session.sessionRoot == nil,
            // 応答途中の本文も表示に追従させる。完了時はStop処理が最終本文を
            // 確定するため、ここで古い本文を上書きしない。
            needsAnswer: session.state == .thinking
        )
        return (query, checkpoint)
    }

    private func apply(_ snapshot: TranscriptSnapshot, to session: MonitoredSession) {
        guard !AppearancePreferences.hidePreviewText else { return }
        var info = session.info
        if let rootName = snapshot.sessionRootName {
            session.sessionRoot = rootName
            info.projectName = rootName
        }
        if let title = snapshot.title { info.sessionTitle = title }
        if info != session.info { session.replaceInfoPreservingState(info) }

        if let tasks = snapshot.tasks { session.taskList = tasks }
        if let prompt = snapshot.userPrompt { session.lastUserPrompt = prompt }
        if session.state == .thinking, !snapshot.answer.isEmpty {
            session.preview = snapshot.answer
            session.lastReply = snapshot.answer.joined(separator: " ")
        }
    }

    /// 各セッションの作業ディレクトリを解決する。
    private func refreshWorkingDirectories() async {
        for session in sessions {
            let pid = session.info.pid
            // 作業ディレクトリは一度解決すれば変わらないので、未取得のときだけ求める
            guard pid > 0, session.info.workingDirectory == nil else { continue }

            // ファイルI/Oとlsofを伴うため、メインアクターの外で実行する
            let cwd = await Task.detached {
                ConversationLocator.workingDirectory(pid: pid)
            }.value

            if let cwd {
                var info = session.info
                info.workingDirectory = cwd
                session.replaceInfoPreservingState(info)
            }
        }
    }

    /// Codexの使用量をセッション記録から読み出す。
    /// Codexにはstatuslineの仕組みが無いため、記録のレート制限イベントを見る。
    @ObservationIgnored private var lastCodexUsageRefreshAt: Date?

    private func refreshCodexUsageIfNeeded(at now: Date = Date()) {
        guard UsagePreferences.isCodexCollectionEnabled else {
            if usageByAgent[CLIProfile.codex.id] != nil { clearUsage(for: CLIProfile.codex.id) }
            return
        }
        guard sessions.contains(where: { $0.info.profile.id == "codex" }) else { return }
        guard lastCodexUsageRefreshAt.map({ now.timeIntervalSince($0) >= 30 }) ?? true else { return }
        lastCodexUsageRefreshAt = now
        guard let path = CodexRollout.latestPath() else { return }
        guard let text = TranscriptReader.readTail(path: path) else { return }
        if let stats = UsageParser.parseCodexRateLimits(inJSONLines: text) {
            usageByAgent[stats.agentID] = stats
        }
    }

    /// 使用量の取得を切った直後に、前回値も画面から取り除く。
    func clearUsage(for agentID: String) {
        usageByAgent.removeValue(forKey: agentID)
        if agentID == CLIProfile.codex.id { lastCodexUsageRefreshAt = nil }
    }

    /// 内部状態をJSONで書き出す（診断用）。
    /// `defaults write com.HR.Subghost writeStateDump -bool true` で有効になる。
    /// 常駐アプリはUIしか手掛かりが無く原因調査が難しいため、外から観測できる口を用意する。
    private func writeStateDumpIfEnabled(trigger: String = "poll") {
        guard DiagnosticsPreferences.writeStateDump else { return }

        let payload: [String: Any] = [
            "trigger": trigger,
            "updatedAt": ISO8601DateFormatter().string(from: Date()),
            "activeSessionName": activeSessionName ?? "(なし)",
            "hookServerRunning": hookServerRunning,
            "sessions": sessions.map { session in
                [
                    "tty": session.info.tty,
                    "pid": Int(session.info.pid),
                    "profile": session.info.profile.id,
                    "state": session.state.rawValue,
                    "hookSessionID": session.info.hookSessionID ?? "(なし)",
                    "lastActivitySecondsAgo": Date().timeIntervalSince(session.lastActivityAt),
                ]
            },
        ]
        let url = HookInstaller.supportDirectory.appendingPathComponent("run/state.json")
        do {
            let data = try JSONSerialization.data(
                withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
        } catch {
            // 握り潰すと「出力されない理由」が分からなくなるため必ず記録する
            NSLog("Subghost: 状態ダンプの書き出しに失敗しました: \(error.localizedDescription)")
        }
    }

    private nonisolated static func isProcessAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        if bytes == size { return true }
        return errno == EPERM
    }

    func reconcile(agents: [DiscoveredAgent]) {
        let incoming = Dictionary(uniqueKeysWithValues: agents.map { (SessionInfo(agent: $0).id, $0) })

        // セッションはフック受信時だけに作る。終了フックを受けたもの、および
        // 実行プロセスが既に消滅したもの・12時間以上無通信のセッションを一覧から掃除する。
        let now = Date()
        // 監視対象の配列は、触れるだけで一覧の再描画が走る。変化があるときだけ書き換える。
        var expiredIDs: Set<String> = []
        for session in sessions {
            let alive = session.info.pid > 0
                && (incoming[session.info.id] != nil || isProcessAlive(session.info.pid))
            switch SessionLifecycle.evaluate(
                endedAt: session.hookSessionEndedAt,
                pid: session.info.pid,
                isProcessAlive: alive,
                lastActivityAt: session.lastActivityAt,
                at: now
            ) {
            case .remove:
                expiredIDs.insert(session.id)
            case .markDead:
                session.hookSessionEndedAt = now
                if session.state == .thinking {
                    session.state = .idle
                    session.currentStep = nil
                }
            case .keep:
                break
            }
        }
        if !expiredIDs.isEmpty { sessions.removeAll { expiredIDs.contains($0.id) } }

        for session in sessions {
            let matchedAgent: DiscoveredAgent?
            if let direct = incoming[session.info.id] {
                matchedAgent = direct
            } else if session.info.pid <= 0, !session.info.tty.isEmpty {
                let ttyMatches = agents.filter {
                    $0.profile.id == session.info.profile.id && $0.tty == session.info.tty
                }
                matchedAgent = ttyMatches.count == 1 ? ttyMatches[0] : nil
            } else {
                matchedAgent = nil
            }
            guard let agent = matchedAgent else { continue }
            var refreshed = SessionInfo(agent: agent)
            refreshed.hookSessionID = session.info.hookSessionID
            refreshed.sessionTitle = session.info.sessionTitle
            refreshed.projectName = session.sessionRoot ?? session.info.projectName
            refreshed.workingDirectory = session.info.workingDirectory
            refreshed.hostBundleID = session.info.hostBundleID
            let previousID = session.info.id
            // 同じプロセスを指すセッションが既にあれば、IDを重複させない
            guard refreshed.id == previousID
                || !sessions.contains(where: { $0.info.id == refreshed.id }) else { continue }
            refreshed.terminalName = session.info.terminalName
            if refreshed != session.info { session.replaceInfoPreservingState(refreshed) }
            if activeSessionName == previousID { activeSessionName = refreshed.id }
        }

        sortSessions()

        // 選んでいたセッションが終了したら、ユーザー指定は解除して自動選択に戻す
        if let name = activeSessionName, !sessions.contains(where: { $0.info.id == name }) {
            isActiveSessionUserChosen = false
        }

        if activeSessionName == nil || !sessions.contains(where: { $0.info.id == activeSessionName }) {
            // 前回選択していたセッションが生きていればそれを優先する
            let saved = defaults.string(forKey: "activeSessionName")
            activeSessionName = saved.flatMap { savedID in
                sessions.contains(where: { $0.info.id == savedID }) ? savedID : nil
            }
                ?? sessions.first?.info.id
        }
    }

    /// 表示順を安定させる（CLI種別 → tty → ID）
    private func sortSessions() {
        let sorted = sessions.sorted {
            ($0.info.profile.id, $0.info.tty, $0.id) < ($1.info.profile.id, $1.info.tty, $1.id)
        }
        if !sorted.elementsEqual(sessions, by: ===) { sessions = sorted }
    }

    /// ターミナル名が分からないセッションについて、動いているターミナルを調べる。
    /// `ps` を伴うため、フックの処理とは切り離し、1つのttyにつき1度だけ行う。
    private func resolveMissingTerminalNames() async {
        for session in sessions {
            let tty = session.info.tty
            guard session.info.terminalName == nil, !tty.isEmpty,
                  session.terminalLookupTTY != tty else { continue }
            session.terminalLookupTTY = tty
            guard let name = await terminalNameResolver(tty),
                  session.info.tty == tty, session.info.terminalName == nil else { continue }
            var info = session.info
            info.terminalName = name
            session.replaceInfoPreservingState(info)
        }
    }

    // MARK: - 表示対象の切替 (設計書 4.3: 複数セッションの選択)

    /// 表示対象を次へ循環切替する。
    func cycleActiveSession() {
        let names = sessions.map { $0.info.id }
        if let next = Self.nextSessionName(in: names, after: activeSession?.info.id) {
            chooseActiveSession(next)
        }
    }

    /// 現在の次にあたるセッション名を返す（末尾なら先頭へ循環）
    nonisolated static func nextSessionName(in names: [String], after current: String?) -> String? {
        guard let first = names.first else { return nil }
        guard let current, let index = names.firstIndex(of: current) else { return first }
        return names[(index + 1) % names.count]
    }

    private func apply(event: DetectorEvent, to session: MonitoredSession) {
        switch event {
        case .none:
            return
        case .becameThinking:
            session.state = .thinking
        case .becameCompleted(let preview):
            session.state = .completed
            session.preview = preview
            session.lastCompletedAt = Date()
        case .becameError(let preview):
            session.state = .error
            session.preview = preview
        case .becameIdle:
            session.state = .idle
        }
        onEvent?(session, event)
    }

    // MARK: - フック方式

    /// フック受信サーバを起動する。
    func startHookServer() {
        guard hookServer == nil else { return }

        // 既に登録済みなら、ブリッジスクリプトを最新の内容に更新しておく。
        // スクリプト側の不具合修正を、ユーザーが再登録しなくても反映させるため。
        if HookTarget.allCases.contains(where: { HookInstaller.isInstalled($0) }) {
            do {
                try HookInstaller.installBridgeScript()
            } catch {
                NSLog("Subghost: ブリッジスクリプトの更新に失敗しました: \(error.localizedDescription)")
            }
        }
        let server = HookServer(socketPath: HookInstaller.socketPath)
        server.onRequest = { [weak self] request, connection in
            // 監視専用なので、CLIへは受信スレッド上で先に空応答する。
            // MainActorの混雑、ps、記録I/OがCLIを待たせることはない。
            connection.respondPassthrough()
            // サーバは専用スレッドで動くため、状態更新はメインアクターへ移す
            Task { @MainActor in
                await self?.handleHook(request: request)
            }
        }
        do {
            try server.start()
            hookServer = server
            hookServerRunning = true
        } catch {
            NSLog("Subghost: フック受信サーバを起動できませんでした: \(error.localizedDescription)")
            hookServerRunning = false
        }
    }

    func stopHookServer() {
        hookServer?.stop()
        hookServer = nil
        hookServerRunning = false
    }

    func handleHook(request: HookRequest) async {
        if request.path == "/health" {
            lastHealthCheckAt = Date()
            return
        }
        // statuslineからの使用量は別経路。
        if request.path == "/usage" {
            if let stats = UsageParser.parse(request.body) { usageByAgent[stats.agentID] = stats }
            return
        }
        guard request.path == "/hook", HookTarget(rawValue: request.source) != nil else { return }
        guard let event = HookEventDecoder.decode(
            request.body,
            fallbackEventName: request.fallbackEvent,
            fallbackSessionID: request.fallbackSessionID,
            fallbackCwd: request.fallbackCwd
        ) else {
            return
        }
        let receivedAt = Date()
        lastHookEventAt = receivedAt
        lastHookEventAtBySource[request.source] = receivedAt

        let resolvedHost = TerminalApp.resolve(
            bundleID: request.bundleID,
            termProgram: request.termProgram,
            entrypoint: request.entrypoint
        )

        var session = matchSession(request: request, event: event)
        if session == nil {
            session = makeHookNativeSession(request: request, event: event, resolvedHost: resolvedHost)
        }
        guard let session else {
            unmatchedHookEventCount += 1
            // どのセッションにも紐づかなかったことを記録する（原因調査のため）
            NSLog("Subghost: フック \(event.kind.rawValue) の宛先セッションが見つかりません "
                + "(pid=\(request.pid.map(String.init) ?? "なし") tty=\(request.tty ?? "なし") "
                + "sessions=\(sessions.count))")
            writeStateDumpIfEnabled(trigger: "hook:unmatched:\(event.kind.rawValue)")
            return
        }

        let outcome = SessionTransition.outcome(
            for: event, in: transitionContext(for: session, event: event))
        guard outcome != .ignore else {
            writeStateDumpIfEnabled(trigger: "hook:ignored:\(event.kind.rawValue)")
            return
        }

        let previousID = session.info.id
        var info = session.info
        if !event.sessionID.isEmpty {
            info.hookSessionID = event.sessionID
        }
        if info.workingDirectory == nil, let cwd = event.cwd, !cwd.isEmpty {
            info.workingDirectory = cwd
        }
        if let rootName = session.sessionRoot, !rootName.isEmpty {
            info.projectName = rootName
        } else if let projectName = event.projectName, !projectName.isEmpty {
            info.projectName = projectName
        }
        if let resolvedHost {
            info.hostBundleID = resolvedHost.bundleID
            info.terminalName = resolvedHost.displayName
        } else {
            if info.hostBundleID == nil, let bundleID = request.bundleID, !bundleID.isEmpty {
                info.hostBundleID = bundleID
            }
        }
        // PID不明で仮作成したセッションへの補完と、別プロセスで再開された会話の引っ越し
        if let pid = request.pid, pid != info.pid {
            if info.pid > 0, resolvedHost == nil {
                info.hostBundleID = request.bundleID
                info.terminalName = nil
            }
            let hydrated = SessionInfo(
                hookSource: info.profile.id,
                sessionID: info.hookSessionID ?? "",
                pid: pid,
                tty: request.tty ?? info.tty,
                cwd: info.workingDirectory,
                hostBundleID: info.hostBundleID,
                terminalName: info.terminalName
            )
            var merged = hydrated
            merged.sessionTitle = info.sessionTitle
            merged.projectName = info.projectName
            info = merged
        }
        if info != session.info { session.replaceInfoPreservingState(info) }
        if activeSessionName == previousID { activeSessionName = info.id }
        if outcome != .keepState { session.lastActivityAt = Date() }
        if SessionTransition.revivesSession(outcome) { session.hookSessionEndedAt = nil }

        if let path = event.transcriptPath {
            session.transcriptPath = path
        } else if session.transcriptPath == nil,
                  session.info.profile.id == CLIProfile.codex.id,
                  !AppearancePreferences.hidePreviewText,
                  let path = CodexRollout.matchingPath(sessionID: info.hookSessionID) {
            session.transcriptPath = path
        }

        // 会話本文の表示を明示的に有効にしている場合だけ記録を読む。
        if !AppearancePreferences.hidePreviewText {
            if outcome != .work || event.kind == .userPromptSubmit { session.transcriptRevision += 1 }
            if event.kind == .userPromptSubmit {
                // 新しい往復が始まったら、前の返信とタスクを混ぜない。
                session.preview = []
                session.lastReply = nil
                session.taskList = []
                if let prompt = event.prompt {
                    // ポップアップでは送信した文章そのものを読めるよう、フックが
                    // 直接渡した本文は省略せず保持する。コンパクトな一覧側では
                    // lineLimitで表示量を制限する。
                    session.lastUserPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                } else if let path = session.transcriptPath,
                          let prompt = TranscriptReader.latestUserText(transcriptPath: path) {
                    session.lastUserPrompt = prompt
                }
            } else if outcome == .work {
                scheduleTranscriptRefresh(for: session)
            } else {
                refreshTranscriptNow(for: session)
            }
        }
        applyHook(event: event, outcome: outcome, to: session)
        Task { await resolveMissingTerminalNames() }
        writeStateDumpIfEnabled(trigger: "hook:\(event.kind.rawValue)")
    }

    /// フックのイベントを既知のセッションに突き合わせる。
    private func matchSession(request: HookRequest, event: HookEvent) -> MonitoredSession? {
        let match = SessionMatcher.match(
            SessionMatcher.Query(
                source: request.source,
                sessionID: event.sessionID,
                pid: request.pid,
                tty: request.tty,
                workingDirectory: event.cwd
            ),
            in: sessions.map(\.info),
            isProcessAlive: isProcessAlive
        )
        guard let match else { return nil }
        return sessions.first { $0.info.id == match.id }
    }

    private func transitionContext(
        for session: MonitoredSession,
        event: HookEvent
    ) -> SessionTransition.Context {
        let knownID = session.info.hookSessionID.flatMap { id in
            SessionMatcher.isPlaceholderSessionID(id, source: session.info.profile.id) ? nil : id
        }
        return SessionTransition.Context(
            state: session.state,
            isTurnFinished: session.isTurnFinished,
            finishedTurnID: session.finishedTurnID,
            activeTurnID: session.activeTurnID,
            isSessionEnded: session.hookSessionEndedAt != nil,
            isDifferentSessionID: !event.sessionID.isEmpty && knownID != nil && knownID != event.sessionID
        )
    }

    private func makeHookNativeSession(
        request: HookRequest,
        event: HookEvent,
        resolvedHost: TerminalApp?
    ) -> MonitoredSession? {
        guard CLIProfile.builtins.contains(where: { $0.id == request.source }) else { return nil }
        let effectiveSessionID = event.sessionID.isEmpty
            ? SessionMatcher.placeholderSessionID(
                source: request.source, detail: event.cwd ?? request.tty)
            : event.sessionID
        let info = SessionInfo(
            hookSource: request.source,
            sessionID: effectiveSessionID,
            pid: request.pid,
            tty: request.tty,
            cwd: event.cwd,
            hostBundleID: resolvedHost?.bundleID ?? request.bundleID,
            terminalName: resolvedHost?.displayName
        )
        let session = MonitoredSession(info: info)
        sessions.append(session)
        sortSessions()
        if activeSessionName == nil
            || !sessions.contains(where: { $0.info.id == activeSessionName }) {
            isActiveSessionUserChosen = false
            activeSessionName = session.info.id
        }
        return session
    }

    private func applyHook(
        event: HookEvent,
        outcome: SessionTransition.Outcome,
        to session: MonitoredSession
    ) {
        switch outcome {
        case .ignore:
            return

        case .keepState:
            playContextLimitSoundIfNeeded(event: event, session: session)

        case .startSession:
            session.beginTurn()
            session.currentStep = nil
            session.state = .completed
            playSound(.sessionStart, session.info)

        case .endSession:
            session.currentStep = nil
            session.state = .completed
            session.hookSessionEndedAt = Date()

        case .work:
            playContextLimitSoundIfNeeded(event: event, session: session)
            session.beginTurn(submittedID: event.kind == .userPromptSubmit ? event.turnID : nil)
            updateCurrentStep(event: event, session: session)
            if session.state != .thinking {
                apply(event: .becameThinking, to: session)
            }

        case .complete:
            session.finishTurn(id: event.turnID)
            session.currentStep = nil
            let answer = finalAnswer(event: event, session: session)
            session.lastReply = answer.isEmpty ? nil : answer.joined(separator: " ")
            apply(event: .becameCompleted(preview: answer.isEmpty ? ["応答が完了しました"] : answer),
                  to: session)

        case .repeatCompletion:
            let answer = finalAnswer(event: event, session: session)
            guard session.state == .completed, !answer.isEmpty else { return }
            session.preview = answer
            session.lastReply = answer.joined(separator: " ")

        case .fail:
            session.finishTurn(id: event.turnID)
            session.currentStep = nil
            let detail = (!AppearancePreferences.hidePreviewText ? event.errorDetail : nil)
                ?? "APIエラーでタスクが終了しました"
            apply(event: .becameError(preview: [detail]), to: session)

        case .interrupt:
            session.finishTurn(id: event.turnID)
            session.currentStep = nil
            apply(event: .becameIdle, to: session)
        }
    }

    /// 完了時に表示する返答。フックが本文を持たなければ記録から読み出す。
    private func finalAnswer(event: HookEvent, session: MonitoredSession) -> [String] {
        guard !AppearancePreferences.hidePreviewText else { return [] }
        let inlineAnswer = event.lastAssistantMessage.map { TranscriptReader.normalize($0) } ?? []
        if !inlineAnswer.isEmpty { return inlineAnswer }
        if !session.preview.isEmpty { return session.preview }
        guard let path = event.transcriptPath ?? session.transcriptPath else { return [] }
        return TranscriptReader.latestAssistantText(transcriptPath: path)
    }

    private func updateCurrentStep(event: HookEvent, session: MonitoredSession) {
        if event.kind == .userPromptSubmit {
            session.currentStep = nil
            return
        }
        guard !AppearancePreferences.hidePreviewText else { return }
        switch event.kind {
        case .preToolUse, .postToolUseFailure:
            if let step = event.stepLabel { session.currentStep = step }
        case .subagentStart:
            session.currentStep = "サブエージェント実行中"
        case .subagentStop:
            session.currentStep = "サブエージェント完了"
        default:
            break
        }
    }

    /// コンテキストの逼迫やレート制限を音だけで知らせる（状態は変えない）
    private func playContextLimitSoundIfNeeded(event: HookEvent, session: MonitoredSession) {
        let message = event.notificationMessage?.lowercased() ?? ""
        let isRateLimit = ["rate limit", "レート制限", "limite d"].contains { message.contains($0) }
        guard event.kind == .preCompact || isRateLimit else { return }
        playSound(.contextLimit, session.info)
    }

    /// 完了は次のタスク開始まで保持する。
    func acknowledge(_ session: MonitoredSession) {
        // 監視表示だけなので、通知を開いても状態は変えない。
    }
}

//
//  SessionRules.swift
//  Subghost
//
//  設計書 4: フックイベントによる状態遷移と、セッションの突き合わせ
//
//  フックは重複・順序逆転・欠落がありうる。どのイベントが状態を動かしてよいか、
//  どのセッション宛てかの判断を、I/Oを持たない純粋ロジックとしてここへ隔離する。
//

import Foundation

// MARK: - 状態遷移

nonisolated enum SessionTransition {

    /// 判断に使うセッション側の状態
    struct Context: Equatable {
        var state: AIState
        /// 直近のタスクが終了イベントを受け取り済みか。
        /// `SessionStart` でも `.completed` になるため、stateだけでは区別できない。
        var isTurnFinished: Bool
        /// 終了済みタスクのID（Claudeは prompt_id、Codexは turn_id）
        var finishedTurnID: String?
        /// 直近に送信されたタスクのID
        var activeTurnID: String?
        /// `SessionEnd` を受け取り済みか
        var isSessionEnded: Bool
        /// イベントのsession_idが、セッションが今持つものと食い違うか
        var isDifferentSessionID: Bool
    }

    enum Outcome: Equatable {
        /// 状態に影響しない、または遅れて届いたイベント。
        case ignore
        /// 状態は変えないが、補助情報（音など）だけを扱う
        case keepState
        case startSession
        case endSession
        case work
        case complete
        /// 同じタスクの完了が重ねて届いた。返答だけ更新し、通知はしない。
        case repeatCompletion
        case fail
        case interrupt
    }

    static func outcome(for event: HookEvent, in context: Context) -> Outcome {
        switch event.kind {
        case .sessionStart:
            return sessionStartOutcome(for: event, in: context)
        case .sessionEnd:
            // /clear 後に届いた、古いsession_idの終了で新しい会話を閉じない
            return context.isDifferentSessionID ? .ignore : .endSession

        // CLIが実行前にフックの終了を待つため、完了後に届けば作業の再開とみなせる。
        // Stopフックが継続を指示した場合は、同じタスクIDのまま再開する。
        case .userPromptSubmit, .preToolUse, .permissionRequest, .subagentStart:
            return .work

        case .postToolUse, .postToolUseFailure, .subagentStop:
            return trailingOutcome(in: context)
        case .notification:
            // 入力待ちや認証完了などの通知は、作業中である根拠にならない
            guard event.isAttentionRequest else { return .keepState }
            return trailingOutcome(in: context) == .work ? .work : .keepState
        case .preCompact, .postCompact:
            // 圧縮は手動でも起きるため、作業中である根拠にならない
            return .keepState

        case .stop:
            return isSameFinishedTurn(event, context) ? .repeatCompletion : .complete
        case .stopFailure:
            return isSameFinishedTurn(event, context) ? .ignore : .fail
        case .interrupt:
            return interruptOutcome(for: event, in: context)
        }
    }

    /// 終了扱いのセッションを再び生かしてよい結果か
    static func revivesSession(_ outcome: Outcome) -> Bool {
        outcome == .work || outcome == .startSession
    }

    private static func sessionStartOutcome(for event: HookEvent, in context: Context) -> Outcome {
        switch event.sessionStartSource {
        case "compact":
            // 圧縮は作業の途中でも起きる
            return .ignore
        case "startup", "new":
            // 起動は会話の先頭でしか起きない。同じ会話が作業中なら遅れて届いたもの。
            let isLate = context.state == .thinking && !context.isDifferentSessionID
            return isLate ? .ignore : .startSession
        default:
            return .startSession
        }
    }

    /// 作業の後に続くイベント。タスクの終了に追い越されることがあるため、
    /// 終わったタスクを作業中へ戻す根拠にはしない。
    private static func trailingOutcome(in context: Context) -> Outcome {
        let isLate = context.isTurnFinished || context.isSessionEnded || context.isDifferentSessionID
        return isLate ? .ignore : .work
    }

    private static func interruptOutcome(for event: HookEvent, in context: Context) -> Outcome {
        guard context.state == .thinking else { return .ignore }
        // 次の指示を送った後に届いた、前のタスクの中断では止めない
        if let turnID = event.turnID, let active = context.activeTurnID, turnID != active { return .ignore }
        return .interrupt
    }

    private static func isSameFinishedTurn(_ event: HookEvent, _ context: Context) -> Bool {
        guard context.isTurnFinished, !context.isDifferentSessionID else { return false }
        guard let turnID = event.turnID, let finished = context.finishedTurnID else { return true }
        return turnID == finished
    }
}

// MARK: - セッションの突き合わせ

nonisolated enum SessionMatcher {

    struct Query {
        var source: String
        var sessionID: String
        var pid: Int32?
        var tty: String?
        var workingDirectory: String?
    }

    /// 宛先のセッションを返す。確信が持てなければ nil（新しいセッションとして扱う）。
    ///
    /// 誤って別タブへ合流させると、完了の誤報や誤ったタブへの移動につながる。
    /// PIDが食い違う候補は、TTYやフォルダが同じでも選ばない。
    static func match(
        _ query: Query,
        in sessions: [SessionInfo],
        isProcessAlive: (Int32) -> Bool
    ) -> SessionInfo? {
        let candidates = sessions.filter { $0.profile.id == query.source }

        // 同じプロセスなら、/clear や /resume でsession_idが変わっても同じセッション
        if let pid = query.pid, let match = candidates.first(where: { $0.pid == pid }) {
            return match
        }

        if !query.sessionID.isEmpty {
            let sameID = candidates.filter { $0.hookSessionID == query.sessionID }
            guard query.pid != nil else {
                if let match = sameID.first(where: { $0.tty == query.tty }) ?? sameID.first {
                    return match
                }
                return fallbackMatch(query, in: candidates)
            }
            // 元のプロセスが終了していれば、別プロセスで再開された会話とみなす。
            // 生きていれば同じ会話を2か所で開いているので、別のセッションにする。
            if let match = sameID.first(where: { $0.pid <= 0 || !isProcessAlive($0.pid) }) {
                return match
            }
            if !sameID.isEmpty { return nil }
        }
        return fallbackMatch(query, in: candidates)
    }

    private static func fallbackMatch(_ query: Query, in candidates: [SessionInfo]) -> SessionInfo? {
        let compatible = candidates.filter { query.pid == nil || $0.pid <= 0 }

        if let tty = query.tty {
            let sameTTY = compatible.filter { $0.tty == tty }
            if sameTTY.count == 1 { return sameTTY[0] }
        }
        if let directory = query.workingDirectory, !directory.isEmpty {
            let sameFolder = compatible.filter {
                $0.workingDirectory == directory
                    && (query.tty == nil || $0.tty.isEmpty)
                    && !hasConflictingSessionID($0, query)
            }
            if sameFolder.count == 1 { return sameFolder[0] }
        }
        return nil
    }

    private static func hasConflictingSessionID(_ info: SessionInfo, _ query: Query) -> Bool {
        guard !query.sessionID.isEmpty, let known = info.hookSessionID, !known.isEmpty else { return false }
        return !isPlaceholderSessionID(known, source: query.source) && known != query.sessionID
    }

    // MARK: 仮のsession_id

    /// session_idを渡さないイベントから作ったセッションに付ける仮のID
    static func placeholderSessionID(source: String, detail: String?) -> String {
        "\(source)+\(detail ?? "unknown")"
    }

    static func isPlaceholderSessionID(_ id: String, source: String) -> Bool {
        id.hasPrefix("\(source)+")
    }
}

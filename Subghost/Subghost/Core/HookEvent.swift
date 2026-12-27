//
//  HookEvent.swift
//  Subghost
//
//  設計書 追補: フック方式
//
//  Claude Codeのフックが標準入力へ渡すJSONを解釈する。
//  仕様変更に耐えるため、未知のフィールドや形が違う場合は
//  「解釈できない」として素通し（CLI本来の挙動）に倒す。
//

import Foundation

// MARK: - イベント種別

nonisolated enum HookEventKind: String, CaseIterable, Sendable {
    case sessionStart = "SessionStart"
    case sessionEnd = "SessionEnd"
    case userPromptSubmit = "UserPromptSubmit"
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case postToolUseFailure = "PostToolUseFailure"
    case notification = "Notification"
    case permissionRequest = "PermissionRequest"
    case stop = "Stop"
    case stopFailure = "StopFailure"
    case interrupt = "Interrupt"
    case subagentStop = "SubagentStop"
    case preCompact = "PreCompact"   // コンテキストが逼迫し圧縮が始まる
    case postCompact = "PostCompact"
    case subagentStart = "SubagentStart"

    /// このイベントが表すセッション状態。nilなら状態を変えない。
    var resultingState: AIState? {
        switch self {
        case .sessionStart, .sessionEnd: return .completed
        case .userPromptSubmit, .preToolUse, .postToolUse, .postToolUseFailure: return .thinking
        // サブエージェントが終わっても親はまだ作業中
        case .subagentStart, .subagentStop: return .thinking
        // 圧縮は処理の一部なので状態は変えない
        case .preCompact, .postCompact: return nil
        case .notification, .permissionRequest: return .thinking
        case .stop: return .completed
        case .stopFailure: return .error
        case .interrupt: return .idle
        }
    }

    /// CLIによって表記が揺れる（PascalCase / snake_case / 各CLI固有イベント名）ため、
    /// 正規化して解釈する。
    init?(normalizing raw: String) {
        if let exact = HookEventKind(rawValue: raw) {
            self = exact
            return
        }
        // "permission_request" や各CLIの固有イベント名も受け付ける
        let flattened = raw.replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        switch flattened {
        case "beforetool", "beforetoolselection":
            self = .preToolUse
            return
        case "aftertool", "aftermodel", "postinvocation":
            self = .postToolUse
            return
        case "beforeagent", "preinvocation", "userpromptsubmitted":
            self = .userPromptSubmit
            return
        case "afteragent", "agentstop":
            self = .stop
            return
        case "startup":
            self = .sessionStart
            return
        case "exit":
            self = .sessionEnd
            return
        default:
            guard let match = HookEventKind.allCases.first(where: {
                $0.rawValue.lowercased() == flattened
            }) else { return nil }
            self = match
        }
    }

    /// 監視専用のため、CLIを待たせるイベントはない。
    var isBlocking: Bool { false }
}

// MARK: - イベント

nonisolated struct HookEvent: Sendable, Equatable {
    let kind: HookEventKind
    let sessionID: String
    let cwd: String?
    /// セッション記録(JSONL)のパス。プレビューを明示的に有効にした場合だけ読む。
    let transcriptPath: String?
    /// UserPromptSubmitに直接含まれる入力本文。CLIやバージョンによっては
    /// transcript_pathより早く、または確実に取得できる。
    let prompt: String?
    /// Stopイベントが直接渡す最新のAI返答。Codexはtranscript_pathと合わせて
    /// 提供するが、書き込み完了前でもポップアップへ即座に出せるよう利用する。
    let lastAssistantMessage: String?
    /// PreToolUse / PostToolUse 等のツール名（正規化済み）
    let toolName: String?
    /// 作業ステップの短い日本語ラベル（例: "編集 · HookEvent.swift", "テスト · swift test"）
    let stepLabel: String?
    /// StopFailure のエラー詳細（APIエラー種別やメッセージ）
    let errorDetail: String?
    /// Notification のメッセージ本文（レート制限警告等の判定に使う）
    let notificationMessage: String?

    /// タスク1往復の識別子（Claudeは prompt_id、Codexは turn_id）。無いCLIもある。
    let turnID: String?
    /// SessionStart の発生理由（"startup" / "resume" / "clear" / "compact" など）
    let sessionStartSource: String?
    /// Notification の種別（"permission_prompt" / "idle_prompt" など）
    let notificationType: String?

    /// 作業の途中で、ユーザーの判断を待っていることを示す通知か
    var isAttentionRequest: Bool {
        guard kind == .notification, let notificationType else { return false }
        return Self.attentionNotificationTypes.contains(notificationType)
    }

    private static let attentionNotificationTypes: Set<String> = [
        "permission_prompt", "elicitation_dialog", "elicitation_url_dialog", "ToolPermission",
    ]

    /// 作業ディレクトリ名（表示用）
    var projectName: String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }
}

// MARK: - 解釈

nonisolated enum HookEventDecoder {

    /// フックのJSONを解釈する。解釈できなければ nil。
    static func decode(
        _ data: Data,
        fallbackEventName: String? = nil,
        fallbackSessionID: String? = nil,
        fallbackCwd: String? = nil
    ) -> HookEvent? {
        let dict: [String: Any]
        if data.isEmpty {
            guard fallbackEventName != nil else { return nil }
            dict = [:]
        } else {
            guard let object = try? JSONSerialization.jsonObject(with: data),
                  let parsed = object as? [String: Any]
            else { return nil }
            dict = parsed
        }

        guard let rawName = Self.eventName(in: dict) ?? fallbackEventName,
              let namedKind = HookEventKind(normalizing: rawName)
        else { return nil }
        let kind = Self.refinedKind(namedKind, in: dict)

        let toolName = Self.toolName(in: dict)
        let toolInput = Self.toolInput(in: dict)
        let stepLabel: String? = switch kind {
        case .preToolUse:
            toolName.map { Self.stepLabel(tool: $0, input: toolInput) }
        case .postToolUseFailure:
            toolName.map { "失敗（再試行中） · \($0)" } ?? "ツール失敗（継続中）"
        default:
            nil
        }

        return HookEvent(
            kind: kind,
            sessionID: Self.sessionID(in: dict, fallback: fallbackSessionID),
            cwd: Self.cwd(in: dict, fallback: fallbackCwd),
            transcriptPath: Self.transcriptPath(in: dict),
            prompt: kind == .userPromptSubmit ? Self.prompt(in: dict).map { SecretMasker.mask($0) } : nil,
            lastAssistantMessage: (kind == .stop || kind == .subagentStop || kind == .stopFailure)
                ? Self.lastAssistantMessage(in: dict, includeMessageFallback: kind == .stop)
                    .map { SecretMasker.mask($0) }
                : nil,
            toolName: toolName,
            stepLabel: stepLabel,
            errorDetail: kind == .stopFailure ? Self.stopFailureDetail(in: dict) : nil,
            notificationMessage: kind == .notification ? Self.oneLine(dict["message"] as? String) : nil,
            turnID: Self.firstString(in: dict, keys: ["prompt_id", "turn_id"]),
            sessionStartSource: kind == .sessionStart ? Self.firstString(in: dict, keys: ["source"]) : nil,
            notificationType: kind == .notification
                ? Self.firstString(in: dict, keys: ["notification_type", "notificationType"]) : nil
        )
    }

    /// Antigravityは中断や失敗も `Stop` で知らせるため、終了理由から種別を決め直す。
    private static func refinedKind(_ kind: HookEventKind, in dict: [String: Any]) -> HookEventKind {
        guard kind == .stop else { return kind }
        switch dict["terminationReason"] as? String {
        case "ERROR": return .stopFailure
        case "USER_CANCELED": return .interrupt
        default: return kind
        }
    }

    private static func firstString(in dict: [String: Any], keys: [String]) -> String? {
        keys.lazy.compactMap { dict[$0] as? String }.first { !$0.isEmpty }
    }

    private static func sessionID(in dict: [String: Any], fallback: String?) -> String {
        for key in ["session_id", "conversationId", "conversation_id", "sessionId", "GEMINI_SESSION_ID"] {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        if let fallback, !fallback.isEmpty { return fallback }
        return ""
    }

    private static func cwd(in dict: [String: Any], fallback: String?) -> String? {
        for key in ["cwd", "workdir", "workingDirectory"] {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        for arrayKey in ["workspacePaths", "workspace_roots"] {
            if let paths = dict[arrayKey] as? [String],
               let first = paths.first(where: { !$0.isEmpty }) {
                return first
            }
        }
        if let fallback, !fallback.isEmpty { return fallback }
        return nil
    }

    private static func transcriptPath(in dict: [String: Any]) -> String? {
        for key in ["transcript_path", "transcriptPath", "rollout_path", "rolloutPath"] {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func prompt(in dict: [String: Any]) -> String? {
        // Claude Codeはprompt、Codexやラッパーはuser_prompt/messageを使うことがある。
        for key in ["prompt", "user_prompt", "userPrompt", "message"] {
            if let value = dict[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return nil
    }

    private static func lastAssistantMessage(
        in dict: [String: Any],
        includeMessageFallback: Bool = false
    ) -> String? {
        // prompt_response はGemini CLIの AfterAgent が渡す返答本文
        var keys = ["last_assistant_message", "lastAssistantMessage", "assistant_message", "prompt_response"]
        if includeMessageFallback { keys.append("message") }
        for key in keys {
            if let value = dict[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return nil
    }

    private static func toolName(in dict: [String: Any]) -> String? {
        for key in ["tool_name", "toolName", "tool"] {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        if let toolCall = dict["toolCall"] as? [String: Any],
           let value = toolCall["name"] as? String, !value.isEmpty {
            return value
        }
        return nil
    }

    private static func toolInput(in dict: [String: Any]) -> [String: Any] {
        var raw = (dict["tool_input"] as? [String: Any])
            ?? (dict["toolArgs"] as? [String: Any])
            ?? ((dict["toolCall"] as? [String: Any])?["args"] as? [String: Any])
            ?? [:]
        // Antigravity 等が使う PascalCase キーを正規化する
        let aliases: [(String, String)] = [
            ("CommandLine", "command"),
            ("FilePath", "file_path"),
            ("TargetFile", "file_path"),
            ("Path", "path"),
            ("SearchPath", "path"),
            ("Url", "url"),
            ("Query", "query"),
            ("Pattern", "pattern"),
        ]
        for (source, dest) in aliases where raw[dest] == nil {
            if let value = raw[source] { raw[dest] = value }
        }
        return raw
    }

    /// ツール名と引数から、ノッチ用の簡潔な1行ステップ文字列を組み立てる
    static func stepLabel(tool: String, input: [String: Any]) -> String {
        let lower = tool.lowercased()
        let baseLabel: String
        switch lower {
        case "bash", "run_command", "shell":
            if let cmd = input["command"] as? String, let summary = oneLine(cmd, maxLength: 60) {
                return "\(bashVerb(cmd)) · \(summary)"
            }
            return "実行"
        case "read", "read_file", "view_file":
            baseLabel = "読込"
        case "write", "write_file", "write_to_file":
            baseLabel = "作成"
        case "edit", "multiedit", "edit_file", "replace_file_content", "multi_replace_file_content":
            baseLabel = "編集"
        case "apply_patch":
            if let patch = input["command"] as? String ?? input["patch"] as? String {
                for line in patch.split(separator: "\n") {
                    for prefix in ["*** Update File: ", "*** Add File: ", "*** Delete File: "] {
                        if line.hasPrefix(prefix) {
                            let path = String(line.dropFirst(prefix.count))
                            return "編集 · \((path as NSString).lastPathComponent)"
                        }
                    }
                }
            }
            return "編集"
        case "glob", "grep", "grep_search", "find_by_name":
            baseLabel = "検索"
        case "websearch", "search_web":
            baseLabel = "Web検索"
        case "webfetch", "read_url_content":
            baseLabel = "取得"
        case "todowrite", "update_plan", "taskcreate", "taskupdate":
            return "タスク更新"
        case "task", "spawn_agent":
            return "サブエージェント"
        case "askuserquestion", "ask_question":
            baseLabel = "入力待ち"
        default:
            if lower.hasSuffix(":ask_question") {
                baseLabel = "入力待ち"
            } else if tool.hasPrefix("mcp__") {
                let parts = tool.dropFirst(5).components(separatedBy: "__")
                baseLabel = parts.count >= 2
                    ? "\(parts[0]) · \(parts.dropFirst().joined(separator: "__"))"
                    : String(tool.dropFirst(5))
            } else {
                baseLabel = tool
            }
        }

        if lower == "askuserquestion" || lower == "ask_question" || lower.hasSuffix(":ask_question"),
           let questions = input["questions"] as? [[String: Any]],
           let first = questions.first?["question"] as? String,
           let summary = oneLine(first, maxLength: 50) {
            return "\(baseLabel) · \(summary)"
        }
        if let cmd = input["command"] as? String, let summary = oneLine(cmd, maxLength: 60) {
            return "\(baseLabel) · \(summary)"
        }
        if let filePath = (input["file_path"] as? String) ?? (input["path"] as? String),
           !filePath.isEmpty {
            return "\(baseLabel) · \((filePath as NSString).lastPathComponent)"
        }
        if let query = (input["query"] as? String) ?? (input["pattern"] as? String) ?? (input["url"] as? String),
           let summary = oneLine(query, maxLength: 60) {
            return "\(baseLabel) · \(summary)"
        }
        return baseLabel
    }

    static func bashVerb(_ command: String) -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = trimmed.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        switch first {
        case "cat", "bat", "head", "tail", "less", "more", "nl":
            return "読込"
        case "rg", "grep", "find", "fd", "ls", "tree", "wc":
            return "検索"
        default:
            break
        }
        let testRunners = [
            "pytest", "vitest", "jest", "npm test", "npm run test",
            "cargo test", "go test", "swift test", "make test",
            "xcodebuild", "unittest",
        ]
        if testRunners.contains(where: { trimmed.contains($0) }) { return "テスト" }
        return "実行"
    }

    /// StopFailure フックから、利用者に伝わるエラー原因を取り出す。
    static func stopFailureDetail(in payload: [String: Any]) -> String? {
        for key in ["error_message", "error_details", "message"] {
            if let text = payload[key] as? String, let detail = oneLine(text, maxLength: 140) {
                return detail
            }
        }
        if let error = payload["error"] as? [String: Any],
           let text = error["message"] as? String,
           let detail = oneLine(text, maxLength: 140) {
            return detail
        }
        let kind = (payload["error_type"] as? String) ?? (payload["error"] as? String) ?? ""
        switch kind {
        case "rate_limit":
            return "レート制限に達しました。時間をおいて再試行してください"
        case "overloaded":
            return "API が混み合っています。少し待ってから再試行してください"
        case "authentication_failed", "oauth_org_not_allowed":
            return "認証エラーが発生しました。ログイン状態または API キーを確認してください"
        case "billing_error":
            return "アカウントの請求・残高に関するエラーが発生しました"
        case "server_error":
            return "サーバー側でエラーが発生しました。時間をおいて再試行してください"
        case "max_output_tokens":
            return "出力上限に達したため応答が途中で終了しました"
        case "model_not_found":
            return "指定されたモデルを利用できません"
        default:
            if let last = payload["last_assistant_message"] as? String,
               last.range(of: "error", options: .caseInsensitive) != nil,
               let detail = oneLine(last, maxLength: 140) {
                return detail
            }
            if kind.count > 3, Int(kind) == nil, kind != "unknown" {
                return SecretMasker.mask(kind)
            }
            return nil
        }
    }

    private static func oneLine(_ text: String?, maxLength: Int = 120) -> String? {
        guard let text else { return nil }
        // 切り詰めた後ではキーの形が崩れるため、先に伏せる
        let flat = SecretMasker.mask(text)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !flat.isEmpty else { return nil }
        return flat.count > maxLength ? String(flat.prefix(maxLength)) + "…" : flat
    }

    /// イベント名のキーはCLIによって異なるため、候補を順に探す
    static func eventName(in dict: [String: Any]) -> String? {
        let candidateKeys = ["hook_event_name", "hookEventName", "hook_event", "event_name", "event"]
        for key in candidateKeys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }
}

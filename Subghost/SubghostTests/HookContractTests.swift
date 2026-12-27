//
//  HookContractTests.swift
//  SubghostTests
//
//  対応CLIのフック仕様に対する契約テスト。
//  ペイロードは公式資料（2026-12-27 参照）の項目表から組み立てたもので、実機の記録ではない。
//  出典と確認したバージョンは 詳細設計書.md の「5.1 互換性」にまとめる。
//

import Foundation
import Testing
@testable import Subghost

/// 登録イベント1つ分の期待値
struct HookContract: Sendable, CustomTestStringConvertible {
    let target: HookTarget
    let event: String
    let kind: HookEventKind
    /// 作業中のセッションが受け取った後の状態
    let stateAfter: AIState
    let json: String

    var testDescription: String { "\(target.rawValue):\(event)" }

    var payload: [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]) ?? [:]
    }

    static let sessionID = "contract-session"

    private static func make(
        _ target: HookTarget, _ event: String, _ kind: HookEventKind, _ stateAfter: AIState, _ fields: String = ""
    ) -> HookContract {
        let extra = fields.isEmpty ? "" : ", " + fields
        let common: String
        switch target {
        case .claude, .codex, .gemini:
            common = #""session_id": "contract-session", "cwd": "/tmp/contract", "transcript_path": "/nonexistent/t.jsonl", "hook_event_name": "\#(event)""#
        case .copilot:
            // camelCaseのイベント名で登録すると、イベント名を含まない形式で届く
            common = #""sessionId": "contract-session", "timestamp": 1798300800000, "cwd": "/tmp/contract""#
        case .antigravity:
            common = #""conversationId": "contract-session", "workspacePaths": ["/tmp/contract"], "cwd": "/tmp/contract", "hookEventName": "\#(event)""#
        }
        return HookContract(
            target: target, event: event, kind: kind, stateAfter: stateAfter, json: "{\(common)\(extra)}")
    }

    static let all: [HookContract] = claude + codex + gemini + antigravity + copilot

    private static let tool = #""prompt_id": "p1", "tool_name": "Bash", "tool_input": {"command": "ls"}"#

    static let claude: [HookContract] = [
        make(.claude, "SessionStart", .sessionStart, .thinking, #""source": "compact""#),
        make(.claude, "SessionEnd", .sessionEnd, .completed, #""reason": "prompt_input_exit""#),
        make(.claude, "UserPromptSubmit", .userPromptSubmit, .thinking, #""prompt_id": "p1", "prompt": "依頼""#),
        make(.claude, "PreToolUse", .preToolUse, .thinking, tool),
        make(.claude, "PostToolUse", .postToolUse, .thinking, tool),
        make(.claude, "PostToolUseFailure", .postToolUseFailure, .thinking, tool),
        make(.claude, "Notification", .notification, .thinking,
             #""message": "Claude needs your permission", "notification_type": "permission_prompt""#),
        make(.claude, "SubagentStart", .subagentStart, .thinking, #""agent_id": "a1", "agent_type": "Explore""#),
        make(.claude, "SubagentStop", .subagentStop, .thinking, #""agent_id": "a1", "agent_type": "Explore""#),
        make(.claude, "Stop", .stop, .completed,
             #""prompt_id": "p1", "stop_hook_active": false, "last_assistant_message": "返答""#),
        make(.claude, "StopFailure", .stopFailure, .error, #""error": "rate_limit""#),
        make(.claude, "Interrupt", .interrupt, .idle, #""prompt_id": "p1""#),
        make(.claude, "PreCompact", .preCompact, .thinking, #""trigger": "auto""#),
    ]

    private static let codexTool = #""turn_id": "t1", "tool_name": "Bash", "tool_use_id": "u1", "tool_input": {"command": "ls"}"#

    static let codex: [HookContract] = [
        make(.codex, "SessionStart", .sessionStart, .thinking, #""source": "compact""#),
        make(.codex, "SessionEnd", .sessionEnd, .completed, #""reason": "other""#),
        make(.codex, "UserPromptSubmit", .userPromptSubmit, .thinking, #""turn_id": "t1", "prompt": "依頼""#),
        make(.codex, "PreToolUse", .preToolUse, .thinking, codexTool),
        make(.codex, "PermissionRequest", .permissionRequest, .thinking, codexTool),
        make(.codex, "PostToolUse", .postToolUse, .thinking, codexTool),
        make(.codex, "PreCompact", .preCompact, .thinking, #""turn_id": "t1", "trigger": "auto""#),
        make(.codex, "PostCompact", .postCompact, .thinking, #""turn_id": "t1", "trigger": "auto""#),
        make(.codex, "SubagentStart", .subagentStart, .thinking, #""turn_id": "t1", "agent_id": "a1""#),
        make(.codex, "SubagentStop", .subagentStop, .thinking, #""turn_id": "t1", "agent_id": "a1""#),
        make(.codex, "Stop", .stop, .completed, #""turn_id": "t1", "last_assistant_message": "返答""#),
        make(.codex, "Interrupt", .interrupt, .idle, #""turn_id": "t1""#),
    ]

    static let gemini: [HookContract] = [
        make(.gemini, "SessionStart", .sessionStart, .completed, #""source": "resume""#),
        make(.gemini, "SessionEnd", .sessionEnd, .completed, #""reason": "exit""#),
        make(.gemini, "BeforeAgent", .userPromptSubmit, .thinking, #""prompt": "依頼""#),
        make(.gemini, "BeforeTool", .preToolUse, .thinking,
             #""tool_name": "run_shell_command", "tool_input": {"command": "ls"}"#),
        make(.gemini, "AfterTool", .postToolUse, .thinking,
             #""tool_name": "run_shell_command", "tool_input": {"command": "ls"}"#),
        make(.gemini, "AfterAgent", .stop, .completed,
             #""prompt": "依頼", "prompt_response": "返答", "stop_hook_active": false"#),
    ]

    private static let agyTool = #""toolCall": {"id": "c1", "name": "run_command", "args": {"CommandLine": "ls"}}, "stepIdx": 1"#

    static let antigravity: [HookContract] = [
        make(.antigravity, "PreInvocation", .userPromptSubmit, .thinking, #""invocationNum": 0"#),
        make(.antigravity, "PreToolUse", .preToolUse, .thinking, agyTool),
        make(.antigravity, "PostToolUse", .postToolUse, .thinking, agyTool),
        make(.antigravity, "PostInvocation", .postToolUse, .thinking, #""invocationNum": 0"#),
        make(.antigravity, "Stop", .stop, .completed, #""terminationReason": "NO_TOOL_CALL", "fullyIdle": true"#),
    ]

    static let copilot: [HookContract] = [
        make(.copilot, "sessionStart", .sessionStart, .completed, #""source": "resume""#),
        make(.copilot, "userPromptSubmitted", .userPromptSubmit, .thinking, #""prompt": "依頼""#),
        make(.copilot, "preToolUse", .preToolUse, .thinking, #""toolName": "bash", "toolArgs": {"command": "ls"}"#),
        make(.copilot, "permissionRequest", .permissionRequest, .thinking),
        make(.copilot, "postToolUse", .postToolUse, .thinking, #""toolName": "bash", "toolArgs": {"command": "ls"}"#),
        make(.copilot, "agentStop", .stop, .completed, #""stopReason": "end_turn", "stop_hook_active": false"#),
        make(.copilot, "sessionEnd", .sessionEnd, .completed, #""reason": "user_exit""#),
        make(.copilot, "notification", .notification, .thinking,
             #""message": "Permission needed", "notification_type": "permission_prompt""#),
    ]
}

@MainActor
struct HookContractTests {

    /// ブリッジがイベント名を引数で受け取り、ヘッダで添えるCLIか
    private func bridgeEventName(for contract: HookContract) -> String? {
        switch contract.target {
        case .claude, .codex: return nil
        case .gemini, .antigravity, .copilot: return contract.target.canonicalEventName(for: contract.event)
        }
    }

    @Test(arguments: HookTarget.allCases)
    func 登録する全イベントに契約がある(target: HookTarget) {
        let covered = HookContract.all.filter { $0.target == target }.map(\.event)
        #expect(Set(covered) == Set(target.events))
        #expect(covered.count == target.events.count)
    }

    @Test(arguments: HookContract.all)
    func 資料どおりの入力を解釈できる(contract: HookContract) throws {
        let event = try #require(HookEventDecoder.decode(
            Data(contract.json.utf8), fallbackEventName: bridgeEventName(for: contract)))
        #expect(event.kind == contract.kind)
        #expect(event.sessionID == HookContract.sessionID)
        #expect(event.cwd == "/tmp/contract")
    }

    @Test(arguments: HookContract.all)
    func 作業中のセッションが期待どおりに遷移する(contract: HookContract) async throws {
        let harness = WatcherHarness(source: contract.target.rawValue)
        await harness.send("UserPromptSubmit", sessionID: HookContract.sessionID)
        await harness.send(payload: contract.payload, fallbackEvent: bridgeEventName(for: contract))
        #expect(harness.watcher.sessions.count == 1)
        #expect(harness.watcher.sessions.first?.state == contract.stateAfter)
    }

    @Test func Antigravityの終了理由を完了と区別する() {
        func kind(_ reason: String) -> HookEventKind? {
            HookEventDecoder.decode(Data(
                #"{"hookEventName": "Stop", "conversationId": "c", "terminationReason": "\#(reason)"}"#.utf8))?.kind
        }
        #expect(kind("USER_CANCELED") == .interrupt)
        #expect(kind("ERROR") == .stopFailure)
        #expect(kind("NO_TOOL_CALL") == .stop)
    }

    @Test func GeminiのAfterAgentから返答を取り出す() {
        let event = HookEventDecoder.decode(Data(
            #"{"hook_event_name": "AfterAgent", "session_id": "g", "prompt_response": "返答本文"}"#.utf8))
        #expect(event?.lastAssistantMessage == "返答本文")
    }
}

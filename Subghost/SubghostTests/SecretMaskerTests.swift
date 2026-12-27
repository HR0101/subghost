//
//  SecretMaskerTests.swift
//  SubghostTests
//
//  本文から機密情報を取り除く処理のテスト。
//  値はすべて架空のもの。公開リポジトリの検査で本物と誤認されないよう、分割して組み立てる。
//

import Foundation
import Testing
@testable import Subghost

struct SecretMaskerTests {
    private static let mark = SecretMasker.replacement
    private static let body = "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6"

    private static let keys: [String] = [
        ["sk-", "ant-api03-", body],
        ["sk-", "proj-", body],
        ["sk_", "live_", body],
        ["AKIA", "ABCDEFGHIJKLMNOP"],
        ["AIza", body],
        ["ghp", "_", body],
        ["github", "_pat_", body],
        ["glpat", "-", body],
        ["xoxb", "-1234567890-", body],
        ["hf", "_", body],
        ["npm", "_", body],
        ["eyJ", "hbGciOiJIUzI1NiJ9.eyJ", "zdWIiOiIxMjM0In0.abc-DEF_123"],
    ].map { $0.joined() }

    @Test(arguments: keys)
    func 発行元の決まったキーを伏せる(key: String) {
        #expect(SecretMasker.mask("キーは「\(key)」です") == "キーは「\(Self.mark)」です")
    }

    @Test func エラー文に残るキーの断片も伏せる() {
        let text = "Incorrect API key provided: sk-proj-********ab12. Check your key."
        #expect(SecretMasker.mask(text) == "Incorrect API key provided: \(Self.mark). Check your key.")
    }

    @Test func 秘密鍵は終わりの行が無くても伏せる() {
        let begin = "-----BEGIN " + "OPENSSH PRIVATE KEY-----"
        let end = "-----END " + "OPENSSH PRIVATE KEY-----"
        #expect(SecretMasker.mask("前\n\(begin)\nabc\ndef\n\(end)\n後") == "前\n\(Self.mark)\n後")
        #expect(SecretMasker.mask("前\n\(begin)\nabc\ndef") == "前\n\(Self.mark)")
    }

    @Test(arguments: [
        ("export DB_PASSWORD=correcthorse", "export DB_PASSWORD=\(mark)"),
        (#"{"api_key": "abcdefgh"}"#, #"{"api_key": "\#(mark)"}"#),
        ("password: hunter2", "password: \(mark)"),
        ("パスワードは hunter2x です", "パスワードは \(mark) です"),
        ("postgres://app:p4ssw0rd@db.example/main", "postgres://app:\(mark)@db.example/main"),
        ("Authorization: Bearer abcdefghijklmnop", "Authorization: Bearer \(mark)"),
        ("tool --token abcd1234 --verbose", "tool --token \(mark) --verbose"),
        ("curl -u admin:s3cret https://example.com", "curl -u admin:\(mark) https://example.com"),
        ("https://example.com/?access_token=abc123def&x=1", "https://example.com/?access_token=\(mark)"),
    ])
    func 名前から分かる値を伏せる(input: String, expected: String) {
        #expect(SecretMasker.mask(input) == expected)
    }

    @Test(arguments: [
        "git show 9b1cc49ec027d6dadacebf2d4be1534b86194b19",
        "id: 43438fa2-38cc-4f04-a7cb-c010e9b89295",
        "/Users/me/Projects/subghost/Core/SecretMasker.swift:42",
        "max_tokens=4096",
        "token count: 1234、tokens: 128,000",
        "let token: String",
        "TOKEN=$GITHUB_TOKEN",
        "sk-learn-pipeline-example",
        "パスワードはご自身で設定してください",
        "https://localhost:3000/@scope/package",
        "Basic understanding of tokens",
        "",
    ])
    func 機密ではない文字列は変えない(text: String) {
        #expect(SecretMasker.mask(text) == text)
    }

    @Test func 二度通しても結果が変わらない() {
        let once = SecretMasker.mask("API_KEY=abcdef123456 と password: hunter2")
        #expect(SecretMasker.mask(once) == once)
    }

    // MARK: - 本文の入口

    private func decode(_ payload: [String: Any]) throws -> HookEvent {
        try #require(HookEventDecoder.decode(JSONSerialization.data(withJSONObject: payload)))
    }

    @Test func フックが渡す本文から伏せる() throws {
        let key = "sk-" + "ant-api03-" + Self.body
        let prompt = try decode(["hook_event_name": "UserPromptSubmit", "session_id": "s", "prompt": "使って \(key)"])
        #expect(prompt.prompt == "使って \(Self.mark)")
        let stop = try decode(["hook_event_name": "Stop", "session_id": "s", "last_assistant_message": "鍵は \(key)"])
        #expect(stop.lastAssistantMessage == "鍵は \(Self.mark)")
        let failure = try decode(["hook_event_name": "StopFailure", "session_id": "s", "error_message": "invalid \(key)"])
        #expect(failure.errorDetail == "invalid \(Self.mark)")
    }

    @Test func 切り詰める位置にあるキーも残さない() throws {
        // 60文字で切り詰められるため、先に伏せないと「sk-ant-…」の先頭が残る
        let command = "echo " + String(repeating: "x", count: 48) + " sk-" + "ant-api03-" + Self.body
        let event = try decode([
            "hook_event_name": "PreToolUse", "session_id": "s", "tool_name": "Bash",
            "tool_input": ["command": command],
        ])
        #expect(event.stepLabel?.contains("sk-") == false)
    }

    @Test func 照合に使う値は変えない() throws {
        let event = try decode([
            "hook_event_name": "Stop", "session_id": "sk-12345678abcd",
            "cwd": "/tmp/token=abc12345", "transcript_path": "/tmp/token=abc12345/t.jsonl",
        ])
        #expect(event.sessionID == "sk-12345678abcd")
        #expect(event.cwd == "/tmp/token=abc12345")
        #expect(event.transcriptPath == "/tmp/token=abc12345/t.jsonl")
    }

    @Test func 会話記録の本文とタスクから伏せる() throws {
        let begin = "-----BEGIN " + "RSA PRIVATE KEY-----"
        let record: [String: Any] = [
            "type": "assistant", "message": ["content": [["type": "text", "text": "結果\n\(begin)\nabc\ndef"]]],
        ]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
        #expect(TranscriptReader.latestAssistantText(inJSONLines: line) == ["結果", Self.mark])

        let task = AITaskItem(id: "1", title: "password: hunter2 を更新", activeForm: "password: hunter2 を更新中")
        #expect(task.title == "password: \(Self.mark) を更新")
        #expect(task.activeForm == "password: \(Self.mark) を更新中")
    }

    @Test func 以前の版で保存した履歴からも取り除く() throws {
        let suite = "SubghostTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let entry = ActivityEntry(
            kind: .completed, sessionTTY: "", sessionPID: 1, agentID: "claude",
            agentName: "Claude Code", sessionName: "token=abc12345", summary: "password: hunter2")
        let original = try JSONEncoder().encode([entry])
        defaults.set(original, forKey: "history")

        let store = ActivityStore(defaults: defaults, storageKey: "history")
        #expect(defaults.data(forKey: "history") == original, "読み込むだけでは書き換えない")
        store.maskStoredSecrets()

        let saved = try JSONDecoder().decode(
            [ActivityEntry].self, from: try #require(defaults.data(forKey: "history")))
        #expect(saved.map(\.summary) == ["password: \(Self.mark)"])
        #expect(saved.map(\.sessionName) == ["token=\(Self.mark)"])
        #expect(saved.first?.id == entry.id)
    }
}

# Subghost

AI CLI のタスク状態をMacのノッチから確認する、SwiftUI製macOS常駐アプリです。

## できること

- フックイベントを受信したAI CLIセッションを自動表示
- 各タスクを `Working`（作業途中）/ `Done`（完了）で表示
- 作業中のツール実行ステップや `/rename` セッション名、APIエラー詳細をノッチへ反映
- タスク完了時にノッチ、macOS通知、サウンドで通知
- 本文表示を許可した場合、CLI本文・送信内容・返答・AIタスクリストをノッチのポップアップで表示
- 対象のターミナル・エディタへ移動（`TERM_PROGRAM` / バンドルID / TTY から自動判定）
- 指定したタスクの完了後にMacをスリープ
- 設定で有効にすると、セッションのタブのメモを [QuickMemo](https://github.com/HR0101/QuickMemo) で開き、一覧にも表示
- ノッチを見失った場合も使えるメニューバーの復旧メニュー

Subghostは監視専用です。プロンプト、承認、質問への回答をCLIへ送信せず、CLIプロセスの終了も行いません。
送信内容はCLIフック、CLI本文・返答・AIタスクリストはフックが示すローカルのセッション記録から読み取ります。端末画面のキャプチャやターミナルマルチプレクサには依存しません。

## 動作環境

- macOS 14 Sonoma以降
- 対応AI CLI（状態監視にはフック連携が必要）

## 対応CLI

| CLI | 状態監視 | フック定義先 |
| --- | --- | --- |
| Claude Code | フック連携で対応 | `~/.claude/settings.json` |
| Codex CLI | フック連携で対応 | `~/.codex/hooks.json` |
| Antigravity | フック連携で対応（非介入素通し） | `~/.gemini/config/hooks.json` |
| Gemini CLI | フック連携で対応（非介入素通し） | `~/.gemini/settings.json` |
| Copilot CLI | フック連携で対応（非介入素通し） | `~/.copilot/hooks/subghost.json` |

## セットアップ

1. Subghostを起動する
2. 設定の「統合」で使用するCLIを有効にする
3. 実行中のCLIを再起動する

各CLIの設定ファイルへSubghost用フックを追記します。既存設定や同じマッチャー内の他ツールフックは保持し、変更前にバックアップを作成します。Subghostが起動していない場合、ブリッジはCLIを待たせず既定の素通し応答だけを行って正常終了します。

現行版はシェル起動設定を変更せず、フック設定だけを監視専用イベントへ更新します。

## 状態の扱い

- タスク開始、ツール実行、承認要求など、終了していないイベントは `Working`
- `Stop` とセッション終了は `Done`
- `StopFailure` は内部ではエラーとして記録し、2状態表示では `Done`
- `Done` は次のタスクが始まるまで保持

承認や質問が発生してもSubghostは回答せず、CLI本来の画面へそのまま委ねます。
本文ポップアップは設定の「会話本文とAIタスクを表示しない」をオフにした場合だけ表示します。タスクリストも会話本文と同じプライバシー設定に従います。

終了フックを取りこぼした場合、誤って完了扱いにせず `Working` を維持します。設定の「統合」にある受信テストと最終受信時刻で疎通を確認できます。

## QuickMemo連携

[QuickMemo](https://github.com/HR0101/QuickMemo) は、ターミナルのタブごとにメモを持つ別アプリです。連携を有効にすると、セッション一覧からそのタブのメモを開けます。

1. QuickMemo 0.4.0以降をインストールする
2. Subghostの設定の「一般」で「セッションのメニューに「メモを開く」を表示」をオンにする
3. 一覧の行の「…」から「メモを開く」を選ぶ

「一覧にメモの内容を表示」もオンにすると、一覧の行にメモの1行目が出ます。行の右側のメモのアイコンを押すと、残りも読めます。表示するのは、QuickMemoが起動している間の、そのタブで開いているページです。一覧を開いたままメモを書き換えた場合は、開き直すと反映されます。

使えるのはGhosttyとターミナル.appのセッションです。iTerm2、WezTerm、Orcaと、`tmux`の中で動くCLIには対応していません。渡す情報は [PRIVACY.md](PRIVACY.md) を参照してください。

## プライバシー

会話本文のプレビューは既定で無効です。この状態では、Subghostはフックに含まれるセッション記録パスから本文やタスクリストを読みません。プレビューを有効にした場合だけ、ローカルの記録末尾を読み、ポップアップと通知に表示します。詳しくは [PRIVACY.md](PRIVACY.md) を参照してください。

Codexの使用量取得も既定で無効です。必要な場合は設定から有効にできます。

以前の版から使っている場合、設定を変えていなければ、どちらも更新前の動作（有効）を引き継ぎます。無効にするには設定を変更してください。

## 常駐時の負荷

表1 改善前後の比較（3回計測した中央値）

| 項目 | 改善前 | 改善後 |
| --- | ---: | ---: |
| 待機中のCPU使用率 | 1.5% | 0.7% |
| 5セッション作業中のCPU使用率 | 16.4% | 1.4% |
| 5セッション作業中の起床回数（毎秒） | 146 | 8 |
| フック1件あたりのCPU時間 | 18.1ミリ秒 | 12.0ミリ秒 |
| 5セッション作業中のメモリ | 21MB | 23MB |

- 計測日と環境: 2026-12-27、Apple M3、macOS 26.7、Releaseビルド
- 改善前はコミット`1625145`。CPU使用率は1コアを100%とし、起動した子プロセス（`ps`）を含みます。画面を合成するシステム側（WindowServer）の負荷は含みません。
- 本文表示は有効、Codexの使用量取得は無効、会話記録は1セッション約400KB以上。待機中と作業中は各16秒、フックは100件を連続して送りました。

## ビルドとテスト

```sh
xcodebuild -project Subghost/Subghost.xcodeproj -scheme Subghost \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Subghost/Subghost.xcodeproj -scheme Subghost \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO \
  -only-testing:SubghostTests test
```

UIテストを含む全テストは、署名できるローカル環境で次を実行します。

```sh
xcodebuild -project Subghost/Subghost.xcodeproj -scheme Subghost \
  -destination 'platform=macOS' test
```

配布前の手順は [RELEASING.md](RELEASING.md) にまとめています。

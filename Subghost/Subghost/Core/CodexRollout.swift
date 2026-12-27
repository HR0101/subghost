//
//  CodexRollout.swift
//  Subghost
//
//  設計書 追補: Codexの使用量取得
//
//  Codexにはstatuslineの仕組みが無く、レート制限はセッション記録(JSONL)の
//  `token_count` イベントにのみ含まれる。記録は日付階層に置かれるため、
//  最も新しいファイルを探して末尾を読む。
//

import Foundation

nonisolated enum CodexRollout {

    static var sessionsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions", isDirectory: true)
    }

    /// 日付階層とISO日時を含むファイル名から、直近のセッション記録を選ぶ。
    /// ファイル時刻APIを使わず、Codexの命名規則どおりの辞書順で比較する。
    static func latestPath(in directory: URL = sessionsDirectory) -> String? {
        newestRollout(in: directory) { _ in true }
    }

    /// 指定されたセッションIDの記録を返す。
    /// 見つからない場合に最新の記録で代用すると、別の会話の本文を表示してしまう。
    static func matchingPath(sessionID: String?, in directory: URL = sessionsDirectory) -> String? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        return newestRollout(in: directory) { $0.contains(sessionID) }
    }

    /// 新しい日付のフォルダから順に降り、最初に条件へ合ったファイルを返す。
    private static func newestRollout(in directory: URL, where matches: (String) -> Bool) -> String? {
        let children = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for child in children.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            if child.pathExtension == "jsonl" {
                if matches(child.lastPathComponent) { return child.path }
            } else if child.hasDirectoryPath,
                      let found = newestRollout(in: child, where: matches) {
                return found
            }
        }
        return nil
    }
}

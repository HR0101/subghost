//
//  SecretMasker.swift
//  Subghost
//
//  表示・通知・履歴へ渡す本文から、APIキーなどの機密情報を取り除く。
//
//  切り詰めや行分割の後では形が崩れて見つけられないため、必ずそれより前に通す。
//  形の決まった値だけを対象とし、コミットIDやパスまで伏せないよう、
//  「長くて不規則な文字列」という理由だけでは伏せない。
//

import Foundation

nonisolated enum SecretMasker {
    static let replacement = "［伏せ字］"

    static func mask(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        return rules.reduce(text) { $1.apply(to: $0) }
    }

    static func mask(_ text: String?) -> String? {
        text.map { mask($0) }
    }

    // MARK: - 規則

    /// 正規表現1つ分の規則。
    /// 値のグループがあればそこだけを、無ければ一致した範囲全体を伏せる。
    private struct Rule: Sendable {
        let expression: NSRegularExpression
        let valueGroup: Int
        /// 前後の文脈から、機密情報ではない値を除外する
        let accepts: @Sendable (_ key: String, _ value: String, _ isQuoted: Bool) -> Bool

        init(
            _ pattern: String,
            options: NSRegularExpression.Options = [],
            valueGroup: Int = 0,
            accepts: @escaping @Sendable (String, String, Bool) -> Bool = { _, _, _ in true }
        ) {
            // パターンは固定の文字列なので、失敗は実装の誤り（単体テストで必ず通る）
            expression = try! NSRegularExpression(pattern: pattern, options: options)
            self.valueGroup = valueGroup
            self.accepts = accepts
        }

        func apply(to text: String) -> String {
            let source = text as NSString
            let matches = expression.matches(in: text, range: NSRange(location: 0, length: source.length))
            guard !matches.isEmpty else { return text }

            let result = NSMutableString(string: source)
            for match in matches.reversed() {
                let range = match.range(at: valueGroup)
                guard range.location != NSNotFound else { continue }
                let lead = source.substring(with: NSRange(
                    location: match.range.location, length: range.location - match.range.location))
                let isQuoted = lead.last.map { "\"'`「".contains($0) } ?? false
                guard accepts(lead, source.substring(with: range), isQuoted) else { continue }
                result.replaceCharacters(in: range, with: SecretMasker.replacement)
            }
            return result as String
        }
    }

    /// 発行元ごとに決まった接頭辞を持つキー
    private static let vendorKeys = [
        // エラー文に出る「sk-proj-****abcd」のような断片も対象にする
        #"(?:sk|rk|pk)[-_](?=[A-Za-z0-9_*•…-]*[0-9*•…])(?:[A-Za-z0-9_*•…-]|\.{2,}){8,}"#,
        #"(?:AKIA|ASIA)[A-Z0-9]{12,}"#,
        #"AIza[A-Za-z0-9_-]{20,}"#,
        #"ya29\.[A-Za-z0-9_-]{16,}"#,
        #"GOCSPX-[A-Za-z0-9_-]{16,}"#,
        #"gh[pousr]_[A-Za-z0-9]{16,}"#,
        #"github_pat_[A-Za-z0-9_]{16,}"#,
        #"glpat-[A-Za-z0-9_-]{16,}"#,
        #"xox[a-z]-[A-Za-z0-9-]{10,}"#,
        #"xapp-[A-Za-z0-9-]{10,}"#,
        #"hf_[A-Za-z0-9]{16,}"#,
        #"npm_[A-Za-z0-9]{20,}"#,
        #"pypi-[A-Za-z0-9_-]{20,}"#,
        #"ntn_[A-Za-z0-9]{20,}"#,
        #"lin_api_[A-Za-z0-9]{16,}"#,
        #"sbp_[A-Za-z0-9]{20,}"#,
        #"dapi[a-f0-9]{32}"#,
        #"SG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}"#,
        #"AGE-SECRET-KEY-1[A-Z0-9]{20,}"#,
        // JWT
        #"eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]+)?"#,
    ]

    private static let secretName =
        #"(?:api[_-]?key|access[_-]?key|secret[_-]?key|private[_-]?key|secret|token|passw(?:or)?d|passphrase|pwd|credentials?)"#

    private static let rules: [Rule] = [
        // 秘密鍵。終わりの行が届いていなくても、始まりから先をすべて伏せる。
        Rule(#"-----BEGIN [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----|\z)"#),
        Rule(#"(?<![A-Za-z0-9])(?:"# + vendorKeys.joined(separator: "|") + ")"),
        // https://利用者:パスワード@ホスト
        Rule(#"://[^\s/:@]{0,64}:([^\s/@]{1,256})@"#, valueGroup: 1),
        Rule(#"\bAuthorization["']?\s{0,3}[:=]\s{0,3}["']?(?:Bearer|Basic|Token)\s+([A-Za-z0-9._~+/=-]{6,})"#,
             options: .caseInsensitive, valueGroup: 1),
        Rule(#"\bBearer\s+([A-Za-z0-9._~+/=-]{12,})"#, options: .caseInsensitive, valueGroup: 1) { _, value, _ in
            value.contains(where: \.isNumber)
        },
        // API_KEY=値、"password": "値"、token: 値
        Rule(secretName + #"["'`]?\s{0,3}(?:=>|:=|[:=])\s{0,3}["'`]?([^\s"'`,;(){}\[\]<>]{6,})"#,
             options: .caseInsensitive, valueGroup: 1, accepts: isLikelySecret),
        // --token 値
        Rule(#"--?[a-z-]{0,20}"# + secretName + #"\s+["']?([^\s"'-][^\s"']{3,})"#,
             options: .caseInsensitive, valueGroup: 1) { _, value, _ in !isReference(value) },
        // curl -u 利用者:パスワード
        Rule(#"(?<!\S)(?:-u|--user)\s+["']?[^\s:"']{1,64}:([^\s"']{3,})"#, valueGroup: 1),
        // パスワードは「値」、APIキー：値
        Rule(#"(?:パスワード|パスフレーズ|APIキー|アクセスキー|シークレット|秘密鍵|トークン)\s{0,3}(?:は|が|[:：=＝])\s{0,3}["'`「]?([\x21\x23-\x26\x28-\x5F\x61-\x7E]{6,})"#,
             valueGroup: 1, accepts: isLikelySecret),
    ]

    // MARK: - 値の判定

    /// 「token: String」や「max_tokens=4096」のような、機密ではない記述を除く。
    @Sendable private static func isLikelySecret(key: String, value: String, isQuoted: Bool) -> Bool {
        guard !isReference(value) else { return false }
        let isPassword = ["pass", "pwd", "パス"].contains { key.lowercased().contains($0) }
        if value.allSatisfy({ $0.isNumber || ".,_".contains($0) }) { return isPassword }
        let name = key.prefix { $0.isLetter || "_-".contains($0) }
        let isEnvironmentStyle = key.contains("=") && !name.isEmpty && name == name.uppercased()
        return isQuoted || isEnvironmentStyle || value.contains(where: \.isNumber)
    }

    /// 値そのものではなく、環境変数などへの参照か
    private static func isReference(_ value: String) -> Bool {
        ["$", "%", "process.env", "os.environ", "env."].contains { value.hasPrefix($0) }
            || value.contains(replacement)
    }
}

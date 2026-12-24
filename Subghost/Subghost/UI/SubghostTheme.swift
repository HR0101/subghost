//
//  SubghostTheme.swift
//  Subghost
//
//  ノッチUIと設定画面で共有する視覚トークンと操作部品。
//  黒いノッチに合わせたマットな面と、ドット絵の状態色を使う。
//

import ConfettiSwiftUI
import SwiftUI

// MARK: - カード階層

enum NotchCardTier {
    case recessed
    case standard
    case elevated
}

// MARK: - 視覚トークン

enum SubghostTheme {

    // MARK: ニュートラル面（ノッチハードウェア / インキ・グラファイト）

    static let bezel = Color.black
    static let surfaceInset = Color(red: 0.043, green: 0.048, blue: 0.059)
    static let surface = Color(red: 0.068, green: 0.073, blue: 0.084)
    static let surfaceRaised = Color(red: 0.094, green: 0.102, blue: 0.122)
    static let surfacePressed = Color(red: 0.128, green: 0.141, blue: 0.168)
    static let hairline = Color.white.opacity(0.08)
    static let hairlineStrong = Color.white.opacity(0.14)

    // MARK: テキスト階層（3ロール）

    static let textPrimary = Color(red: 0.929, green: 0.929, blue: 0.937)
    static let textSecondary = Color(red: 0.701, green: 0.713, blue: 0.749)
    static let textMuted = Color(red: 0.562, green: 0.584, blue: 0.627)

    // MARK: アクセントと調和済みセマンティック色

    nonisolated static let accent = Color(red: 0.369, green: 0.608, blue: 1.0)
    nonisolated static let positive = Color(red: 0.298, green: 0.765, blue: 0.541)
    static let warning = Color(red: 0.898, green: 0.663, blue: 0.235)
    static let negative = Color(red: 0.925, green: 0.357, blue: 0.376)

    static func cardFill(tier: NotchCardTier) -> Color {
        switch tier {
        case .recessed: return surfaceInset
        case .standard: return surface
        case .elevated: return surfaceRaised
        }
    }

    static func cardBorder(accent: Color? = nil, emphasized: Bool = false) -> Color {
        if let accent {
            return accent.opacity(emphasized ? 0.34 : 0.20)
        }
        return emphasized ? hairlineStrong : hairline
    }

    static func color(for state: AIState) -> Color {
        switch state {
        case .idle: return .gray
        case .thinking: return accent
        case .completed: return positive
        case .error: return negative
        }
    }

    static func color(for status: AITaskStatus) -> Color {
        switch status {
        case .pending: return textMuted
        case .inProgress: return accent
        case .completed: return positive
        case .blocked: return warning
        case .cancelled: return negative
        }
    }

    nonisolated static func fallbackAgentColor(for agentID: String) -> Color {
        switch agentID {
        case "claude": return Color(red: 0.851, green: 0.541, blue: 0.424)
        case "codex": return accent
        case "gemini": return Color(red: 0.451, green: 0.690, blue: 0.980)
        case "copilot": return Color(red: 0.620, green: 0.640, blue: 0.720)
        default: return positive
        }
    }

    // MARK: 内側の角丸

    static let radiusCard: CGFloat = 10
    static let radiusControl: CGFloat = 6
    static let radiusMicro: CGFloat = 4

    // MARK: モーション

    static let hoverAnimation: Animation = .timingCurve(0.22, 1, 0.36, 1, duration: 0.14)
    static let pressAnimation: Animation = .timingCurve(0.22, 1, 0.36, 1, duration: 0.10)
}

// MARK: - ノッチカード

private struct NotchCardModifier: ViewModifier {
    let tier: NotchCardTier
    let cornerRadius: CGFloat
    let accent: Color?
    let emphasized: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(shape.fill(SubghostTheme.cardFill(tier: tier)))
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        stops: edgeStops,
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
            }
    }

    private var edgeStops: [Gradient.Stop] {
        if tier == .recessed {
            return [
                .init(color: .black.opacity(0.72), location: 0),
                .init(color: .white.opacity(0.035), location: 0.55),
                .init(color: SubghostTheme.hairline, location: 1),
            ]
        }
        return [
            .init(color: SubghostTheme.cardBorder(accent: accent, emphasized: emphasized || tier == .elevated), location: 0),
            .init(color: SubghostTheme.hairline, location: 0.40),
            .init(color: .white.opacity(0.035), location: 1),
        ]
    }
}

extension View {
    func notchCard(
        tier: NotchCardTier = .standard,
        cornerRadius: CGFloat = SubghostTheme.radiusCard,
        accent: Color? = nil,
        emphasized: Bool = false
    ) -> some View {
        modifier(
            NotchCardModifier(
                tier: tier,
                cornerRadius: cornerRadius,
                accent: accent,
                emphasized: emphasized
            )
        )
    }
}

// MARK: - ゴーストと動作表示

/// ゴーストの周囲にだけ、ドットマトリクスのディスプレイを描く。
struct GhostStageView: View {
    let state: AIState
    var size: CGFloat = 34
    var pixelSize: CGFloat = 3
    var celebrationID: Int?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AppearancePreferences.ghostAnimationEnabledKey) private var ghostAnimation = true
    @State private var celebrationTrigger = 0

    private var canAnimate: Bool { ghostAnimation && !reduceMotion }

    var body: some View {
        let color = SubghostTheme.color(for: state)
        let isLarge = size >= 52
        let tile = RoundedRectangle(cornerRadius: isLarge ? 10 : 7, style: .continuous)
        PixelGhostView(
            state: state,
            pixelSize: pixelSize,
            completionCue: celebrationTrigger,
            waitsForCompletionCue: celebrationID != nil
        )
            .frame(width: size, height: size)
            .background {
                tile.fill(SubghostTheme.surfaceInset)
                tile.fill(color.opacity(0.07))
                PixelGrid(color: color.opacity(isLarge ? 0.20 : 0.14), step: isLarge ? 5 : 4)
                    .clipShape(tile)
            }
            .overlay {
                tile.strokeBorder(color.opacity(0.24), lineWidth: 1)
                if isLarge {
                    PixelFrame()
                        .stroke(color.opacity(0.66), lineWidth: 1)
                        .padding(5)
                }
            }
            .overlay(alignment: .bottom) {
                if state == .completed {
                    Rectangle()
                        .fill(SubghostTheme.positive.opacity(0.84))
                        .frame(width: 12, height: 1)
                }
            }
            .overlay {
                if celebrationID != nil && canAnimate {
                    CompletionConfetti(trigger: $celebrationTrigger)
                }
            }
            .task(id: celebrationID) {
                guard celebrationID != nil, canAnimate else { return }
                // 展開してゴーストが見えてから、弾みと紙吹雪を一緒に再生する。
                try? await Task.sleep(for: .milliseconds(140))
                guard !Task.isCancelled, canAnimate else { return }
                celebrationTrigger &+= 1
            }
            .accessibilityHidden(true)
    }
}

struct PixelGrid: View {
    let color: Color
    var step: CGFloat = 6

    var body: some View {
        Canvas { context, size in
            var dots = Path()
            for y in stride(from: step / 2, to: size.height, by: step) {
                for x in stride(from: step / 2, to: size.width, by: step) {
                    dots.addRect(CGRect(x: floor(x), y: floor(y), width: 1, height: 1))
                }
            }
            context.fill(dots, with: .color(color))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 面積の小さい使用量ゲージを、途切れた四角い目盛りで読む。
struct PixelMeter: View {
    let fraction: Double
    let segments: Int
    let tint: Color
    let track: Color

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Canvas { context, size in
            let count = CGFloat(segments)
            let gap: CGFloat = 1
            let width = max(0, (size.width - (count - 1) * gap) / count)
            let filled = CGFloat(fraction.isFinite ? min(max(fraction, 0), 1) : 0) * count
            let scale = max(displayScale, 1)

            var emptyCells = Path()
            var litCells = Path()
            for index in 0..<segments {
                let x = CGFloat(index) * (width + gap)
                let cellStart = (x * scale).rounded() / scale
                let cellEnd = ((x + width) * scale).rounded() / scale
                emptyCells.addRect(CGRect(x: cellStart, y: 0, width: cellEnd - cellStart, height: size.height))

                let portion = min(max(filled - CGFloat(index), 0), 1)
                let litEnd = min(cellEnd, ((x + width * portion) * scale).rounded() / scale)
                litCells.addRect(CGRect(x: cellStart, y: 0, width: max(0, litEnd - cellStart), height: size.height))
            }
            context.fill(emptyCells, with: .color(track))
            context.fill(litCells, with: .color(tint))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct PixelFrame: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let length: CGFloat = 5
        for x in [rect.minX + 0.5, rect.maxX - 0.5] {
            let horizontal = x < rect.midX ? length : -length
            for y in [rect.minY + 0.5, rect.maxY - 0.5] {
                let vertical = y < rect.midY ? length : -length
                path.move(to: CGPoint(x: x, y: y + vertical))
                path.addLine(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + horizontal, y: y))
            }
        }
        return path
    }
}

/// 完了ポップアップと外観プレビューで、ゴーストの周囲にだけ紙吹雪を出す。
private struct CompletionConfetti: View {
    @Binding var trigger: Int

    var body: some View {
        Color.clear.confettiCannon(
            trigger: $trigger,
            num: 12,
            confettis: [.shape(.square)],
            colors: [SubghostTheme.positive, SubghostTheme.accent, SubghostTheme.warning, .white],
            confettiSize: 4,
            rainHeight: 42,
            opacity: 0.9,
            openingAngle: .degrees(20),
            closingAngle: .degrees(150),
            radius: 28,
            hapticFeedback: false
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 生成中（Working）を示す 3 本の極小ライブ・アクティビティバー。
/// 視差効果を減らす設定またはゴーストアニメーション無効時は静止表示へ切り替える。
struct LiveActivityBars: View {
    var color: Color = SubghostTheme.accent
    var barWidth: CGFloat = 2
    var spacing: CGFloat = 1.5
    var maxHeight: CGFloat = 9
    var animate: Bool = true

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @AppStorage(AppearancePreferences.ghostAnimationEnabledKey) private var ghostAnimation = true

    private var shouldAnimate: Bool {
        animate && !systemReduceMotion && ghostAnimation
    }

    private static let phaseHeights: [[CGFloat]] = [
        [0.35, 0.95, 0.55],
        [0.85, 0.45, 1.00],
        [0.50, 1.00, 0.35],
        [0.95, 0.60, 0.75],
    ]

    private static let staticHeights: [CGFloat] = [0.55, 1.00, 0.70]

    var body: some View {
        Group {
            if shouldAnimate {
                PhaseAnimator([0, 1, 2, 3]) { phase in
                    bars(ratios: Self.phaseHeights[phase])
                } animation: { _ in
                    .easeInOut(duration: 0.24)
                }
            } else {
                bars(ratios: Self.staticHeights)
            }
        }
        .frame(height: maxHeight, alignment: .bottom)
        .accessibilityHidden(true)
    }

    private func bars(ratios: [CGFloat]) -> some View {
        HStack(alignment: .bottom, spacing: spacing) {
            ForEach(0..<3, id: \.self) { index in
                Rectangle()
                    .fill(color)
                    .frame(width: barWidth, height: max(2, maxHeight * ratios[index]))
            }
        }
    }
}

// MARK: - 共通UI部品

/// ショートカットや Esc を示す立体感ある等幅キーキャップ。
struct KeycapView: View {
    let label: String
    var onDarkBackground = true

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SubghostTheme.radiusMicro, style: .continuous)

        Text(label)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(onDarkBackground ? SubghostTheme.textPrimary : Color.primary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background {
                if onDarkBackground {
                    shape.fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.13), Color.white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                } else {
                    shape.fill(Color(nsColor: .controlBackgroundColor))
                }
            }
            .overlay {
                if onDarkBackground {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.22), Color.white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
                } else {
                    shape.strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
                }
            }
            .background(alignment: .bottom) {
                shape
                    .fill(onDarkBackground ? Color.black.opacity(0.68) : Color.black.opacity(0.14))
                    .offset(y: 1.5)
            }
            .padding(.bottom, 1.5)
    }
}

/// ノッチの主ボタン。用途に応じてアクセント色の塗りか薄い色面を使う。
struct NotchPrimaryButtonStyle: ButtonStyle {
    enum Emphasis {
        case accent(Color)
        case tinted(accent: Color?)
    }

    var emphasis: Emphasis = .accent(SubghostTheme.accent)
    var cornerRadius: CGFloat = SubghostTheme.radiusCard

    func makeBody(configuration: Configuration) -> some View {
        NotchPrimaryButtonBody(
            configuration: configuration,
            emphasis: emphasis,
            cornerRadius: cornerRadius
        )
    }
}

private struct NotchPrimaryButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let emphasis: NotchPrimaryButtonStyle.Emphasis
    let cornerRadius: CGFloat
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var foregroundColor: Color {
        switch emphasis {
        case .accent: return Color.white
        case .tinted: return SubghostTheme.textPrimary
        }
    }

    private var fillColor: Color {
        switch emphasis {
        case .accent(let color):
            return color.opacity(configuration.isPressed ? 0.41 : (isHovering ? 0.56 : 0.50))
        case .tinted(let accent):
            let color = accent ?? Color.white
            return color.opacity(configuration.isPressed ? 0.04 : (isHovering ? 0.12 : 0.07))
        }
    }

    private var borderColor: Color {
        switch emphasis {
        case .accent(let color):
            return color.opacity(isHovering ? 0.55 : 0.36)
        case .tinted:
            return SubghostTheme.hairlineStrong
        }
    }

    var body: some View {
        let isDepressed = configuration.isPressed && !reduceMotion

        configuration.label
            .foregroundStyle(foregroundColor)
            .notchKeyFace(cornerRadius: cornerRadius, tint: fillColor, rim: borderColor, pressed: isDepressed)
            .opacity(isEnabled ? 1 : 0.54)
            .animation(SubghostTheme.hoverAnimation, value: isHovering)
            .animation(SubghostTheme.pressAnimation, value: configuration.isPressed)
            .onHover { isHovering = $0 }
    }
}

extension View {
    /// キーの天面にだけ上から光を当て、下に側面を2pt見せる。
    func notchKeyFace(cornerRadius: CGFloat, tint: Color, rim: Color, pressed: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background {
            shape.fill(SubghostTheme.surfaceRaised)
            shape.fill(tint)
            shape.fill(LinearGradient(
                colors: [.white.opacity(0.09), .clear, .black.opacity(0.20)],
                startPoint: .top,
                endPoint: .bottom
            ))
        }
        .overlay {
            shape.strokeBorder(
                LinearGradient(colors: [rim, SubghostTheme.hairline], startPoint: .top, endPoint: .bottom),
                lineWidth: 1
            )
            .allowsHitTesting(false)
        }
        .offset(y: pressed ? 1 : 0)
        .background {
            shape.fill(SubghostTheme.surfaceInset)
                .overlay(shape.strokeBorder(SubghostTheme.hairline, lineWidth: 1))
                .offset(y: 2)
        }
    }
}

/// ノッチの補助ボタン。
struct NotchSecondaryButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = SubghostTheme.radiusControl

    func makeBody(configuration: Configuration) -> some View {
        NotchSecondaryButtonBody(configuration: configuration, cornerRadius: cornerRadius)
    }
}

private struct NotchSecondaryButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let cornerRadius: CGFloat
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    private var fillColor: Color {
        if configuration.isPressed { return SubghostTheme.surfacePressed }
        return isHovering ? SubghostTheme.surfaceRaised : SubghostTheme.surface
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        configuration.label
            .foregroundStyle(SubghostTheme.textPrimary)
            .background(shape.fill(fillColor))
            .overlay(shape.strokeBorder(isHovering ? SubghostTheme.hairlineStrong : SubghostTheme.hairline, lineWidth: 1))
            .opacity(isEnabled ? 1 : 0.54)
            .animation(SubghostTheme.hoverAnimation, value: isHovering)
            .animation(SubghostTheme.pressAnimation, value: configuration.isPressed)
            .onHover { isHovering = $0 }
    }
}

/// ノッチ上端のツールバーをまとめる。
struct NotchToolbarRail<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        HStack(spacing: 2) {
            content()
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 2)
        .background(shape.fill(Color.white.opacity(0.055)))
        .overlay(
            shape.strokeBorder(
                SubghostTheme.hairline,
                lineWidth: 0.75
            )
        )
    }
}

/// ノッチ上端ツールバーの小さなアイコンボタン（26×22 の精密押下領域）。
struct NotchToolbarButtonStyle: ButtonStyle {
    var tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        NotchToolbarButtonBody(configuration: configuration, tint: tint)
    }
}

private struct NotchToolbarButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let tint: Color?
    @State private var isHovering = false

    private var foreground: Color {
        if let tint { return isHovering ? SubghostTheme.textPrimary : tint }
        return isHovering ? SubghostTheme.textPrimary : SubghostTheme.textSecondary
    }

    private var fillColor: Color {
        if configuration.isPressed { return Color.white.opacity(0.18) }
        return isHovering ? Color.white.opacity(0.13) : Color.clear
    }

    private var borderColor: Color {
        if configuration.isPressed || isHovering { return Color.white.opacity(0.14) }
        return Color.clear
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SubghostTheme.radiusControl, style: .continuous)

        configuration.label
            .foregroundStyle(foreground)
            .frame(minWidth: 26, minHeight: 22)
            .padding(.horizontal, 1)
            .background(shape.fill(fillColor))
            .overlay(shape.strokeBorder(borderColor, lineWidth: 0.75))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(SubghostTheme.hoverAnimation, value: isHovering)
            .animation(SubghostTheme.pressAnimation, value: configuration.isPressed)
            .onHover { isHovering = $0 }
    }
}

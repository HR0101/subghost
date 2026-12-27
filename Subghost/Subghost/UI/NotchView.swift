//
//  NotchView.swift
//  Subghost
//
//  設計書 6. UI/UX仕様（コンパクト / 通知 / セッション一覧 / 履歴）
//
//  ノッチパネルの中身を描くSwiftUIビュー一式。
//  AppCoordinator.displayMode に従って、状態ドットだけのコンパクト表示から、
//  完了通知・セッション一覧・履歴・初回案内を切り替える。
//
//  物理ノッチと展開部分は NotchSurfaceShape が1本の連続したパスとして描く。
//  形状の寸法は NotchLayout に集約されており、パネル側のサイズ計算と
//  必ず同じ関数を通す（片方だけ変えると輪郭がずれる）。
//

import SwiftUI

/// CLIが返すMarkdownを、ポップアップ用の読みやすいネイティブ表現へ変換する。
/// 壊れた途中応答でもカード全体を空にしないよう、部分的に解析できる場合はその結果を使う。
nonisolated enum MarkdownPreview {
    static func source(from lines: [String]) -> String {
        lines.joined(separator: "\n")
    }

    static func attributedString(_ markdown: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        return (try? AttributedString(markdown: markdown, options: options))
            ?? AttributedString(markdown)
    }
}

/// 見出し・箇条書き・強調・リンクなどを保持したまま、会話カード内でMarkdownを表示する。
private struct MarkdownPreviewText: View {
    let markdown: String

    var body: some View {
        Text(MarkdownPreview.attributedString(markdown))
            .font(.system(size: 12))
            .foregroundStyle(SubghostTheme.textPrimary)
            .tint(SubghostTheme.accent)
            .lineSpacing(3.5)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }
}

/// 物理ノッチと展開パネルを、1本の連続したパスとして描画する。
struct NotchSurfaceShape: Shape {
    var progress: CGFloat
    let compactWidth: CGFloat
    let compactHeight: CGFloat
    /// 上端の外側カーブを描画するため、本体の左右に確保した透明余白。
    let canvasShoulderInset: CGFloat
    /// 下側の角丸。折りたたみと展開で同じ半径を使う。
    let cornerRadius: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let value = min(max(progress, 0), 1)
        // Dynamic Islandらしく、横方向をわずかに先行させてから下へ膨らませる。
        let horizontalProgress = smoothstep(min(value * 1.16, 1))
        let verticalProgress = smoothstep(max((value - 0.06) / 0.94, 0))
        let availableBodyWidth = max(rect.width - canvasShoulderInset * 2, 0)
        let startWidth = min(compactWidth, availableBodyWidth)
        let startHeight = min(compactHeight, rect.height)
        let width = startWidth + (availableBodyWidth - startWidth) * horizontalProgress
        let height = startHeight + (rect.height - startHeight) * verticalProgress
        let surfaceRect = CGRect(
            x: rect.midX - width / 2,
            y: rect.minY,
            width: width,
            height: height
        )
        let requestedRadius = NotchLayout.cornerRadius(Double(cornerRadius), compactHeight: startHeight)
        let bottomRadius = min(CGFloat(requestedRadius), startWidth / 2)
        let shoulder = min(
            NotchLayout.topShoulderWidth,
            max((rect.width - width) / 2, 0)
        )

        // 上端は本体より外へ張り出し、逆カーブで側面へ溶け込ませる。
        // 画面上端と黒いノッチの間に直角の継ぎ目ができない。
        let top = surfaceRect.minY
        let bottom = surfaceRect.maxY
        let left = surfaceRect.minX
        let right = surfaceRect.maxX
        let shoulderDepth = min(shoulder, startHeight / 2)
        let leftOuter = left - shoulder
        let rightOuter = right + shoulder

        var path = Path()
        path.move(to: CGPoint(x: leftOuter, y: top))
        path.addLine(to: CGPoint(x: rightOuter, y: top))
        path.addCurve(
            to: CGPoint(x: right, y: top + shoulderDepth),
            control1: CGPoint(x: rightOuter - shoulder * 0.46, y: top),
            control2: CGPoint(x: right, y: top + shoulderDepth * 0.42)
        )
        path.addLine(to: CGPoint(x: right, y: bottom - bottomRadius))
        path.addCurve(
            to: CGPoint(x: right - bottomRadius, y: bottom),
            control1: CGPoint(
                x: right,
                y: bottom - bottomRadius * NotchLayout.cornerBezierControl
            ),
            control2: CGPoint(
                x: right - bottomRadius * NotchLayout.cornerBezierControl,
                y: bottom
            )
        )
        path.addLine(to: CGPoint(x: left + bottomRadius, y: bottom))
        path.addCurve(
            to: CGPoint(x: left, y: bottom - bottomRadius),
            control1: CGPoint(
                x: left + bottomRadius * NotchLayout.cornerBezierControl,
                y: bottom
            ),
            control2: CGPoint(
                x: left,
                y: bottom - bottomRadius * NotchLayout.cornerBezierControl
            )
        )
        path.addLine(to: CGPoint(x: left, y: top + shoulderDepth))
        path.addCurve(
            to: CGPoint(x: leftOuter, y: top),
            control1: CGPoint(x: left, y: top + shoulderDepth * 0.42),
            control2: CGPoint(x: leftOuter + shoulder * 0.46, y: top)
        )
        path.closeSubpath()
        return path
    }

    private func smoothstep(_ value: CGFloat) -> CGFloat {
        value * value * (3 - 2 * value)
    }
}

struct NotchView: View {
    @Bindable var coordinator: AppCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(NotchPreferences.expansionAnimationDurationKey)
    private var expansionAnimationDuration = NotchPreferences.defaultExpansionAnimationDuration
    @AppStorage(AppearancePreferences.expandedCornerRadiusKey)
    private var cornerRadius = AppearancePreferences.defaultCornerRadius
    @State private var showAllUsage = false
    @State private var showQuitConfirmation = false
    /// 黒いノッチ面の内側に表示する内容。輪郭の変形と時間差を付ける。
    @State private var renderedMode: NotchMode = .compact
    /// 0が物理ノッチ寸法、1が展開寸法。常に同じ輪郭を変形させる。
    @State private var morphProgress: CGFloat = 0
    @State private var contentOpacity: Double = 1
    /// 短時間に開閉が反転した場合、古い遅延処理を無効化する。
    @State private var transitionID = UUID()
    /// ゴーストへの「覗き込み」合図（コンパクト表示にマウスが乗るたびに+1）
    @State private var ghostPeekTrigger = 0
    /// 黒い面の濃さ。
    /// コンパクト時は必ず不透明にする（物理ノッチと地続きに見せる必要があるため）。
    /// 展開するにつれて設定した不透明度へ寄せる。
    private var surfaceOpacity: Double {
        let target = AppearancePreferences.panelOpacity
        return 1 - (1 - target) * Double(morphProgress)
    }

    private var metrics: NotchMetrics? { coordinator.notchMetrics }
    private var topInset: CGFloat { metrics?.topInset ?? 34 }
    private var notchWidth: CGFloat { metrics?.notchWidth ?? 190 }

    var body: some View {
        let requestedMode = coordinator.displayMode
        let surfaceShape = NotchSurfaceShape(
            progress: morphProgress,
            compactWidth: notchWidth + NotchLayout.sideWidth * 2,
            compactHeight: topInset,
            canvasShoulderInset: NotchLayout.topShoulderWidth,
            cornerRadius: CGFloat(cornerRadius)
        )

        ZStack(alignment: .top) {
            // 表示モードが変わっても差し替えない、1枚のノッチ面。
            // 大きな透明キャンバス内で中央上端を固定し、左右と下へ膨らむ。
            surfaceShape
                .fill(SubghostTheme.bezel.opacity(surfaceOpacity))
                .shadow(
                    color: .black.opacity(morphProgress * 0.42),
                    radius: 8 * morphProgress,
                    y: 2 * morphProgress
                )

            content(for: renderedMode)
                .frame(width: contentWidth(for: renderedMode))
                // 内容の差し替えで輪郭まで新しいビューにしない。
                // 先に黒い面を膨らませ、スペースができてから内容を見せる。
                .opacity(contentOpacity)
                .mask(alignment: .top) {
                    NotchSurfaceShape(
                        progress: morphProgress,
                        compactWidth: notchWidth + NotchLayout.sideWidth * 2,
                        compactHeight: topInset,
                        // 内容のマスクは本体幅と同じなので、外側余白は不要。
                        canvasShoulderInset: 0,
                        cornerRadius: CGFloat(cornerRadius)
                    )
                    .fill(.white)
                }
                // 実際の内容高をパネルの最終寸法に反映する。
                .background(
                    Group {
                        // セッション一覧だけは、内部ScrollViewの実測高を使う。
                        // 外側で測ると、NSPanelが先に確保した余白まで内容高として
                        // 返ってしまい、下の黒い余白を縮められない。
                        if renderedMode != .sessions {
                            GeometryReader { proxy in
                                Color.clear
                                    .onChange(of: proxy.size.height, initial: true) { _, height in
                                        coordinator.reportContentHeight(height, for: renderedMode)
                                    }
                            }
                        }
                    }
                )
        }
        .contentShape(surfaceShape)
        .onHover { coordinator.hoverChanged(to: $0) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            renderedMode = requestedMode
            morphProgress = requestedMode == .compact ? 0 : 1
            contentOpacity = 1
        }
        .onChange(of: requestedMode) { _, newMode in
            transition(to: newMode)
        }
        .confirmationDialog(
            "Subghostを終了しますか？",
            isPresented: $showQuitConfirmation,
            titleVisibility: .visible
        ) {
            Button("終了", role: .destructive) { NSApp.terminate(nil) }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("AI CLIの監視とタスク完了後のスリープ予約を停止します。")
        }
    }

    private func morphAnimation(to mode: NotchMode) -> Animation {
        guard !reduceMotion else { return .linear(duration: 0.01) }
        return .spring(
            response: animationDuration(to: mode),
            dampingFraction: 0.94,
            blendDuration: 0.08
        )
    }

    private func animationDuration(to mode: NotchMode) -> TimeInterval {
        mode == .compact
            ? NotchLayout.collapseAnimationDuration
            : NotchPreferences.normalizedExpansionAnimationDuration(
                expansionAnimationDuration
            )
    }

    /// 輪郭と内容を同時に差し替えず、Dynamic Islandのように段階的に見せる。
    private func transition(to newMode: NotchMode) {
        let token = UUID()
        transitionID = token
        let duration = reduceMotion ? 0.01 : animationDuration(to: newMode)

        if newMode == .compact {
            withAnimation(.easeOut(duration: min(0.10, duration * 0.30))) {
                contentOpacity = 0
            }
            withAnimation(morphAnimation(to: newMode)) {
                morphProgress = 0
            }
            schedule(after: duration * 0.58, token: token) {
                renderedMode = .compact
                withAnimation(.easeIn(duration: min(0.12, duration * 0.35))) {
                    contentOpacity = 1
                }
            }
            return
        }

        if morphProgress < 0.99 {
            // コンパクト内容は展開開始とともに消し、開いた領域へ新しい内容を出す。
            withAnimation(.easeOut(duration: min(0.10, duration * 0.22))) {
                contentOpacity = 0
            }
            withAnimation(morphAnimation(to: newMode)) {
                morphProgress = 1
            }
            schedule(after: duration * 0.16, token: token) {
                renderedMode = newMode
            }
            schedule(after: duration * 0.34, token: token) {
                withAnimation(.easeIn(duration: min(0.16, duration * 0.32))) {
                    contentOpacity = 1
                }
            }
        } else {
            // 展開済みモード間では輪郭を縮めず、内容だけを素早く交差させる。
            withAnimation(.easeOut(duration: 0.08)) {
                contentOpacity = 0
            }
            schedule(after: 0.08, token: token) {
                renderedMode = newMode
                withAnimation(.easeIn(duration: 0.12)) {
                    contentOpacity = 1
                }
            }
        }
    }

    private func schedule(
        after delay: TimeInterval,
        token: UUID,
        action: @escaping @MainActor () -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard transitionID == token else { return }
            action()
        }
    }

    @ViewBuilder
    private func content(for mode: NotchMode) -> some View {
        switch mode {
        case .compact: compactContent
        case .notification: notificationContent
        case .sessions: sessionsContent
        case .activity: activityContent
        case .onboarding: onboardingContent
        case .sleep: sleepContent
        }
    }

    private func contentWidth(for mode: NotchMode) -> CGFloat {
        NotchLayout.contentWidth(for: mode, notchWidth: notchWidth)
    }

    // MARK: - コンパクト：状態アイコンのみ (設計書 4.1 / 6.2)

    private var compactContent: some View {
        let activeState = coordinator.watcher.activeSession?.state ?? .idle

        return HStack(spacing: 0) {
            // 左余白：アクティブセッションの状態
            HStack {
                PixelGhostView(
                    state: activeState,
                    peekTrigger: ghostPeekTrigger
                )
            }
            .frame(width: NotchLayout.sideWidth)
            // マウスが乗った瞬間だけ一瞬「覗き込む」。展開判定(coordinator.hoverChanged)とは
            // 別に、ゴースト自体のちょっとした反応として独立させている。
            .onHover { hovering in
                if hovering { ghostPeekTrigger += 1 }
            }

            Spacer(minLength: notchWidth)

            // 右余白：一覧に出しているセッション数とライブ計器。
            // コンパクト時はドットを並べるより、動作中の件数を一目で読めるようにする。
            HStack(spacing: 4) {
                let visible = coordinator.watcher.visibleSessions
                if let countdown = coordinator.sleepScheduler.countdown {
                    let tint = countdown.isPaused ? SubghostTheme.textMuted : SubghostTheme.accent
                    // まもなく寝ることは、どの表示に切り替わっていても目に入るようにする。
                    HStack(spacing: 3) {
                        Image(systemName: "moon.zzz")
                            .font(.system(size: 9, weight: .medium))
                        Text("\(Int(ceil(countdown.remaining)))")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                    }
                    .foregroundStyle(tint)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule(style: .continuous).fill(tint.opacity(0.16)))
                } else if visible.isEmpty {
                    Image(systemName: "moon.zzz")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(SubghostTheme.textMuted.opacity(0.8))
                } else {
                    if let active = coordinator.watcher.activeSession {
                        StateDot(
                            state: active.state,
                            pulsing: active.state.shouldPulse,
                            size: 6
                        )
                    }
                    Text("\(visible.count)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(SubghostTheme.textSecondary)
                }
            }
            .frame(width: NotchLayout.sideWidth)
        }
        .frame(height: topInset)
        .contentShape(Rectangle())
        .onTapGesture { coordinator.jumpToTerminal() }
        // ゴーストもドットも図形を描いているだけで、支援技術には何も伝わらない。
        // このアプリの中核情報（どのセッションがどの状態か）が無音にならないよう、
        // まとめて1つの要素にして読み上げ内容を明示する。
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(compactAccessibilityLabel)
        .accessibilityHint("該当するターミナルのタブへ移動します")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { coordinator.jumpToTerminal() }
    }

    /// コンパクト表示の読み上げ文。状態は色と絵でしか出していないため、言葉で補う。
    private var compactAccessibilityLabel: String {
        let sessions = coordinator.watcher.sessions
        // 秒数の数字だけでは何のカウントか伝わらないため、真っ先に読み上げる
        if let countdown = coordinator.sleepScheduler.countdown {
            return "Subghost。\(countdown.label) の完了により、"
                + "あと\(Int(ceil(countdown.remaining)))秒でスリープします"
        }
        guard let active = coordinator.watcher.activeSession else {
            return sessions.isEmpty
                ? "Subghost。AI CLIは実行されていません"
                : "Subghost。\(sessions.count)件のセッションを監視中"
        }

        var text = "Subghost。\(active.info.profile.displayName) "
            + "\(coordinator.displayedName(for: active.info)) は\(active.state.accessibilityDescription)"
        if sessions.count > 1 { text += "。ほかに\(sessions.count - 1)件を監視中" }
        return text
    }

    // MARK: - 展開（通知）：応答チラ見せ (設計書 4.2 / 6.2)

    private var notificationContent: some View {
        let session = coordinator.notificationSession ?? coordinator.watcher.activeSession

        return VStack(alignment: .leading, spacing: 8) {
            Color.clear.frame(height: topInset)   // ノッチ本体を避ける

            notificationHeader(session)

            if session != nil, let reason = coordinator.concealReason {
                Label(reason.message, systemImage: "eye.slash")
                    .font(.system(size: 12))
                    .foregroundStyle(SubghostTheme.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            } else if let session,
               session.lastUserPrompt?.isEmpty == false
                   || !session.preview.isEmpty
                   || session.lastReply?.isEmpty == false
                   || !session.taskList.isEmpty {
                conversationPreview(
                    prompt: session.lastUserPrompt,
                    reply: session.preview.isEmpty
                        ? (session.lastReply.map { [$0] } ?? [])
                        : session.preview,
                    tasks: session.taskList
                )
            } else if let rawPreview = session?.preview, !rawPreview.isEmpty {
                // 画面共有向けに本文を伏せる設定があるため、描画の直前で差し替える
                let preview = AppearancePreferences.maskedPreview(rawPreview)
                // 応答は長くなるため、折り返して読めるようにし、スクロールできるようにする
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(preview.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 12))
                                .foregroundStyle(SubghostTheme.textPrimary)
                                .lineSpacing(3)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: 210, alignment: .leading)
            } else if AppearancePreferences.hidePreviewText {
                Text("会話本文はプライバシー設定で非表示です")
                    .font(.system(size: 12))
                    .foregroundStyle(SubghostTheme.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                Text(session == nil
                     ? "AI CLI が見つかりません"
                     : "応答待ち…")
                    .font(.system(size: 12))
                    .foregroundStyle(SubghostTheme.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            }

            let stateColor = session.map { SubghostTheme.color(for: $0.state) }

            HStack(spacing: 8) {
                Button { coordinator.jumpToTerminal() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(stateColor ?? SubghostTheme.accent)
                            .frame(width: 18)
                        Text("該当タブへ移動")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(SubghostTheme.textPrimary)

                        Spacer(minLength: 4)

                        if let terminal = session?.info.terminalName {
                            Text(terminal)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(SubghostTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 38, maxHeight: 38, alignment: .leading)
                }
                .buttonStyle(
                    NotchPrimaryButtonStyle(
                        emphasis: .tinted(accent: stateColor),
                        cornerRadius: SubghostTheme.radiusCard
                    )
                )
                .accessibilityLabel("該当タブへ移動")
                .accessibilityHint("このセッションが動いているターミナルのタブを前面に出します")
                .frame(maxWidth: .infinity)

                Button {
                    coordinator.showSessions()
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 12.5, weight: .medium))
                        .frame(width: 38, height: 38)
                }
                .buttonStyle(NotchSecondaryButtonStyle(cornerRadius: SubghostTheme.radiusCard))
                .help("セッション一覧を開く")
                .accessibilityLabel("セッション一覧を開く")
            }
        }
        .padding(.horizontal, NotchLayout.expandedHorizontalPadding)
        .padding(.bottom, NotchLayout.expandedBottomPadding)
        .contentShape(Rectangle())
        .onTapGesture { coordinator.jumpToTerminal() }
    }

    /// セッション名と状態を見せ、本文は下の会話カードにまとめる。
    private func notificationHeader(_ session: MonitoredSession?) -> some View {
        let isCompletionNotification = coordinator.mode == .notification
            && coordinator.notificationSession?.state == .completed

        return HStack(alignment: .center, spacing: 12) {
            GhostStageView(
                state: session?.state ?? .idle,
                size: 52,
                pixelSize: 5,
                celebrationID: isCompletionNotification ? coordinator.completionCelebrationID : nil
            )

            VStack(alignment: .leading, spacing: 5) {
                if let session {
                    HStack(spacing: 8) {
                        TagBadge(text: session.info.profile.displayName, style: .agent(session.info.profile.id))
                        TagBadge(text: session.state.displayName, style: .state(session.state))
                    }
                }

                Text(session.map { coordinator.displayedName(for: $0.info) } ?? "セッションなし")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(SubghostTheme.textPrimary)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)

                if let session,
                   session.state == .thinking,
                   let step = session.currentStep,
                   !step.isEmpty,
                   coordinator.concealReason == nil,
                   !AppearancePreferences.hidePreviewText {
                    HStack(spacing: 6) {
                        LiveActivityBars(color: SubghostTheme.accent, maxHeight: 8)
                        Text(step)
                            .font(.system(size: 11))
                            .foregroundStyle(SubghostTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 5) {
                if let usage = coordinator.watcher.usage {
                    UsageBadge(usage: usage, showsRemainingTime: false)
                }
                if let session {
                    Text(sessionElapsedText(session))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(SubghostTheme.textMuted)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 2)
    }

    private func sessionElapsedText(_ session: MonitoredSession) -> String {
        let seconds = Int(Date().timeIntervalSince(session.lastActivityAt))
        if seconds < 60 { return "<1m" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        return hours < 24 ? "\(hours)h" : "\(hours / 24)d"
    }

    /// transcriptを読める環境では、完了通知の中に直近の往復をまとめて出す。
    /// 本文はCLIフックが渡す入力とローカル記録から得る。
    private func conversationPreview(
        prompt: String?,
        reply: [String],
        tasks: [AITaskItem]
    ) -> some View {
        let displayedPrompt = prompt.map(AppearancePreferences.maskedPreview)
        let displayedReply = AppearancePreferences.maskedPreview(reply)
        return ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 16) {
                if let displayedPrompt, !displayedPrompt.isEmpty {
                    previewSection(
                        title: "送信内容",
                        systemImage: "arrow.up.right",
                        markdown: displayedPrompt,
                        isPrompt: true
                    )
                }
                if !displayedReply.isEmpty {
                    previewSection(
                        title: "返答",
                        systemImage: "arrow.down.left",
                        markdown: MarkdownPreview.source(from: displayedReply),
                        isPrompt: false
                    )
                }
                if !tasks.isEmpty {
                    taskListSection(tasks)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: 300, alignment: .leading)
    }

    private func taskListSection(_ tasks: [AITaskItem]) -> some View {
        let completedCount = tasks.filter { $0.status == .completed }.count
        let inProgressCount = tasks.filter { $0.status == .inProgress }.count
        let pendingCount = tasks.filter { $0.status == .pending }.count
        let progress = tasks.isEmpty ? 0 : CGFloat(completedCount) / CGFloat(tasks.count)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("タスク")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SubghostTheme.textSecondary)
                Text("\(completedCount) / \(tasks.count)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(SubghostTheme.textPrimary)

                PixelMeter(fraction: Double(progress), segments: 10, tint: SubghostTheme.positive, track: .white.opacity(0.12))
                .frame(width: 48, height: 4)

                Spacer(minLength: 4)

                Text("\(inProgressCount) 進行中・\(pendingCount) 未着手")
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(SubghostTheme.textMuted)
            }

            ForEach(Array(tasks.prefix(3))) { task in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: task.status.systemImage)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(SubghostTheme.color(for: task.status))
                        .frame(width: 16, alignment: .center)
                    Text(AppearancePreferences.maskedPreview(task.title))
                        .font(.system(size: 11))
                        .foregroundStyle(task.status == .completed
                                         ? SubghostTheme.textMuted
                                         : SubghostTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(1)
                        .strikethrough(task.status == .completed, color: SubghostTheme.textMuted.opacity(0.6))
                }
            }

            if tasks.count > 3 {
                Text("ほか \(tasks.count - 3) 件")
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(SubghostTheme.textMuted)
            }
        }
    }

    private func previewSection(
        title: String,
        systemImage: String,
        markdown: String,
        isPrompt: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .medium))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(isPrompt ? SubghostTheme.textMuted : SubghostTheme.accent)
            .accessibilityAddTraits(.isHeader)

            MarkdownPreviewText(markdown: markdown)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 展開（一覧）：複数CLIをまとめて見る

    private var sessionsContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 使用量と操作は、ノッチ下に専用の行を作らずメニューバー帯へ収める。
            sessionsMenuBar

            sleepReservationBanner

            let visible = coordinator.watcher.visibleSessions
            let canOpenMemo = QuickMemoPreferences.isEnabled && QuickMemoLauncher.executablePath() != nil
            if !visible.isEmpty {
                ScrollView(.vertical) {
                    LazyVStack(spacing: NotchLayout.sessionRowSpacing) {
                        ForEach(visible) { session in
                            SessionRow(
                                session: session,
                                concealReason: coordinator.concealReason,
                                isActive: session.info.id == coordinator.watcher.activeSessionName,
                                isSleepReserved: coordinator.sleepScheduler.isReservedSession(
                                    tty: session.info.tty, pid: session.info.pid
                                ),
                                onJump: { coordinator.jump(to: session) },
                                onHide: { coordinator.hideSession(session) },
                                onToggleSleep: { coordinator.toggleSleepReservation(for: session) },
                                onOpenMemo: canOpenMemo && QuickMemoLauncher.request(for: session.info) != nil
                                    ? { coordinator.openMemo(for: session) }
                                    : nil
                            )
                        }
                    }
                    .padding(.trailing, 4)
                }
                .scrollIndicators(.visible)
                // パネルの高さをPreferenceで測って再設定すると、NSHostingViewの
                // レイアウトと測定が相互に発火し続けることがある。行高の見積りは
                // NotchPanel側と共有し、一覧は常に安定したビューポートで描画する。
                .frame(height: NotchLayout.sessionsListHeight(
                    count: visible.count,
                    memoCount: visible.count { $0.memo != nil }
                ))
                .onChange(of: visible.map(\.id)) { _, _ in coordinator.refreshMemos() }
            }

            if coordinator.watcher.sessions.isEmpty {
                emptySessionsCard
            }

            // 隠したぶんは黙って消さず、件数と戻す手段を残す
            if coordinator.watcher.revealsHiddenSessions {
                Button("放置中のセッションを隠す") {
                    coordinator.watcher.revealsHiddenSessions = false
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(SubghostTheme.textSecondary)
                .padding(.top, 4)
            } else if coordinator.watcher.hiddenSessionCount > 0 {
                HStack(spacing: 8) {
                    Text("他に \(coordinator.watcher.hiddenSessionCount) 件（放置中）")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(SubghostTheme.textMuted)
                    Button("すべて表示") {
                        coordinator.watcher.unhideAll()
                        coordinator.watcher.revealsHiddenSessions = true
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(SubghostTheme.textSecondary)
                }
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, NotchLayout.expandedHorizontalPadding)
        .padding(.bottom, NotchLayout.expandedBottomPadding)
    }

    private var emptySessionsCard: some View {
        HStack(spacing: 20) {
            GhostStageView(state: .idle, size: 76, pixelSize: 7)

            VStack(alignment: .leading, spacing: 8) {
                Text("AI CLIを待っています")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(SubghostTheme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text("フック連携を有効にすると、CLIの作業状態がここに表示されます。")
                    .font(.system(size: 12))
                    .foregroundStyle(SubghostTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 12) {
                    Button {
                        coordinator.openSettings()
                    } label: {
                        Label("設定を開く", systemImage: "gearshape")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                    }
                    .buttonStyle(NotchSecondaryButtonStyle())

                    HStack(spacing: 6) {
                        ForEach(CLIProfile.builtins) { profile in
                            AgentIconView(agentID: profile.id, pixelSize: 2)
                                .help(profile.displayName)
                        }
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: NotchLayout.emptySessionsCardHeight, alignment: .leading)
    }

    /// 物理ノッチの左右にあるメニューバー帯を、情報と操作の置き場として使う。
    private var sessionsMenuBar: some View {
        HStack(spacing: 0) {
            // 使用量まで並べると幅が足りないことがある。文字を折り返させず、
            // 見出し、使用率の低い枠の順に省く。
            ViewThatFits(in: .horizontal) {
                sessionsMenuBarStatus(showsTitle: true, showsAllWindows: true)
                sessionsMenuBarStatus(showsTitle: false, showsAllWindows: true)
                sessionsMenuBarStatus(showsTitle: false, showsAllWindows: false)
            }
            .popover(isPresented: $showAllUsage, arrowEdge: .bottom) {
                UsagePopover(items: coordinator.watcher.allUsage)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)

            // 物理ノッチと文字・ボタンが重ならないための中央クリアランス。
            Color.clear
                .frame(width: notchWidth + NotchLayout.menuBarNotchClearance * 2)

            HStack {
                NotchToolbarRail {
                    Button {
                        coordinator.showActivity()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 11.5, weight: .regular))
                            if coordinator.activity.unreadCount > 0 {
                                Text("\(coordinator.activity.unreadCount)")
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(Color.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule(style: .continuous).fill(SubghostTheme.negative))
                            }
                        }
                    }
                    .buttonStyle(NotchToolbarButtonStyle())
                    .help("アクティビティ履歴")
                    .accessibilityLabel(coordinator.activity.unreadCount > 0
                                        ? "アクティビティ履歴。未読\(coordinator.activity.unreadCount)件"
                                        : "アクティビティ履歴")

                    Button {
                        coordinator.dismissExpandedPanel()
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11.5, weight: .regular))
                    }
                    .buttonStyle(NotchToolbarButtonStyle())
                    .help("折りたたむ")
                    .accessibilityLabel("折りたたむ")

                    Button {
                        coordinator.toggleMute()
                    } label: {
                        Image(systemName: coordinator.isMuted ? "speaker.slash" : "speaker.wave.2")
                            .font(.system(size: 11.5, weight: .regular))
                    }
                    .buttonStyle(NotchToolbarButtonStyle(
                        tint: coordinator.isMuted ? SubghostTheme.textMuted : nil
                    ))
                    .help(coordinator.isMuted ? "サウンドを有効にする" : "サウンドを消音する")
                    .accessibilityLabel("サウンド")
                    .accessibilityValue(coordinator.isMuted ? "消音中" : "オン")
                    .accessibilityHint(coordinator.isMuted ? "サウンドを有効にします" : "サウンドを消音します")

                    // SettingsLink は Scene の環境が要るため、Scene外のこのパネルでは動かない。
                    // 自前の設定ウインドウを開く（SettingsWindowController 参照）。
                    Button {
                        coordinator.openSettings()
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 11.5, weight: .regular))
                    }
                    .buttonStyle(NotchToolbarButtonStyle())
                    .help("設定を開く")
                    .accessibilityLabel("設定を開く")

                    // ノッチからもすぐ終了できるようにする
                    Button {
                        showQuitConfirmation = true
                    } label: {
                        Image(systemName: "power")
                            .font(.system(size: 11.5, weight: .regular))
                    }
                    .buttonStyle(NotchToolbarButtonStyle(tint: SubghostTheme.textMuted))
                    .help("Subghostを終了")
                    .accessibilityLabel("Subghostを終了")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: topInset)
    }

    /// メニューバー帯の左側に出す、件数と使用量。
    private func sessionsMenuBarStatus(showsTitle: Bool, showsAllWindows: Bool) -> some View {
        let count = coordinator.watcher.visibleSessions.count

        return HStack(spacing: 6) {
            if count > 0 {
                StateDot(
                    state: coordinator.watcher.activeSession?.state ?? .idle,
                    pulsing: false,
                    size: 6
                )
            }
            if showsTitle {
                Text("セッション")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SubghostTheme.textPrimary)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }
            Text("\(count)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(SubghostTheme.textMuted)
                .accessibilityLabel(showsTitle ? "\(count)" : "セッション \(count)")
            if let usage = coordinator.watcher.usage {
                let hasOthers = coordinator.watcher.allUsage.count > 1
                Button {
                    if hasOthers { showAllUsage.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        UsageBadge(
                            usage: showsAllWindows ? usage : usage.keepingHighestWindow,
                            showsRemainingTime: false
                        )
                        if hasOthers {
                            Image(systemName: showAllUsage ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(SubghostTheme.textMuted)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help(hasOthers ? "他のAIの使用量も表示" : "レート制限の消費率")
                .accessibilityLabel(hasOthers ? "使用量。他のAIの使用量も表示" : "レート制限の消費率")
            }
        }
    }

    /// 一覧の先頭に出す、スリープ予約の状況。
    ///
    /// 予約したこと自体を忘れると「なぜか勝手に寝る」ようにしか見えない。
    /// 予約がある間は常にここへ出し、その場で解除できるようにする。
    @ViewBuilder
    private var sleepReservationBanner: some View {
        let scheduler = coordinator.sleepScheduler
        if let countdown = scheduler.countdown {
            sleepBannerFrame {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(countdown.isPaused ? SubghostTheme.textMuted : SubghostTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(countdown.label) の完了により、あと \(Int(ceil(countdown.remaining))) 秒でスリープします")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(SubghostTheme.textPrimary)
                    if let hold = countdown.holdMessage {
                        Text(hold)
                            .font(.system(size: 10))
                            .foregroundStyle(SubghostTheme.warning)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    coordinator.cancelSleepCountdown()
                } label: {
                    Text("取り消す")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                }
                .buttonStyle(NotchSecondaryButtonStyle(
                    cornerRadius: SubghostTheme.radiusControl,
                    isOnHighlight: true
                ))
            }
        } else if scheduler.isReserved {
            sleepBannerFrame {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SubghostTheme.textSecondary)
                // 複数を予約しているときは、最後の1つが終わるまで待つことを明示する
                Text(scheduler.reservations.count > 1
                     ? "\(scheduler.reservationLabel) のタスクがすべて終わったらスリープします"
                     : "\(scheduler.reservationLabel) のタスクが終わったらスリープします")
                    .font(.system(size: 11))
                    .foregroundStyle(SubghostTheme.textSecondary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Button {
                    coordinator.cancelAllSleepReservations()
                } label: {
                    Text("解除")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                }
                .buttonStyle(NotchSecondaryButtonStyle(
                    cornerRadius: SubghostTheme.radiusControl,
                    isOnHighlight: true
                ))
            }
        }
    }

    private func sleepBannerFrame<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .notchHighlight(true)
    }

    // MARK: - 展開（履歴）：見逃したイベントを確認

    private var activityContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear.frame(height: topInset)

            HStack(spacing: 8) {
                Button {
                    coordinator.showSessions()
                } label: {
                    Label("一覧", systemImage: "chevron.left")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
                .buttonStyle(NotchSecondaryButtonStyle(cornerRadius: SubghostTheme.radiusControl))
                .accessibilityLabel("セッション一覧へ戻る")

                Text("アクティビティ")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SubghostTheme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if !coordinator.activity.entries.isEmpty {
                    Button("すべて消去") {
                        coordinator.activity.clear()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(SubghostTheme.textMuted)
                }
            }

            if coordinator.activity.entries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(SubghostTheme.textMuted)
                    Text("履歴はまだありません")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SubghostTheme.textSecondary)
                    Text("完了とエラーがここに表示されます")
                        .font(.system(size: 11))
                        .foregroundStyle(SubghostTheme.textMuted)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 120)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 4) {
                        ForEach(coordinator.activity.entries) { entry in
                            ActivityRow(
                                entry: entry,
                                isConcealed: coordinator.concealReason != nil,
                                hasLiveSession: coordinator.hasLiveSession(for: entry),
                                onOpen: { coordinator.jump(to: entry) }
                            )
                        }
                    }
                    .padding(.trailing, 4)
                }
                .scrollIndicators(.visible)
                .frame(height: min(
                    CGFloat(coordinator.activity.entries.count) * 66,
                    NotchLayout.sessionsListMaxHeight
                ))
            }
        }
        .padding(.horizontal, NotchLayout.expandedHorizontalPadding)
        .padding(.bottom, NotchLayout.expandedBottomPadding)
    }

    // MARK: - 展開（初回案内）：ようこそ→フック連携→権限→完了

    private var onboardingContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Color.clear.frame(height: topInset)

            HStack(spacing: 8) {
                Text("セットアップ")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SubghostTheme.textPrimary)
                Spacer()
                Text("\(coordinator.onboardingStep.rawValue + 1) / \(OnboardingStep.allCases.count)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(SubghostTheme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule(style: .continuous).fill(Color.white.opacity(0.08)))
                if coordinator.onboardingStep != .done {
                    Button("スキップ") { coordinator.skipOnboarding() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(SubghostTheme.textMuted)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(
                "セットアップ \(coordinator.onboardingStep.rawValue + 1) / \(OnboardingStep.allCases.count)"
            )

            HStack(spacing: 5) {
                ForEach(OnboardingStep.allCases, id: \.self) { step in
                    let isReached = step.rawValue <= coordinator.onboardingStep.rawValue
                    let isCurrent = step == coordinator.onboardingStep
                    RoundedRectangle(cornerRadius: 1)
                        .fill(isReached ? SubghostTheme.accent : Color.white.opacity(0.10))
                        .frame(maxWidth: .infinity)
                        .frame(height: 4)
                        .opacity(isCurrent || !isReached ? 1 : 0.48)
                }
            }
            .animation(SubghostTheme.hoverAnimation, value: coordinator.onboardingStep)

            onboardingStepContent
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

            HStack {
                Spacer()
                Button {
                    coordinator.advanceOnboarding()
                } label: {
                    HStack(spacing: 6) {
                        Text(coordinator.onboardingStep == .done ? "はじめる" : "次へ")
                            .font(.system(size: 12, weight: .semibold))
                        Image(systemName: coordinator.onboardingStep == .done
                              ? "checkmark"
                              : "arrow.right")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .buttonStyle(
                    NotchPrimaryButtonStyle(
                        emphasis: .accent(SubghostTheme.accent),
                        cornerRadius: SubghostTheme.radiusControl
                    )
                )
            }
        }
        .padding(.horizontal, NotchLayout.expandedHorizontalPadding)
        .padding(.bottom, NotchLayout.expandedBottomPadding)
    }

    @ViewBuilder
    private var onboardingStepContent: some View {
        switch coordinator.onboardingStep {
        case .welcome:
            HStack(alignment: .top, spacing: 14) {
                GhostStageView(state: .completed, size: 52, pixelSize: 5)
                VStack(alignment: .leading, spacing: 6) {
                    Text("ノッチから AI CLI を見守る")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(SubghostTheme.textPrimary)
                        .accessibilityIdentifier("onboarding.title")
                    Text("AI CLIのタスクが作業途中か完了したかを、ノッチから静かに見守れます。")
                        .font(.system(size: 12))
                        .foregroundStyle(SubghostTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        onboardingCapabilityPill("5 CLI対応")
                        onboardingCapabilityPill("ローカル完結")
                        onboardingCapabilityPill("リアルタイム検知")
                    }
                    .padding(.top, 2)
                }
            }

        case .hooks:
            VStack(alignment: .leading, spacing: 8) {
                Text("フック連携（推奨）")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SubghostTheme.textPrimary)
                Text("有効にすると、画面の文字解析に頼らず正確に状態を検知できます。")
                    .font(.system(size: 12))
                    .foregroundStyle(SubghostTheme.textSecondary)
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(HookTarget.allCases) { target in
                            onboardingHookRow(target)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }

        case .permissions:
            VStack(alignment: .leading, spacing: 8) {
                Text("完了通知")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SubghostTheme.textPrimary)
                Text("作業中に別のアプリを使っていても、タスクが終了したことを通知できます。")
                    .font(.system(size: 12))
                    .foregroundStyle(SubghostTheme.textSecondary)

                Button {
                    coordinator.requestNotificationPermission()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bell.badge")
                            .font(.system(size: 12, weight: .regular))
                        Text("通知を有効にする")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .buttonStyle(NotchSecondaryButtonStyle(cornerRadius: SubghostTheme.radiusControl))

                if let message = coordinator.onboardingNotificationMessage {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(SubghostTheme.textSecondary)
                }
                Text("SubghostはCLIへの入力を一切送信しません。")
                    .font(.system(size: 11))
                    .foregroundStyle(SubghostTheme.textMuted)
            }

        case .done:
            VStack(alignment: .leading, spacing: 8) {
                Text("準備ができました")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SubghostTheme.textPrimary)
                Text("ノッチまたはメニューバーのゴーストアイコンから、いつでも設定を開けます。")
                    .font(.system(size: 12))
                    .foregroundStyle(SubghostTheme.textSecondary)
                HStack(spacing: 6) {
                    KeycapView(label: HotkeyAction.showSessions.shortcutOrName)
                    Text("でセッション一覧を開閉できます")
                        .font(.system(size: 12))
                        .foregroundStyle(SubghostTheme.textSecondary)
                }
            }
        }
    }

    private func onboardingCapabilityPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(SubghostTheme.textSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule(style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private func onboardingHookRow(_ target: HookTarget) -> some View {
        let isOn = HookInstaller.isInstalled(target)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                AgentBadgeIcon(agentID: target.rawValue, size: 16)
                Text(target.displayName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SubghostTheme.textPrimary)
                Spacer()
                if isOn {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(SubghostTheme.positive)
                            .frame(width: 5, height: 5)
                        Text("連携済み")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(SubghostTheme.positive)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule(style: .continuous).fill(SubghostTheme.positive.opacity(0.14)))
                } else {
                    Button {
                        coordinator.enableHookFromOnboarding(target)
                    } label: {
                        Text("有効にする")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(NotchSecondaryButtonStyle(cornerRadius: SubghostTheme.radiusControl))
                }
            }
            if let message = coordinator.onboardingHookMessage[target] {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(SubghostTheme.textMuted)
            }
        }
    }

    // MARK: - 展開（スリープ）：まもなく寝ることを知らせ、取り消す機会を出す

    /// スリープは取り消せない操作なので、この画面の主役は残り時間と取り消しボタン。
    /// 「何が終わったから寝るのか」も併せて出し、身に覚えのない発火に気づけるようにする。
    private var sleepContent: some View {
        let scheduler = coordinator.sleepScheduler
        let countdown = scheduler.countdown
        let total = max(SleepPreferences.countdown, 1)
        let fraction = countdown.map { min(max($0.remaining, 0), total) / total } ?? 0

        return VStack(alignment: .leading, spacing: 12) {
            Color.clear.frame(height: topInset)   // ノッチ本体を避ける

            HStack(spacing: 8) {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(countdown?.isPaused == true ? SubghostTheme.textMuted : SubghostTheme.accent)
                Text("まもなくスリープします")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SubghostTheme.textPrimary)
                Spacer()
                if let countdown {
                    Text("\(Int(ceil(countdown.remaining))) 秒")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(countdown.isPaused ? SubghostTheme.textMuted : SubghostTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule(style: .continuous).fill(Color.white.opacity(0.08)))
                }
            }

            if let countdown {
                // 複数を予約していた場合は「すべて終わった」ことを明示する
                Text(countdown.completionText)
                    .font(.system(size: 12))
                    .foregroundStyle(SubghostTheme.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                GeometryReader { proxy in
                    let activeWidth = max(0, proxy.size.width * fraction)
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color.white.opacity(0.10))
                        Rectangle()
                            .fill(countdown.isPaused ? SubghostTheme.textMuted : SubghostTheme.accent)
                            .frame(width: activeWidth)
                    }
                }
                .frame(height: 6)

                if let hold = countdown.holdMessage {
                    Label(hold, systemImage: "pause.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(SubghostTheme.warning)
                }
            } else if let message = scheduler.statusMessage {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(SubghostTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button {
                    coordinator.cancelSleepCountdown()
                } label: {
                    Text("取り消す")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                }
                .buttonStyle(
                    NotchPrimaryButtonStyle(
                        emphasis: .accent(SubghostTheme.accent),
                        cornerRadius: SubghostTheme.radiusControl
                    )
                )
                .accessibilityHint("スリープをやめます。予約は残るので、次に完了したとき改めて確認します")

                Button {
                    coordinator.cancelAllSleepReservations()
                } label: {
                    Text("予約も解除")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                }
                .buttonStyle(NotchSecondaryButtonStyle(cornerRadius: SubghostTheme.radiusControl))
                .accessibilityHint("スリープをやめ、この予約自体を取り消します")

                Spacer()

                Button {
                    coordinator.sleepImmediately()
                } label: {
                    Label("今すぐスリープ", systemImage: "moon")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(SubghostTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .disabled(countdown == nil)
            }

            HStack(spacing: 4) {
                KeycapView(label: "Esc")
                Text("でも取り消せます")
                    .font(.system(size: 11))
                    .foregroundStyle(SubghostTheme.textMuted)
            }
        }
        .padding(.horizontal, NotchLayout.expandedHorizontalPadding)
        .padding(.bottom, NotchLayout.expandedBottomPadding)
        .focusable()
        .focusEffectDisabled()
        .onExitCommand { coordinator.cancelSleepCountdown() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(sleepAccessibilityLabel)
    }

    private var sleepAccessibilityLabel: String {
        guard let countdown = coordinator.sleepScheduler.countdown else {
            return coordinator.sleepScheduler.statusMessage ?? "スリープの予定はありません"
        }
        var text = "\(countdown.completionText)。"
            + "あと\(Int(ceil(countdown.remaining)))秒でスリープします"
        if let hold = countdown.holdMessage { text += "。\(hold)" }
        return text
    }

}

// MARK: - セッション一覧の1行

struct SessionRow: View {
    let session: MonitoredSession
    /// 本文を一時的に隠している理由。隠していなければ nil
    let concealReason: ConcealReason?
    /// 一覧で選択中のセッションか
    let isActive: Bool
    /// このセッションの完了でスリープする予約が入っているか
    let isSleepReserved: Bool
    /// 行本体を押したとき（そのタブへ移動）
    let onJump: () -> Void
    /// 一覧から外すとき（プロセスはそのまま）
    let onHide: () -> Void
    /// 完了後スリープの予約を入り切りするとき
    let onToggleSleep: () -> Void
    /// タブのメモを開くとき。QuickMemoを使えないセッションでは nil
    let onOpenMemo: (() -> Void)?

    @State private var isHovering = false
    @State private var isMuteHovering = false
    @State private var isHideHovering = false
    @State private var isMemoHovering = false
    @State private var showsMemo = false
    /// このセッションを黙らせているか。
    /// SessionMuteStore は実行中のみの保持で @Observable の変更通知が
    /// このビューまで届かないため、押した結果をここへ写して表示に反映する。
    @State private var isMuted = false

    private var mutedIconColor: Color {
        if isMuted { return isMuteHovering ? SubghostTheme.textPrimary : SubghostTheme.textSecondary }
        return isMuteHovering ? SubghostTheme.textPrimary : SubghostTheme.textMuted
    }

    /// 先頭に出す見出し。直近の用件は下の本文行へ分け、同じ文言を重複させない。
    private var title: String {
        session.info.locationName
    }

    var body: some View {
        // 行全体の移動ボタンと、右側の補助操作を分けて配置する
        HStack(alignment: .top, spacing: 8) {
            Button(action: onJump) {
                HStack(alignment: .top, spacing: 12) {
                    GhostStageView(state: session.state, size: 40, pixelSize: 4)

                    VStack(alignment: .leading, spacing: 4) {
                        // 1行目: 作業フォルダと更新時刻
                        HStack(spacing: 8) {
                            Text(title)
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                .foregroundStyle(SubghostTheme.textPrimary)
                                .lineLimit(1)
                                .layoutPriority(1)
                            Spacer(minLength: 4)
                            Text(elapsedText)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(SubghostTheme.textMuted)
                        }

                        // 2行目: CLI、状態、実行環境
                        HStack(spacing: 8) {
                            TagBadge(
                                text: session.info.profile.displayName,
                                style: .agent(session.info.profile.id)
                            )
                            TagBadge(
                                text: session.state.displayName,
                                style: .state(session.state)
                            )
                            if let terminal = session.info.terminalName {
                                Label(terminal, systemImage: "terminal")
                                    .font(.system(size: 10))
                                    .foregroundStyle(SubghostTheme.textMuted)
                                    .lineLimit(1)
                            }
                            // 予約中であることは行を見た時点で分かるようにする
                            if isSleepReserved {
                                TagBadge(text: "スリープ予約", style: .sleep)
                            }
                        }

                        // 3行目: 直近のユーザー発言
                        if let concealReason {
                            excerpt(concealReason.message, symbol: "eye.slash")
                        } else if let prompt = session.lastUserPrompt, !prompt.isEmpty {
                            excerpt(AppearancePreferences.maskedPreview(prompt), symbol: "arrow.up.right")
                        }

                        // 4行目: 実行中ステップ、または直近のAIの返信（状態が読めなくても記録から出す）
                        if session.state == .thinking,
                           let step = session.currentStep,
                           !step.isEmpty,
                           concealReason == nil,
                           !AppearancePreferences.hidePreviewText {
                            HStack(spacing: 6) {
                                LiveActivityBars(
                                    color: SubghostTheme.accent,
                                    barWidth: 1.8,
                                    spacing: 1.3,
                                    maxHeight: 8
                                )
                                Text(step)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(SubghostTheme.textPrimary)
                                    .lineLimit(1)
                            }
                        } else if let reply = secondaryText {
                            excerpt(reply, symbol: "arrow.down.left")
                        }

                        if let taskSummary {
                            HStack(spacing: 4) {
                                Image(systemName: "checklist")
                                    .font(.system(size: 10, weight: .regular))
                                    .foregroundStyle(SubghostTheme.textMuted)
                                Text(taskSummary)
                                    .font(.system(size: 10))
                                    .monospacedDigit()
                                    .foregroundStyle(SubghostTheme.textMuted)
                                    .lineLimit(1)
                            }
                        }

                        if isActive && !session.taskList.isEmpty && concealReason == nil {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(session.taskList.prefix(4))) { task in
                                    HStack(spacing: 6) {
                                        Image(systemName: task.status.systemImage)
                                            .font(.system(size: 11, weight: .regular))
                                            .foregroundStyle(SubghostTheme.color(for: task.status))
                                            .frame(width: 16, alignment: .center)
                                        Text(AppearancePreferences.maskedPreview(task.title))
                                            .font(.system(size: 11))
                                            .foregroundStyle(SubghostTheme.textSecondary)
                                            .lineLimit(1)
                                    }
                                }
                                if session.taskList.count > 4 {
                                    Text("ほか \(session.taskList.count - 4) 件")
                                        .font(.system(size: 10))
                                        .monospacedDigit()
                                        .foregroundStyle(SubghostTheme.textMuted)
                                }
                            }
                            .padding(.top, 2)
                        }

                        if let memo = session.memo {
                            excerpt((concealReason == nil ? memo : .hidden).summary, symbol: "note.text")
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // 状態はバッジの文字とゴーストの色で示しているが、行全体を1つのボタンとして
            // 読み上げるため、状態・エージェント・経過時間を明示的に組み立てる。
            .accessibilityLabel(rowAccessibilityLabel)
            .accessibilityHint("このセッションのターミナルのタブへ移動します")

            HStack(spacing: 4) {
                if concealReason == nil, case .text(let text) = session.memo {
                    Button {
                        showsMemo.toggle()
                    } label: {
                        Image(systemName: "note.text")
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(isMemoHovering ? SubghostTheme.textPrimary : SubghostTheme.textMuted)
                            .frame(width: 26, height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: SubghostTheme.radiusControl, style: .continuous)
                                    .fill(isMemoHovering ? Color.white.opacity(0.14) : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                    .animation(SubghostTheme.hoverAnimation, value: isMemoHovering)
                    .onHover { isMemoHovering = $0 }
                    .help("このタブのメモを読む")
                    .accessibilityLabel("\(spokenName) のメモを読む")
                    .popover(isPresented: $showsMemo, arrowEdge: .bottom) {
                        TabMemoPopover(text: text, onOpen: onOpenMemo)
                    }
                }

                // このセッションだけを黙らせる。設定を開かずに、うるさい1本を素早く止められる。
                Button {
                    AppCoordinator.shared.sessionMutes.toggle(session.info)
                    isMuted = AppCoordinator.shared.sessionMutes.isMuted(session.info)
                } label: {
                    Image(systemName: isMuted ? "bell.slash" : "bell")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(mutedIconColor)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: SubghostTheme.radiusControl, style: .continuous)
                                .fill(isMuteHovering
                                      ? Color.white.opacity(0.14)
                                      : (isMuted ? Color.white.opacity(0.06) : Color.clear))
                        )
                }
                .buttonStyle(.plain)
                .animation(SubghostTheme.hoverAnimation, value: isMuteHovering)
                .onHover { isMuteHovering = $0 }
                .help(isMuted ? "このセッションの知らせを再開する" : "このセッションだけ知らせを止める")
                .accessibilityLabel(
                    isMuted
                        ? "\(spokenName) の知らせを再開する"
                        : "\(spokenName) の知らせを止める"
                )

                // 使い終わったセッションを一覧から片付ける。
                // 監視専用なので、CLIプロセスそのものは操作しない。
                Menu {
                    if let onOpenMemo {
                        Button("メモを開く", action: onOpenMemo)
                    }
                    Button("一覧から隠す", action: onHide)
                    Button(
                        isSleepReserved
                            ? "完了後のスリープ予約を解除"
                            : "このタスクが終わったらMacをスリープ",
                        action: onToggleSleep
                    )
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(isHideHovering ? SubghostTheme.textPrimary : SubghostTheme.textMuted)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: SubghostTheme.radiusControl, style: .continuous)
                                .fill(isHideHovering ? Color.white.opacity(0.14) : Color.clear)
                        )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 26, height: 26)
                .animation(SubghostTheme.hoverAnimation, value: isHideHovering)
                .onHover { isHideHovering = $0 }
                .help(onOpenMemo == nil ? "一覧から隠す・スリープ予約" : "メモを開く・一覧から隠す・スリープ予約")
                .accessibilityLabel("\(spokenName) の操作")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(
            minHeight: NotchLayout.sessionRowEstimatedHeight - NotchLayout.sessionRowSpacing,
            alignment: .topLeading
        )
        .notchHighlight(isActive || isHovering)
        .animation(SubghostTheme.hoverAnimation, value: isHovering)
        .onHover { isHovering = $0 }
        // 一覧を開き直すたびに、実際のミュート状態へ表示を合わせる
        .onAppear { isMuted = AppCoordinator.shared.sessionMutes.isMuted(session.info) }
    }

    private func excerpt(_ text: String, symbol: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(SubghostTheme.textMuted)
                .frame(width: 12)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(SubghostTheme.textSecondary)
                .lineLimit(1)
        }
    }

    /// 読み上げに使う名前。会話から作られた名前は、本文と一緒に隠す。
    private var spokenName: String {
        concealReason == nil ? session.info.displayName : session.info.locationName
    }

    /// 行全体をひとまとまりで読み上げるための文言
    private var rowAccessibilityLabel: String {
        var parts = [
            session.info.profile.displayName,
            spokenName,
            session.state.accessibilityDescription,
        ]
        if isActive { parts.append("選択中") }
        if isSleepReserved { parts.append("完了後にスリープを予約中") }
        if let concealReason {
            parts.append(concealReason.message)
        } else if let prompt = session.lastUserPrompt, !prompt.isEmpty {
            parts.append("直近の指示 \(prompt)")
        }
        if let reply = secondaryText, !reply.isEmpty { parts.append("応答 \(reply)") }
        if let taskSummary, !taskSummary.isEmpty { parts.append(taskSummary) }
        if session.memo != nil { parts.append("メモあり") }
        parts.append("最終更新 \(elapsedText)")
        return parts.joined(separator: "、")
    }

    /// 3行目: 直近のAIの返信。状態が読めなくても記録から出す。
    private var secondaryText: String? {
        guard concealReason == nil else { return nil }
        if let line = session.preview.first(where: { !$0.isEmpty }) {
            return AppearancePreferences.maskedPreview(line)
        }
        if let reply = session.lastReply, !reply.isEmpty {
            return AppearancePreferences.maskedPreview(reply)
        }
        return nil
    }

    private var taskSummary: String? {
        guard !session.taskList.isEmpty else { return nil }
        let completed = session.taskList.filter { $0.status == .completed }.count
        return "AIタスク \(completed)/\(session.taskList.count) 完了"
    }

    /// 最後の動きからの経過時間
    private var elapsedText: String {
        let seconds = Int(Date().timeIntervalSince(session.lastActivityAt))
        if seconds < 60 { return "<1m" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        return hours < 24 ? "\(hours)h" : "\(hours / 24)d"
    }
}

/// CLI やセッションの状態を示す小さなラベル。
/// タブのメモの内容。読むだけで、編集はQuickMemoで行う。
private struct TabMemoPopover: View {
    let text: String
    let onOpen: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("タブのメモ")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if let onOpen {
                    Button("QuickMemoで開く", action: onOpen)
                        .controlSize(.small)
                }
            }
            ScrollView(.vertical) {
                Text(text)
                    .font(.system(size: 12))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 240)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 340)
    }
}

struct TagBadge: View {
    enum Style {
        case neutral
        case agent(String)
        case state(AIState)
        case sleep
    }

    let text: String
    var style: Style = .neutral

    private var hasStatusBackground: Bool {
        switch style {
        case .state, .sleep: return true
        case .neutral, .agent: return false
        }
    }

    private var textColor: Color {
        switch style {
        case .neutral: return SubghostTheme.textSecondary
        case .agent: return SubghostTheme.textSecondary
        case .state(let state):
            switch state {
            case .thinking: return SubghostTheme.accent
            case .completed: return SubghostTheme.positive
            case .error: return SubghostTheme.negative
            case .idle: return SubghostTheme.textMuted
            }
        case .sleep: return SubghostTheme.accent
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SubghostTheme.radiusMicro, style: .continuous)

        HStack(spacing: 4) {
            switch style {
            case .agent(let agentID):
                AgentIconView(agentID: agentID, pixelSize: 2)
            case .state(let state):
                if state == .thinking {
                    LiveActivityBars(
                        color: textColor,
                        barWidth: 1.5,
                        spacing: 1.2,
                        maxHeight: 7
                    )
                } else {
                    Rectangle()
                        .fill(textColor)
                        .frame(width: 4, height: 4)
                }
            case .sleep:
                Image(systemName: "moon.zzz")
                    .font(.system(size: 8.5, weight: .medium))
            case .neutral:
                EmptyView()
            }

            Text(text)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(textColor)
        .padding(.horizontal, hasStatusBackground ? 5 : 0)
        .padding(.vertical, 2)
        .background {
            if hasStatusBackground {
                shape.fill(textColor.opacity(0.12))
            }
        }
    }
}

private struct ActivityRow: View {
    let entry: ActivityEntry
    /// 本文を一時的に隠しているか（保存済みの履歴は変えない）
    let isConcealed: Bool
    let hasLiveSession: Bool
    let onOpen: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                AgentBadgeIcon(agentID: entry.agentID, size: 24)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if !entry.isRead {
                            Circle()
                                .fill(tint)
                                .frame(width: 5, height: 5)
                        }
                        Label(entry.kind.displayName, systemImage: iconName)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(tint)
                        Text(sessionName)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(SubghostTheme.textMuted)
                        Spacer()
                        Text(entry.createdAt, style: .relative)
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(SubghostTheme.textMuted)
                    }
                    Text(summary.isEmpty ? entry.agentName : summary)
                        .font(.system(size: 11))
                        .foregroundStyle(SubghostTheme.textSecondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // 終了済みでも内容は読めるべきなので、選択とコピーを許可する。
                        .textSelection(.enabled)
                }

                if hasLiveSession {
                    Text("開く")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isHovering ? SubghostTheme.textPrimary : SubghostTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.white.opacity(isHovering ? 0.14 : 0.07))
                        )
                } else {
                    Text("終了済み")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(SubghostTheme.textMuted)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .notchHighlight(!entry.isRead || isHovering)
            .animation(SubghostTheme.hoverAnimation, value: isHovering)
            .onHover { isHovering = $0 }
        }
        .buttonStyle(.plain)
        // 以前は .disabled(!hasLiveSession) で行全体を無効化しており、
        // 終了済みセッションの本文を読むことも選択することもできなかった。
        // 移動できないことは「終了済み」表示とヒントで伝え、閲覧は妨げない。
        .allowsHitTesting(hasLiveSession)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(hasLiveSession
                           ? "ターミナルのタブへ移動します"
                           : "このセッションは終了しているため移動できません")
    }

    /// セッション名は会話から作られることがあるため、本文と一緒に隠す
    private var sessionName: String { isConcealed ? "" : entry.sessionName }

    private var summary: String { isConcealed ? "（本文は非表示）" : entry.summary }

    private var accessibilityLabel: String {
        var parts = [entry.kind.displayName, entry.agentName, sessionName].filter { !$0.isEmpty }
        if !summary.isEmpty { parts.append(summary) }
        if !entry.isRead { parts.append("未読") }
        if !hasLiveSession { parts.append("終了済み") }
        return parts.joined(separator: "、")
    }

    private var iconName: String {
        switch entry.kind {
        case .completed: return "checkmark.circle"
        case .error: return "exclamationmark.triangle"
        }
    }

    private var tint: Color {
        switch entry.kind {
        case .completed: return SubghostTheme.positive
        case .error: return SubghostTheme.negative
        }
    }
}

// MARK: - 状態ドット

struct StateDot: View {
    let state: AIState
    var pulsing = false
    var size: CGFloat = 9

    /// 「視差効果を減らす」が有効なら点滅させない。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var color: Color {
        SubghostTheme.color(for: state)
    }

    /// 点滅を止めている間も「注意が必要」と分かるよう、リングで強調する。
    private var shouldPulse: Bool { pulsing && !reduceMotion }

    private var baseDot: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
    }

    var body: some View {
        Group {
            if shouldPulse {
                PulsingDot(color: color)
                    .frame(width: size, height: size)
            } else {
                baseDot
            }
        }
        .overlay {
            if pulsing, reduceMotion {
                Circle()
                    .stroke(color, lineWidth: max(1, size * 0.18))
                    .padding(-max(1.5, size * 0.28))
            }
        }
        // 単独では意味を持たないため、既定では装飾扱い。
        // 状態を伝える必要がある箇所では呼び出し側がラベルを付ける。
        .accessibilityHidden(true)
    }
}


/// 点滅する点。
///
/// 作業中はずっと表示されるため、SwiftUIのアニメーションでは画面の更新ごとに
/// アプリ側の再描画が走り続ける。Core Animationへ任せ、描画サーバ側だけで動かす。
private struct PulsingDot: NSViewRepresentable {
    let color: Color

    func makeNSView(context: Context) -> DotView { DotView() }

    func updateNSView(_ view: DotView, context: Context) {
        view.layer?.backgroundColor = NSColor(color).cgColor
    }

    final class DotView: NSView {
        private static let animationKey = "pulse"

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

        override func layout() {
            super.layout()
            layer?.cornerRadius = min(bounds.width, bounds.height) / 2
        }

        /// ウインドウから外れるとアニメーションが失われるため、載るたびに付け直す
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.35
            pulse.duration = 0.7
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.isRemovedOnCompletion = false
            layer?.add(pulse, forKey: Self.animationKey)
        }

        /// 飾りなので、下にある操作を妨げない
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

// MARK: - 使用量の表示

/// レート制限の消費率を精密ゲージ付きで出す
struct UsageBadge: View {
    let usage: UsageStats
    /// 黒いノッチ面の上に置く場合は true。
    /// ポップオーバーのような明るい背景では、白のハードコードでは読めなくなるため
    /// システム色へ切り替える。
    var onDarkBackground = true
    /// メニューバー帯では横幅を抑え、残り時間はヘルプと読み上げだけで伝える。
    var showsRemainingTime = true

    private var labelColor: Color {
        onDarkBackground ? SubghostTheme.textSecondary : .secondary
    }

    private var mutedColor: Color {
        onDarkBackground ? SubghostTheme.textMuted : .secondary
    }

    private var content: some View {
        HStack(spacing: 6) {
            AgentIconView(agentID: usage.agentID, pixelSize: 2)
            if let window = usage.fiveHour {
                windowView(label: "5h", window: window)
            }
            if usage.fiveHour != nil, usage.sevenDay != nil {
                Rectangle()
                    .fill(onDarkBackground ? Color.white.opacity(0.14) : Color.primary.opacity(0.12))
                    .frame(width: 1, height: 10)
                    .accessibilityHidden(true)
            }
            if let window = usage.sevenDay {
                windowView(label: "7d", window: window)
            }
        }
    }

    var body: some View {
        content
        .lineLimit(1)
        .help("\(agentLabel) のレート制限の消費率と、リセットまでの残り時間")
        // 「5h 68% 48m」は目で拾う前提の圧縮表記なので、読み上げは言葉に開く。
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(agentLabel) の使用量")
        .accessibilityValue(usageAccessibilityValue)
    }

    private var usageAccessibilityValue: String {
        var parts: [String] = []
        if let window = usage.fiveHour { parts.append(describe("5時間枠", window)) }
        if let window = usage.sevenDay { parts.append(describe("7日枠", window)) }
        return parts.isEmpty ? "取得できていません" : parts.joined(separator: "、")
    }

    private func describe(_ name: String, _ window: UsageWindow) -> String {
        var text = "\(name) \(Int(window.usedPercent.rounded()))パーセント使用"
        if window.isCritical { text += "、残りわずか" }
        else if window.isWarning { text += "、警告" }
        if let remaining = window.remainingText() { text += "、リセットまで \(remaining)" }
        return text
    }

    private func windowView(label: String, window: UsageWindow) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .regular))
                .foregroundStyle(labelColor)

            PixelMeter(
                fraction: window.usedPercent / 100,
                segments: 5,
                tint: meterColor(for: window),
                track: onDarkBackground ? .white.opacity(0.15) : .primary.opacity(0.13)
            )
            .frame(width: 16, height: 4)

            Text("\(Int(window.usedPercent.rounded()))%")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(color(for: window))

            if showsRemainingTime, let remaining = window.remainingText() {
                Text(remaining)
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(mutedColor)
            }
        }
    }

    private var agentLabel: String {
        switch usage.agentID {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "antigravity": return "Antigravity"
        case "gemini": return "Gemini CLI"
        case "copilot": return "Copilot CLI"
        default: return usage.agentID
        }
    }

    /// しきい値未満は落ち着いたニュートラルに保ち、警告・危険域だけ色を立てる
    private func color(for window: UsageWindow) -> Color {
        if window.isCritical { return SubghostTheme.negative }
        if window.isWarning { return SubghostTheme.warning }
        return onDarkBackground ? SubghostTheme.textPrimary : .primary
    }

    private func meterColor(for window: UsageWindow) -> Color {
        if window.isCritical { return SubghostTheme.negative }
        if window.isWarning { return SubghostTheme.warning }
        return onDarkBackground ? SubghostTheme.accent : Color.accentColor
    }
}


// MARK: - 全AIの使用量ポップオーバー

/// アイコンをクリックしたとき、取得済みの全AIの使用量を並べて出す
struct UsagePopover: View {
    let items: [UsageStats]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("AIごとの使用量")
                .font(.system(size: 12, weight: .semibold))
            ForEach(items, id: \.agentID) { usage in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        AgentBadgeIcon(agentID: usage.agentID, size: 15)
                        Text(agentLabel(usage.agentID))
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                    }
                    if let window = usage.fiveHour {
                        windowDetailRow(label: "5時間枠", window: window)
                    }
                    if let window = usage.sevenDay {
                        windowDetailRow(label: "7日枠", window: window)
                    }
                }
            }
            Text("最後に使ったAIの使用量をノッチに表示しています")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(minWidth: 290)
    }

    private func windowDetailRow(label: String, window: UsageWindow) -> some View {
        let tint: Color = window.isCritical
            ? SubghostTheme.negative
            : (window.isWarning ? SubghostTheme.warning : Color.accentColor)

        return HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)

            PixelMeter(fraction: window.usedPercent / 100, segments: 16, tint: tint, track: .primary.opacity(0.13))
            .frame(width: 96, height: 6)

            Text("\(Int(window.usedPercent.rounded()))%")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(window.isCritical || window.isWarning ? tint : .primary)
                .frame(width: 34, alignment: .trailing)

            if let remaining = window.remainingText() {
                Text(remaining)
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 36, alignment: .trailing)
            }
        }
    }

    private func agentLabel(_ id: String) -> String {
        switch id {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "antigravity": return "Antigravity"
        case "gemini": return "Gemini CLI"
        case "copilot": return "Copilot CLI"
        default: return id
        }
    }
}

//
//  NotchPanel.swift
//  Subghost
//
//  設計書 6.1: ノッチオーバーレイ（NSPanel .nonactivatingPanel / .borderless）
//
//  ノッチUIを載せるウインドウそのものと、その位置・大きさの計算を担う。
//  NotchMetrics が画面ごとのノッチ位置を求め、NotchPanelController が
//  パネルの生成・表示・追従を行い、NotchLayout が寸法定数を持つ。
//
//  NotchPanel が constrainFrameRect(_:to:) を上書きして矩形をそのまま返しているのは
//  必須の処置。これが無いと macOS がパネルをメニューバーの下へ押し下げ、
//  ノッチの位置に固定できなくなる。削除しないこと。
//

import AppKit
import CoreGraphics
import SwiftUI

// MARK: - NSScreen との橋渡し

extension NSScreen {

    /// CoreGraphicsのディスプレイID
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// 再接続・再起動をまたいで安定する識別子。
    /// ディスプレイUUIDを使い、取得できない場合のみ表示名で代用する。
    var stableIdentifier: String {
        guard let displayID,
              let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
              let text = CFUUIDCreateString(nil, uuid) as String?
        else { return localizedName }
        return text
    }

    /// 物理的なノッチを持つか
    var hasPhysicalNotch: Bool { safeAreaInsets.top > 0 }

    var descriptor: ScreenDescriptor {
        ScreenDescriptor(
            id: stableIdentifier,
            name: localizedName,
            hasNotch: hasPhysicalNotch,
            // 主ディスプレイは CGMainDisplayID で判定する。
            // NSScreen.main は「フォーカスされている画面」であり主ディスプレイではない。
            isPrimary: displayID == CGMainDisplayID(),
            isActive: self == NSScreen.main
        )
    }

    /// 設定で選ばれている表示先の画面
    static func preferredNotchScreen(
        preference: DisplayPreference = .current
    ) -> NSScreen? {
        let screens = NSScreen.screens
        guard let chosen = DisplaySelector.select(
            from: screens.map(\.descriptor), preference: preference)
        else { return nil }

        if DiagnosticsPreferences.logDisplaySelection {
            let detail = screens.map {
                "\($0.localizedName)[notch=\($0.hasPhysicalNotch) main=\($0 == NSScreen.main) safeTop=\($0.safeAreaInsets.top)]"
            }.joined(separator: " / ")
            NSLog("Subghost[display] 設定=\(preference) 画面=\(detail) 選択=\(chosen.name)")
        }

        return screens.first { $0.stableIdentifier == chosen.id }
    }
}

// MARK: - ノッチ位置の算出

struct NotchMetrics: Equatable {
    let screenFrame: NSRect
    let hasNotch: Bool
    let notchWidth: CGFloat
    let topInset: CGFloat   // ノッチ高さ（非搭載機はメニューバー相当）
    let topY: CGFloat       // パネル上端のy座標

    /// ノッチ非搭載画面で使う擬似ノッチの幅（実機のノッチ幅に合わせている）
    static let pseudoNotchWidth: CGFloat = 190
    /// メニューバー高さを測れなかった場合の既定値
    static let fallbackMenuBarHeight: CGFloat = 24

    static func compute() -> NotchMetrics {
        // 設定で指定された画面を使う。未指定ならノッチ搭載画面→メインの順 (設計書 6.1)
        guard let screen = NSScreen.preferredNotchScreen() else {
            return NotchMetrics(
                screenFrame: .zero, hasNotch: false,
                notchWidth: pseudoNotchWidth, topInset: fallbackMenuBarHeight, topY: 0)
        }

        return make(
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            safeAreaTop: screen.safeAreaInsets.top,
            auxiliaryWidths: zip(screen.auxiliaryTopLeftArea, screen.auxiliaryTopRightArea)
        )
    }

    /// NSScreenに依存しない寸法計算（テスト対象の純粋ロジック）
    ///
    /// 重要: ノッチの有無によらず `topY` は画面の絶対上端（`frame.maxY`）とする。
    /// `visibleFrame.maxY` はメニューバーを除いた領域の上端なので、
    /// それを使うとメニューバーの高さぶん下にずれて表示されてしまう。
    static func make(
        frame: NSRect,
        visibleFrame: NSRect,
        safeAreaTop: CGFloat,
        auxiliaryWidths: (left: CGFloat, right: CGFloat)?
    ) -> NotchMetrics {
        // 物理ノッチがある画面
        if safeAreaTop > 0, let auxiliaryWidths {
            return NotchMetrics(
                screenFrame: frame,
                hasNotch: true,
                notchWidth: frame.width - auxiliaryWidths.left - auxiliaryWidths.right,
                topInset: safeAreaTop,
                topY: frame.maxY
            )
        }

        // ノッチ非搭載画面：メニューバーに重ねて擬似ノッチを表示する (設計書 12 フォールバック)
        // 高さは決め打ちにせず実測する（外部モニタは30pt、内蔵は32pt など画面ごとに異なる）
        let measured = frame.maxY - visibleFrame.maxY
        let menuBarHeight = measured > 0 ? measured : fallbackMenuBarHeight

        return NotchMetrics(
            screenFrame: frame,
            hasNotch: false,
            notchWidth: pseudoNotchWidth,
            topInset: menuBarHeight,
            topY: frame.maxY
        )
    }
}

/// 2つのオプショナルな矩形から幅の組を作る補助
private func zip(_ left: NSRect?, _ right: NSRect?) -> (left: CGFloat, right: CGFloat)? {
    guard let left, let right else { return nil }
    return (left.width, right.width)
}

// MARK: - パネル

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// macOSはウインドウをメニューバー下に押し下げようとするため、
    /// ノッチ位置（画面最上端）に重ねるには制約を無効化する必要がある
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    /// メモのポップオーバーなど、パネルから出したウインドウも同じ扱いにする
    override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode) {
        super.addChildWindow(childWin, ordered: place)
        childWin.sharingType = sharingType
    }

    /// 画面の共有・収録・撮影に、このパネルを映すかどうか
    func setSharing(_ type: NSWindow.SharingType) {
        guard sharingType != type else { return }
        sharingType = type
        for child in childWindows ?? [] { child.sharingType = type }
    }
}

// MARK: - コントローラ

@MainActor
final class NotchPanelController {

    private unowned let coordinator: AppCoordinator
    private let panel: NotchPanel
    private(set) var metrics: NotchMetrics
    /// NSPanelの拡大中にSwiftUIから届いた実測高さ。アニメーション完了後に反映する。
    private var pendingMeasuredHeight: CGFloat?
    private var isAnimatingFrame = false
    private var pendingFrameTransition: DispatchWorkItem?
    private var menuBarTimer: Timer?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    /// パネルを画面に出しているか（メニューバー追従で切り替わる）
    private var isVisible = true

    /// パネルのウインドウレベル。
    /// メニューバー(24)・ステータスバー(25)より上に置き、全画面アプリの上にも出せるようにする。
    static let panelLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)

    /// パネルの外観・重なり順・入力の設定。
    ///
    /// **設定順序に依存する処理があるため、テストで固定している。**
    /// `isFloatingPanel = true` は副作用として `level` を `.floating`(3) に上書きする。
    /// 先に `level` を指定すると 3 に潰され、メニューバー(24)や全画面アプリより
    /// 下に潜り込んで「表示されない・クリックが通らない」状態になる。
    static func configure(_ panel: NSPanel) {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        // クリックを受け取れるようにする（非アクティブのままでも入力は届く）
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        // makeKeyAndOrderFront でキーウインドウにできるようにする。
        // true のままだと入力欄にフォーカスが渡らないことがある。
        panel.becomesKeyOnlyIfNeeded = false
        // 全画面アプリのスペースにも参加させる
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        // level は isFloatingPanel より必ず後に設定する（上のコメント参照）
        panel.level = panelLevel
    }

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        self.metrics = NotchMetrics.compute()

        panel = NotchPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configure(panel)

        let hostingView = NSHostingView(rootView: NotchView(coordinator: coordinator))
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView

        coordinator.notchMetrics = metrics

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        startOutsideClickMonitoring()
    }

    func show() {
        panel.setFrame(frame(for: coordinator.displayMode), display: true)
        panel.orderFrontRegardless()
        startMenuBarTracking()
    }

    // MARK: - メニューバーへの追従 (追補)

    /// メニューバーの表示状態を見張る間隔（秒）
    private static let menuBarPollInterval: TimeInterval = 1.0

    /// 全画面アプリでメニューバーが隠れている画面では、ノッチUIも隠す。
    private func startMenuBarTracking() {
        menuBarTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: Self.menuBarPollInterval, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated {
                self?.coordinator.refreshPrivacyMode()
                self?.updateVisibility()
            }
        }
        // メニュー操作中などでも止まらないようにする
        RunLoop.main.add(timer, forMode: .common)
        menuBarTimer = timer
        updateVisibility()
    }

    private func updateVisibility() {
        refreshMetricsIfNeeded()
        // 検知は始まった後になるため、有効な間は常に映らないようにしておく
        panel.setSharing(PrivacyModePreferences.concealsDuringScreenSharing ? .none : .readOnly)

        let shouldShow = shouldBeVisible()
        guard shouldShow != isVisible else { return }
        isVisible = shouldShow

        if shouldShow {
            panel.setFrame(frame(for: coordinator.displayMode), display: true)
            panel.orderFrontRegardless()
        } else {
            panel.orderOut(nil)
        }
    }

    /// 表示先や寸法が変わっていたら取り直す。
    ///
    /// 起動直後は `NSScreen.safeAreaInsets` がまだ確定しておらず0を返すことがある。
    /// その瞬間だけを見て一度きりで決めると「ノッチ無し」と誤判定し、
    /// 画面構成が変わるまで誤った画面に出続けてしまう。
    /// 定期的に計算し直して自己修復する。
    private func refreshMetricsIfNeeded() {
        let fresh = NotchMetrics.compute()
        guard fresh != metrics else { return }
        metrics = fresh
        coordinator.notchMetrics = fresh
        panel.setFrame(frame(for: coordinator.displayMode), display: true)
    }

    private func shouldBeVisible() -> Bool {
        // 展開中の案内や一覧は、全画面アプリの上でも見せる
        guard coordinator.displayMode == .compact else { return true }
        if NotchPreferences.hideWhenNoSessions, coordinator.watcher.sessions.isEmpty {
            return false
        }
        guard NotchPreferences.hideInFullScreen else { return true }
        guard let screen = NSScreen.preferredNotchScreen() else { return false }
        return MenuBarVisibility.shouldShowNotch(on: screen)
    }

    /// 設定変更を、次回の定期監視を待たずに表示へ反映する。
    func preferencesChanged() {
        isVisible = !shouldBeVisible()
        updateVisibility()
        modeChanged()
    }

    // MARK: - 外側クリックで収納

    private func startOutsideClickMonitoring() {
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closeForOutsideClickIfNeeded()
            }
        }

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            // パネルから出したポップオーバーの中は、外側として扱わない
            if let self, event.windowNumber != self.panel.windowNumber,
               event.window?.parent !== self.panel {
                self.closeForOutsideClickIfNeeded()
            }
            return event
        }
    }

    private func closeForOutsideClickIfNeeded() {
        guard coordinator.canCloseOnOutsideClick else { return }
        coordinator.dismissExpandedPanel()
    }

    /// モード変更時のパネルフレーム更新。
    ///
    /// NSPanel自体をアニメーションすると「ノッチとは別のウインドウが現れる」見た目になる。
    /// 展開時は透明な表示領域だけを先に確保し、黒いノッチ形状の変形はSwiftUIへ任せる。
    /// 収納時は形状がノッチへ戻り終えてから、透明な表示領域を小さくする。
    func modeChanged() {
        // モード変更を現在のメニューバー表示状態へ即座に反映する
        updateVisibility()

        let target = frame(for: coordinator.displayMode)
        let current = panel.frame
        let needsLargerCanvas = target.width * target.height >= current.width * current.height
        let isCollapsingToNotch = coordinator.displayMode == .compact

        pendingFrameTransition?.cancel()
        pendingFrameTransition = nil

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = isCollapsingToNotch
            ? NotchLayout.collapseAnimationDuration
            : NotchPreferences.expansionAnimationDuration

        // setFrameによるホスティングビューの再レイアウトでも高さ通知が来るため、
        // キャンバスを広げる前から実測値を保留する。
        isAnimatingFrame = !reduceMotion

        // 展開先の透明なキャンバスは先に用意する。黒い面はNotchView内で変形する。
        if needsLargerCanvas || reduceMotion {
            panel.setFrame(target, display: true)
        }

        guard !reduceMotion else {
            isAnimatingFrame = false
            applyPendingMeasuredHeightIfNeeded()
            return
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // 収納時だけ、黒い面が小さくなった後でウインドウ領域を合わせる。
            if !needsLargerCanvas {
                self.panel.setFrame(
                    self.frame(for: self.coordinator.displayMode),
                    display: true
                )
            }
            self.isAnimatingFrame = false
            self.applyPendingMeasuredHeightIfNeeded()
        }
        pendingFrameTransition = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func applyPendingMeasuredHeightIfNeeded() {
        guard let height = pendingMeasuredHeight else { return }
        pendingMeasuredHeight = nil
        applyMeasuredHeight(height)
    }

    // MARK: - フォーカス復帰

    func resignInput() {
        guard panel.isKeyWindow else { return }
        // 一旦orderOutして直前のアプリへキーボードフォーカスを返す
        panel.orderOut(nil)
        panel.orderFrontRegardless()
        // 操作を終えたら元のアプリへフォーカスを戻す
        NSApp.deactivate()
    }

    /// SwiftUIのonHoverは、ビュー差し替えやウインドウの拡大中にも一時的な
    /// mouseExitedを送ることがある。実際の画面座標でパネル内かを確認する。
    func containsCurrentMouseLocation() -> Bool {
        guard isVisible, panel.isVisible else { return false }
        // NSPanel.frameをアニメーション中に繰り返し読むと、AppKitの暗黙フレーム
        // アニメーションが現在値へ同期され、拡大が瞬時に完了して見えることがある。
        // 表示モードから算出した「展開後の予定領域」で判定し、描画には触れない。
        let hoverFrame = frame(for: coordinator.displayMode)
        // 境界上の丸め誤差で内外を往復しないよう、わずかな余裕を持たせる。
        return hoverFrame.insetBy(dx: -3, dy: -3).contains(NSEvent.mouseLocation)
    }

    // MARK: - フレーム計算

    private func frame(for mode: NotchMode) -> NSRect {
        let size: NSSize
        switch mode {
        case .compact:
            size = NSSize(
                width: NotchLayout.canvasWidth(
                    for: metrics.notchWidth + NotchLayout.sideWidth * 2
                ),
                height: metrics.topInset
            )
        case .notification:
            // 送信内容・返信・AIタスクの量に応じて高さを変える。
            // ホバー時のフォーカスカードも一覧と同じ横幅に揃える。
            let session = coordinator.notificationSession ?? coordinator.watcher.activeSession
            let replyLines = session?.preview.isEmpty == false
                ? (session?.preview.count ?? 0)
                : (session?.lastReply?.isEmpty == false ? 1 : 0)
            let taskLines = session?.taskList.count ?? 0
            let hasPrompt = session?.lastUserPrompt?.isEmpty == false
            size = NSSize(width: NotchLayout.canvasWidth(
                for: NotchLayout.contentWidth(for: mode, notchWidth: metrics.notchWidth)),
                          height: NotchLayout.notificationHeight(
                              topInset: metrics.topInset,
                              hasPrompt: hasPrompt,
                              replyLineCount: replyLines,
                              taskCount: taskLines
                          ))
        case .sessions:
            // 一覧は最大高を超えた分だけ内部スクロールする。
            // SwiftUI側のPreferenceで実測した高さをNSPanelへ反映すると、
            // パネルの再レイアウトと測定が連鎖して常駐CPUを消費することがある。
            // 一覧のビューポートと同じ安定した行高見積りを使う。
            let visibleSessions = coordinator.watcher.visibleSessions
            let listHeight = NotchLayout.sessionsListHeight(
                count: visibleSessions.count,
                memoCount: visibleSessions.count { $0.memo != nil }
            )
            let hasSleepBanner = coordinator.sleepScheduler.countdown != nil
                || coordinator.sleepScheduler.isReserved
            let hasHiddenSessionsNotice = coordinator.watcher.revealsHiddenSessions
                || coordinator.watcher.hiddenSessionCount > 0
            let auxiliaryHeight: CGFloat = (hasSleepBanner ? 44 : 0)
                + (hasHiddenSessionsNotice ? 22 : 0)
            let contentHeight: CGFloat
            if coordinator.watcher.sessions.isEmpty {
                contentHeight = metrics.topInset + NotchLayout.emptySessionsCardHeight
                    + NotchLayout.sessionsContentPaddingHeight + auxiliaryHeight
            } else if visibleSessions.isEmpty {
                contentHeight = metrics.topInset + 56 + auxiliaryHeight
            } else {
                contentHeight = metrics.topInset + NotchLayout.sessionsContentPaddingHeight
                    + listHeight + auxiliaryHeight
            }
            size = NSSize(
                width: NotchLayout.canvasWidth(
                    for: NotchLayout.contentWidth(for: mode, notchWidth: metrics.notchWidth)
                ),
                height: min(contentHeight, 520))
        case .activity:
            let listHeight = min(
                CGFloat(coordinator.activity.entries.count) * 66,
                NotchLayout.sessionsListMaxHeight
            )
            size = NSSize(
                width: NotchLayout.canvasWidth(
                    for: NotchLayout.contentWidth(for: mode, notchWidth: metrics.notchWidth)
                ),
                height: min(metrics.topInset + 90 + max(listHeight, 150), 520)
            )
        case .onboarding:
            // 「フック連携」ステップだけ対象CLI数ぶん行が増える。他のステップは短い固定文言。
            let extraRows = coordinator.onboardingStep == .hooks ? HookTarget.allCases.count : 0
            size = NSSize(
                width: NotchLayout.canvasWidth(
                    for: NotchLayout.contentWidth(for: mode, notchWidth: metrics.notchWidth)
                ),
                height: min(metrics.topInset + 150 + CGFloat(extraRows) * 36, 420)
            )
        case .sleep:
            // 残り時間・進捗バー・ボタン列の固定構成。保留理由が出る分だけ余裕を持たせる。
            size = NSSize(
                width: NotchLayout.canvasWidth(
                    for: NotchLayout.contentWidth(for: mode, notchWidth: metrics.notchWidth)
                ),
                height: metrics.topInset + 175
            )
        }
        return NSRect(
            x: metrics.screenFrame.midX - size.width / 2,
            y: metrics.topY - size.height,
            width: size.width,
            height: size.height
        )
    }

    @objc private func screensChanged() {
        relayout()
    }

    /// SwiftUIが実際に描画した高さへパネルを合わせる。
    ///
    /// 高さを見積もりで決めると、描画された内容より下に透明な余白ができる。
    /// パネルは透明部分でもマウスイベントを受け取るため、そこが「見えない当たり判定」になり
    /// 下のアプリやメニューバーへのクリックを奪ってしまう。
    func adjustHeight(to contentHeight: CGFloat, for measuredMode: NotchMode) {
        guard contentHeight > 0 else { return }
        // 内容は輪郭より遅れて差し替える。古いモードの高さで
        // 展開先キャンバスを縮めないよう、現在の表示モードと対応する実測値だけ使う。
        guard measuredMode == coordinator.displayMode else { return }
        let target = ceil(contentHeight)
        if isAnimatingFrame {
            if measuredMode == .compact {
                // 収納中は黒い面が縮み終わるまで大きな透明領域を維持する。
                pendingMeasuredHeight = target
            } else {
                // 展開中は内容がフェードインする前に最終高が分かる。
                // ここでキャンバスを合わせ、展開完了後の二段階の縮小を防ぐ。
                pendingMeasuredHeight = nil
                applyMeasuredHeight(target)
            }
            return
        }
        applyMeasuredHeight(target)
    }

    private func applyMeasuredHeight(_ target: CGFloat) {
        // 1pt以内の誤差で作り直すと再測定と往復してしまうため許容する
        guard abs(panel.frame.height - target) > 1 else { return }

        var frame = panel.frame
        frame.size.height = target
        frame.origin.y = metrics.topY - target
        panel.setFrame(frame, display: true)
    }

    /// 表示先の画面や画面構成が変わったときに、寸法と位置を取り直す
    func relayout() {
        metrics = NotchMetrics.compute()
        coordinator.notchMetrics = metrics
        panel.setFrame(frame(for: coordinator.displayMode), display: true)
        // 表示先を変えた直後は、その画面のメニューバー状態で出し入れを決め直す
        isVisible = !shouldBeVisible()
        updateVisibility()
    }

    deinit {
        menuBarTimer?.invalidate()
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
    }
}

/// レイアウト定数（パネルとSwiftUIビューで共有）
enum NotchLayout {
    static let sideWidth: CGFloat = 44      // コンパクト時、ノッチ左右のアイコン領域幅
    static let expandedHorizontalPadding: CGFloat = 8
    static let expandedBottomPadding: CGFloat = 8
    static let menuBarNotchClearance: CGFloat = 8
    /// 四分円に近い、側面と底面の接線が連続するベジェ制御係数。
    static let cornerBezierControl: CGFloat = 0.447715
    static let topShoulderWidth: CGFloat = 12 // 画面上端とつなぐ外向きのカーブ

    /// コンパクト時にも肩と下角が重ならない範囲を、両方の表示で使う。
    static func cornerRadiusRange(compactHeight: CGFloat) -> ClosedRange<Double> {
        let range = AppearancePreferences.cornerRadiusRange
        let shoulderDepth = min(topShoulderWidth, compactHeight / 2)
        let maximum = min(range.upperBound, Double(max(0, compactHeight - shoulderDepth).rounded(.down)))
        return min(range.lowerBound, maximum)...maximum
    }

    static func cornerRadius(_ requested: Double, compactHeight: CGFloat) -> Double {
        let range = cornerRadiusRange(compactHeight: compactHeight)
        return min(max(requested, range.lowerBound), range.upperBound)
    }

    static let collapseAnimationDuration: TimeInterval = 0.32
    /// セッションが増えてもノッチが画面下まで伸びないよう、一覧部分だけを制限する。
    /// 本文と返信を持つ通常のセッション行の高さ。パネルとSwiftUIで共有する。
    static let sessionRowEstimatedHeight: CGFloat = 92
    static let sessionRowSpacing: CGFloat = 6
    /// メモの1行と、その上の間隔
    static let sessionMemoLineHeight: CGFloat = 18
    /// メニューバー帯と一覧の間隔・下余白。メニューバー自体の高さはtopInsetに含まれる。
    static let sessionsContentPaddingHeight: CGFloat = 16
    static let emptySessionsCardHeight: CGFloat = 136
    /// 一覧に一度に見せる件数から高さを決める。これを超えるぶんはスクロールになる。
    static var sessionsListMaxHeight: CGFloat {
        CGFloat(AppearancePreferences.sessionListMaxRows) * sessionRowEstimatedHeight
    }

    static func sessionsListHeight(count: Int, memoCount: Int = 0) -> CGFloat {
        let height = CGFloat(max(count, 0)) * sessionRowEstimatedHeight
            + CGFloat(max(memoCount, 0)) * sessionMemoLineHeight
        return min(height, sessionsListMaxHeight)
    }

    /// 実測値を利用する場合の純粋な高さ計算。設定した最大表示行ぶんの高さを
    /// 超えた部分はScrollViewへ任せる。通常表示では安定した件数見積りを使う。
    static func sessionsListViewportHeight(
        measuredContentHeight: CGFloat,
        count: Int
    ) -> CGFloat {
        let idealHeight = measuredContentHeight > 0
            ? measuredContentHeight
            : sessionsListHeight(count: count)
        return min(idealHeight, sessionsListMaxHeight)
    }

    /// 通知ポップアップの初期高さ。会話カードは本文行だけでなく見出し・余白を
    /// 必要とするため、単純な行数計算では返答カードが下側に隠れてしまう。
    /// 表示前に十分な領域を確保し、長い返答だけを内部スクロールに委ねる。
    static func notificationHeight(
        topInset: CGFloat,
        hasPrompt: Bool,
        replyLineCount: Int,
        taskCount: Int
    ) -> CGFloat {
        let visibleReplyLines = min(max(replyLineCount, 0), 12)
        let visibleTasks = min(max(taskCount, 0), 3)

        // 送信内容・返答の各セクションは、見出しと1行ぶんの本文でおよそ31pt。
        // 2セクションが並ぶ場合の間隔と外側パディングも先に見込む。
        var previewHeight: CGFloat = 16 // ScrollView内の上下パディング
        var sectionCount = 0
        if hasPrompt {
            previewHeight += 31
            sectionCount += 1
        }
        if visibleReplyLines > 0 {
            previewHeight += 31 + CGFloat(visibleReplyLines - 1) * 17
            sectionCount += 1
        }
        if visibleTasks > 0 {
            previewHeight += 28 + CGFloat(visibleTasks) * 16
            sectionCount += 1
        }
        previewHeight += CGFloat(max(sectionCount - 1, 0)) * 8

        // ノッチ余白、セッションヘッダー、CTA、各VStackの間隔と下余白。
        let chromeHeight = topInset + 117
        let minimum: CGFloat = sectionCount > 1 ? 250 : 200
        return min(max(chromeHeight + previewHeight, minimum), 480)
    }
    /// 展開内容の幅。NSPanelとSwiftUIで共有し、透明な余白や内容の切れを防ぐ。
    static func contentWidth(for mode: NotchMode, notchWidth: CGFloat) -> CGFloat {
        switch mode {
        case .compact:
            return notchWidth + sideWidth * 2
        case .notification:
            // 参考アプリのフォーカスカードと同じ、横長の一枚面にする。
            return max(notchWidth + 470, 660)
        case .sessions:
            // 広い物理ノッチでも、右側の5操作がメニューバー帯に収まる幅を残す。
            return max(notchWidth + 370, 620)
        case .activity:
            return max(notchWidth + 340, 620)
        case .onboarding:
            return max(notchWidth + 250, 580)
        case .sleep:
            return max(notchWidth + 230, 560)
        }
    }

    static func canvasWidth(for surfaceWidth: CGFloat) -> CGFloat {
        surfaceWidth + topShoulderWidth * 2
    }
}

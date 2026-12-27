//
//  PrivacyModeTests.swift
//  SubghostTests
//
//  画面共有・カメラ使用中に本文を隠すかどうかの判断のテスト。
//

import AppKit
import Testing
@testable import Subghost

struct PrivacyModeTests {
    private func reason(
        screen: Bool = false, camera: Bool = false,
        concealsScreen: Bool = true, concealsCamera: Bool = true
    ) -> ConcealReason? {
        ConcealReason.evaluate(
            isScreenCaptured: screen, isCameraInUse: camera,
            concealsDuringScreenSharing: concealsScreen, concealsDuringCameraUse: concealsCamera)
    }

    @Test func 共有もカメラも使っていなければ隠さない() {
        #expect(reason() == nil)
    }

    @Test func 使用中のものを理由として返す() {
        #expect(reason(screen: true) == .screenSharing)
        #expect(reason(camera: true) == .camera)
        #expect(reason(screen: true, camera: true) == .screenSharing)
    }

    @Test func 設定で無効にしたものでは隠さない() {
        #expect(reason(screen: true, concealsScreen: false) == nil)
        #expect(reason(camera: true, concealsCamera: false) == nil)
        #expect(reason(screen: true, camera: true, concealsScreen: false) == .camera)
    }

    @Test func 設定は書き出しの対象に含まれる() {
        #expect(SettingsStore.isPortableKey(PrivacyModePreferences.screenSharingKey))
        #expect(SettingsStore.isPortableKey(PrivacyModePreferences.cameraKey))
    }

    @Test func 隠している間の名前に会話由来のセッション名を使わない() {
        var info = SessionInfo(hookSource: "claude", sessionID: "s", pid: 1, tty: "/dev/ttys001", cwd: "/tmp/project")
        info.sessionTitle = "未公開の企画"
        #expect(info.displayName == "未公開の企画")
        #expect(info.locationName == "project")
    }

    @MainActor
    @Test func パネルから出したウインドウも共有に映さない() {
        let panel = NotchPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        let before = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        let after = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        for window in [panel, before, after] { window.isReleasedWhenClosed = false }

        panel.addChildWindow(before, ordered: .above)
        panel.setSharing(.none)
        panel.addChildWindow(after, ordered: .above)

        #expect(panel.sharingType == .none)
        #expect(before.sharingType == .none)
        #expect(after.sharingType == .none)
        panel.setSharing(.readOnly)
        #expect(before.sharingType == .readOnly)
    }
}

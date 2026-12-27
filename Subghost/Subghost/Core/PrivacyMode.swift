//
//  PrivacyMode.swift
//  Subghost
//
//  画面共有やカメラの使用中に、本文を一時的に隠すかどうかを決める。
//
//  隠すのは表示だけで、設定の「会話本文とAIタスクを表示しない」とは別に扱う。
//  あちらは読み取りを止めて保存済みの履歴も消すため、共有が始まるたびに
//  切り替えると、終わっても元へ戻せなくなる。
//

import CoreMediaIO
import Foundation

// MARK: - 設定

nonisolated enum PrivacyModePreferences {
    static let screenSharingKey = "concealsDuringScreenSharing"
    static let cameraKey = "concealsDuringCameraUse"

    static var concealsDuringScreenSharing: Bool {
        NotchPreferences.bool(forKey: screenSharingKey, default: true)
    }

    static var concealsDuringCameraUse: Bool {
        NotchPreferences.bool(forKey: cameraKey, default: true)
    }
}

// MARK: - 隠す理由 (純粋ロジック)

/// 本文を隠している理由
nonisolated enum ConcealReason: Sendable, Equatable {
    case screenSharing
    case camera

    static func evaluate(
        isScreenCaptured: Bool,
        isCameraInUse: Bool,
        concealsDuringScreenSharing: Bool,
        concealsDuringCameraUse: Bool
    ) -> ConcealReason? {
        if isScreenCaptured, concealsDuringScreenSharing { return .screenSharing }
        if isCameraInUse, concealsDuringCameraUse { return .camera }
        return nil
    }

    var message: String {
        switch self {
        case .screenSharing: return "画面の共有・収録中のため、本文を隠しています"
        case .camera: return "カメラの使用中のため、本文を隠しています"
        }
    }
}

// MARK: - 画面の共有・収録

/// 画面またはウインドウが、ほかのアプリに読み取られ続けているか。
///
/// 公開APIには「自分の画面が共有されているか」を知る手段が無いため、WindowServerの
/// 非公開関数を使う。将来のmacOSで無くなっても落ちないよう実行時に探し、
/// 見つからなければ検知だけを諦める（パネル自体は `sharingType` で映らないようにしている）。
nonisolated enum ScreenCaptureDetector {
    private typealias Query = @convention(c) () -> Bool

    private static let query: Query? = {
        let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        guard let library = dlopen(path, RTLD_LAZY),
              let symbol = dlsym(library, "SLSIsScreenWatcherPresent")
        else { return nil }
        return unsafeBitCast(symbol, to: Query.self)
    }()

    static var isAvailable: Bool { query != nil }

    static var isScreenCaptured: Bool { query?() ?? false }
}

// MARK: - カメラ

/// いずれかのカメラが使われているかを調べる。
/// 映像には触れず、使用中かどうかだけを読むため、カメラの許可は要らない。
nonisolated enum CameraUseDetector {
    /// 最初の呼び出しはカメラの一覧を用意するため時間がかかる。メインスレッドでは呼ばない。
    static func isCameraInUse() -> Bool {
        deviceIDs().contains { isRunning($0) }
    }

    private static func deviceIDs() -> [CMIOObjectID] {
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &address, 0, nil, &size) == 0, size > 0 else { return [] }

        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &address, 0, nil, size, &used, &devices) == 0 else { return [] }
        return Array(devices.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size))
    }

    private static func isRunning(_ device: CMIOObjectID) -> Bool {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard)
        )
        var value: UInt32 = 0
        var used: UInt32 = 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        guard CMIOObjectGetPropertyData(device, &address, 0, nil, size, &used, &value) == 0 else { return false }
        return value != 0
    }
}

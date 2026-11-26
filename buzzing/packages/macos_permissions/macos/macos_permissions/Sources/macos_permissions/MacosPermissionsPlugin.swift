import Cocoa
import FlutterMacOS
import AVFoundation

/// Buzzing 自研 macOS 隐私权限插件。
///
/// 只做三件事：摄像头、麦克风、屏幕录制。相比已停维护的
/// `flutter_macos_permissions`，去掉了通知/定位/蓝牙/全盘访问等未使用能力，
/// 避免引入 ScreenCaptureKit、CoreLocation、CoreBluetooth 等重依赖。
public class MacosPermissionsPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "buzzing/macos_permissions",
      binaryMessenger: registrar.messenger)
    registrar.addMethodCallDelegate(MacosPermissionsPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    // MARK: 摄像头 / 麦克风（AVFoundation）
    case "requestCamera":
      requestAVAccess(for: .video, result: result)

    case "requestMicrophone":
      requestAVAccess(for: .audio, result: result)

    case "cameraStatus":
      result(mapAVStatus(AVCaptureDevice.authorizationStatus(for: .video)))

    case "microphoneStatus":
      result(mapAVStatus(AVCaptureDevice.authorizationStatus(for: .audio)))

    // MARK: 屏幕录制（CoreGraphics）
    case "requestScreenRecording":
      result(requestScreenRecordingAccess())

    case "screenRecordingStatus":
      result(CGPreflightScreenCaptureAccess() ? "authorized" : "denied")

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Helpers

  /// 未决定时才弹系统面板；已决定时直接把结果回给 Dart 层。
  private func requestAVAccess(
    for mediaType: AVMediaType, result: @escaping FlutterResult
  ) {
    let status = AVCaptureDevice.authorizationStatus(for: mediaType)
    switch status {
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: mediaType) { granted in
        NSLog("[MacosPermissions] requestAccess(\(mediaType.rawValue)) -> \(granted)")
        DispatchQueue.main.async { result(granted) }
      }
    default:
      let granted = status == .authorized
      NSLog("[MacosPermissions] requestAccess(\(mediaType.rawValue)) already \(mapAVStatus(status))")
      result(granted)
    }
  }

  /// 返回用户是否已同意授予屏幕录制权限。
  ///
  /// 首次调用会弹出系统面板；用户同意后需重启 App 才能真正采集屏幕。
  private func requestScreenRecordingAccess() -> Bool {
    if CGPreflightScreenCaptureAccess() {
      return true
    }
    let granted = CGRequestScreenCaptureAccess()
    NSLog("[MacosPermissions] CGRequestScreenCaptureAccess -> \(granted)")
    return granted
  }

  private func mapAVStatus(_ status: AVAuthorizationStatus) -> String {
    switch status {
    case .authorized:
      return "authorized"
    case .denied:
      return "denied"
    case .restricted:
      return "restricted"
    case .notDetermined:
      return "notDetermined"
    @unknown default:
      return "unknown"
    }
  }
}

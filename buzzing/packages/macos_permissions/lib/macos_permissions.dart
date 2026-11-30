import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// macOS 隐私权限的授权状态。
enum MacosPermissionStatus {
  /// 用户已授权。
  authorized,

  /// 用户已拒绝。
  denied,

  /// 尚未询问过用户（首次调用 request* 会弹出系统面板）。
  notDetermined,

  /// 被家长控制 / MDM 等策略限制，用户无法自行更改。
  restricted,

  /// 未知状态（仅 macOS 上可能出现）。
  unknown,
}

/// macOS 隐私权限请求入口。
///
/// 非 macOS 平台全部为 no-op：`request*` 直接返回 `true`，`*Status` 返回
/// [MacosPermissionStatus.authorized]，保证 Windows / Linux 构建与运行不受影响。
class MacosPermissions {
  MacosPermissions._();

  static const MethodChannel _channel =
      MethodChannel('buzzing/macos_permissions');

  static bool get _isMacOS =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  /// 请求摄像头权限。
  ///
  /// 若用户尚未决定会弹出系统授权面板；已决定时直接返回既有结果。
  static Future<bool> requestCamera() => _request('requestCamera');

  /// 请求麦克风权限。
  static Future<bool> requestMicrophone() => _request('requestMicrophone');

  /// 请求屏幕录制权限。
  ///
  /// 注意：用户首次同意后，需要重启 App 才能真正采集屏幕。
  static Future<bool> requestScreenRecording() =>
      _request('requestScreenRecording');

  /// 查询摄像头权限状态。
  static Future<MacosPermissionStatus> cameraStatus() =>
      _status('cameraStatus');

  /// 查询麦克风权限状态。
  static Future<MacosPermissionStatus> microphoneStatus() =>
      _status('microphoneStatus');

  /// 查询屏幕录制权限状态。
  ///
  /// 该状态反映的是**当前进程**是否已获得采集能力，故首次授权后、重启前
  /// 仍会返回 [MacosPermissionStatus.denied]。
  static Future<MacosPermissionStatus> screenRecordingStatus() =>
      _status('screenRecordingStatus');

  static Future<bool> _request(String method) async {
    if (!_isMacOS) return true;
    try {
      final granted = await _channel.invokeMethod<bool>(method);
      return granted ?? false;
    } on PlatformException catch (e) {
      debugPrint('[MacosPermissions] $method failed: ${e.code} ${e.message}');
      return false;
    } on MissingPluginException {
      // 原生端未注册（例如直接在未集成插件的宿主里跑）：降级为不阻塞业务流程。
      debugPrint('[MacosPermissions] $method: plugin not registered');
      return false;
    }
  }

  static Future<MacosPermissionStatus> _status(String method) async {
    if (!_isMacOS) return MacosPermissionStatus.authorized;
    try {
      final value = await _channel.invokeMethod<String>(method);
      return _parseStatus(value);
    } on PlatformException catch (e) {
      debugPrint('[MacosPermissions] $method failed: ${e.code} ${e.message}');
      return MacosPermissionStatus.unknown;
    } on MissingPluginException {
      debugPrint('[MacosPermissions] $method: plugin not registered');
      return MacosPermissionStatus.unknown;
    }
  }

  static MacosPermissionStatus _parseStatus(String? value) {
    switch (value) {
      case 'authorized':
      case 'granted':
        return MacosPermissionStatus.authorized;
      case 'denied':
        return MacosPermissionStatus.denied;
      case 'notDetermined':
        return MacosPermissionStatus.notDetermined;
      case 'restricted':
        return MacosPermissionStatus.restricted;
      default:
        return MacosPermissionStatus.unknown;
    }
  }
}

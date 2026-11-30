# macOS 隐私权限插件

Buzzing 自研，替代已停止维护的 [`flutter_macos_permissions`](https://pub.dev/packages/flutter_macos_permissions)。

## 为什么要自研

1. 上游最后一次发布是 2.1.0，且 2.1.0 的 SwiftPM 集成缺陷导致链接/嵌入失败（见 `buzzing/pubspec.yaml` 里的版本锁定注释），只能钉在 2.0.8。
2. Flutter 已明确「不支持 SwiftPM 的插件将来会构建失败」，上游无人修复。
3. 业务实际只用到 3 个 API（摄像头、麦克风、屏幕录制），上游却引入 ScreenCaptureKit / CoreLocation / CoreBluetooth / UserNotifications / FileProvider 一堆依赖。

## 支持范围

| 平台 | 行为 |
|------|------|
| macOS 12+ | 真实调用系统隐私授权 |
| 其它平台 | 全部 no-op，`request*` 返回 `true`，`*Status` 返回 `authorized`（保证 Windows/Linux 可编译可运行） |

> 摄像头 / 麦克风在 Windows、Linux 上由 `permission_handler` 或系统提示负责，本插件不介入。

## API

```dart
import 'package:macos_permissions/macos_permissions.dart';

// 请求（不确定时弹系统面板，已决定时直接返回结果）
final camOk = await MacosPermissions.requestCamera();
final micOk = await MacosPermissions.requestMicrophone();
final screenOk = await MacosPermissions.requestScreenRecording();

// 查询当前状态
final status = await MacosPermissions.screenRecordingStatus(); // MacosPermissionStatus
```

## 宿主工程必须配置

`macos/Runner/Info.plist` 需要用途描述，否则请求权限时进程会被系统终止：

```xml
<key>NSCameraUsageDescription</key>
<string>用于视频会议</string>
<key>NSMicrophoneUsageDescription</key>
<string>用于语音通话与会议</string>
```

`macos/Runner/DebugProfile.entitlements` / `Release.entitlements`（App Sandbox 下）：

```xml
<key>com.apple.security.device.camera</key>
<true/>
<key>com.apple.security.device.audio-input</key>
<true/>
```

## 屏幕录制注意事项

- 使用 `CGPreflightScreenCaptureAccess` / `CGRequestScreenCaptureAccess`（CoreGraphics，macOS 10.15+），不引入 ScreenCaptureKit。
- 用户首次授权后，**系统要求 App 重启**才能生效（`requestScreenRecording` 返回 `true` 只代表「用户已同意」，不代表当前进程已获得采集能力）。
- macOS 15+ 系统会周期性复现授权提示，属于系统行为。

## 实现说明

- 单一源码树 `macos/macos_permissions/Sources/macos_permissions/`，CocoaPods（podspec）与 SwiftPM（Package.swift）共用，避免再次出现"只支持 Pod"的问题。
- MethodChannel: `buzzing/macos_permissions`

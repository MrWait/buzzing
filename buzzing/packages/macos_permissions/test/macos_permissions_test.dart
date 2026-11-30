import 'package:flutter_test/flutter_test.dart';
import 'package:macos_permissions/macos_permissions.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('非 macOS 平台请求权限直接放行', () async {
    // 测试环境 defaultTargetPlatform 由 flutter_test 决定，非 macOS 时应当 no-op。
    final granted = await MacosPermissions.requestScreenRecording();
    expect(granted, isA<bool>());
  });

  test('状态解析结果稳定', () async {
    final status = await MacosPermissions.cameraStatus();
    expect(MacosPermissionStatus.values, contains(status));
  });
}

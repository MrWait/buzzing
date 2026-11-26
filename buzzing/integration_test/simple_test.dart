import 'package:flutter_test/flutter_test.dart';
import 'package:buzzing/ffi/rust/frb_generated.dart';
import 'package:integration_test/integration_test.dart';

/// Rust FFI 链路冒烟测试。
///
/// 只验证 flutter_rust_bridge 能在真实设备上完成初始化（动态库可加载、
/// codegen 版本一致）。原模板里的 `Hello, Tom!` 断言是 `flutter create`
/// 残留，且引用了已不存在的 `package:buzzing/src/rust/frb_generated.dart`，
/// 已替换。
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('rust bridge 在设备上可初始化', (WidgetTester tester) async {
    await RustLib.init();
    expect(true, isTrue);
  });
}

import 'package:buzzing/provider/sdk_provider.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Single AiService instance so the push callback is registered once and all
/// AI pages share the same event stream.
final aiServiceProvider = Provider<AiService>((ref) {
  return AiService(ref.watch(sdkProvider));
});

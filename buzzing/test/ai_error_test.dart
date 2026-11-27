import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/service/ai_error.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('maps SDK error codes to friendly text', () {
    expect(
      aiErrorMessage(Exception('runtime_unavailable: spawn failed')),
      t.aiErrRuntime,
    );
    expect(aiErrorMessage(Exception('model_auth: 401')), t.aiErrAuth);
    expect(
      aiErrorMessage(Exception('model_rate_limited: 429')),
      t.aiErrRateLimited,
    );
    expect(
      aiErrorMessage(Exception('context_limit: too long')),
      t.aiErrContext,
    );
    expect(
      aiErrorMessage(Exception('workspace_invalid: missing')),
      t.aiErrWorkspace,
    );
    expect(aiErrorMessage(Exception('storage: disk')), t.aiErrStorage);
  });

  test('keeps unknown errors intact', () {
    expect(aiErrorMessage(Exception('boom')), contains('boom'));
  });
}

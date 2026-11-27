import 'package:buzzing/i18n/strings.g.dart';

/// Map SDK error codes (see app-ai `AiError::code`) to actionable text.
String aiErrorMessage(Object error) {
  final text = error.toString();
  if (text.contains('runtime_unavailable') ||
      text.contains('runtime_crashed')) {
    return t.aiErrRuntime;
  }
  if (text.contains('model_auth')) return t.aiErrAuth;
  if (text.contains('model_rate_limited')) return t.aiErrRateLimited;
  if (text.contains('context_limit')) return t.aiErrContext;
  if (text.contains('workspace_invalid')) return t.aiErrWorkspace;
  if (text.contains('storage')) return t.aiErrStorage;
  return text;
}

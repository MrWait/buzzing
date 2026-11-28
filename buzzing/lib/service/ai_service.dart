import 'dart:async';

import 'package:buzzing/controller/sdk_controller.dart';
import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/models/idl/command.pb.dart';
import 'package:flutter/foundation.dart';
import 'package:protobuf/protobuf.dart';

/// Thin Flutter wrapper over the SDK's `invoke` entry for AI local commands.
///
/// Local AI commands use the 2100-2199 segment; the SDK maps them to
/// `ai_local.proto` and returns an `AiLocalResponse`.
class AiService {
  AiService(this.sdk) {
    sdk?.regPushCallback(Command.AI_LOCAL_EVENT.value, (dynamic data) {
      try {
        final bytes = data is Uint8List
            ? data
            : Uint8List.fromList(List<int>.from(data as List));
        pushEvent(AiLocalEvent.fromBuffer(bytes));
      } catch (_) {
        // Ignore malformed push payloads; the request path still reports errors.
      }
    });
  }

  /// Test-only constructor: no FFI push registration; overrides must provide
  /// every command the widget under test uses.
  AiService.forTest() : sdk = null;

  final SdkController? sdk;
  final _events = StreamController<AiLocalEvent>.broadcast();
  final _history = <String, List<AiLocalEvent>>{};

  /// Streaming ACP events pushed by AppAi (`Command.AI_LOCAL_EVENT`).
  Stream<AiLocalEvent> get events => _events.stream;

  /// Events replayed by `session/load`, buffered so a newly opened chat can
  /// render history before subscribing to the live stream.
  List<AiLocalEvent> bufferedEvents(String sessionId) =>
      List.unmodifiable(_history[sessionId] ?? const []);

  /// Feed an event into the same buffer/stream used by FFI pushes. Kept
  /// visible for widget tests that do not own an SDK controller.
  @visibleForTesting
  void pushEvent(AiLocalEvent event) {
    final history = _history.putIfAbsent(event.sessionId, () => []);
    history.add(event);
    if (history.length > 2000) {
      history.removeRange(0, history.length - 2000);
    }
    _events.add(event);
  }

  static const int _commandOffset = 2000;

  Future<Uint8List> _invoke(AiLocalCmd cmd, GeneratedMessage request) async {
    final command = Command.values.firstWhere(
      (value) => value.value == cmd.value + _commandOffset,
      orElse: () => throw AiException('AI command not registered: ${cmd.name}'),
    );
    final req = AiLocalRequest.create()
      ..cmd = cmd
      ..payload = request.writeToBuffer();
    final controller = sdk;
    if (controller == null) {
      throw AiException(t.aiError);
    }
    final result = await controller.invokeAsync(command, req.writeToBuffer());
    if (result.data == null) {
      throw AiException(t.aiError);
    }
    final response = AiLocalResponse.fromBuffer(result.data!);
    if (response.code != 0) {
      throw AiException(
        response.message.isEmpty ? t.aiError : response.message,
      );
    }
    return Uint8List.fromList(response.payload);
  }

  Future<RuntimeStatus> runtimeStatus() async {
    final bytes = await _invoke(
      AiLocalCmd.AI_LOCAL_RUNTIME_STATUS,
      RuntimeStatus.create(),
    );
    return RuntimeStatus.fromBuffer(bytes);
  }

  Future<ModelList> modelList() async {
    final bytes = await _invoke(
      AiLocalCmd.AI_LOCAL_MODEL_LIST,
      ModelList.create(),
    );
    return ModelList.fromBuffer(bytes);
  }

  Future<void> runtimeRestart() async {
    await _invoke(AiLocalCmd.AI_LOCAL_RUNTIME_RESTART, RuntimeStatus.create());
  }

  Future<ProviderList> providerList() async {
    final bytes = await _invoke(
      AiLocalCmd.AI_LOCAL_PROVIDER_LIST,
      ProviderList.create(),
    );
    return ProviderList.fromBuffer(bytes);
  }

  Future<ProviderInfo> providerSet({
    required String id,
    required String name,
    required String baseUrl,
    required String apiKey,
    required List<String> models,
  }) async {
    final request = ProviderSetRequest.create()
      ..id = id
      ..name = name
      ..baseUrl = baseUrl
      ..apiKey = apiKey
      ..models.addAll(models);
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_PROVIDER_SET, request);
    return ProviderInfo.fromBuffer(bytes);
  }

  Future<void> providerDelete(String id) async {
    final request = ProviderRef.create()..id = id;
    await _invoke(AiLocalCmd.AI_LOCAL_PROVIDER_DELETE, request);
  }

  Future<ProviderTestResult> providerTest(String id) async {
    final request = ProviderRef.create()..id = id;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_PROVIDER_TEST, request);
    return ProviderTestResult.fromBuffer(bytes);
  }

  Future<WorkspaceGroupList> workspaceGroups() async {
    final bytes = await _invoke(
      AiLocalCmd.AI_LOCAL_WORKSPACE_GROUPS,
      WorkspaceGroupList.create(),
    );
    return WorkspaceGroupList.fromBuffer(bytes);
  }

  Future<void> workspacePin(String path, bool pinned) async {
    final request = WorkspacePinRequest.create()
      ..path = path
      ..pinned = pinned;
    await _invoke(AiLocalCmd.AI_LOCAL_WORKSPACE_PIN, request);
  }

  Future<void> workspaceRename(String path, String name) async {
    final request = WorkspaceRenameRequest.create()
      ..path = path
      ..name = name;
    await _invoke(AiLocalCmd.AI_LOCAL_WORKSPACE_RENAME, request);
  }

  Future<void> workspaceRemove(String path) async {
    final request = WorkspaceRef.create()..path = path;
    await _invoke(AiLocalCmd.AI_LOCAL_WORKSPACE_REMOVE, request);
  }

  Future<void> workspaceReveal(String path) async {
    final request = WorkspaceRef.create()..path = path;
    await _invoke(AiLocalCmd.AI_LOCAL_WORKSPACE_REVEAL, request);
  }

  Future<FsTreeResult> fsTree(
    String workspacePath, {
    int maxDepth = 2,
    int maxEntries = 200,
  }) async {
    final request = FsTreeRequest.create()
      ..workspacePath = workspacePath
      ..maxDepth = maxDepth
      ..maxEntries = maxEntries;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_FS_TREE, request);
    return FsTreeResult.fromBuffer(bytes);
  }

  Future<WorkspaceList> workspaceList() async {
    final bytes = await _invoke(
      AiLocalCmd.AI_LOCAL_WORKSPACE_LIST,
      WorkspaceList.create(),
    );
    return WorkspaceList.fromBuffer(bytes);
  }

  Future<SessionList> sessionList(String workspacePath) async {
    final request = SessionListRequest.create()..workspacePath = workspacePath;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_SESSION_LIST, request);
    return SessionList.fromBuffer(bytes);
  }

  Future<SessionSummary> sessionCreate({
    required String workspacePath,
    required String model,
    required String mode,
  }) async {
    final request = SessionCreateRequest.create()
      ..workspacePath = workspacePath
      ..model = model
      ..mode = mode;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_SESSION_CREATE, request);
    return SessionSummary.fromBuffer(bytes);
  }

  Future<FsList> fsList(String workspacePath, String relativePath) async {
    final request = FsListRequest.create()
      ..workspacePath = workspacePath
      ..relativePath = relativePath;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_FS_LIST, request);
    return FsList.fromBuffer(bytes);
  }

  Future<FsSearchResult> fsSearch(
    String workspacePath,
    String query, {
    int limit = 100,
  }) async {
    final request = FsSearchRequest.create()
      ..workspacePath = workspacePath
      ..query = query
      ..limit = limit;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_FS_SEARCH, request);
    return FsSearchResult.fromBuffer(bytes);
  }

  Future<FsGrepResult> fsGrep(
    String workspacePath,
    String query, {
    int limit = 100,
    bool caseSensitive = false,
  }) async {
    final request = FsGrepRequest.create()
      ..workspacePath = workspacePath
      ..query = query
      ..limit = limit
      ..caseSensitive = caseSensitive;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_FS_GREP, request);
    return FsGrepResult.fromBuffer(bytes);
  }

  Future<void> revertFile(
    String workspacePath,
    String path,
    String oldText,
  ) async {
    final request = RevertFileRequest.create()
      ..workspacePath = workspacePath
      ..path = path
      ..oldText = oldText;
    await _invoke(AiLocalCmd.AI_LOCAL_REVERT_FILE, request);
  }

  Future<void> loadSession(String sessionId, String workspacePath) async {
    // `session/load` replays the full history; drop the live buffer first so
    // reopening a session does not duplicate messages.
    _history.remove(sessionId);
    final request = SessionLoadRequest.create()
      ..sessionId = sessionId
      ..workspacePath = workspacePath;
    await _invoke(AiLocalCmd.AI_LOCAL_SESSION_LOAD, request);
  }

  Future<SessionSummary> forkSession(
    String sessionId,
    String workspacePath,
  ) async {
    final request = SessionForkRequest.create()
      ..sessionId = sessionId
      ..workspacePath = workspacePath;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_SESSION_FORK, request);
    return SessionSummary.fromBuffer(bytes);
  }

  Future<Workspace> workspaceOpen(String path, {String name = ''}) async {
    final request = Workspace.create()
      ..path = path
      ..name = name;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_WORKSPACE_OPEN, request);
    return Workspace.fromBuffer(bytes);
  }

  Future<AttachmentRef> attach(String path) async {
    final request = AttachmentAddRequest.create()..path = path;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_ATTACHMENT_ADD, request);
    return AttachmentRef.fromBuffer(bytes);
  }

  Future<PromptResult> prompt(
    String sessionId,
    String text, {
    List<AttachmentRef> attachments = const [],
  }) async {
    final request = PromptRequest.create()
      ..sessionId = sessionId
      ..text = text
      ..attachments.addAll(attachments);
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_PROMPT_SEND, request);
    return PromptResult.fromBuffer(bytes);
  }

  Future<void> cancel(String sessionId) async {
    final request = SessionRef.create()..sessionId = sessionId;
    await _invoke(AiLocalCmd.AI_LOCAL_PROMPT_CANCEL, request);
  }

  Future<void> respondPermission(String requestId, String optionId) async {
    final request = PermissionReply.create()
      ..requestId = requestId
      ..optionId = optionId;
    await _invoke(AiLocalCmd.AI_LOCAL_PERMISSION_REPLY, request);
  }

  Future<ConfigResult> configGet(String sessionId) async {
    final request = ConfigGet.create()..sessionId = sessionId;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_CONFIG_GET, request);
    return ConfigResult.fromBuffer(bytes);
  }

  Future<void> configSet(
    String sessionId, {
    required String configId,
    required String value,
  }) async {
    final request = ConfigSet.create()
      ..sessionId = sessionId
      ..configId = configId
      ..value = value;
    await _invoke(AiLocalCmd.AI_LOCAL_CONFIG_SET, request);
  }

  Future<PermissionPolicy> permissionGet() async {
    final bytes = await _invoke(
      AiLocalCmd.AI_LOCAL_PERMISSION_GET,
      PermissionPolicy.create(),
    );
    return PermissionPolicy.fromBuffer(bytes);
  }

  Future<void> permissionSet(PermissionPolicy policy) async {
    await _invoke(AiLocalCmd.AI_LOCAL_PERMISSION_SET, policy);
  }

  Future<String> runtimeDiagnose() async {
    final bytes = await _invoke(
      AiLocalCmd.AI_LOCAL_RUNTIME_DIAGNOSE,
      DiagnoseResult.create(),
    );
    return DiagnoseResult.fromBuffer(bytes).json;
  }

  Future<SessionSummary> setPinned(String sessionId, bool pinned) async {
    final request = SessionPinRequest.create()
      ..sessionId = sessionId
      ..pinned = pinned;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_SESSION_PIN, request);
    return SessionSummary.fromBuffer(bytes);
  }

  Future<SessionSummary> rename(String sessionId, String title) async {
    final request = SessionRenameRequest.create()
      ..sessionId = sessionId
      ..title = title;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_SESSION_RENAME, request);
    return SessionSummary.fromBuffer(bytes);
  }

  Future<void> delete(String sessionId) async {
    final request = SessionRef.create()..sessionId = sessionId;
    await _invoke(AiLocalCmd.AI_LOCAL_SESSION_DELETE, request);
  }

  Future<SkillList> skillList(
    String workspacePath, {
    String scope = 'workspace',
  }) async {
    final request = SkillListRequest.create()
      ..workspacePath = workspacePath
      ..scope = scope;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_SKILL_LIST, request);
    return SkillList.fromBuffer(bytes);
  }

  Future<SkillInfo> skillAdd({
    required String workspacePath,
    required String id,
    required String name,
    required String description,
    required String content,
    String scope = 'workspace',
  }) async {
    final request = SkillAddRequest.create()
      ..workspacePath = workspacePath
      ..id = id
      ..name = name
      ..description = description
      ..content = content
      ..scope = scope;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_SKILL_ADD, request);
    return SkillInfo.fromBuffer(bytes);
  }

  Future<void> skillRemove(
    String workspacePath,
    String id, {
    String scope = 'workspace',
  }) async {
    final request = SkillRef.create()
      ..workspacePath = workspacePath
      ..id = id
      ..scope = scope;
    await _invoke(AiLocalCmd.AI_LOCAL_SKILL_REMOVE, request);
  }

  Future<SkillInfo> skillSetEnabled(
    String workspacePath,
    String id,
    bool enabled, {
    String scope = 'workspace',
  }) async {
    final request = SkillSetEnabled.create()
      ..workspacePath = workspacePath
      ..id = id
      ..enabled = enabled
      ..scope = scope;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_SKILL_ENABLE, request);
    return SkillInfo.fromBuffer(bytes);
  }

  Future<HistorySearchResult> search(String query) async {
    final request = HistorySearchRequest.create()
      ..query = query
      ..limit = 50;
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_HISTORY_SEARCH, request);
    return HistorySearchResult.fromBuffer(bytes);
  }

  Future<String> export(String sessionId, String workspacePath) async {
    final request = SessionExportRequest.create()
      ..sessionId = sessionId
      ..workspacePath = workspacePath
      ..format = 'markdown';
    final bytes = await _invoke(AiLocalCmd.AI_LOCAL_SESSION_EXPORT, request);
    return String.fromCharCodes(bytes);
  }
}

class AiException implements Exception {
  AiException(this.message);
  final String message;

  @override
  String toString() => message;
}

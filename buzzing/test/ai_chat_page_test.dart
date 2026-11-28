import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/page/ai/ai_chat_page.dart';
import 'package:buzzing/page/ai/ai_chat_view.dart';
import 'package:buzzing/page/ai/ai_file_browser.dart';
import 'package:buzzing/page/ai/ai_settings_page.dart';
import 'package:buzzing/page/ai/ai_skills_page.dart';
import 'package:buzzing/page/ai/ai_work_page.dart';
import 'package:buzzing/provider/ai_provider.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeAiService extends AiService {
  _FakeAiService() : super.forTest();

  final prompts = <String>[];
  final reverts = <String>[];
  final sessions = <SessionSummary>[
    SessionSummary.create()
      ..id = 'ses_1'
      ..workspaceId = Int64(2)
      ..title = 'Existing session'
      ..status = 'idle'
      ..model = 'fake/model'
      ..mode = 'build',
  ];
  final skills = <SkillAddRequest>[];
  final skillListScopes = <String>[];

  @override
  Future<ConfigResult> configGet(String sessionId) async {
    return ConfigResult.create()
      ..model = 'fake/model'
      ..mode = 'build';
  }

  @override
  Future<ModelList> modelList() async {
    return ModelList.create()
      ..models.add(
        ModelInfo.create()
          ..id = 'fake/model'
          ..provider = 'fake'
          ..name = 'Fake Model',
      );
  }

  @override
  Future<SkillList> skillList(
    String workspacePath, {
    String scope = 'workspace',
  }) async {
    skillListScopes.add(scope);
    return SkillList.create();
  }

  @override
  Future<SkillInfo> skillAdd({
    required String workspacePath,
    required String id,
    required String name,
    required String description,
    required String content,
    String scope = 'workspace',
  }) async {
    skills.add(
      SkillAddRequest.create()
        ..workspacePath = workspacePath
        ..id = id
        ..name = name
        ..description = description
        ..content = content,
    );
    return SkillInfo.create()
      ..id = id
      ..name = name
      ..description = description
      ..content = content
      ..enabled = true;
  }

  @override
  Future<FsList> fsList(String workspacePath, String relativePath) async {
    final list = FsList.create()..relativePath = relativePath;
    if (relativePath.isEmpty) {
      list.entries.addAll([
        FsEntry.create()
          ..name = 'src'
          ..path = '$workspacePath/src'
          ..isDir = true,
        FsEntry.create()
          ..name = 'README.md'
          ..path = '$workspacePath/README.md'
          ..isDir = false
          ..sizeBytes = Int64(12),
      ]);
    } else {
      list.entries.add(
        FsEntry.create()
          ..name = 'main.rs'
          ..path = '$workspacePath/src/main.rs'
          ..isDir = false
          ..sizeBytes = Int64(10),
      );
    }
    return list;
  }

  @override
  Future<FsSearchResult> fsSearch(
    String workspacePath,
    String query, {
    int limit = 100,
  }) async {
    return FsSearchResult.create()
      ..entries.add(
        FsEntry.create()
          ..name = 'main.rs'
          ..path = '$workspacePath/src/main.rs'
          ..isDir = false
          ..sizeBytes = Int64(10),
      );
  }

  @override
  Future<FsGrepResult> fsGrep(
    String workspacePath,
    String query, {
    int limit = 100,
    bool caseSensitive = false,
  }) async {
    return FsGrepResult.create()
      ..matches.add(
        FsGrepMatch.create()
          ..path = '$workspacePath/src/main.rs'
          ..line = 2
          ..preview = 'let Needle = 1;',
      );
  }

  @override
  Future<void> revertFile(
    String workspacePath,
    String path,
    String oldText,
  ) async {
    reverts.add(path);
  }

  @override
  Future<WorkspaceGroupList> workspaceGroups() async {
    return WorkspaceGroupList.create()
      ..groups.addAll([
        WorkspaceGroup.create()
          ..workspace = (Workspace.create()
            ..id = Int64(1)
            ..path = '/tmp/global'
            ..name = 'Global'
            ..kind = 'global'),
        WorkspaceGroup.create()
          ..workspace = (Workspace.create()
            ..id = Int64(2)
            ..path = '/tmp/workspace'
            ..name = 'workspace'
            ..kind = 'project')
          ..sessions.addAll(sessions),
      ]);
  }

  @override
  Future<HistorySearchResult> search(String query) async {
    return HistorySearchResult.create()
      ..sessions.addAll(
        sessions.where(
          (session) =>
              session.title.toLowerCase().contains(query.toLowerCase()),
        ),
      );
  }

  @override
  Future<FsTreeResult> fsTree(
    String workspacePath, {
    int maxDepth = 2,
    int maxEntries = 200,
  }) async {
    return FsTreeResult.create()
      ..entries.add(
        FsTreeEntry.create()
          ..path = 'src/main.rs'
          ..isDir = false
          ..depth = 2,
      );
  }

  @override
  Future<WorkspaceList> workspaceList() async {
    return WorkspaceList.create()
      ..workspaces.add(
        Workspace.create()
          ..path = '/tmp/workspace'
          ..name = 'workspace',
      );
  }

  @override
  Future<Workspace> workspaceOpen(String path, {String name = ''}) async {
    return Workspace.create()
      ..path = path
      ..name = name;
  }

  @override
  Future<SessionList> sessionList(String workspacePath) async {
    return SessionList.create()..sessions.addAll(sessions);
  }

  @override
  Future<SessionSummary> sessionCreate({
    required String workspacePath,
    required String model,
    required String mode,
  }) async {
    final session = SessionSummary.create()
      ..id = 'ses_${sessions.length + 1}'
      ..workspaceId = Int64(2)
      ..title = 'New session'
      ..status = 'idle'
      ..model = model
      ..mode = mode;
    sessions.add(session);
    return session;
  }

  @override
  Future<void> loadSession(String sessionId, String workspacePath) async {}

  @override
  Future<PermissionPolicy> permissionGet() async {
    return PermissionPolicy.create()
      ..edit = 'allow'
      ..shell = 'ask'
      ..externalDirectory = 'ask'
      ..readEnv = 'ask';
  }

  @override
  Future<RuntimeStatus> runtimeStatus() async {
    return RuntimeStatus.create()
      ..state = 'ready'
      ..version = 'fake-1.0'
      ..bin = '/tmp/fake-opencode';
  }

  @override
  Future<ProviderList> providerList() async {
    return ProviderList.create()
      ..providers.add(
        ProviderInfo.create()
          ..id = 'company'
          ..name = 'Company AI'
          ..baseUrl = 'https://ai.example/v1'
          ..hasKey = true
          ..models.addAll(['company/model-a']),
      );
  }

  @override
  Future<PromptResult> prompt(
    String sessionId,
    String text, {
    List<AttachmentRef> attachments = const [],
  }) async {
    prompts.add(text);
    return PromptResult.create()
      ..stopReason = 'end_turn'
      ..text = 'WIDGET_OK';
  }
}

void main() {
  testWidgets('work page shows sessions and opens chat in the right pane', (
    tester,
  ) async {
    final fake = _FakeAiService();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: const MaterialApp(home: AiWorkPage(showNavigation: false)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('AI Work'), findsOneWidget);
    expect(find.text('Existing session'), findsOneWidget);
    expect(find.text(t.aiNewTaskTitle), findsOneWidget);
    expect(find.text(t.aiGlobal), findsWidgets);
    expect(find.text('workspace'), findsOneWidget);

    await tester.tap(find.text('Existing session'));
    await tester.pumpAndSettle();

    expect(find.byType(AiChatView), findsOneWidget);
    expect(find.text('Existing session'), findsNWidgets(2));
    expect(find.text(t.aiModeBuild), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('sidebar collapse hides the session list and can reopen', (
    tester,
  ) async {
    final fake = _FakeAiService();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: const MaterialApp(home: AiWorkPage(showNavigation: false)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(t.aiNewTask), findsOneWidget);

    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pumpAndSettle();
    expect(find.text(t.aiNewTask), findsNothing);
    expect(find.byIcon(Icons.menu_open), findsOneWidget);

    await tester.tap(find.byIcon(Icons.menu_open));
    await tester.pumpAndSettle();
    expect(find.text(t.aiNewTask), findsOneWidget);
  });

  testWidgets('new task template creates a session and sends it', (
    tester,
  ) async {
    final fake = _FakeAiService();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: const MaterialApp(home: AiWorkPage(showNavigation: false)),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text(t.aiTemplateAnalyze));
    await tester.pumpAndSettle();
    expect(find.text(t.aiInjectedTree), findsOneWidget);

    await tester.enterText(find.byType(TextField), '分析这个项目');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(fake.sessions, hasLength(2));
    expect(find.byType(AiChatView), findsOneWidget);
    expect(fake.prompts, isNotEmpty);
    expect(fake.prompts.last, contains('分析这个项目'));
  });

  testWidgets('session inspector shows files and tools', (tester) async {
    final fake = _FakeAiService();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: const MaterialApp(
          home: AiChatPage(
            sessionId: 'ses_1',
            workspace: '/tmp/workspace',
            title: 'Inspector',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    fake.pushEvent(
      AiLocalEvent.create()
        ..eventType = 'tool_call'
        ..sessionId = 'ses_1'
        ..payloadJson = '{"ToolCall":{"call":{"toolCallId":"t1","title":"edit","kind":"edit","status":"completed","rawOutput":"done","content":[{"type":"diff","path":"/tmp/a.txt","oldText":"a","newText":"b"}]}}}',
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.vertical_split_outlined));
    await tester.pumpAndSettle();
    expect(find.text(t.aiInspector), findsOneWidget);
    expect(find.text(t.aiOverview), findsOneWidget);

    await tester.tap(find.text(t.aiFilesTab));
    await tester.pumpAndSettle();
    expect(find.text('/tmp/a.txt'), findsOneWidget);

    await tester.tap(find.text(t.aiToolsTab));
    await tester.pumpAndSettle();
    expect(find.textContaining('edit'), findsWidgets);
  });

  testWidgets('chat sends a prompt and renders the reply', (tester) async {
    final fake = _FakeAiService();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: const MaterialApp(
          home: AiChatPage(
            sessionId: 'ses_1',
            workspace: '/tmp/workspace',
            title: 'Demo session',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Demo session'), findsOneWidget);
    expect(find.textContaining('/tmp/workspace'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'hello widget');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(fake.prompts, ['hello widget']);
    expect(find.text('hello widget'), findsOneWidget);
    expect(find.text('WIDGET_OK'), findsOneWidget);
  });

  testWidgets('replays buffered history when the chat opens', (tester) async {
    final fake = _FakeAiService();
    fake
      ..pushEvent(
        AiLocalEvent.create()
          ..eventType = 'user_message_chunk'
          ..sessionId = 'ses_1'
          ..payloadJson = '{"UserMessageChunk":{"text":"old question"}}',
      )
      ..pushEvent(
        AiLocalEvent.create()
          ..eventType = 'agent_message_chunk'
          ..sessionId = 'ses_1'
          ..payloadJson = '{"AgentMessageChunk":{"text":"old answer"}}',
      );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: const MaterialApp(
          home: AiChatPage(
            sessionId: 'ses_1',
            workspace: '/tmp/workspace',
            title: 'History',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('old question'), findsOneWidget);
    expect(find.text('old answer'), findsOneWidget);
  });

  testWidgets('replayed user messages keep separate bubbles', (tester) async {
    final fake = _FakeAiService();
    fake
      ..pushEvent(
        AiLocalEvent.create()
          ..eventType = 'user_message_chunk'
          ..sessionId = 'ses_1'
          ..payloadJson = '{"UserMessageChunk":{"message_id":"m1","text":"first question"}}',
      )
      ..pushEvent(
        AiLocalEvent.create()
          ..eventType = 'user_message_chunk'
          ..sessionId = 'ses_1'
          ..payloadJson = '{"UserMessageChunk":{"message_id":"m2","text":"second question"}}',
      );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: const MaterialApp(
          home: AiChatPage(
            sessionId: 'ses_1',
            workspace: '/tmp/workspace',
            title: 'History',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('first question'), findsOneWidget);
    expect(find.text('second question'), findsOneWidget);
    expect(find.text('first questionsecond question'), findsNothing);
  });

  testWidgets('saves the conversation as a skill', (tester) async {
    final fake = _FakeAiService();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: const MaterialApp(
          home: AiChatPage(
            sessionId: 'ses_1',
            workspace: '/tmp/workspace',
            title: 'Demo',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text(t.aiSaveSkill));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, t.save));
    await tester.pumpAndSettle();

    expect(fake.skills, hasLength(1));
    expect(fake.skills.first.id, isNotEmpty);
    expect(fake.skills.first.workspacePath, '/tmp/workspace');
  });

  testWidgets('skills page switches workspace/global scope', (tester) async {
    final fake = _FakeAiService();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: const MaterialApp(
          home: AiSkillsPage(workspace: '/tmp/workspace'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(fake.skillListScopes, ['workspace']);

    await tester.tap(find.text(t.aiSkillScopeGlobal));
    await tester.pumpAndSettle();
    expect(fake.skillListScopes, ['workspace', 'global']);
  });

  testWidgets('file browser navigates folders', (tester) async {
    final fake = _FakeAiService();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: MaterialApp(
          home: AiFileBrowserDialog(ai: fake, workspace: '/tmp/workspace'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('README.md'), findsOneWidget);
    await tester.tap(find.text('src'));
    await tester.pumpAndSettle();
    expect(find.text('main.rs'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();
    expect(find.text('README.md'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'main');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text('main.rs'), findsOneWidget);

    await tester.tap(find.text(t.aiSearchModeContent));
    await tester.pumpAndSettle();
    expect(find.textContaining('L2:'), findsOneWidget);
    expect(find.textContaining('Needle'), findsOneWidget);
  });

  testWidgets('settings lists runtime and providers', (tester) async {
    final fake = _FakeAiService();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: const MaterialApp(home: AiSettingsPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('ready'), findsOneWidget);
    expect(find.text('fake-1.0'), findsOneWidget);
    expect(find.text(t.aiPermissions), findsOneWidget);

    await tester.drag(find.byType(ListView), const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(find.text('Company AI'), findsOneWidget);
    expect(find.textContaining('company'), findsOneWidget);
  });

  testWidgets('tool messages render as expandable cards', (tester) async {
    final fake = _FakeAiService();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [aiServiceProvider.overrideWithValue(fake)],
        child: const MaterialApp(
          home: AiChatPage(
            sessionId: 'ses_1',
            workspace: '/tmp/workspace',
            title: 'Demo',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    fake.pushEvent(
      AiLocalEvent.create()
        ..eventType = 'tool_call'
        ..sessionId = 'ses_1'
        ..payloadJson = '{"ToolCall":{"call":{"toolCallId":"t1","title":"edit","kind":"edit","status":"pending","rawOutput":"command finished","content":[{"type":"diff","path":"/tmp/a.txt","oldText":"a","newText":"b"}]}}}',
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('edit'), findsOneWidget);
    await tester.tap(find.textContaining('edit'));
    await tester.pumpAndSettle();
    expect(find.text('/tmp/a.txt'), findsOneWidget);
    expect(find.text('command finished'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.undo));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, t.aiRevert));
    await tester.pumpAndSettle();
    expect(fake.reverts, ['/tmp/a.txt']);
  });
}

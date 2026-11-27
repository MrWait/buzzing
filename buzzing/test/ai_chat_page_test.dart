import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/page/ai/ai_chat_page.dart';
import 'package:buzzing/page/ai/ai_settings_page.dart';
import 'package:buzzing/provider/ai_provider.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeAiService extends AiService {
  _FakeAiService() : super.forTest();

  final prompts = <String>[];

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
  Future<SkillList> skillList(String workspacePath) async {
    return SkillList.create();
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
        ..payloadJson = '{"ToolCall":{"call":{"toolCallId":"t1","title":"edit","kind":"edit","status":"pending","content":[{"type":"diff","path":"/tmp/a.txt","oldText":"a","newText":"b"}]}}}',
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('edit'), findsOneWidget);
    await tester.tap(find.textContaining('edit'));
    await tester.pumpAndSettle();
    expect(find.text('/tmp/a.txt'), findsOneWidget);
  });
}

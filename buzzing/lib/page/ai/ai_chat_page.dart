import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/page/ai/ai_chat_view.dart';
import 'package:flutter/material.dart';

/// Route wrapper for narrow screens and deep links. Desktop renders
/// [AiChatView] directly inside the two-pane AI workspace.
class AiChatPage extends StatelessWidget {
  const AiChatPage({
    super.key,
    required this.sessionId,
    required this.workspace,
    required this.title,
    this.initialPrompt = '',
    this.initialAttachments = const [],
  });

  final String sessionId;
  final String workspace;
  final String title;
  final String initialPrompt;
  final List<AttachmentRef> initialAttachments;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: AiChatView(
          sessionId: sessionId,
          workspace: workspace,
          title: title,
          showBack: true,
          initialPrompt: initialPrompt,
          initialAttachments: initialAttachments,
        ),
      ),
    );
  }
}

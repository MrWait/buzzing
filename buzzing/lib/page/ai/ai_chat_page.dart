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
  });

  final String sessionId;
  final String workspace;
  final String title;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: AiChatView(
          sessionId: sessionId,
          workspace: workspace,
          title: title,
          showBack: true,
        ),
      ),
    );
  }
}

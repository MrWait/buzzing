import 'dart:io';

import 'package:buzzing/utils/screencapture_pc.dart';
import 'package:flutter/material.dart';
import 'package:buzzing/widget/button.dart';
import 'package:buzzing/res/theme.dart';
import 'package:buzzing/provider/im_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_permissions/macos_permissions.dart';

class DraftInput extends ConsumerWidget {
  const DraftInput({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final bt = Theme.of(context).extension<BuzzingTheme>()!;
    final im = ref.watch(imProvider);
    return Container(
      color: bt.mentionBg,
      child: Column(
        children: [
          TextField(
            maxLines: 5,
            minLines: 1,
            onSubmitted: (v) {
              im.onSendMessage(v);
            },
            controller: im.imInputCtrl,
          ),
          Row(
            children: [
              Text("tool", textAlign: TextAlign.left),
              Button(
                enabled: true,
                text: "SC",
                textStyle: tt.bodyLarge?.copyWith(fontSize: 17),
                onTap: () async {
                  if (Platform.isMacOS) {
                    var granted =
                        await MacosPermissions.requestScreenRecording();
                    if (!granted) {
                      debugPrint('[draft_input] 屏幕录制权限未授予');
                    }
                  }
                  await captureScreen(null);
                },
              ),
              Spacer(),
              Button(
                enabled: true,
                text: "Send",
                textStyle: tt.bodyLarge?.copyWith(fontSize: 17),
                onTap: () {
                  im.onSendMessage("");
                },
              ),
            ],
          ),
        ],
      ),
    );
  }
}

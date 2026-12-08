import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../camera/session/camera_state.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/material/ceramic_dialogs.dart';
import '../../widgets/material/ceramic_field.dart';

Future<void> editFtpPassword(BuildContext context, AppState app) async {
  final value = await showDialog<String>(context: context, builder: (_) => _PasswordDialog(initial: app.settings.ftpPass));
  if (value == null) return;
  try {
    await app.setFtpPassword(value);
    app.showToast(app.settings.ftpEnabled && !app.ftpRunning ? '密码已保存，无线接收未能启动' : '密码已更新，请同步修改相机的 FTP 密码');
  } catch (_) {
    app.showToast('密码未能保存，请重试');
  }
}

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.initial});
  final String initial;
  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  late final controller = TextEditingController(text: widget.initial);
  String? error;
  @override
  void dispose() { controller.dispose(); super.dispose(); }

  void save() {
    final message = ftpPasswordError(controller.text);
    if (message != null) { setState(() => error = message); return; }
    Navigator.of(context).pop(controller.text);
  }

  @override
  Widget build(BuildContext context) => CeramicDialog(
    title: 'FTP 密码',
    message: '这个密码也要写进相机的 FTP 设置，两边一致才能收图。',
    content: SizedBox(width: 340, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      CeramicField(
        fieldKey: const ValueKey('ftp-password-input'),
        label: '密码',
        controller: controller,
        autofocus: true,
        keyboardType: TextInputType.visiblePassword,
        textInputAction: TextInputAction.done,
        error: error,
        helper: '可自行设置，留空表示空密码',
        onSubmitted: (_) => save(),
      ),
      const SizedBox(height: Sp.s),
      Wrap(children: [
        TextAction('随机生成', key: const ValueKey('ftp-password-random'), onPressed: () => controller.text = generateFtpPassword()),
        TextAction('复制密码', onPressed: () => Clipboard.setData(ClipboardData(text: controller.text))),
      ]),
    ])),
    actions: [
      TextAction('取消', onPressed: () => Navigator.of(context).pop()),
      TextAction('保存', key: const ValueKey('ftp-password-save'), bold: true, onPressed: save),
    ],
  );
}

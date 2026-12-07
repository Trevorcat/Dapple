import 'package:flutter/material.dart';
import 'package:flutter/services.dart';import '../../camera/receiver/ftp_backend.dart';
import '../../state/app_state.dart';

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
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('FTP 密码'),
    content: SizedBox(width: 340, child: Column(mainAxisSize: MainAxisSize.min, children: [
      TextField(
        key: const ValueKey('ftp-password-input'),
        controller: controller,
        autofocus: true,
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: TextInputType.visiblePassword,
        textInputAction: TextInputAction.done,
        decoration: InputDecoration(labelText: '密码', errorText: error, helperText: '可自行设置，留空表示空密码', helperMaxLines: 2),
        onSubmitted: (_) => save(),
      ),
      Align(alignment: Alignment.centerLeft, child: TextButton(
        key: const ValueKey('ftp-password-random'),
        onPressed: () => controller.text = generateFtpPassword(),
        child: const Text('随机生成'),
      )),
      Align(alignment: Alignment.centerLeft, child: TextButton(
        onPressed: () => Clipboard.setData(ClipboardData(text: controller.text)),
        child: const Text('复制密码'),
      )),
    ])),
    actions: [
      TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
      TextButton(key: const ValueKey('ftp-password-save'), onPressed: save, child: const Text('保存')),
    ],
  );
}

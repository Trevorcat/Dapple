import 'package:dapple/screens/library/ftp_password_dialog.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

void main() {
  testWidgets(
    'password controls fit a short landscape window with large text',
    (t) async {
      useWindow(t, const Size(805, 351));
      final app = AppState.demo();
      await t.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => editFtpPassword(context, app),
                child: const Text('改密码'),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('改密码'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      await t.ensureVisible(find.byKey(const ValueKey('ftp-password-random')));
      await t.tap(find.byKey(const ValueKey('ftp-password-random')));
      await t.pump();
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      app.dispose();
    },
  );
  for (final save in [false, true]) {
    testWidgets('FTP password changes persist only on save=$save', (t) async {
      useWindow(t, const Size(360, 780));
      final app = AppState.demo();
      app.settings.ftpPass = 'saved-password';
      await t.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => editFtpPassword(context, app),
                child: const Text('改密码'),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('改密码'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('ftp-password-random')));
      await t.pump();
      final field = t.widget<TextField>(
        find.byKey(const ValueKey('ftp-password-input')),
      );
      expect(field.controller!.text, isNot('saved-password'));
      expect(field.controller!.text, isNotEmpty);
      expect(app.settings.ftpPass, 'saved-password');
      await t.enterText(
        find.byKey(const ValueKey('ftp-password-input')),
        'my-new-password',
      );
      expect(app.settings.ftpPass, 'saved-password');
      await t.tap(
        save
            ? find.byKey(const ValueKey('ftp-password-save'))
            : find.text('取消'),
      );
      await t.pumpAndSettle();
      expect(app.settings.ftpPass, save ? 'my-new-password' : 'saved-password');
      expect(find.byKey(const ValueKey('ftp-password-input')), findsNothing);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      app.dispose();
    });
  }
}

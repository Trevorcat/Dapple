import 'package:dapple/models.dart';
import 'package:dapple/screens/home/desktop_library.dart';
import 'package:dapple/screens/library/desktop_ftp.dart';import 'package:dapple/camera/receiver/ftp_backend.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:dapple/widgets/desktop_photos.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the receiver card shows a Chinese error, can dismiss it, and hides technical details', (tester) async {
    final app = AppState.demo()..ftpError = '相机登录失败：用户名或密码不对';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: ListenableBuilder(listenable: app, builder: (_, _) => DesktopFtpCard(app)),
        ),
      ),
    );
    expect(find.text('最近错误 · 相机登录失败：用户名或密码不对'), findsOneWidget);
    await tester.tap(find.byTooltip('忽略此错误'));
    await tester.pump();
    expect(app.ftpError, isNull);
    expect(find.textContaining('最近错误'), findsNothing);
    app.ftpError = 'SocketException: diagnostic detail';
    app.changed(save: false);
    await tester.pump();
    expect(find.textContaining('SocketException'), findsNothing);
    expect(find.textContaining('接收失败，请从相机重试'), findsOneWidget);
  });

  testWidgets('a receiving RAW tile shows its filename, folder and announced or unknown progress', (tester) async {
    const path = 'DCIM/100SONY/DSC00396.ARW';
    final app = AppState.demo();
    app.simulatePhotoForTest(
      Photo(id: 'ftp:arr:$path', name: 'DSC00396.ARW', addedMs: DateTime.now().millisecondsSinceEpoch, status: PhotoStatus.arriving),
    );
    app.ftpTransfers[path] = FtpEvent('progress', name: path, bytes: 25, size: 100);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: ListenableBuilder(
          listenable: app,
          builder: (_, _) => DesktopLibrary(app: app),
        ),
      ),
    );
    final tile = find.byWidgetPredicate((w) => w is DesktopThumbnail && w.photo.id == 'ftp:arr:$path');
    Finder inside(Finder child) => find.descendant(of: tile, matching: child);
    expect(inside(find.text('DSC00396.ARW')), findsOneWidget);
    expect(inside(find.text('DCIM/100SONY')), findsOneWidget);
    expect(find.textContaining(path), findsNothing);
    final ring = inside(find.byType(CircularProgressIndicator));
    expect(tester.widget<CircularProgressIndicator>(ring).value, .25);
    app.ftpTransfers[path] = FtpEvent('progress', name: path, bytes: 80);
    app.changed(save: false);
    await tester.pump();
    expect(tester.widget<CircularProgressIndicator>(ring).value, isNull);
  });

  testWidgets('an older failed export job cannot expose its native exception', (tester) async {
    final app = AppState.demo();
    app.simulatePhotoForTest(
      Photo(
        id: 'ftp:shot',
        name: 'shot.ARW',
        addedMs: 1,
        ftpExport: 'failed',
        ftpExportError: 'FileSystemException: private technical detail',
      ),
    );
    await tester.pumpWidget(MaterialApp(theme: buildTheme(Brightness.light), home: Scaffold(body: DesktopFtpCard(app))));
    await tester.tap(find.text('直出队列'));
    await tester.pumpAndSettle();
    expect(find.text('失败 · 导出失败，请检查原片后重试'), findsOneWidget);
    expect(find.textContaining('FileSystemException'), findsNothing);
  });
}

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dapple/screens/home/sony_viewfinder_page.dart';
import 'package:dapple/services/sony/sony_liveview.dart';
import 'package:dapple/platform/sony_camera.dart';
import 'package:dapple/state/sony_connection.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/models.dart';
import 'package:dapple/screens/editor/editor_page.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:dapple/widgets/icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

Widget themedApp({ThemeData? theme, required Widget home}) => RepaintBoundary(
  key: shotKey,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme ?? buildTheme(Brightness.light),
    home: home,
  ),
);

class FakeView extends SonyLiveView {
  final source = StreamController<Uint8List>.broadcast();
  int starts = 0, stops = 0;
  Uri? lastDescription;
  @override
  Stream<Uint8List> get frames => source.stream;
  @override
  Future<void> start(Uri descriptionUrl) async {
    lastDescription = descriptionUrl;
    starts++;
  }

  @override
  Future<void> dispose() async {
    stops++;
    await source.close();
  }
}

class PagePlatform extends ChannelSonyCameraPlatform {
  final source = StreamController<Map<dynamic, dynamic>>.broadcast();
  @override
  Stream<Map<dynamic, dynamic>> get events => source.stream;
  @override
  Future<void> disconnect() async {}
  @override
  Future<void> releaseHotspot() async {}
}

Future<Uint8List> validFrame() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawPaint(ui.Paint()..color = const Color(0xff6699aa));
  final picture = recorder.endRecording();
  final image = await picture.toImage(2, 2);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return bytes!.buffer.asUint8List();
}

Future<void> pumpDecode(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'integrated entry starts automatically but streaming requires decoded pixels',
    (tester) async {
      final platform = PagePlatform();
      final connection = SonyConnection(
        platform: platform,
        startReceiver: () async =>
            const SonyReceiverInfo('192.168.1.2', 2121, 'dapple', 'secret'),
      );
      final app = AppState.demo()..ftpRunning = true;
      app.settings.ftpEnabled = true;
      final view = FakeView();
      await tester.pumpWidget(
        themedApp(
          home: SonyViewfinderPage(
            app: app,
            connection: connection,
            viewFactory: () => view,
            findDescription: (_) async =>
                Uri.parse('http://192.168.1.5/dd.xml'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(view.starts, 1);
      expect(connection.viewfinderPhase, SonyViewfinderPhase.waitingForFrame);
      final bytes = await tester.runAsync(validFrame);
      view.source.add(bytes!);
      expect(connection.viewfinderPhase, isNot(SonyViewfinderPhase.streaming));
      await pumpDecode(tester);
      expect(connection.viewfinderPhase, SonyViewfinderPhase.streaming);
      await tester.tap(find.text('停止取景'));
      await tester.pumpAndSettle();
      expect(connection.viewfinderPhase, SonyViewfinderPhase.idle);
      expect(app.ftpRunning, isTrue);
      expect(app.settings.ftpEnabled, isTrue);
      await tester.pumpWidget(const SizedBox());
      connection.dispose();
      app.dispose();
      await tester.pump();
      await platform.source.close();
    },
  );
  testWidgets(
    'resolved network description bypasses page discovery and interface selection',
    (tester) async {
      final view = FakeView();
      final description = Uri.parse('http://192.168.1.5/actual-dd.xml');
      await tester.pumpWidget(
        themedApp(
          home: SonyViewfinderPage(
            viewFactory: () => view,
            openNetwork: (direct, cancelled) async =>
                SonyViewfinderNetworkSession(
                  sourceAddress: '192.168.1.2',
                  descriptionUrl: description,
                  release: () async {},
                ),
            sourceAddressProvider: () =>
                throw StateError('Page must not choose a source'),
            cameraHostProvider: () =>
                throw StateError('Page must not choose a host'),
            findDescription: (_) async =>
                throw StateError('Page must not rediscover'),
          ),
        ),
      );
      await tester.tap(find.text('开始取景'));
      await tester.pumpAndSettle();
      expect(view.lastDescription, description);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
  testWidgets('invalid image bytes never claim a decoded live view', (
    tester,
  ) async {
    final view = FakeView();
    await tester.pumpWidget(
      themedApp(
        home: SonyViewfinderPage(
          viewFactory: () => view,
          findDescription: (_) async => Uri.parse('http://192.168.1.5/dd.xml'),
        ),
      ),
    );
    await tester.tap(find.text('开始取景'));
    await tester.pumpAndSettle();
    view.source.add(Uint8List.fromList([1, 2, 3]));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pumpAndSettle();
    expect(find.text('实时画面'), findsNothing);
    expect(find.textContaining('无法解码'), findsWidgets);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
  testWidgets(
    'a successfully decoded frame can become live and stop retains photo reception',
    (tester) async {
      final app = AppState.demo()..ftpRunning = true;
      app.settings.ftpEnabled = true;
      final view = FakeView();
      await tester.pumpWidget(
        themedApp(
          theme: buildTheme(Brightness.light),
          home: SonyViewfinderPage(
            app: app,
            viewFactory: () => view,
            findDescription: (_) async =>
                Uri.parse('http://192.168.1.5/dd.xml'),
          ),
        ),
      );
      await tester.tap(find.text('开始取景'));
      await tester.pumpAndSettle();
      expect(find.text('实时画面'), findsNothing);
      final bytes = await tester.runAsync(validFrame);
      view.source.add(bytes!);
      await pumpDecode(tester);
      expect(find.byType(RawImage), findsOneWidget);
      expect(find.text('实时画面'), findsOneWidget);
      await tester.tap(find.text('停止取景'));
      await tester.pumpAndSettle();
      expect(app.ftpRunning, isTrue);
      expect(app.settings.ftpEnabled, isTrue);
      expect(view.stops, 1);
      await tester.pumpWidget(const SizedBox());
      app.dispose();
      await tester.pump();
    },
  );
  testWidgets(
    'latest received photo opens the existing editor without changing receive preference',
    (tester) async {
      final app = AppState.demo()..ftpRunning = true;
      app.settings.ftpEnabled = true;
      app.simulatePhotoForTest(
        Photo(
          id: 'ftp:new.JPG',
          name: 'new.JPG',
          addedMs: 9999999999999,
          status: PhotoStatus.done,
          demo: 0,
        ),
      );
      await tester.pumpWidget(
        themedApp(
          theme: buildTheme(Brightness.light),
          home: SonyViewfinderPage(app: app, viewFactory: FakeView.new),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('sony-recent-photo')));
      await tester.pumpAndSettle();
      final editor = tester.widget<EditorPage>(find.byType(EditorPage));
      expect(editor.app, same(app));
      expect(editor.photoId, 'ftp:new.JPG');
      expect(app.ftpRunning, isTrue);
      expect(app.settings.ftpEnabled, isTrue);
      await tester.pumpWidget(const SizedBox());
      app.dispose();
      await tester.pump();
    },
  );
  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets('Dapple viewfinder controls fit short $brightness canvas', (
      tester,
    ) async {
      await loadTestFonts();
      tester.view.physicalSize = const Size(650, 300);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        themedApp(
          theme: buildTheme(brightness),
          home: SonyViewfinderPage(viewFactory: FakeView.new),
        ),
      );
      expect(find.byType(DIcon), findsWidgets);
      expect(find.byType(AppBar), findsNothing);
      expect(tester.takeException(), isNull);
      await shot(tester, 'sony_viewfinder_${brightness.name}_short');
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }
  testWidgets(
    'normal viewfinder hides manual network fields in collapsed connection details',
    (tester) async {
      await tester.pumpWidget(
        themedApp(home: SonyViewfinderPage(viewFactory: FakeView.new)),
      );
      expect(find.text('开始取景'), findsOneWidget);
      expect(find.text('连接详情'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      await tester.tap(find.text('连接详情'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
  testWidgets(
    'viewfinder reuses the existing camera network by default without switching phone Wi-Fi',
    (tester) async {
      final requestedModes = <bool>[];
      await tester.pumpWidget(
        themedApp(
          home: SonyViewfinderPage(
            viewFactory: FakeView.new,
            openNetwork: (direct, cancelled) async {
              requestedModes.add(direct);
              throw SonyPreparationFailure('test completed');
            },
          ),
        ),
      );
      await tester.tap(find.text('开始取景'));
      await tester.pump();
      expect(requestedModes, [false]);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
  testWidgets(
    'network addresses are resolved after preparation instead of captured before restore',
    (tester) async {
      final preparing = Completer<void>();
      var source = '192.168.0.2', camera = '192.168.0.5';
      final resolvedSources = <String>[], discoveredHosts = <String?>[];
      await tester.pumpWidget(
        themedApp(
          home: SonyViewfinderPage(
            initialHost: camera,
            sourceAddress: source,
            sourceAddressProvider: () {
              resolvedSources.add(source);
              return source;
            },
            cameraHostProvider: () => camera,
            prepareRemote: () => preparing.future,
            viewFactory: FakeView.new,
            findDescription: (host) async {
              discoveredHosts.add(host);
              return Uri.parse('http://192.168.1.5/dd.xml');
            },
          ),
        ),
      );
      await tester.tap(find.text('开始取景'));
      await tester.pump();
      expect(resolvedSources, isEmpty);
      source = '192.168.1.2';
      camera = '';
      preparing.complete();
      await tester.pump();
      await tester.pump();
      expect(resolvedSources, ['192.168.1.2']);
      expect(discoveredHosts, [null]);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
  testWidgets(
    'preparation failure has no bypass and never discloses arbitrary payloads',
    (tester) async {
      var prepares = 0, discoveries = 0;
      final view = FakeView();
      await tester.pumpWidget(
        themedApp(
          home: SonyViewfinderPage(
            platform: const ChannelSonyCameraPlatform(),
            viewFactory: () => view,
            prepareRemote: () async {
              prepares++;
              throw StateError('password=secret-credential');
            },
            findDescription: (_) async {
              discoveries++;
              return Uri.parse('http://192.168.1.5/dd.xml');
            },
          ),
        ),
      );
      expect(
        find.byKey(const ValueKey('sony-saved-identity-diagnostic')),
        findsNothing,
      );
      await tester.tap(find.text('开始取景'));
      await tester.pumpAndSettle();
      expect(prepares, 1);
      expect(discoveries, 0);
      expect(view.starts, 0);
      expect(find.textContaining('secret-credential'), findsNothing);
      expect(find.textContaining('请检查手机热点'), findsWidgets);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
  testWidgets(
    'viewfinder preserves a safe actionable access-point-limit message',
    (tester) async {
      await tester.pumpWidget(
        themedApp(
          home: SonyViewfinderPage(
            viewFactory: FakeView.new,
            prepareRemote: () async =>
                throw SonyPreparationFailure('相机已登记的 Wi-Fi 接入点已满，请删除不用的旧热点。'),
          ),
        ),
      );
      await tester.tap(find.text('开始取景'));
      await tester.pumpAndSettle();
      expect(find.textContaining('接入点已满'), findsWidgets);
      expect(find.textContaining('请开启相机和蓝牙'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
  testWidgets(
    'stop and restart during remote preparation cannot start a stale attempt',
    (tester) async {
      final preparing = Completer<void>(), views = <FakeView>[];
      var discoveries = 0;
      await tester.pumpWidget(
        themedApp(
          home: SonyViewfinderPage(
            prepareRemote: () => preparing.future,
            viewFactory: () {
              final view = FakeView();
              views.add(view);
              return view;
            },
            findDescription: (_) async {
              discoveries++;
              return Uri.parse('http://192.168.1.5/dd.xml');
            },
          ),
        ),
      );
      await tester.tap(find.text('开始取景'));
      await tester.pump();
      expect(discoveries, 0);
      await tester.tap(find.text('停止取景'));
      await tester.pump();
      await tester.tap(find.text('开始取景'));
      await tester.pump();
      preparing.complete();
      await tester.pump();
      await tester.pump();
      expect(discoveries, 1);
      expect(views[0].starts, 0);
      expect(views[1].starts, 1);
      expect(views[1].stops, 0);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
  testWidgets('a stale discovery completion cannot stop a newer viewfinder', (
    tester,
  ) async {
    final first = Completer<Uri>(), views = <FakeView>[];
    var calls = 0;
    await tester.pumpWidget(
      themedApp(
        home: SonyViewfinderPage(
          viewFactory: () {
            final view = FakeView();
            views.add(view);
            return view;
          },
          findDescription: (_) => calls++ == 0
              ? first.future
              : Future.value(Uri.parse('http://192.168.1.5/dd.xml')),
        ),
      ),
    );
    await tester.tap(find.text('开始取景'));
    await tester.pump();
    await tester.tap(find.text('停止取景'));
    await tester.pump();
    await tester.tap(find.text('开始取景'));
    await tester.pump();
    first.complete(Uri.parse('http://192.168.1.5/dd.xml'));
    await tester.pump();
    expect(views.length, 2);
    expect(views[1].starts, 1);
    expect(views[1].stops, 0);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('viewfinder controls fit a short landscape keyboard layout', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(650, 300);
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = const FakeViewPadding(bottom: 140);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      themedApp(home: SonyViewfinderPage(viewFactory: FakeView.new)),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}

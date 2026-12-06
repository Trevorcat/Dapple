import 'dart:async';
import 'dart:typed_data';

import 'package:dapple/screens/home/sony_viewfinder_page.dart';
import 'package:dapple/services/sony/sony_liveview.dart';
import 'package:dapple/platform/sony_camera.dart';
import 'package:dapple/state/sony_connection.dart' show SonyPreparationFailure;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeView extends SonyLiveView {
  final source = StreamController<Uint8List>.broadcast();
  int starts = 0, stops = 0;
  @override
  Stream<Uint8List> get frames => source.stream;
  @override
  Future<void> start(Uri descriptionUrl) async {
    starts++;
  }

  @override
  Future<void> dispose() async {
    stops++;
    await source.close();
  }
}

void main() {
  testWidgets(
    'normal viewfinder hides manual network fields in collapsed connection details',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: SonyViewfinderPage(viewFactory: FakeView.new)),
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
        MaterialApp(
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
        MaterialApp(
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
        MaterialApp(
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
        MaterialApp(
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
        MaterialApp(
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
      MaterialApp(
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
      MaterialApp(home: SonyViewfinderPage(viewFactory: FakeView.new)),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}

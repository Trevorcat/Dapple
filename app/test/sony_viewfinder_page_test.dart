import 'dart:async';
import 'dart:typed_data';

import 'package:dapple/screens/home/sony_viewfinder_page.dart';
import 'package:dapple/services/sony/sony_liveview.dart';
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

import 'package:dapple/screens/editor/editor_overlays.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_layout_refinement_test.dart' show openLayout;

void main() {
  testWidgets(
    'reserved toolbar keeps three clipped capsules without backdrop sampling',
    (t) async {
      await openLayout(t, const Size(692, 763));
      final toolbar = find.byType(EditorTopBar);
      expect(
        find.descendant(of: toolbar, matching: find.byType(GlassCapsule)),
        findsNWidgets(3),
      );
      expect(
        find.descendant(of: toolbar, matching: find.byType(ClipRRect)),
        findsNWidgets(3),
      );
      expect(
        find.descendant(of: toolbar, matching: find.byType(BackdropFilter)),
        findsNothing,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('floating capsules retain their default blur and decoration', (
    t,
  ) async {
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const Scaffold(
          body: GlassCapsule(
            radius: 24,
            child: SizedBox(width: 48, height: 48),
          ),
        ),
      ),
    );
    expect(find.byType(BackdropFilter), findsOneWidget);
    expect(find.byType(DecoratedBox), findsWidgets);
    expect(
      t.widget<ClipRRect>(find.byType(ClipRRect)).borderRadius,
      BorderRadius.circular(24),
    );
    expect(t.takeException(), isNull);
  });
}

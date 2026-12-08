// The floating capsules (top-bar groups, dock) are glazed ceramic, not frosted glass (docs/design/ui/components/actions.md): no blur,
// no backdrop sampling, no clip layer; they keep their name [GlassCapsule] for the call sites.
import 'package:dapple/screens/editor/editor_overlays.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:dapple/widgets/material/ceramic.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_layout_refinement_test.dart' show openLayout;

void main() {
  testWidgets('reserved toolbar keeps three ceramic capsules without backdrop sampling', (t) async {
    await openLayout(t, const Size(692, 763));
    final toolbar = find.byType(EditorTopBar);
    expect(find.descendant(of: toolbar, matching: find.byType(GlassCapsule)), findsNWidgets(3));
    expect(find.descendant(of: toolbar, matching: find.byType(CeramicSurface)), findsNWidgets(3));
    expect(find.descendant(of: toolbar, matching: find.byType(BackdropFilter)), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('a floating capsule is a ceramic surface of its radius, with no blur', (t) async {
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: const Scaffold(body: GlassCapsule(radius: 24, child: SizedBox(width: 48, height: 48))),
    ));
    expect(find.byType(BackdropFilter), findsNothing);
    expect(t.widget<CeramicSurface>(find.byType(CeramicSurface)).radius, 24);
    expect(t.takeException(), isNull);
  });
}

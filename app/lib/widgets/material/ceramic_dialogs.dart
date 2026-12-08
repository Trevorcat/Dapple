// Ceramic sheets, dialogs and page bars for the pages outside the editor (step C; docs/design/ui/components/panels.md, actions.md).
// A bottom sheet floats 8 dp from the screen edges with four round smooth corners; a dialog is the same ceramic with its actions as text;
// a page bar is the stage with a ceramic round back button and the title, nothing painted behind it.
import 'package:flutter/material.dart';

import '../../theme/tokens.dart';
import '../controls.dart';
import '../icons.dart';
import 'ceramic.dart';

/// The widest a floating sheet or dialog gets (a wide window centres it instead of stretching it).
const double kSheetMaxW = 560;

/// A modal bottom sheet on ceramic: inset 8 dp (plus the safe area) on the sides and bottom, radius 34, a short handle on top, the
/// body scrolls when it is taller than the window allows.
Future<R?> showCeramicSheet<R>({required BuildContext context, required WidgetBuilder builder, bool dismissible = true, Color? barrier}) {
  return showModalBottomSheet<R>(
    context: context,
    isScrollControlled: true,
    isDismissible: dismissible,
    backgroundColor: Colors.transparent,
    elevation: 0,
    barrierColor: barrier,
    constraints: const BoxConstraints(),
    shape: const RoundedRectangleBorder(),
    builder: (ctx) => CeramicSheetFrame(child: builder(ctx)),
  );
}

/// A modal bottom panel whose [builder] draws its own ceramic surface (a fixed-height page such as the camera setup, which scrolls inside
/// itself): the route adds nothing but the scrim and the safe area on top.
Future<R?> showCeramicPanel<R>({required BuildContext context, required WidgetBuilder builder}) {
  return showModalBottomSheet<R>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    elevation: 0,
    constraints: const BoxConstraints(),
    shape: const RoundedRectangleBorder(),
    builder: builder,
  );
}

/// The floating frame of a bottom sheet (also usable on its own).
class CeramicSheetFrame extends StatelessWidget {
  const CeramicSheetFrame({super.key, required this.child, this.handle = true});
  final Widget child;
  final bool handle;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final c = context.c;
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
        child: Align(
          alignment: Alignment.bottomCenter,
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: kSheetMaxW, maxHeight: mq.size.height * 0.88),
            child: CeramicSurface(
              key: const ValueKey('ceramic-sheet'),
              radius: MatRadii.panel,
              child: SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  if (handle)
                    Center(child: Padding(padding: const EdgeInsets.only(top: 8, bottom: 4), child: Container(width: 36, height: 4, decoration: BoxDecoration(color: c.sep, borderRadius: BorderRadius.circular(2))))),
                  child,
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A row of a sheet: [title] with an optional [sub] line, a trailing mark; 56 dp, pressing sinks it (like a menu item).
class CeramicSheetRow extends StatelessWidget {
  const CeramicSheetRow({super.key, required this.title, this.sub, this.onTap, this.selected = false, this.trailing, this.danger = false, this.leading});
  final String title;
  final String? sub;
  final VoidCallback? onTap;
  final bool selected, danger;
  final Widget? trailing, leading;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      button: true,
      selected: selected,
      enabled: onTap != null,
      label: sub == null ? title : '$title，$sub',
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: sub == null ? 48 : 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: 6),
            child: Row(children: [
              if (leading != null) ...[leading!, const SizedBox(width: Sp.l)],
              Expanded(
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, style: T.body17(danger ? c.danger : c.text, w: selected ? FontWeight.w600 : FontWeight.w400)),
                  if (sub != null) Text(sub!, style: T.smallL(c.text2)),
                ]),
              ),
              if (selected) DIcon(DI.check, size: 20, color: c.text, stroke: 2.4),
              ?trailing,
              if (trailing == null && !selected && onTap != null && sub != null) DIcon(DI.forward, size: 18, color: c.text2),
            ]),
          ),
        ),
      ),
    );
  }
}

/// A dialog on ceramic: a title, a body, actions as text (the destructive one in the danger colour, no red fill; panels.md).
Future<R?> showCeramicDialog<R>({
  required BuildContext context,
  required String title,
  Widget? content,
  String? message,
  required List<Widget> Function(BuildContext) actions,
  bool dismissible = true,
}) {
  return showDialog<R>(
    context: context,
    barrierDismissible: dismissible,
    builder: (ctx) => CeramicDialog(title: title, message: message, content: content, actions: actions(ctx)),
  );
}

class CeramicDialog extends StatelessWidget {
  const CeramicDialog({super.key, required this.title, this.message, this.content, this.actions = const []});
  final String title;
  final String? message;
  final Widget? content;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Dialog(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: CeramicSurface(
          key: const ValueKey('ceramic-dialog'),
          radius: MatRadii.dialog,
          padding: const EdgeInsets.fromLTRB(Sp.xl, Sp.xl, Sp.xl, Sp.s),
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(title, style: T.title(c.text)),
              if (message != null) Padding(padding: const EdgeInsets.only(top: Sp.m), child: Text(message!, style: T.body(c.text2))),
              if (content != null) Padding(padding: const EdgeInsets.only(top: Sp.m), child: content),
              const SizedBox(height: Sp.s),
              if (actions.isNotEmpty) Align(alignment: Alignment.centerRight, child: Wrap(alignment: WrapAlignment.end, children: actions)),
            ]),
          ),
        ),
      ),
    );
  }
}

/// The top bar of a page that is not the editor: the stage, a ceramic round back button, the title; [trailing] on the right.
/// The bar paints nothing behind itself (stage base, ui/color.md).
class StagePageBar extends StatelessWidget {
  const StagePageBar(this.title, {super.key, this.onBack, this.trailing, this.back = true});
  final String title;
  final VoidCallback? onBack;
  final Widget? trailing;
  final bool back;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final top = MediaQuery.paddingOf(context).top;
    return Container(
      height: top + 64,
      padding: EdgeInsets.only(top: top, left: back ? 8 : Sp.l, right: 4),
      child: Row(children: [
        if (back) ...[
          DIconButton(DI.back, label: '返回', ceramic: true, onPressed: onBack ?? () => Navigator.of(context).maybePop()),
          const SizedBox(width: Sp.s),
        ],
        Expanded(child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.title(c.text))),
        ?trailing,
      ]),
    );
  }
}

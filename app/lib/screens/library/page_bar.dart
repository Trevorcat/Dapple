import 'package:flutter/material.dart';

import '../../theme/tokens.dart';

/// Top bar of the top-level pages: the stage colour, status bar + 64, title 22/28; [leading] is a ceramic round button where there is one.
class PageBar extends StatelessWidget {
  const PageBar(this.title, {super.key, this.leading, this.trailing});
  final String title;
  final Widget? leading;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final top = MediaQuery.paddingOf(context).top;
    return Container(
      color: c.bg,
      height: top + 64,
      padding: EdgeInsets.only(top: top, left: leading == null ? Sp.l : 4, right: 4),
      child: Row(children: [
        ?leading,
        Expanded(child: Semantics(header: true, child: Text(title, style: T.title(c.text)))),
        ?trailing,
      ]),
    );
  }
}

/// Section title outside the card: 13 / 600 in the secondary ink (lists-settings.md), a heading for screen readers.
class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(Sp.l, Sp.xl, Sp.l, Sp.s),
        child: Semantics(header: true, child: Text(text, style: T.small(context.c.text2, w: FontWeight.w600))),
      );
}

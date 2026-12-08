// A text field on ceramic: the label above, the entry in a well (a groove, no outline), an error or helper line below.
// Used by the dialogs that ask for a value (FTP password, port and login) so none of them draws a Material underline.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../theme/tokens.dart';
import 'ceramic.dart';

class CeramicField extends StatelessWidget {
  const CeramicField({
    super.key,
    this.fieldKey,
    required this.label,
    required this.controller,
    this.error,
    this.helper,
    this.autofocus = false,
    this.enabled = true,
    this.obscure = false,
    this.keyboardType,
    this.textInputAction,
    this.inputFormatters,
    this.onChanged,
    this.onSubmitted,
  });

  /// The key of the inner [TextField] (tests find it).
  final Key? fieldKey;
  final String label;
  final TextEditingController controller;
  final String? error, helper;
  final bool autofocus, obscure, enabled;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final List<TextInputFormatter>? inputFormatters;
  final ValueChanged<String>? onChanged, onSubmitted;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      Text(label, style: T.small(c.text2, w: FontWeight.w600)),
      const SizedBox(height: 6),
      CeramicWell(
        radius: MatRadii.chip,
        moves: false,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Center(
            child: TextField(
              key: fieldKey,
              controller: controller,
              autofocus: autofocus,
              enabled: enabled,
              obscureText: obscure,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: keyboardType,
              textInputAction: textInputAction,
              inputFormatters: inputFormatters,
              style: T.body17(c.text),
              cursorColor: c.accent,
              decoration: const InputDecoration(isCollapsed: true, border: InputBorder.none, contentPadding: EdgeInsets.symmetric(vertical: 12)),
              onChanged: onChanged,
              onSubmitted: onSubmitted,
            ),
          ),
        ),
      ),
      if (error != null)
        Padding(padding: const EdgeInsets.only(top: 6), child: Semantics(liveRegion: true, child: Text(error!, style: T.smallL(c.danger))))
      else if (helper != null)
        Padding(padding: const EdgeInsets.only(top: 6), child: Text(helper!, style: T.smallL(c.text2))),
    ]);
  }
}

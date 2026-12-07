/// One place for the spacing rule of camera copy (guidelines 13.2): a half-width
/// space between Latin letters or digits and Chinese characters, including
/// names inserted at runtime ("在 Fakeflex 上确认配对"). Existing spaces stay.
String spaced(String text) {
  final cjk = RegExp(r'[㐀-鿿]');
  final latin = RegExp(r'[A-Za-z0-9]');
  final out = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final ch = text[i];
    if (i > 0) {
      final prev = text[i - 1];
      if ((latin.hasMatch(prev) && cjk.hasMatch(ch)) || (cjk.hasMatch(prev) && latin.hasMatch(ch))) {
        out.write(' ');
      }
    }
    out.write(ch);
  }
  return out.toString();
}

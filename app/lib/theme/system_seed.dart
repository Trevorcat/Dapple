// The system theme seed (docs/design/ui/color.md 1.2; MAT-04): Android 12+ gives the current dynamic-colour accent; elsewhere the
// default seed is used. Read on start, on resume and when the platform brightness / accessibility settings change, never per photo.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

abstract class SystemSeed {
  static const MethodChannel _channel = MethodChannel('dapple/theme');

  /// The system accent as an ARGB colour, or null when there is none (iOS, desktop, Android below 12, or a failed read).
  /// Android side: `android.R.color.system_accent1_500` (API 31+). That is the tone-50 swatch of the system's primary palette; the
  /// TonalSpot scheme built from it yields the same hue and nearly the same chroma as the system's own scheme.
  static Future<Color?> read() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;
    try {
      final v = await _channel.invokeMethod<int>('seed');
      return v == null ? null : Color(v);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}

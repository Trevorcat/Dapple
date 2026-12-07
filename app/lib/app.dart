import 'package:flutter/material.dart';

import 'screens/home/shell.dart';
import 'screens/tools/launcher.dart';
import 'state/app_state.dart';
import 'theme/system_seed.dart';
import 'theme/tokens.dart';

/// Root widget. Light first, follows the system dark mode; the accent comes from the system theme (Android 12+ dynamic colour,
/// else the default seed) and is re-read only when the app resumes or the platform settings change (MAT-04, color.md 1.2).
class DappleApp extends StatefulWidget {
  const DappleApp({super.key, required this.state, this.forceBrightness, this.seed, this.highContrast});
  final AppState state;

  /// Tests / screenshots only.
  final Brightness? forceBrightness;

  /// Tests / screenshots only: a fixed seed (skips the platform read) and a fixed increase-contrast setting.
  final Color? seed;
  final bool? highContrast;

  @override
  State<DappleApp> createState() => _DappleAppState();
}

class _DappleAppState extends State<DappleApp> with WidgetsBindingObserver {
  Color? _seed;
  bool _highContrast = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _readSeed();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _readSeed() async {
    if (widget.seed != null) return;
    final s = await SystemSeed.read();
    if (mounted && s != _seed) setState(() => _seed = s);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) _readSeed();
  }

  @override
  void didChangePlatformBrightness() => _readSeed();

  @override
  void didChangeAccessibilityFeatures() {
    final hc = WidgetsBinding.instance.platformDispatcher.accessibilityFeatures.highContrast;
    if (hc != _highContrast) setState(() => _highContrast = hc);
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    state.reopenTool = (job) => reopenToolForJob(state, job);
    final seed = widget.seed ?? _seed;
    final hc = widget.highContrast ?? _highContrast;
    final forced = widget.forceBrightness;
    return MaterialApp(
      navigatorKey: state.navigatorKey,
      title: 'Dapple',
      debugShowCheckedModeBanner: false,
      themeMode: forced == null ? ThemeMode.system : (forced == Brightness.dark ? ThemeMode.dark : ThemeMode.light),
      theme: buildTheme(Brightness.light, seed: seed, highContrast: hc),
      darkTheme: buildTheme(Brightness.dark, seed: seed, highContrast: hc),
      home: DappleShell(app: state),
    );
  }
}

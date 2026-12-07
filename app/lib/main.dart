import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'platform/ios_autotest.dart';
import 'platform/mac_automation.dart';
import 'platform/mac_capture.dart';
import 'platform/ios_debug_open.dart';
import 'services/debug_open.dart';
import 'screens/editor/editor_page.dart';
import 'services/perf_probe.dart';
import 'state/app_state.dart';

void main() {
  PerfBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  runApp(const _Root());
}

class _Root extends StatefulWidget {
  const _Root();
  @override
  State<_Root> createState() => _RootState();
}

class _RootState extends State<_Root> with WidgetsBindingObserver {
  final AppState state = AppState();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    state.onDesktopOpenPhoto = (id) {
      final nav = state.navigatorKey.currentState;
      if (!mounted || nav == null) return;
      nav.popUntil((route) => route.isFirst);
      final overlay = nav.overlay;
      if (overlay != null) openEditor(overlay.context, state, id);
    };
    macAutomationDocuments().then((docs) => state.init(documents: docs)).then((_) => runMacAutomation(state));
    DebugOpen.start(state); // debug builds only
    IosDebugOpen.start(state); // debug builds on iOS only (DAPPLE_OPEN)
    IosAutotest.runIfRequested(); // --dart-define=DAPPLE_IOS_AUTOTEST=true builds only
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed && state.ready) {
      state.refreshPermission().then((_) => state.scan());
      if (Platform.isIOS) state.initFtp();
    } else if (Platform.isIOS && s == AppLifecycleState.paused && state.ready) {
      state.setFtpEnabled(false, persist: false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => macCaptureWindow(DappleApp(state: state));
}

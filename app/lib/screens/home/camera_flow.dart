import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

import '../../state/app_state.dart';
import 'sony_setup_page.dart';
import 'sony_viewfinder_page.dart';

bool cameraActionsAvailable(AppState app) =>
    !app.isDemo &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

/// Camera state is created only on an explicit action, never while drawing home.
Future<void> openCameraSetup(BuildContext context, AppState app) async {
  final connection = app.sony;
  await Navigator.of(context).push<void>(
    MaterialPageRoute(builder: (_) => SonySetupPage(connection: connection)),
  );
  if (context.mounted) app.changed(save: false);
}

Future<void> openCameraViewfinder(BuildContext context, AppState app) async {
  final connection = app.sony;
  await connection.initialize(reconnect: false);
  if (!context.mounted) return;
  if (connection.selectedDevice == null) {
    return openCameraSetup(context, app);
  }
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => SonyViewfinderPage(
        initialHost: connection.cameraHost,
        sourceAddress: connection.serverHost.isEmpty
            ? null
            : connection.serverHost,
        platform: connection.platform,
        prepareRemote: connection.prepareViewfinder,
        openNetwork: (direct, cancelled) => connection.openViewfinderNetwork(
          direct: direct,
          cancelled: cancelled,
        ),
        sourceAddressProvider: () =>
            connection.serverHost.isEmpty ? null : connection.serverHost,
        cameraHostProvider: () => connection.cameraHost,
      ),
    ),
  );
  if (context.mounted) app.changed(save: false);
}

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

import '../../camera/camera_session.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import 'sony_setup_page.dart';
import 'sony_viewfinder_page.dart';

bool cameraActionsAvailable(AppState app) =>
    !app.isDemo &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

/// Camera state is created only on an explicit action, never while drawing home.
Future<void> openCameraSetup(BuildContext context, AppState app) async {
  final connection = app.camera;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    backgroundColor: context.c.surface,
    constraints: const BoxConstraints(maxWidth: 640),
    builder: (_) => SonySetupPage(connection: connection, app: app),
  );
  if (context.mounted) app.changed(save: false);
}

Future<void> connectCameraAndReceive(BuildContext context, AppState app) async {
  final connection = app.camera;
  await connection.initialize(reconnect: false);
  if (!context.mounted) return;
  if (connection.selectedDevice == null) return openCameraSetup(context, app);
  await connection.connectAndReceive();
  if (context.mounted) app.changed(save: false);
}

Future<void> openCameraViewfinder(BuildContext context, AppState app) async {
  final connection = app.camera;
  await connection.initialize(reconnect: false);
  if (!context.mounted) return;
  if (connection.selectedDevice == null) {
    return openCameraSetup(context, app);
  }
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => SonyViewfinderPage(
        app: app,
        connection: connection,
        platform: connection.camera.platform,
        openNetwork: (direct, cancelled) => connection.openViewfinderNetwork(
          direct: direct,
          cancelled: cancelled,
        ),
      ),
    ),
  );
  if (context.mounted) app.changed(save: false);
}

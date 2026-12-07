import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../camera/camera_setup_page.dart';
import '../camera/camera_viewfinder_page.dart';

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
    builder: (_) => CameraSetupPage(
      session: connection,
      app: app,
      onViewfinder: () {
        Navigator.of(context).pop();
        openCameraViewfinder(context, app);
      },
    ),
  );
  if (context.mounted) app.changed(save: false);
}

Future<void> connectCameraAndReceive(BuildContext context, AppState app) async {
  final connection = app.camera;
  await connection.initialize(reconnect: false);
  if (!context.mounted) return;
  if (!connection.hasSelectedCamera) return openCameraSetup(context, app);
  await connection.connectAndReceive();
  if (context.mounted) app.changed(save: false);
}

Future<void> openCameraViewfinder(BuildContext context, AppState app) async {
  final connection = app.camera;
  await connection.initialize(reconnect: false);
  if (!context.mounted) return;
  if (!connection.hasSelectedCamera) {
    return openCameraSetup(context, app);
  }
  final details = connection.state.details;
  final controller = connection.openViewfinder();
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => CameraViewfinderPage(
        controller: controller,
        capabilities: details.capabilities,
        brand: details.brand,
        cameraName: details.cameraName,
        app: app,
        onDetails: () => openCameraSetup(context, app),
      ),
    ),
  );
  if (context.mounted) app.changed(save: false);
}

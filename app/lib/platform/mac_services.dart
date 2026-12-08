import 'dart:io';

import 'package:flutter/services.dart';

import 'package:path/path.dart' as p;

import '../camera/net/local_network.dart';
import '../camera/receiver/camera_ftp_server.dart';
import '../services/ingest.dart';
import 'platform_services.dart';

class MacPlatformServices extends NullServices {
  MacPlatformServices() : super('macos');

  final MacFiles _files = MacFiles();
  @override
  MacFiles get media => _files;
  @override
  bool get gpuView => true;
  @override
  WirelessSetup wirelessReceiver({required Directory documents, required LocalNetwork network}) => WirelessSetup(
    CameraFtpServer(_files.inboxFolder, receipts: File(p.join(documents.path, 'ftp-receipts.jsonl'))),
    rootFolder: () async => (await _files.inboxFolder()).path,
    enablesReceiver: true,
  );
}

/// AppKit stages Powerbox and Finder selections into the same persistent inbox.
class MacFiles extends NullMediaLibrary {
  static const channel = MethodChannel('dapple/desktop');

  Future<List<PickedItem>> pickItems(Directory inbox, String source, List<String> known) async {
    final rows = await channel.invokeListMethod<Map>('pick', {'dest': inbox.path, 'source': source, 'known': known});
    final now = DateTime.now().millisecondsSinceEpoch;
    return [for (final row in rows ?? <Map>[]) PickedItem.fromRow(row.cast<String, dynamic>(), now)];
  }

  @override
  Future<List<IncomingFile>> pick(Directory inbox) async => [for (final item in await pickItems(inbox, 'files', [])) ?item.file];

  Future<Directory> inboxFolder() async => Directory((await channel.invokeMethod<String>('inbox'))!);
  Future<String?> chooseInbox() => channel.invokeMethod<String>('chooseInbox');
  Future<bool> chooseExport() async => await channel.invokeMethod<bool>('chooseExport') ?? false;
  Future<bool> prepareExport() async => await channel.invokeMethod<bool>('prepareExport') ?? false;

  @override
  Future<bool> saveToLibrary(String path, String name, {bool replace = false}) async =>
      await channel.invokeMethod<bool>('save', {'path': path, 'name': name}) ?? false;

  Future<void> listenForDrops(void Function() onDrop) async {
    channel.setMethodCallHandler((call) async {
      if (call.method == 'pending') onDrop();
    });
    if (await channel.invokeMethod<bool>('ready') == true) onDrop();
  }
}

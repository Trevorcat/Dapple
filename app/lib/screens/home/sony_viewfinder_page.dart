import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../platform/sony_camera.dart';
import '../../services/sony/sony_liveview.dart';
import '../../services/sony/sony_ssh.dart';

class SonyViewfinderPage extends StatefulWidget {
  const SonyViewfinderPage({
    super.key,
    this.initialHost = '',
    this.sourceAddress,
    this.platform,
    this.viewFactory,
    this.findDescription,
    this.prepareRemote,
  });
  final String initialHost;
  final String? sourceAddress;
  final SonyGatt? platform;
  final SonyLiveView Function()? viewFactory;
  final Future<Uri> Function(String? host)? findDescription;
  final Future<void> Function()? prepareRemote;
  @override
  State<SonyViewfinderPage> createState() => _SonyViewfinderPageState();
}

class _Attempt {
  _Attempt(this.view, this.cancelled);
  final SonyLiveView view;
  final Completer<void> cancelled;
  StreamSubscription<Uint8List>? subscription;
  Future<void>? _closing;
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    if (!cancelled.isCompleted) cancelled.complete();
    await subscription?.cancel();
    try {
      await view.dispose();
    } catch (_) {
      /* transport teardown is best effort */
    }
  }
}

class _SonyViewfinderPageState extends State<SonyViewfinderPage> {
  late final _host = TextEditingController(text: widget.initialHost);
  _Attempt? _attempt;
  Uint8List? _frame;
  bool _running = false;
  String _status = '打开相机的智能手机连接功能，并让相机与手机连接同一网络。';
  int _generation = 0;

  Future<void> _start() async {
    final generation = ++_generation;
    final old = _attempt;
    _attempt = null;
    await old?.close();
    if (!mounted || generation != _generation) return;
    final cancelled = Completer<void>();
    final view =
        widget.viewFactory?.call() ??
        SonyLiveView(
          timeout: const Duration(seconds: 30),
          onPairingRequired: () {
            if (mounted && generation == _generation) {
              setState(() => _status = '正在进行无线配对，如相机提示请确认 Dapple 的连接请求');
            }
          },
          secureTransport: widget.platform == null
              ? null
              : (host) => openSonySecureRoute(
                  host,
                  widget.platform!,
                  cancelled: cancelled.future,
                ),
        );
    final attempt = _Attempt(view, cancelled);
    _attempt = attempt;
    attempt.subscription = view.frames.listen(
      (frame) {
        if (mounted && identical(_attempt, attempt) && _running) {
          setState(() {
            _frame = frame;
            _status = '实时画面';
          });
        }
      },
      onError: (Object error) {
        debugPrint(
          'SonyLiveView stage=frame_stream error=${error.runtimeType}',
        );
        if (mounted && identical(_attempt, attempt)) {
          setState(() {
            _running = false;
            _frame = null;
            _status = '取景连接已中断，请检查相机与网络后重试';
          });
          unawaited(attempt.close());
        }
      },
    );
    setState(() {
      _running = true;
      _frame = null;
      _status = '正在查找相机并建立取景连接…';
    });
    var stage = widget.prepareRemote == null ? 'discovery' : 'prepare_remote';
    try {
      if (widget.prepareRemote != null) {
        setState(() => _status = '正在准备相机手机遥控…');
        await Future.any<void>([
          widget.prepareRemote!(),
          cancelled.future.then<void>(
            (_) => throw StateError('Viewfinder preparation cancelled'),
          ),
        ]);
        if (!mounted || generation != _generation) {
          await attempt.close();
          return;
        }
        stage = 'discovery';
        setState(() => _status = '正在查找相机并建立取景连接…');
      }
      final host = _host.text.trim();
      Uri description;
      if (host.contains('://')) {
        description = Uri.parse(host);
      } else {
        if (host.isNotEmpty &&
            InternetAddress.tryParse(host)?.type != InternetAddressType.IPv4) {
          throw const FormatException('请输入相机 IPv4 地址');
        }
        description =
            await (widget.findDescription?.call(host.isEmpty ? null : host) ??
                SonyDiscovery().find(
                  cameraHost: host.isEmpty ? null : host,
                  sourceAddress: widget.sourceAddress,
                ));
      }
      if (!mounted || generation != _generation) {
        await attempt.close();
        return;
      }
      stage = 'liveview_session';
      await view.start(description);
      if (!mounted || generation != _generation) {
        await attempt.close();
        return;
      }
      if (_frame == null) setState(() => _status = '控制会话已建立，等待首帧…');
    } catch (error) {
      debugPrint('SonyLiveView stage=$stage error=${error.runtimeType}');
      await attempt.close();
      if (mounted && generation == _generation) {
        setState(() {
          _running = false;
          _status = stage == 'prepare_remote'
              ? '未能准备手机遥控。请开启相机和蓝牙后重试。'
              : stage == 'discovery'
              ? '未能发现相机。请确认连接模式，或输入相机设备描述地址重试。'
              : '未能建立取景会话。请检查相机连接模式后重试。';
        });
      }
    }
  }

  Future<void> _stop() async {
    _generation++;
    final attempt = _attempt;
    _attempt = null;
    setState(() {
      _running = false;
      _status = '取景已停止';
      _frame = null;
    });
    await attempt?.close();
  }

  @override
  void dispose() {
    _generation++;
    final attempt = _attempt;
    _attempt = null;
    if (attempt != null) unawaited(attempt.close());
    _host.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('α7R V 实时取景')),
    body: LayoutBuilder(
      builder: (context, constraints) => Column(
        children: [
          Expanded(
            child: ColoredBox(
              color: Colors.black,
              child: SizedBox.expand(
                child: _frame == null
                    ? Center(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(16),
                          child: Text(
                            _status,
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.white),
                          ),
                        ),
                      )
                    : Image.memory(
                        _frame!,
                        fit: BoxFit.contain,
                        gaplessPlayback: true,
                        excludeFromSemantics: true,
                        errorBuilder: (_, _, _) => const Center(
                          child: Text(
                            '收到的画面无法解码',
                            style: TextStyle(color: Colors.white),
                          ),
                        ),
                      ),
              ),
            ),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: constraints.maxHeight * .55),
            child: SingleChildScrollView(
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_status),
                      TextField(
                        controller: _host,
                        enabled: !_running,
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                        decoration: const InputDecoration(
                          labelText: '相机 IP 或设备描述地址（通常自动发现）',
                        ),
                      ),
                      const SizedBox(height: 8),
                      FilledButton(
                        onPressed: _running ? _stop : _start,
                        child: Text(_running ? '停止取景' : '开始取景'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

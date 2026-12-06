import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../platform/sony_camera.dart';
import '../../services/sony/sony_liveview.dart';
import '../../services/sony/sony_ssh.dart';
import '../../state/sony_connection.dart'
    show SonyPreparationFailure, SonyViewfinderNetworkSession;

class SonyViewfinderPage extends StatefulWidget {
  const SonyViewfinderPage({
    super.key,
    this.initialHost = '',
    this.sourceAddress,
    this.sourceAddressProvider,
    this.cameraHostProvider,
    this.platform,
    this.viewFactory,
    this.findDescription,
    this.prepareRemote,
    this.openNetwork,
  });
  final String initialHost;
  final String? sourceAddress;
  final String? Function()? sourceAddressProvider;
  final String? Function()? cameraHostProvider;
  final SonyGatt? platform;
  final SonyLiveView Function()? viewFactory;
  final Future<Uri> Function(String? host)? findDescription;
  final Future<void> Function()? prepareRemote;
  final Future<SonyViewfinderNetworkSession> Function(
    bool direct,
    Future<void> cancelled,
  )?
  openNetwork;
  @override
  State<SonyViewfinderPage> createState() => _SonyViewfinderPageState();
}

class _Attempt {
  _Attempt(this.view, this.cancelled);
  final SonyLiveView view;
  final Completer<void> cancelled;
  StreamSubscription<Uint8List>? subscription;
  SonyViewfinderNetworkSession? network;
  StreamSubscription<void>? networkLost;
  Future<void>? _closing;
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    if (!cancelled.isCompleted) cancelled.complete();
    await subscription?.cancel();
    await networkLost?.cancel();
    try {
      await view.dispose();
    } catch (_) {
      /* transport teardown is best effort */
    }
    try {
      await network?.close();
    } catch (error) {
      debugPrint(
        'SonyLiveView stage=network_release error=${error.runtimeType}',
      );
    }
  }
}

class _SonyViewfinderPageState extends State<SonyViewfinderPage> {
  late final _host = TextEditingController(text: widget.initialHost);
  _Attempt? _attempt;
  Uint8List? _frame;
  bool _running = false;
  String _status = '点击开始取景，连接相机。';
  int _generation = 0;
  bool _hostEdited = false;
  bool _direct = false;

  Future<void> _start({bool diagnostic = false}) async {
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
          requireSavedIdentity: diagnostic,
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
    var stage = widget.prepareRemote == null || diagnostic
        ? 'discovery'
        : 'prepare_remote';
    try {
      if (diagnostic) {
        debugPrint(
          'SonyLiveView stage=saved_identity_diagnostic result=started',
        );
      }
      if (widget.openNetwork != null) {
        stage = 'prepare_remote';
        setState(() => _status = _direct ? '正在连接相机，照片接收将暂停…' : '正在连接相机…');
        final opening = widget.openNetwork!(_direct, cancelled.future).then((
          network,
        ) async {
          if (!mounted || generation != _generation || cancelled.isCompleted) {
            await network.close();
            throw StateError('Viewfinder connection cancelled');
          }
          return network;
        });
        final network = await Future.any<SonyViewfinderNetworkSession>([
          opening,
          cancelled.future.then<SonyViewfinderNetworkSession>(
            (_) => throw StateError('Viewfinder connection cancelled'),
          ),
        ]);
        attempt.network = network;
        attempt.networkLost = network.networkLost.listen((_) {
          if (mounted && identical(_attempt, attempt)) {
            setState(() {
              _running = false;
              _frame = null;
              _status = '相机 Wi-Fi 已断开，请重新连接。';
            });
            unawaited(attempt.close());
          }
        });
        stage = 'discovery';
      } else if (widget.prepareRemote != null && !diagnostic) {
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
      final host =
          (!_hostEdited && widget.cameraHostProvider != null
                  ? widget.cameraHostProvider!() ?? ''
                  : _host.text)
              .trim();
      final currentHost = !_hostEdited && attempt.network != null
          ? attempt.network!.cameraHost ?? ''
          : host;
      if (!_hostEdited && _host.text != currentHost) _host.text = currentHost;
      final sourceAddress = attempt.network != null
          ? attempt.network!.sourceAddress
          : widget.sourceAddressProvider != null
          ? widget.sourceAddressProvider!()
          : widget.sourceAddress;
      Uri description;
      if (currentHost.contains('://')) {
        description = Uri.parse(currentHost);
      } else {
        if (currentHost.isNotEmpty &&
            InternetAddress.tryParse(currentHost)?.type !=
                InternetAddressType.IPv4) {
          throw const FormatException('请输入相机 IPv4 地址');
        }
        description =
            await (widget.findDescription?.call(
                  currentHost.isEmpty ? null : currentHost,
                ) ??
                SonyDiscovery().find(
                  cameraHost: currentHost.isEmpty ? null : currentHost,
                  sourceAddress: sourceAddress,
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
      if (_frame == null) setState(() => _status = '已连接，正在等待相机画面…');
    } catch (error) {
      debugPrint('SonyLiveView stage=$stage error=${error.runtimeType}');
      if (mounted && generation == _generation) {
        setState(() {
          _running = false;
          _status = stage == 'prepare_remote'
              ? error is SonyPreparationFailure
                    ? error.userMessage
                    : '相机连接准备失败。请检查手机热点与相机连接状态。'
              : stage == 'discovery'
              ? '没有找到相机。请确认相机已连接手机热点，再重试。'
              : '相机画面没有传过来，请重试。';
        });
      }
      await attempt.close();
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
                            '画面暂时无法显示，请重试',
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
                      if (_frame != null) Text(_status),
                      const SizedBox(height: 8),
                      FilledButton(
                        onPressed: _running ? _stop : _start,
                        child: Text(_running ? '停止取景' : '开始取景'),
                      ),
                      ExpansionTile(
                        key: const ValueKey('sony-connection-details'),
                        tilePadding: EdgeInsets.zero,
                        title: const Text('连接详情'),
                        children: [
                          if (widget.openNetwork != null) ...[
                            DropdownButton<bool>(
                              key: const ValueKey('sony-viewfinder-network'),
                              isExpanded: true,
                              value: _direct,
                              items: const [
                                DropdownMenuItem(
                                  value: false,
                                  child: Text('使用现有网络（推荐）'),
                                ),
                                DropdownMenuItem(
                                  value: true,
                                  child: Text('相机热点直连（备用）'),
                                ),
                              ],
                              onChanged: _running
                                  ? null
                                  : (value) => setState(
                                      () => _direct = value ?? false,
                                    ),
                            ),
                            Text(
                              _direct
                                  ? '相机直连会暂停照片接收。结束取景后，请到连接设置恢复收图。'
                                  : '复用相机已连接的手机热点或 Wi-Fi，不切换手机网络。',
                            ),
                          ],
                          TextField(
                            controller: _host,
                            onChanged: (_) => _hostEdited = true,
                            enabled: !_running,
                            keyboardType: TextInputType.url,
                            autocorrect: false,
                            decoration: const InputDecoration(
                              labelText: '相机地址（一般无需填写）',
                            ),
                          ),
                        ],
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

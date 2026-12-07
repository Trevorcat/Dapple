import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

import '../../camera/sony/ble/sony_gatt.dart';
import '../../camera/sony/ptp/sony_liveview.dart';
import '../../camera/sony/ptp/sony_control.dart';
import '../../camera/net/cancellation.dart';
import '../../camera/net/local_network.dart';
import '../../camera/net/network_platform.dart';
import '../../camera/net/ssdp.dart';
import '../../camera/sony/ptp/sony_frame_metadata.dart';
import '../../camera/sony/ptp/sony_ssh.dart';
import '../../camera/camera_session.dart'
    show
        CameraSession,
        SonyPreparationFailure,
        SonyViewfinderNetworkSession,
        SonyViewfinderPhase;
import '../../state/app_state.dart';
import '../../models.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/icons.dart';
import '../../widgets/photo_art.dart';
import '../editor/editor_page.dart';
import 'sony_camera_hud.dart';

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
    this.app,
    this.connection,
  });
  final AppState? app;
  final CameraSession? connection;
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
  final discoveryCancellation = Cancellation();
  StreamSubscription<SonyLiveViewFrame>? subscription;
  SonyViewfinderNetworkSession? network;
  StreamSubscription<void>? networkLost;
  SonyLiveViewFrame? pendingFrame;
  bool decoding = false;
  bool ready = false;
  bool closing = false;
  bool focusHeld = false;
  bool shutterBusy = false;
  int frameCount = 0;
  int _pendingControls = 0;
  bool get controlBusy => _pendingControls > 0;
  Future<void> _controls = Future<void>.value();

  bool lastControlRejected = false;

  Future<bool> send(SonyControlCommand command) async {
    lastControlRejected = false;
    var success = false;
    try {
      if (kDebugMode) {
        debugPrint('SonyLiveView stage=control_send code=${command.code}');
      }
      await view.control(command);
      success = true;
    } catch (error) {
      // Only explicit protocol rejection proves the press was refused. Transport,
      // timeout and generic failures leave the exposure result unknown.
      lastControlRejected = error is SonyControlRejected;
      // Control failures never disclose transport payloads or credentials.
      if (kDebugMode) {
        debugPrint(
          'SonyLiveView stage=control_error code=${command.code} error=$error',
        );
      }
    }
    if (kDebugMode) {
      debugPrint('SonyLiveView control=${command.code} '
          'value=${command.data.first} result=${success ? 'success' : 'failure'}');
    }
    return success;
  }

  Future<void> enqueue(Future<void> Function() action) {
    _pendingControls++;
    return _controls = _controls.then((_) async {
      try {
        await action();
      } finally {
        _pendingControls--;
      }
    });
  }

  void releaseFocus() {
    if (!focusHeld) return;
    focusHeld = false;
    // A release is cleanup: queue it even while the press is still in flight.
    unawaited(enqueue(() async {
      await send(SonyControlCommand.releaseS1());
    }));
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    closing = true;
    discoveryCancellation.cancel();
    ready = false;
    releaseFocus();
    pendingFrame = null;
    final cancelFrames = subscription?.cancel();
    final cancelNetworkEvents = networkLost?.cancel();
    await _controls;
    // Cancelling the route can close SSH; finish button cleanup first.
    if (!cancelled.isCompleted) cancelled.complete();
    try {
      await view.dispose();
    } catch (_) {
      /* transport teardown is best effort */
    }
    // Best effort: a paused/closed transport stream can leave these futures
    // pending, and teardown must not stall the page.
    unawaited(cancelFrames);
    unawaited(cancelNetworkEvents);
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
  Future<void> _teardown = Future<void>.value();
  ui.Image? _image;
  SonyFrameMetadata? _metadata;
  SonyCameraInfo _info = const SonyCameraInfo();
  bool _running = false;
  String _status = '点击开始取景，连接相机。';
  int _generation = 0;
  bool _hostEdited = false;
  bool _direct = false;

  @override
  void initState() {
    super.initState();
    if (widget.connection != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_start());
      });
    }
  }

  void _phase(SonyViewfinderPhase phase, _Attempt? owner, {String? error}) {
    if (owner != null) {
      widget.connection?.reportViewfinderPhase(
        phase,
        owner: owner,
        error: error,
      );
    }
  }

  void _replaceImage(ui.Image? image) {
    final previous = _image;
    _image = image;
    if (image == null) _metadata = null;
    previous?.dispose();
  }

  bool _current(_Attempt attempt) =>
      mounted && _running && identical(_attempt, attempt);

  Future<void> _closeAttempt(_Attempt? attempt) => _teardown =
      Future.wait<void>([
        _teardown,
        if (attempt != null) attempt.close(),
      ]).then((_) {});

  void _queueFrame(_Attempt attempt, SonyLiveViewFrame frame) {
    if (!_current(attempt)) return;
    attempt.pendingFrame = frame;
    if (kDebugMode && ++attempt.frameCount % 30 == 0) {
      debugPrint('SonyLiveView metadata af=${frame.metadata.afFrames.length} '
          'level=${frame.metadata.level?.status} '
          'levelError=${frame.metadata.level?.errorInformation}');
    }
    if (!attempt.decoding) unawaited(_decodeFrames(attempt));
  }

  Future<void> _decodeFrames(_Attempt attempt) async {
    attempt.decoding = true;
    try {
      while (_current(attempt) && attempt.pendingFrame != null) {
        final frame = attempt.pendingFrame!;
        attempt.pendingFrame = null;
        ui.ImmutableBuffer? buffer;
        ui.ImageDescriptor? descriptor;
        ui.Codec? codec;
        try {
          buffer = await ui.ImmutableBuffer.fromUint8List(frame.jpeg);
          descriptor = await ui.ImageDescriptor.encoded(buffer);
          if (descriptor.width < 1 ||
              descriptor.height < 1 ||
              descriptor.width > 8192 ||
              descriptor.height > 8192 ||
              descriptor.width * descriptor.height > 16 * 1024 * 1024) {
            throw const FormatException(
              'Live frame dimensions exceed the limit',
            );
          }
          codec = await descriptor.instantiateCodec();
          final image = (await codec.getNextFrame()).image;
          if (!_current(attempt)) {
            image.dispose();
            return;
          }
          setState(() {
            _replaceImage(image);
            _metadata = frame.metadata;
            _status = '实时画面';
          });
          _phase(SonyViewfinderPhase.streaming, attempt);
        } catch (_) {
          if (_current(attempt)) {
            setState(() {
              _running = false;
              _replaceImage(null);
              _status = '相机画面无法解码，请重试';
            });
            _phase(SonyViewfinderPhase.failed, attempt, error: _status);
            unawaited(_closeAttempt(attempt));
          }
          return;
        } finally {
          codec?.dispose();
          descriptor?.dispose();
          buffer?.dispose();
        }
      }
    } finally {
      attempt.decoding = false;
    }
  }

  Future<void> _start({bool diagnostic = false}) async {
    final generation = ++_generation;
    final old = _attempt;
    _attempt = null;
    await _closeAttempt(old);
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
    _phase(SonyViewfinderPhase.connecting, attempt);
    attempt.subscription = view.liveFrames.listen(
      (frame) => _queueFrame(attempt, frame),
      onError: (Object error) {
        debugPrint(
          'SonyLiveView stage=frame_stream error=${error.runtimeType}',
        );
        if (mounted && identical(_attempt, attempt)) {
          setState(() {
            _running = false;
            _replaceImage(null);
            _status = '取景连接已中断，请检查相机与网络后重试';
          });
          _phase(SonyViewfinderPhase.failed, attempt, error: _status);
          unawaited(_closeAttempt(attempt));
        }
      },
    );
    setState(() {
      _running = true;
      _info = const SonyCameraInfo();
      _replaceImage(null);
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
              _replaceImage(null);
              _status = '相机 Wi-Fi 已断开，请重新连接。';
            });
            _phase(SonyViewfinderPhase.failed, attempt, error: _status);
            unawaited(_closeAttempt(attempt));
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
          await _closeAttempt(attempt);
          return;
        }
        stage = 'discovery';
        setState(() => _status = '正在查找相机并建立取景连接…');
      }
      Uri description;
      final resolvedDescription = attempt.network?.descriptionUrl;
      if (resolvedDescription != null) {
        description = resolvedDescription;
      } else {
        // Legacy injected pages may still provide discovery seams. Production
        // obtains its complete network/description session from CameraSession.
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
                  (widget.connection?.resolver.discovery ??
                      SsdpDiscovery(
                        network: LocalNetwork(const ChannelNetworkPlatform()),
                        validate: SonyDescription.check,
                      )).locate(
                    cameraHost: currentHost.isEmpty ? null : currentHost,
                    sourceAddress: sourceAddress,
                    cancellation: attempt.discoveryCancellation,
                  ));
        }
      }
      if (!mounted || generation != _generation) {
        await _closeAttempt(attempt);
        return;
      }
      stage = 'liveview_session';
      await view.start(description);
      if (!mounted || generation != _generation) {
        await _closeAttempt(attempt);
        return;
      }
      if (!_current(attempt) || attempt.closing) return;
      attempt.ready = true;
      final properties = view.properties;
      setState(() {
        _info = properties == null
            ? const SonyCameraInfo()
            : SonyCameraInfo.fromProperties(properties);
      });
      if (kDebugMode && properties != null) {
        debugPrint('SonyLiveView properties count=${properties.properties.length} '
            'aperture=${_info.aperture != null} shutter=${_info.shutter != null} '
            'iso=${_info.iso != null} battery=${_info.batteryPercent != null} '
            'mode=${_info.mode != null} remaining=${_info.shotsRemaining != null}');
      }
      if (_image == null && _current(attempt)) {
        setState(() => _status = '已连接，正在等待相机画面…');
        _phase(SonyViewfinderPhase.waitingForFrame, attempt);
      }
    } catch (error) {
      debugPrint('SonyLiveView stage=$stage error=${error.runtimeType}');
      if (mounted && generation == _generation) {
        setState(() {
          _running = false;
          _replaceImage(null);
          _status = stage == 'prepare_remote'
              ? error is SonyPreparationFailure
                    ? error.userMessage
                    : '相机连接准备失败。请检查手机热点与相机连接状态。'
              : stage == 'discovery'
              ? '没有找到相机。请确认相机已连接手机热点，再重试。'
              : '相机画面没有传过来，请重试。';
        });
        _phase(SonyViewfinderPhase.failed, attempt, error: _status);
      }
      await _closeAttempt(attempt);
    }
  }

  Future<void> _stop() async {
    _generation++;
    final attempt = _attempt;
    _attempt = null;
    setState(() {
      _running = false;
      _status = '取景已停止';
      _replaceImage(null);
    });
    _phase(SonyViewfinderPhase.idle, attempt);
    await _closeAttempt(attempt);
  }

  bool _canControl(_Attempt? attempt) =>
      attempt != null && _current(attempt) && attempt.ready &&
      !attempt.closing && _image != null && !attempt.controlBusy;

  void _focusDown() {
    final attempt = _attempt;
    if (attempt == null || !_canControl(attempt) || attempt.focusHeld) return;
    attempt.focusHeld = true;
    unawaited(attempt.enqueue(() async {
      await attempt.send(SonyControlCommand.pressS1());
    }));
  }

  void _focusUp() => _attempt?.releaseFocus();

  Future<void> _shutter() async {
    final attempt = _attempt;
    if (attempt == null || !_canControl(attempt)) return;
    setState(() => attempt.shutterBusy = true);
    var success = true;
    var rejected = false;
    await attempt.enqueue(() async {
      success = await attempt.send(SonyControlCommand.pressS2());
      rejected = !success && attempt.lastControlRejected;
      // Keep release in the same serialized operation, including on failure.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final released = await attempt.send(SonyControlCommand.releaseS2());
      success = success && released;
    });
    attempt.shutterBusy = false;
    if (!_current(attempt) || !mounted) return;
    setState(() {});
    if (!success) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(rejected
            ? '相机明确拒绝了快门指令，请检查相机状态。'
            : '快门结果未知。请先核对相机是否已拍摄，并重新连接；不要直接重拍。')),
      );
    }
  }

  @override
  void dispose() {
    _generation++;
    final attempt = _attempt;
    _attempt = null;
    _phase(SonyViewfinderPhase.idle, attempt);
    _replaceImage(null);
    if (attempt != null) unawaited(_closeAttempt(attempt));
    _host.dispose();
    super.dispose();
  }

  Widget _video(DC colors) => LayoutBuilder(
    builder: (context, constraints) {
      final imageSize = Size(_image!.width.toDouble(), _image!.height.toDouble());
      final canvasSize = constraints.biggest;
      final fitted = applyBoxFit(BoxFit.contain, imageSize, canvasSize);
      final bounds = Alignment.center.inscribe(
        fitted.destination, Offset.zero & canvasSize,
      );
      return Stack(
        fit: StackFit.expand,
        children: [
          RawImage(image: _image, fit: BoxFit.contain),
          if (_metadata != null)
            Positioned.fromRect(
              rect: bounds,
              child: IgnorePointer(
                child: CustomPaint(
                  painter: SonyHudOverlay(
                    metadata: _metadata!, imageSize: imageSize, colors: colors,
                    // Raw level axes have no hardware-verified calibration.
                  ),
                ),
              ),
            ),
          Positioned(
            top: bounds.top, left: bounds.left,
            width: bounds.width,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: bounds.height),
              child: SingleChildScrollView(child: SonyHudInfoBar(info: _info)),
            ),
          ),
        ],
      );
    },
  );

  Future<void> _openRecent(Photo photo) async {
    await _stop();
    if (mounted && widget.app != null) {
      openEditor(context, widget.app!, photo.id);
    }
  }

  Widget _recentPhotos(AppState app) => ListenableBuilder(
    listenable: app,
    builder: (context, _) {
      final received =
          app.photos
              .where((photo) => photo.id.startsWith('ftp:') && photo.openable)
              .toList()
            ..sort((left, right) => right.addedMs.compareTo(left.addedMs));
      if (received.isEmpty) return const SizedBox.shrink();
      final photo = received.first;
      final c = context.c;
      return Semantics(
        button: true,
        label: '查看最近收到的照片 ${photo.name}',
        child: InkWell(
          key: const ValueKey('sony-recent-photo'),
          onTap: () => _openRecent(photo),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: Sp.s),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(Rd.thumb),
                  child: SizedBox(
                    width: 64,
                    height: 48,
                    child: PhotoArt(photo, cacheWidth: 160),
                  ),
                ),
                const SizedBox(width: Sp.m),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('最近收到', style: T.small(c.text2)),
                      Text(
                        photo.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: T.body(c.text),
                      ),
                    ],
                  ),
                ),
                DIcon(DI.forward, size: 18, color: c.text2),
              ],
            ),
          ),
        ),
      );
    },
  );

  Future<void> _showDetails() => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    backgroundColor: context.c.surface,
    constraints: const BoxConstraints(maxWidth: 640),
    builder: (context) => StatefulBuilder(
      builder: (context, update) => SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          Sp.l,
          Sp.s,
          Sp.l,
          Sp.l + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('连接详情', style: T.title(context.c.text)),
            const SizedBox(height: Sp.m),
            if (widget.connection != null)
              Text(
                '沿用当前相机连接。停止取景会保留连接和照片接收；网络与接收设置在首页相机设置中管理。',
                style: T.body(context.c.text2),
              )
            else ...[
              if (widget.openNetwork != null) ...[
                DropdownButton<bool>(
                  key: const ValueKey('sony-viewfinder-network'),
                  isExpanded: true,
                  icon: DIcon(DI.down, color: context.c.text2),
                  value: _direct,
                  items: const [
                    DropdownMenuItem(value: false, child: Text('使用现有网络（推荐）')),
                    DropdownMenuItem(value: true, child: Text('相机热点直连（备用）')),
                  ],
                  onChanged: _running
                      ? null
                      : (value) {
                          setState(() => _direct = value ?? false);
                          update(() {});
                        },
                ),
                Text(
                  _direct
                      ? '相机直连会暂停照片接收。结束取景后，请到连接设置恢复收图。'
                      : '复用相机已连接的手机热点或 Wi-Fi，不切换手机网络。',
                  style: T.body(context.c.text2),
                ),
                const SizedBox(height: Sp.m),
              ],
              TextField(
                controller: _host,
                onChanged: (_) => _hostEdited = true,
                enabled: !_running,
                keyboardType: TextInputType.url,
                autocorrect: false,
                style: T.body(context.c.text),
                decoration: const InputDecoration(labelText: '相机地址（一般无需填写）'),
              ),
            ],
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        child: Column(
          children: [
            SizedBox(
              height: 56,
              child: Row(
                children: [
                  DIconButton(
                    DI.back,
                    key: const ValueKey('sony-viewfinder-exit'),
                    label: '退出取景',
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  Expanded(
                    child: Text(
                      '实时取景',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: T.title(c.text),
                    ),
                  ),
                  DIconButton(DI.more, label: '连接详情', onPressed: _showDetails),
                ],
              ),
            ),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) => Column(
                  children: [
                    Expanded(
                      child: ColoredBox(
                        key: const ValueKey('sony-viewfinder-stage'),
                        color: c.stage,
                        child: SizedBox.expand(
                          child: _image == null
                              ? Center(
                                  child: SingleChildScrollView(
                                    padding: const EdgeInsets.all(Sp.l),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        DIcon(
                                          DI.viewfinder,
                                          size: 40,
                                          color: c.text2,
                                        ),
                                        const SizedBox(height: Sp.m),
                                        Text(
                                          _status,
                                          textAlign: TextAlign.center,
                                          style: T.body17(c.text2),
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                              : _video(c),
                        ),
                      ),
                    ),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: constraints.maxHeight * .5,
                      ),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Sp.l,
                          vertical: Sp.s,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SonyHudControls(
                              onFocusDown: _focusDown,
                              onFocusUp: _focusUp,
                              onShutter: () => unawaited(_shutter()),
                              disabled: !_running || _image == null ||
                                  _attempt?.ready != true || _attempt?.closing == true,
                              // Do not invalidate a held pointer when sending S1.
                              // The owner guards all commands, including stale callbacks.
                              busy: _attempt?.shutterBusy ?? false,
                            ),
                            const SizedBox(height: Sp.s),
                            if (_image != null)
                              Padding(
                                padding: const EdgeInsets.only(bottom: Sp.s),
                                child: Text(_status, style: T.body(c.text2)),
                              ),
                            Wrap(
                              alignment: WrapAlignment.center,
                              spacing: Sp.m,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                SizedBox(
                                  width: 180,
                                  child: _running
                                      ? SecondaryButton(
                                          '停止取景',
                                          height: 48,
                                          onPressed: _stop,
                                        )
                                      : PrimaryButton(
                                          '开始取景',
                                          height: 48,
                                          onPressed: _start,
                                        ),
                                ),
                                TextAction('连接详情', onPressed: _showDetails),
                              ],
                            ),
                            if (widget.app != null) _recentPhotos(widget.app!),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

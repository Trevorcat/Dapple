import 'package:dapple/models.dart';
import 'package:dapple/native/dapple_session.dart';
import 'package:dapple/services/editor_engine.dart';
import 'package:dapple/services/gpu_view_backend.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeSession implements DappleSession {
  @override
  int get address => 100;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeGpu implements GpuViewBackend {
  @override
  void Function(GpuFrameEvent)? onFrame;
  @override
  int get textureId => 777;
  @override
  bool get ready => true;
  @override
  int texW = 1200, texH = 800;
  @override
  int boundSession = 0;
  int seq = 0, analysisReads = 0, resizeCalls = 0;
  @override
  bool bindOwner(DappleSession session) { bindSession(session.address); return true; }
  @override
  void bindSession(int address) {
    boundSession = address;
  }

  @override
  int submit(
    Map<String, dynamic> params, {
    required int longEdge,
    required int flags,
    int bakeSize = 0,
    String? activeParam,
  }) => ++seq;
  @override
  Map<String, dynamic>? takeAnalysis() {
    analysisReads++;
    return null;
  }

  @override
  Future<bool> resize(int w, int h) async {
    resizeCalls++;
    return true;
  }

  @override
  void dispose() {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('a delayed old GPU shown event cannot resurrect the previous photo after attach', () {
    final app = AppState.demo();
    final a = Photo(id: 'a', name: 'a.jpg', addedMs: 1),
        b = Photo(id: 'b', name: 'b.jpg', addedMs: 2);
    final engine = EditorEngine(app);
    final gpu = FakeGpu();
    engine.attach(a);
    engine.useGpuForTest(gpu);
    engine.submitGpuForTest(FakeSession());
    final oldSeq = gpu.seq;
    engine.attach(b);
    var notifications = 0;
    engine.addListener(() => notifications++);
    gpu.onFrame!(GpuFrameEvent(oldSeq, 0, 1200, 800, 1, 1, 1));
    expect(
      engine.gpuTextureId,
      isNull,
      reason: 'a detached frame must never make the old texture live on B',
    );
    expect(engine.gpuAspect, isNull);
    expect(engine.gpuFrameWidth, 0);
    expect(gpu.analysisReads, 0);
    expect(gpu.resizeCalls, 0);
    expect(notifications, 0);
    for (var i = 0; i < 4; i++) {
      gpu.onFrame!(GpuFrameEvent(oldSeq, 1, 1200, 800, 1, 1, 1));
      gpu.onFrame!(const GpuFrameEvent(99999, 0, 1200, 800, 1, 1, 1));
    }
    engine.submitGpuForTest(FakeSession());
    gpu.onFrame!(GpuFrameEvent(gpu.seq, 0, 800, 1200, 1, 1, 1));
    expect(
      engine.gpuTextureId,
      777,
      reason: 'the new photo still presents through GPU',
    );
    expect(engine.gpuAspect, closeTo(2 / 3, .001));
    gpu.onFrame!(GpuFrameEvent(gpu.seq, 0, 800, 1200, 1, 1, 1));
    expect(
      engine.gpuTextureId,
      777,
      reason:
          'a current-source native re-present on resize/resume remains valid',
    );
    final reads = gpu.analysisReads;
    gpu.onFrame!(GpuFrameEvent(oldSeq, 0, 1200, 800, 1, 1, 1));
    expect(engine.gpuAspect, closeTo(2 / 3, .001));
    expect(gpu.analysisReads, reads);
    engine.dispose();
  });
}

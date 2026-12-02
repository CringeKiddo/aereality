// =============================================================================
// AEReality / Shaderly - MotionWorker (NeuFlow rewrite)
//
// One long-lived worker isolate runs everything slow of a Motion S frame so the UI isolate never waits:
//   1. optical flow    : NeuFlowBridge.compute (ONNX Runtime, CPU) on the frame pair (current, previous)
//   2. blur render     : processMotion() / processMotionToSurface() (flow snap + streak on Vulkan, CPU upload + GPU fence waits)
// The native Vulkan state is process-global and mutex-protected, so initVulkan() stays on the main isolate. Frames cross the isolate boundary as
// TransferableTypedData. If the worker cannot start or dies, the request runs inline once (the UI then blocks, but a preview never just disappears).
//
// Three request kinds (the preview uses all three, processAll uses `both`):
//   both       flow + render                     (export path: one message per frame)
//   flowOnly   flow only, returns the field      (preview: the field is cached by the engine)
//   renderOnly render with a field supplied      (preview: moving a blur slider re-renders in tens of ms, the flow is NOT recomputed)
//
// SEQUENTIAL state (kept here, in the worker): the last real flow field and how many HELD frames followed it. An animation shot "on twos / threes" repeats
// pictures: a held frame has zero flow to its neighbour, which would switch the blur off and on every other frame (strobing). nf_compute reports such a
// frame as HOLD without running the network; the worker then re-uses the previous field multiplied by holdDecay ^ n (0.85 per held frame): the blur fades out
// smoothly instead of flashing. A hard scene cut clears the state (the first frame of the new scene is unblurred, nothing smears across the cut).
// =============================================================================

import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'motion_blur_params.dart';
import 'neuflow_bridge.dart';
import 'vulkan_bridge.dart';

/// How much of the previous flow a held (duplicate) frame keeps, per held frame.
const double kHoldDecay = 0.85;

enum MotionKind { both, flowOnly, renderOnly }

class MotionResult {
  final Uint8List rgba;
  final int gpuStatus; // 0 ok, 1 GPU error (frame returned), 2 device lost, 3 timeout
  final int micros;
  final int flowStatus; // NfStatus.* (ok / cut / hold / needPrev / negative = error); -100 = no flow was requested
  final FlowField? field; // flowOnly: the raw field (status ok)
  final double diff;
  final int inferMs;
  final int inputSize;
  final String error;
  MotionResult(this.rgba, this.gpuStatus, this.micros,
      {this.flowStatus = -100, this.field, this.diff = 0, this.inferMs = 0, this.inputSize = 0, this.error = ''});
}

class _Session {
  FlowField? lastField;
  int holdRun = 0;
}

class MotionWorker {
  MotionWorker._();
  static final MotionWorker instance = MotionWorker._();

  Isolate? _isolate;
  SendPort? _send;
  ReceivePort? _recv;
  Future<void>? _starting;
  bool _broken = false;
  int _nextId = 1;
  final Map<int, Completer<MotionResult>> _pending = {};
  final _Session _inlineSession = _Session();

  Future<void> _ensureStarted() {
    if (_send != null || _broken) return Future.value();
    return _starting ??= _start();
  }

  Future<void> _start() async {
    try {
      final recv = ReceivePort();
      final ready = Completer<SendPort>();
      recv.listen((dynamic m) {
        if (m is SendPort) {
          if (!ready.isCompleted) ready.complete(m);
        } else if (m is List) {
          final c = _pending.remove(m[0] as int);
          if (c == null) return;
          c.complete(_decodeReply(m));
        }
      });
      _recv = recv;
      _isolate = await Isolate.spawn(_workerMain, recv.sendPort, debugName: 'ShaderlyMotionWorker');
      _send = await ready.future.timeout(const Duration(seconds: 5));
    } catch (e) {
      debugPrint('MotionWorker: could not start ($e) - falling back to inline processing');
      _broken = true;
      _send = null;
    } finally {
      _starting = null;
    }
  }

  /// Runs one request. [frame] = the frame the blur is applied to (RGBA w * h * 4). Flow frames: [flowCur] (default: [frame]) and [flowPrev]; flowPrev may be
  /// null when the native cache holds it ([sequential] and [frameIndex] == last index + 1): if the cache is empty the request is repeated with [prevProvider]'s frame.
  /// [flowField] / [flowScale]: for renderOnly (the cached field) and for the hold decay of a random-access preview.
  Future<MotionResult> run({
    MotionKind kind = MotionKind.both,
    Uint8List? frame,
    Uint8List? flowCur,
    Uint8List? flowPrev,
    Future<Uint8List> Function()? prevProvider,
    required int w,
    required int h,
    int frameIndex = -1,
    bool sequential = false,
    bool reset = false,
    String modelPath = '',
    int sizeHint = 384,
    int accel = 0,
    required MotionBlurSettings blur,
    Float32List? uniforms,
    bool toSurface = false,
    FlowField? flowField,
    double flowScale = 1.0,
  }) async {
    var res = await _once(kind, frame, flowCur, flowPrev, w, h, frameIndex, sequential, reset, modelPath, sizeHint, accel, blur, uniforms, toSurface, flowField, flowScale);
    if (res.flowStatus == NfStatus.needPrev && prevProvider != null) {
      final prev = await prevProvider();
      res = await _once(kind, frame, flowCur, prev, w, h, frameIndex, sequential, false, modelPath, sizeHint, accel, blur, uniforms, toSurface, flowField, flowScale);
    }
    return res;
  }

  Future<MotionResult> _once(MotionKind kind, Uint8List? frame, Uint8List? flowCur, Uint8List? flowPrev, int w, int h, int frameIndex, bool sequential, bool reset,
      String modelPath, int sizeHint, int accel, MotionBlurSettings blur, Float32List? uniforms, bool toSurface, FlowField? flowField, double flowScale) async {
    await _ensureStarted();
    final send = _send;
    TransferableTypedData? ttd(Uint8List? b) => b == null ? null : TransferableTypedData.fromList([b]);
    TransferableTypedData? ttdF(Float32List? f) => f == null ? null : TransferableTypedData.fromList([f.buffer.asUint8List(f.offsetInBytes, f.lengthInBytes)]);
    if (send == null || _broken) {
      final msg = [0, kind.index, frame, flowCur, flowPrev, w, h, frameIndex, sequential, reset, modelPath, sizeHint, accel, blur.toList(), uniforms, toSurface, flowField?.uv, flowField?.w ?? 0, flowField?.h ?? 0, flowScale];
      return _handle(msg, _inlineSession, direct: true);
    }
    final id = _nextId++;
    final c = Completer<MotionResult>();
    _pending[id] = c;
    send.send([
      id,
      kind.index,
      ttd(frame),
      ttd(flowCur),
      ttd(flowPrev),
      w,
      h,
      frameIndex,
      sequential,
      reset,
      modelPath,
      sizeHint,
      accel,
      blur.toList(),
      ttdF(uniforms),
      toSurface,
      ttdF(flowField?.uv),
      flowField?.w ?? 0,
      flowField?.h ?? 0,
      flowScale,
    ]);
    try {
      return await c.future;
    } catch (e) {
      debugPrint('MotionWorker: $e - inline fallback');
      _pending.remove(id);
      final msg = [0, kind.index, frame, flowCur, flowPrev, w, h, frameIndex, sequential, reset, modelPath, sizeHint, accel, blur.toList(), uniforms, toSurface, flowField?.uv, flowField?.w ?? 0, flowField?.h ?? 0, flowScale];
      return _handle(msg, _inlineSession, direct: true);
    }
  }

  void dispose() {
    _isolate?.kill(priority: Isolate.immediate);
    _recv?.close();
    _isolate = null;
    _send = null;
    _recv = null;
    _broken = false;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError('motion worker disposed'));
    }
    _pending.clear();
  }
}

// ---- reply wire format: [id, rgbaTTD?, gpuStatus, micros, flowStatus, flowW, flowH, fieldTTD?, diff, inferMs, inputSize, error] ----
MotionResult _decodeReply(List m) {
  final rgba = m[1] == null ? Uint8List(0) : (m[1] as TransferableTypedData).materialize().asUint8List();
  FlowField? field;
  if (m[7] != null) {
    final f = (m[7] as TransferableTypedData).materialize().asFloat32List();
    field = FlowField(f, m[5] as int, m[6] as int);
  }
  return MotionResult(rgba, m[2] as int, m[3] as int,
      flowStatus: m[4] as int, field: field, diff: (m[8] as num).toDouble(), inferMs: m[9] as int, inputSize: m[10] as int, error: m[11] as String);
}

Uint8List? _bytes(Object? o, bool direct) {
  if (o == null) return null;
  if (direct) return o as Uint8List;
  return (o as TransferableTypedData).materialize().asUint8List();
}

Float32List? _floats(Object? o, bool direct) {
  if (o == null) return null;
  if (direct) return o as Float32List;
  return (o as TransferableTypedData).materialize().asFloat32List();
}

/// The whole request. Runs inside the worker isolate (direct == false: payloads are TransferableTypedData) or inline on the UI isolate (direct == true).
/// Returns the MotionResult; the isolate wrapper turns it into the wire format.
MotionResult _handle(List msg, _Session ses, {required bool direct}) {
  final sw = Stopwatch()..start();
  final kind = MotionKind.values[msg[1] as int];
  final frame = _bytes(msg[2], direct);
  final flowCurIn = _bytes(msg[3], direct);
  final flowPrev = _bytes(msg[4], direct);
  final w = msg[5] as int;
  final h = msg[6] as int;
  final frameIndex = msg[7] as int;
  final sequential = msg[8] as bool;
  final reset = msg[9] as bool;
  final modelPath = msg[10] as String;
  final sizeHint = msg[11] as int;
  final accel = msg[12] as int;
  final blur = MotionBlurSettings.fromList((msg[13] as List).cast<double>());
  final uniforms = _floats(msg[14], direct);
  final toSurface = msg[15] as bool;
  final suppliedUV = direct ? msg[16] as Float32List? : _floats(msg[16], false);
  final suppliedW = msg[17] as int;
  final suppliedH = msg[18] as int;
  final flowScale = (msg[19] as num).toDouble();

  int flowStatus = -100;
  FlowField? field;
  FlowField? rawField; // returned by flowOnly
  double diff = 0;
  int inferMs = 0;
  int inputSize = 0;
  String error = '';

  // ---- 1. flow ----
  if (kind == MotionKind.renderOnly) {
    if (suppliedUV != null && suppliedW > 1 && suppliedH > 1) field = FlowField(suppliedUV, suppliedW, suppliedH);
    if (field != null) field = field.scaled(flowScale);
    flowStatus = field != null ? NfStatus.ok : -100;
  } else if (blur.active) {
    final err = modelPath.isEmpty ? 'no model path' : NeuFlowBridge.open(modelPath, sizeHint, accel);
    if (err != null) {
      flowStatus = NfStatus.notOpen;
      error = err;
    } else {
      if (reset) {
        NeuFlowBridge.reset();
        ses.lastField = null;
        ses.holdRun = 0;
      }
      final cur = flowCurIn ?? frame;
      if (cur == null) {
        flowStatus = NfStatus.badArgs;
        error = 'no frame';
      } else {
        final fr = NeuFlowBridge.compute(cur, flowPrev, w, h, sequential ? frameIndex : -1);
        flowStatus = fr.status;
        diff = fr.diff;
        inferMs = fr.inferMs;
        inputSize = fr.inputSize;
        error = fr.error;
        if (fr.status == NfStatus.ok) {
          rawField = fr.field;
          field = fr.field;
          if (sequential) {
            ses.lastField = fr.field;
            ses.holdRun = 0;
          }
        } else if (fr.status == NfStatus.hold) {
          if (sequential && ses.lastField != null) {
            ses.holdRun++;
            field = ses.lastField!.scaled(math.pow(kHoldDecay, ses.holdRun).toDouble());
          }
        } else if (fr.status == NfStatus.cut) {
          ses.lastField = null;
          ses.holdRun = 0;
        }
        if (field != null && kind == MotionKind.both) field = field.scaled(flowScale);
      }
    }
  }

  if (kind == MotionKind.flowOnly) {
    return MotionResult(Uint8List(0), 0, sw.elapsedMicroseconds,
        flowStatus: flowStatus, field: rawField, diff: diff, inferMs: inferMs, inputSize: inputSize, error: error);
  }
  if (flowStatus == NfStatus.needPrev) {
    return MotionResult(Uint8List(0), 0, sw.elapsedMicroseconds, flowStatus: flowStatus, diff: diff);
  }

  // ---- 2. render ----
  if (frame == null || uniforms == null) {
    return MotionResult(Uint8List(0), 1, sw.elapsedMicroseconds, flowStatus: flowStatus, error: 'no frame to render');
  }
  if (toSurface) {
    final rc = processMotionToSurface(frame, w, h, field?.uv, field?.w ?? 0, field?.h ?? 0, blur, uniforms);
    final st = rc == 0 ? 0 : (vulkanLastRenderStatus() != 0 ? vulkanLastRenderStatus() : 1);
    return MotionResult(Uint8List(0), st, sw.elapsedMicroseconds, flowStatus: flowStatus, diff: diff, inferMs: inferMs, inputSize: inputSize, error: error);
  }
  final out = processMotion(frame, w, h, field?.uv, field?.w ?? 0, field?.h ?? 0, blur, uniforms);
  return MotionResult(out, vulkanLastRenderStatus(), sw.elapsedMicroseconds,
      flowStatus: flowStatus, field: kind == MotionKind.both ? null : rawField, diff: diff, inferMs: inferMs, inputSize: inputSize, error: error);
}

void _workerMain(SendPort toMain) {
  final port = ReceivePort();
  toMain.send(port.sendPort);
  final ses = _Session();
  port.listen((dynamic m) {
    final List msg = m as List;
    final int id = msg[0] as int;
    try {
      final r = _handle(msg, ses, direct: false);
      toMain.send([
        id,
        r.rgba.isEmpty ? null : TransferableTypedData.fromList([r.rgba]),
        r.gpuStatus,
        r.micros,
        r.flowStatus,
        r.field?.w ?? 0,
        r.field?.h ?? 0,
        r.field == null ? null : TransferableTypedData.fromList([r.field!.uv.buffer.asUint8List(r.field!.uv.offsetInBytes, r.field!.uv.lengthInBytes)]),
        r.diff,
        r.inferMs,
        r.inputSize,
        r.error,
      ]);
    } catch (e) {
      toMain.send([id, null, -1, 0, -101, 0, 0, null, 0.0, 0, 0, e.toString()]);
    }
  });
}

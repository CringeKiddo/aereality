// =============================================================================
// AEReality / Shaderly - NeuFlow bridge
//
//  * NeuFlowModel  : copies the ONNX model from the app assets to app-support storage (ONNX Runtime reads a FILE path, not a Flutter asset) once.
//  * NeuFlowBridge : dart:ffi binding of native/neuflow_runner.cpp (libneuflow_runner.so). The library is opened LAZILY, the first time Motion S needs a flow
//                    field. Nothing here runs at app start: the boot-critical engine (libvulkan_processor.so) never links onnxruntime.
//
// Every call that can take time (open, compute) is made from the MotionWorker isolate (motion_worker.dart), never from the UI isolate.
// The native state (model, session, cached frame) is process-global, so the isolate that opened the model is the one that must call compute.
// =============================================================================

import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'motion_blur_params.dart';

// ---- native structs (same layout as NfOptions / NfStats in neuflow_runner.cpp) --------------------------------------------------------
final class NfOptionsNative extends ffi.Struct {
  @ffi.Float()
  external double holdThreshold;
  @ffi.Float()
  external double cutThreshold;
  @ffi.Int32()
  external int swapRB;
  @ffi.Float()
  external double valueMax;
}

final class NfStatsNative extends ffi.Struct {
  @ffi.Float()
  external double diff;
  @ffi.Int32()
  external int prepMs;
  @ffi.Int32()
  external int inferMs;
  @ffi.Int32()
  external int flowW;
  @ffi.Int32()
  external int flowH;
  @ffi.Int32()
  external int inputW;
  @ffi.Int32()
  external int inputH;
}

typedef _OpenC = ffi.Int32 Function(ffi.Pointer<Utf8> path, ffi.Int32 sizeHint, ffi.Int32 accel, ffi.Int32 threads);
typedef _OpenD = int Function(ffi.Pointer<Utf8> path, int sizeHint, int accel, int threads);
typedef _VoidC = ffi.Void Function();
typedef _VoidD = void Function();
typedef _IntC = ffi.Int32 Function();
typedef _IntD = int Function();
typedef _StrC = ffi.Pointer<Utf8> Function();
typedef _StrD = ffi.Pointer<Utf8> Function();
typedef _ComputeC = ffi.Int32 Function(ffi.Pointer<ffi.Uint8> cur, ffi.Pointer<ffi.Uint8> prev, ffi.Int32 w, ffi.Int32 h, ffi.Int64 frameIndex,
    ffi.Pointer<NfOptionsNative> opt, ffi.Pointer<ffi.Float> outUV, ffi.Int32 cap, ffi.Pointer<NfStatsNative> stats);
typedef _ComputeD = int Function(ffi.Pointer<ffi.Uint8> cur, ffi.Pointer<ffi.Uint8> prev, int w, int h, int frameIndex, ffi.Pointer<NfOptionsNative> opt,
    ffi.Pointer<ffi.Float> outUV, int cap, ffi.Pointer<NfStatsNative> stats);

/// Result codes of nf_compute (same numbers as the C++ enum).
class NfStatus {
  static const int ok = 0, cut = 1, hold = 2, needPrev = 3;
  static const int notOpen = -1, badArgs = -2, capacity = -3, ortError = -4, badOutput = -5;
}

class FlowField {
  final Float32List uv; // flowW * flowH * 2, (u, v): fraction of the frame the content moves per frame
  final int w;
  final int h;
  FlowField(this.uv, this.w, this.h);

  FlowField scaled(double k) {
    if ((k - 1.0).abs() < 1e-6) return this;
    final o = Float32List(uv.length);
    for (int i = 0; i < uv.length; i++) {
      o[i] = uv[i] * k;
    }
    return FlowField(o, w, h);
  }
}

class FlowResult {
  final int status; // NfStatus.*
  final FlowField? field; // only when status == ok
  final double diff; // mean luma difference of the pair (0..255)
  final int inferMs;
  final int inputSize; // network input actually in use
  final String error;
  FlowResult(this.status, this.field, this.diff, this.inferMs, this.inputSize, this.error);
}

class NeuFlowBridge {
  NeuFlowBridge._();

  static ffi.DynamicLibrary? _lib;
  static _OpenD? _open;
  static _VoidD? _close;
  static _VoidD? _reset;
  static _StrD? _lastError;
  static _IntD? _inputW;
  static _ComputeD? _compute;
  static String? _loadError;

  // reusable native buffers (grown on demand, never freed while the isolate lives: one 1440 x 1800 RGBA frame is 10 MB, allocating that per frame is churn)
  static ffi.Pointer<ffi.Uint8>? _curBuf;
  static ffi.Pointer<ffi.Uint8>? _prevBuf;
  static int _frameCap = 0;
  static ffi.Pointer<ffi.Float>? _uvBuf;
  static int _uvCap = 0;
  static ffi.Pointer<NfOptionsNative>? _opt;
  static ffi.Pointer<NfStatsNative>? _stats;

  static String openedPath = '';
  static int openedSize = 0;
  static int openedAccel = -1;

  /// null = loaded; otherwise a plain-English reason. Safe to call many times.
  static String? ensureLoaded() {
    if (_compute != null) return null;
    if (_loadError != null) return _loadError;
    try {
      final lib = ffi.DynamicLibrary.open('libneuflow_runner.so');
      _lib = lib;
      _open = lib.lookupFunction<_OpenC, _OpenD>('nf_open');
      _close = lib.lookupFunction<_VoidC, _VoidD>('nf_close');
      _reset = lib.lookupFunction<_VoidC, _VoidD>('nf_reset');
      _lastError = lib.lookupFunction<_StrC, _StrD>('nf_last_error');
      _inputW = lib.lookupFunction<_IntC, _IntD>('nf_input_width');
      _compute = lib.lookupFunction<_ComputeC, _ComputeD>('nf_compute');
      return null;
    } catch (e) {
      _loadError = 'The optical-flow engine (libneuflow_runner.so) is not part of this build: $e';
      return _loadError;
    }
  }

  static String lastError() {
    final f = _lastError;
    if (f == null) return _loadError ?? '';
    try {
      return f().toDartString();
    } catch (_) {
      return '';
    }
  }

  /// Opens (or re-opens) the model. [accel] 0 = CPU (XNNPACK), 1 = NNAPI first (experimental). Returns null on success, else the reason.
  static String? open(String path, int sizeHint, int accel, {int threads = 4}) {
    final le = ensureLoaded();
    if (le != null) return le;
    if (openedPath == path && openedSize == sizeHint && openedAccel == accel) return null;
    final p = path.toNativeUtf8();
    try {
      final ok = _open!(p, sizeHint, accel, threads);
      if (ok != 1) {
        openedPath = '';
        return 'Could not load the flow model: ${lastError()}';
      }
      openedPath = path;
      openedSize = sizeHint;
      openedAccel = accel;
      return null;
    } finally {
      malloc.free(p);
    }
  }

  static void close() {
    _close?.call();
    openedPath = '';
    openedSize = 0;
    openedAccel = -1;
  }

  /// Forgets the cached previous frame (new clip / seek).
  static void reset() => _reset?.call();

  /// The network input size in use (a fixed-size model ignores the quality tier). 0 = no model.
  static int get inputSize => _inputW?.call() ?? 0;

  static void _ensureFrameCap(int bytes) {
    if (bytes <= _frameCap && _curBuf != null) return;
    if (_curBuf != null) calloc.free(_curBuf!);
    if (_prevBuf != null) calloc.free(_prevBuf!);
    _curBuf = calloc<ffi.Uint8>(bytes);
    _prevBuf = calloc<ffi.Uint8>(bytes);
    _frameCap = bytes;
  }

  /// Flow for the pair (cur, prev). [prev] == null uses the native cache and needs [frameIndex] == the previous call's index + 1 (else status needPrev).
  /// Hold / cut: nf_compute returns status hold / cut without running the network (a held frame and a hard cut cost nothing).
  static FlowResult compute(Uint8List cur, Uint8List? prev, int w, int h, int frameIndex,
      {double holdThreshold = 0.6, double cutThreshold = 38.0, bool swapRB = false, double valueMax = 255.0}) {
    final le = ensureLoaded();
    if (le != null) return FlowResult(NfStatus.notOpen, null, 0, 0, 0, le);
    final fb = w * h * 4;
    if (cur.length < fb || (prev != null && prev.length < fb)) return FlowResult(NfStatus.badArgs, null, 0, 0, 0, 'frame size mismatch');
    _ensureFrameCap(fb);
    _opt ??= calloc<NfOptionsNative>();
    _stats ??= calloc<NfStatsNative>();
    _opt!.ref
      ..holdThreshold = holdThreshold
      ..cutThreshold = cutThreshold
      ..swapRB = swapRB ? 1 : 0
      ..valueMax = valueMax;
    _curBuf!.asTypedList(fb).setAll(0, Uint8List.sublistView(cur, 0, fb));
    if (prev != null) _prevBuf!.asTypedList(fb).setAll(0, Uint8List.sublistView(prev, 0, fb));
    // a field is at most inputSize^2 * 2 floats (the active picture fits inside the square input)
    final side = inputSize;
    final need = side * side * 2;
    if (need <= 0) return FlowResult(NfStatus.notOpen, null, 0, 0, 0, 'no model is open');
    if (need > _uvCap) {
      if (_uvBuf != null) calloc.free(_uvBuf!);
      _uvBuf = calloc<ffi.Float>(need);
      _uvCap = need;
    }
    final rc = _compute!(_curBuf!, prev != null ? _prevBuf! : ffi.nullptr, w, h, frameIndex, _opt!, _uvBuf!, _uvCap, _stats!);
    final st = _stats!.ref;
    if (rc == NfStatus.ok) {
      final n = st.flowW * st.flowH * 2;
      final copy = Float32List(n)..setAll(0, _uvBuf!.asTypedList(n));
      return FlowResult(rc, FlowField(copy, st.flowW, st.flowH), st.diff, st.inferMs, st.inputW, '');
    }
    return FlowResult(rc, null, st.diff, 0, st.inputW, rc < 0 ? lastError() : '');
  }
}

// =============================================================================
// NeuFlowModel: asset -> file
// =============================================================================
class NeuFlowModelInfo {
  final String path;
  final String assetName;
  const NeuFlowModelInfo(this.path, this.assetName);
}

class NeuFlowModel {
  NeuFlowModel._();

  /// Bump this when you replace the .onnx in assets/models/ with a different export: the copy kept on the phone is refreshed once.
  static const String revision = 'sintel-1';

  /// Assets looked at, in order, for a quality tier: a file exported at exactly that size, then the generic one. A model exported with FIXED input
  /// size ignores the tier (it can only run at its own size); a model exported with dynamic axes honours it.
  static List<String> candidates(int proxySize) => [
        'assets/models/neuflow_sintel_$proxySize.onnx',
        'assets/models/neuflow_sintel.onnx',
      ];

  /// Makes sure a model file for [proxySize] is on disk. Throws an Exception with a plain-English message when no model asset is bundled.
  static Future<NeuFlowModelInfo> ensureInstalled(int proxySize) async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/neuflow');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    for (final asset in candidates(proxySize)) {
      final name = asset.split('/').last;
      final file = File('${dir.path}/$name');
      final marker = File('${dir.path}/$name.rev');
      if (file.existsSync() && file.lengthSync() > 1024 && marker.existsSync() && marker.readAsStringSync() == revision) {
        return NeuFlowModelInfo(file.path, asset);
      }
      try {
        final bd = await rootBundle.load(asset); // 40 MB: loaded once, written, released
        final tmp = File('${file.path}.part');
        await tmp.writeAsBytes(bd.buffer.asUint8List(bd.offsetInBytes, bd.lengthInBytes), flush: true);
        if (file.existsSync()) file.deleteSync();
        tmp.renameSync(file.path);
        marker.writeAsStringSync(revision);
        debugPrint('NeuFlowModel: installed $asset -> ${file.path}');
        return NeuFlowModelInfo(file.path, asset);
      } catch (_) {
        continue; // this asset is not bundled: try the next candidate
      }
    }
    throw Exception('The optical-flow model is missing. Put neuflow_sintel.onnx into assets/models/ and rebuild the app.');
  }
}

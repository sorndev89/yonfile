import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

import 'app_log_service.dart';
import 'incoming_file_sink.dart';

bool _isMobileBrowser() {
  if (defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS) {
    return true;
  }
  try {
    final ua = web.window.navigator.userAgent.toLowerCase();
    return ua.contains('android') ||
        ua.contains('iphone') ||
        ua.contains('ipad') ||
        ua.contains('ipod') ||
        ua.contains('mobile');
  } catch (_) {
    return false;
  }
}

bool _supportsShowSaveFilePicker() {
  // Mobile browsers (Android/iOS) fail with NotFoundError during stream writes
  // via Storage Access Framework (SAF). showSaveFilePicker is only reliable on desktop.
  if (_isMobileBrowser()) return false;

  try {
    final win = web.window as JSObject;
    return win.has('showSaveFilePicker');
  } catch (_) {
    return false;
  }
}

bool _supportsShowDirectoryPicker() {
  if (_isMobileBrowser()) return false;

  try {
    final win = web.window as JSObject;
    return win.has('showDirectoryPicker');
  } catch (_) {
    return false;
  }
}

Future<IncomingFileSink> createIncomingFileSink(String fileName) async {
  if (_supportsShowSaveFilePicker()) {
    try {
      final win = web.window as JSObject;
      final options = _SavePickerOptions(suggestedName: fileName);
      final promise = win.callMethod<JSPromise<web.FileSystemFileHandle>>(
        'showSaveFilePicker'.toJS,
        options,
      );
      final handle = await promise.toDart;
      final writer = await handle.createWritable().toDart;
      AppLogService.instance.info(
        'ໃຊ້ FileSystem Access API (SaveFilePicker) ສຳລັບ $fileName',
        tag: 'Storage',
      );
      return _WebIncomingFileSink(writer);
    } catch (e) {
      // If user cancelled save picker, rethrow so offer is rejected as intended
      final errStr = e.toString().toLowerCase();
      if (errStr.contains('aborterror') || errStr.contains('user cancelled')) {
        AppLogService.instance.warn(
          'ຜູ້ໃຊ້ຍົກເລີກການເລືອກບ່ອນບັນທຶກ: $fileName',
          tag: 'Storage',
        );
        rethrow;
      }
      AppLogService.instance.warn(
        'ບໍ່ສາມາດເປີດ showSaveFilePicker, ປ່ຽນໄປໃຊ້ in-memory Blob ($e)',
        tag: 'Storage',
      );
      // Otherwise fall back to in-memory Blob
    }
  }
  final opfsSink = await _tryCreateOpfsSink(fileName);
  if (opfsSink != null) return opfsSink;

  AppLogService.instance.info(
    'Browser ບໍ່ຮອງຮັບ Disk stream (showSaveFilePicker / OPFS), ໃຊ້ in-memory Blob ສຳລັບ $fileName',
    tag: 'Storage',
  );
  return _BlobIncomingFileSink(fileName);
}

Future<IncomingFileSink?> _tryCreateOpfsSink(String fileName) async {
  try {
    final root = await web.window.navigator.storage.getDirectory().toDart;
    final tempName =
        'yonfile_${DateTime.now().microsecondsSinceEpoch}_${math.Random().nextInt(1 << 20)}';
    final handle = await root
        .getFileHandle(tempName, web.FileSystemGetFileOptions(create: true))
        .toDart;
    try {
      final writer = await handle.createWritable().toDart;
      AppLogService.instance.info(
        'ໃຊ້ OPFS disk stream ສຳລັບ $fileName',
        tag: 'Storage',
      );
      return _OpfsIncomingFileSink(root, handle, tempName, fileName, writer);
    } catch (e) {
      try {
        await root.removeEntry(tempName).toDart;
      } catch (_) {}
      rethrow;
    }
  } catch (e) {
    AppLogService.instance.info(
      'OPFS ບໍ່ພ້ອມໃຊ້ງານ ($e), ປ່ຽນໄປໃຊ້ in-memory Blob',
      tag: 'Storage',
    );
    return null;
  }
}

/// ເລືອກໂຟນເດີປາຍທາງພຽງຄັ້ງດຽວ ແລ້ວຂຽນທຸກໄຟລ໌ໃນ batch ລົງໂຟນເດີນັ້ນ.
/// ຕ້ອງເອີ້ນພາຍໃນ user gesture (ປຸ່ມ Accept).
Future<IncomingBatchSinkFactory?> createIncomingBatchSinkFactory() async {
  if (!_supportsShowDirectoryPicker()) return _BlobBatchSinkFactory();
  try {
    final win = web.window as JSObject;
    final promise = win.callMethod<JSPromise<web.FileSystemDirectoryHandle>>(
      'showDirectoryPicker'.toJS,
    );
    final handle = await promise.toDart;
    return _DirectoryBatchSinkFactory(handle);
  } catch (e) {
    final errStr = e.toString().toLowerCase();
    if (errStr.contains('aborterror') || errStr.contains('user cancelled')) {
      rethrow;
    }
    return _BlobBatchSinkFactory();
  }
}

@JS()
extension type _SavePickerOptions._(JSObject _) implements JSObject {
  external factory _SavePickerOptions({String suggestedName});
}

class _DirectoryBatchSinkFactory implements IncomingBatchSinkFactory {
  _DirectoryBatchSinkFactory(this._directory);

  final web.FileSystemDirectoryHandle _directory;
  final Set<String> _usedNames = {};

  @override
  Future<IncomingFileSink> create(String fileName) async {
    final name = _uniqueName(fileName);
    final handle = await _directory
        .getFileHandle(name, web.FileSystemGetFileOptions(create: true))
        .toDart;
    final writer = await handle.createWritable().toDart;
    return _WebIncomingFileSink(writer);
  }

  String _uniqueName(String rawName) {
    final sanitized = rawName
        .replaceAll(RegExp(r'[\\/\u0000-\u001f]'), '_')
        .trim();
    final base = sanitized.isEmpty ? 'file' : sanitized;
    var candidate = base;
    var index = 1;
    while (_usedNames.contains(candidate.toLowerCase())) {
      final dot = base.lastIndexOf('.');
      final stem = dot > 0 ? base.substring(0, dot) : base;
      final extension = dot > 0 ? base.substring(dot) : '';
      candidate = '$stem ($index)$extension';
      index++;
    }
    _usedNames.add(candidate.toLowerCase());
    return candidate;
  }

  @override
  Future<void> dispose() async {}
}

/// ສຳລັບ browser ທີ່ບໍ່ຮອງຮັບ directory picker: ໃຊ້ OPFS ຫຼື Blob ດາວໂຫຼດອັດຕະໂນມັດ.
class _BlobBatchSinkFactory implements IncomingBatchSinkFactory {
  @override
  Future<IncomingFileSink> create(String fileName) async {
    final opfs = await _tryCreateOpfsSink(fileName);
    return opfs ?? _BlobIncomingFileSink(fileName);
  }

  @override
  Future<void> dispose() async {}
}

void _triggerBrowserDownload(web.Blob blob, String fileName, {VoidCallback? onCleanup}) {
  final url = web.URL.createObjectURL(blob);
  final anchor = web.document.createElement('a') as web.HTMLAnchorElement;
  anchor.href = url;
  anchor.download = fileName;
  anchor.style.display = 'none';
  web.document.body?.appendChild(anchor);
  anchor.click();
  anchor.remove();
  Future.delayed(const Duration(seconds: 60), () {
    web.URL.revokeObjectURL(url);
    onCleanup?.call();
  });
}

class _OpfsIncomingFileSink implements IncomingFileSink {
  _OpfsIncomingFileSink(
    this.root,
    this.handle,
    this.tempName,
    this.fileName,
    this.writer,
  );

  final web.FileSystemDirectoryHandle root;
  final web.FileSystemFileHandle handle;
  final String tempName;
  final String fileName;
  final web.FileSystemWritableFileStream writer;
  final _WebBufferedWriter _buffered = _WebBufferedWriter();
  bool _closed = false;

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed) throw StateError('Incoming file is already closed');
    await _buffered.write(writer, bytes);
  }

  @override
  Future<void> flush() async {
    if (!_closed) await _buffered.flush(writer);
  }

  @override
  Future<void> finish() async {
    if (_closed) return;
    await _buffered.flush(writer);
    await writer.close().toDart;
    _closed = true;
    final file = await handle.getFile().toDart;
    AppLogService.instance.success(
      'ດາວໂຫຼດໄຟລ໌ສຳເລັດ (OPFS): $fileName',
      tag: 'Storage',
    );
    _triggerBrowserDownload(
      file,
      fileName,
      onCleanup: () {
        unawaited(root.removeEntry(tempName).toDart.then((_) {}, onError: (_) {}));
      },
    );
  }

  @override
  Future<void> abort() async {
    _buffered.clear();
    if (!_closed) {
      _closed = true;
      try {
        await writer.abort().toDart;
      } catch (_) {}
    }
    try {
      await root.removeEntry(tempName).toDart;
    } catch (_) {}
  }
}

class _BlobIncomingFileSink implements IncomingFileSink {
  _BlobIncomingFileSink(this.fileName);
  final String fileName;
  final List<Uint8List> _chunks = [];
  int _totalBytes = 0;
  bool _closed = false;

  // 1.5 GB limit for in-memory buffer fallback to prevent tab crash
  static const int _maxInMemoryBytes = 1536 * 1024 * 1024;

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed) throw StateError('Incoming file is already closed');
    final u8 = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    _totalBytes += u8.length;
    if (_totalBytes > _maxInMemoryBytes) {
      AppLogService.instance.error(
        'ໄຟລ໌ໃຫຍ່ເກີນຂີດຈຳກັດ memory ($fileName): ${( _totalBytes / (1024*1024) ).toStringAsFixed(0)} MB > 1.5 GB',
        tag: 'Storage',
      );
      throw StateError(
        'Browser ບໍ່ຮອງຮັບ stream ລົງ disk (ຫຼືບໍ່ໄດ້ໃຊ້ HTTPS) ແລະໄຟລ໌ໃຫຍ່ເກີນຂີດຈຳກັດ memory (1.5 GB). ກະລຸນາໃຊ້ Chrome/Edge ຜ່ານ HTTPS ຫຼື ໃຊ້ YonFile App ແທນ.',
      );
    }
    _chunks.add(u8);
  }

  @override
  Future<void> flush() async {}

  @override
  Future<void> finish() async {
    if (_closed) return;
    _closed = true;
    final parts = _chunks.map((c) => c.toJS).toList().toJS;
    final blob = web.Blob(parts);
    _chunks.clear();
    AppLogService.instance.success(
      'ດາວໂຫຼດໄຟລ໌ສຳເລັດ (Blob): $fileName',
      tag: 'Storage',
    );
    _triggerBrowserDownload(blob, fileName);
  }

  @override
  Future<void> abort() async {
    _closed = true;
    _chunks.clear();
  }
}

class _WebBufferedWriter {
  static const int _flushThresholdBytes = 1024 * 1024;
  final BytesBuilder _buffer = BytesBuilder(copy: false);

  Future<void> write(
    web.FileSystemWritableFileStream writer,
    List<int> bytes,
  ) async {
    _buffer.add(bytes);
    if (_buffer.length >= _flushThresholdBytes) {
      await flush(writer);
    }
  }

  Future<void> flush(web.FileSystemWritableFileStream writer) async {
    if (_buffer.isEmpty) return;
    final data = _buffer.takeBytes().toJS;
    await writer.write(data).toDart;
  }

  void clear() {
    _buffer.clear();
  }
}

class _WebIncomingFileSink implements IncomingFileSink {
  _WebIncomingFileSink(this.writer);
  final web.FileSystemWritableFileStream writer;
  final _WebBufferedWriter _buffered = _WebBufferedWriter();
  bool _closed = false;

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed) throw StateError('Incoming file is already closed');
    await _buffered.write(writer, bytes);
  }

  @override
  Future<void> flush() async {
    if (!_closed) await _buffered.flush(writer);
  }

  @override
  Future<void> finish() async {
    if (_closed) return;
    await _buffered.flush(writer);
    await writer.close().toDart;
    _closed = true;
  }

  @override
  Future<void> abort() async {
    _buffered.clear();
    if (_closed) return;
    await writer.abort().toDart;
    _closed = true;
  }
}

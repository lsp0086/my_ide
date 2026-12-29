import 'dart:convert';
import 'dart:io';

import 'package:clipboard/clipboard.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

class PastedImage {
  const PastedImage({
    required this.bytes,
    required this.mime,
    required this.dataUrl,
  });

  final Uint8List bytes;
  final String mime;
  final String dataUrl;
}

/// 从剪贴板读取图片：优先位图，其次文件路径文本。
Future<PastedImage?> readClipboardImage() async {
  // 1) 位图（截图 / 复制图片）
  try {
    final bytes = await FlutterClipboard.pasteImage();
    if (bytes != null && bytes.isNotEmpty && bytes.length <= 8 * 1024 * 1024) {
      final mime = _guessMime(bytes);
      return PastedImage(
        bytes: bytes,
        mime: mime,
        dataUrl: 'data:$mime;base64,${base64Encode(bytes)}',
      );
    }
  } catch (_) {}

  // 2) macOS 原生兜底：osascript 取 PNG
  if (Platform.isMacOS) {
    final native = await _macPasteboardPng();
    if (native != null) return native;
  }

  // 3) 文本路径 / file://
  try {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) return null;
    if (!(text.startsWith('file://') ||
        text.endsWith('.png') ||
        text.endsWith('.jpg') ||
        text.endsWith('.jpeg') ||
        text.endsWith('.webp') ||
        text.endsWith('.gif'))) {
      return null;
    }
    final path = text.startsWith('file://')
        ? Uri.parse(text).toFilePath()
        : text;
    final f = File(path);
    if (!await f.exists()) return null;
    // R10-A3 先判大小再读：此前readAsBytes后才判8MB，大文件先全量进内存。
    try {
      if (await f.length() > 8 * 1024 * 1024) return null;
    } catch (_) {}
    final bytes = await f.readAsBytes();
    if (bytes.isEmpty || bytes.length > 8 * 1024 * 1024) return null;
    final mime = _mimeFromPath(path);
    return PastedImage(
      bytes: Uint8List.fromList(bytes),
      mime: mime,
      dataUrl: 'data:$mime;base64,${base64Encode(bytes)}',
    );
  } catch (_) {
    return null;
  }
}

String _guessMime(List<int> bytes) {
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return 'image/png';
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return 'image/jpeg';
  }
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46) {
    return 'image/gif';
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return 'image/webp';
  }
  return 'image/png';
}

String _mimeFromPath(String path) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.gif')) return 'image/gif';
  return 'image/jpeg';
}

Future<PastedImage?> _macPasteboardPng() async {
  // A21：临时目录统一 finally 清理——此前仅部分 return 路径删除 tmp，
  // python3 超时/缺失（ProcessException）、exists() 抛错等走外层 catch
  // 直接 return null，/tmp 残留 my_ide_paste_*（每次挂起累积一个）。
  Directory? tmp;
  try {
    tmp = await Directory.systemTemp.createTemp('my_ide_paste_');
    final out = p.join(tmp.path, 'clip.png');
    // 优先 AppKit：截图/复制图片通常是 PNG
    // F12：子进程加超时——解释器异常/挂起时 await 永挂表现为"粘贴无响应"。
    final py = await Process.run('python3', [
      '-c',
      r'''
import sys
try:
  from AppKit import NSPasteboard, NSPasteboardTypePNG, NSPasteboardTypeTIFF
except Exception:
  sys.exit(2)
pb = NSPasteboard.generalPasteboard()
data = pb.dataForType_(NSPasteboardTypePNG)
if data is None:
  data = pb.dataForType_(NSPasteboardTypeTIFF)
if data is None:
  sys.exit(1)
open(sys.argv[1], "wb").write(bytes(data))
''',
      out,
    ]).timeout(const Duration(seconds: 10));
    if (py.exitCode != 0) {
      final escaped = out.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
      final result = await Process.run('osascript', [
        '-e',
        'try',
        '-e',
        'set theImage to the clipboard as «class PNGf»',
        '-e',
        // R-DEAD-REPLACE：删除死代码 replaceFirst——上方字符串插值 $escaped
        // 已在编译期展开，replaceFirst(r'$escaped') 永不命中（结果恰好
        // 正确，纯误导性调用）。
        'set theFile to open for access POSIX file "$escaped" with write permission',
        '-e',
        'set eof of theFile to 0',
        '-e',
        'write theImage to theFile',
        '-e',
        'close access theFile',
        '-e',
        'on error',
        '-e',
        'return 1',
        '-e',
        'end try',
      ]).timeout(const Duration(seconds: 10));
      if (result.exitCode != 0) {
        return null;
      }
    }
    final f = File(out);
    if (!await f.exists()) {
      return null;
    }
    // 与文件路径粘贴（本文件上方）同口径：先判大小再读，超大剪贴板导出图
    // 不先全量进内存；读后 bytes.length 仍作竞态/截断二次兜底。
    try {
      if (await f.length() > 8 * 1024 * 1024) return null;
    } catch (_) {}
    final bytes = await f.readAsBytes();
    if (bytes.isEmpty || bytes.length > 8 * 1024 * 1024) return null;
    final mime = _guessMime(bytes);
    return PastedImage(
      bytes: Uint8List.fromList(bytes),
      mime: mime,
      dataUrl: 'data:$mime;base64,${base64Encode(bytes)}',
    );
  } catch (_) {
    return null;
  } finally {
    try {
      await tmp?.delete(recursive: true);
    } catch (_) {}
  }
}

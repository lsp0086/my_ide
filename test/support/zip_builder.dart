import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 构造最小 ZIP（method 0 stored 或 method 8 deflate），够被 DocumentReader
/// 内部有界 ZIP reader 读取。测试专用，不追求完整 ZIP 特性。
List<int> buildZip(Map<String, List<int>> entries, {bool deflate = true}) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  var offset = 0;
  entries.forEach((name, content) {
    final nameBytes = utf8.encode(name);
    final List<int> data;
    final int method;
    if (deflate) {
      data = ZLibCodec(raw: true).encode(content);
      method = 8;
    } else {
      data = content;
      method = 0;
    }
    final localOffset = offset;
    final lh = BytesBuilder();
    lh.add(zipU32(0x04034b50));
    lh.add(zipU16(20));
    lh.add(zipU16(0));
    lh.add(zipU16(method));
    lh.add(zipU16(0));
    lh.add(zipU16(0));
    lh.add(zipU32(0)); // crc
    lh.add(zipU32(data.length));
    lh.add(zipU32(content.length));
    lh.add(zipU16(nameBytes.length));
    lh.add(zipU16(0));
    lh.add(nameBytes);
    lh.add(data);
    final localBytes = lh.toBytes();
    out.add(localBytes);
    offset += localBytes.length;

    central.add(zipU32(0x02014b50));
    central.add(zipU16(20));
    central.add(zipU16(20));
    central.add(zipU16(0));
    central.add(zipU16(method));
    central.add(zipU16(0));
    central.add(zipU16(0));
    central.add(zipU32(0)); // crc
    central.add(zipU32(data.length));
    central.add(zipU32(content.length));
    central.add(zipU16(nameBytes.length));
    central.add(zipU16(0));
    central.add(zipU16(0));
    central.add(zipU16(0));
    central.add(zipU16(0));
    central.add(zipU32(0));
    central.add(zipU32(localOffset));
    central.add(nameBytes);
  });
  final centralBytes = central.toBytes();
  final centralOffset = offset;
  out.add(centralBytes);
  final eocd = BytesBuilder();
  eocd.add(zipU32(0x06054b50));
  eocd.add(zipU16(0));
  eocd.add(zipU16(0));
  eocd.add(zipU16(entries.length));
  eocd.add(zipU16(entries.length));
  eocd.add(zipU32(centralBytes.length));
  eocd.add(zipU32(centralOffset));
  eocd.add(zipU16(0));
  out.add(eocd.toBytes());
  return out.toBytes();
}

List<int> zipU16(int v) => [v & 0xFF, (v >> 8) & 0xFF];

List<int> zipU32(int v) => [
  v & 0xFF,
  (v >> 8) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 24) & 0xFF,
];

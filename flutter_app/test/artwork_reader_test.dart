import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/services/artwork_reader.dart';

/// ID3v2 APIC 解析器的契约测试。
///
/// 这段代码是**手写的二进制解析**，最容易出的错是「偏移错一位」——
/// 而错一位的症状是「封面要么读不出来、要么读出来是花屏」，
/// 靠肉眼听歌根本定位不到。
///
/// 所以这里**手工构造真实的 ID3v2 头部**去喂它，而不是拿真 MP3 文件
/// （仓库里不该塞几 MB 的音频，而且测试要能在任何机器上跑）。
void main() {
  /// 造一个最小的 ID3v2.3 标签，只含一个 APIC 帧。
  Uint8List buildId3WithApic(Uint8List image) {
    // APIC payload: encoding(1)=0, mime="image/jpeg"\0, picType(1)=3,
    //               description=""\0, 然后是图片字节
    final mime = 'image/jpeg'.codeUnits;
    final payload = <int>[
      0x00, // encoding = ISO-8859-1
      ...mime,
      0x00, // mime 结束
      0x03, // picture type = front cover
      0x00, // description 空串，直接以 0 结束
      ...image,
    ];

    final frameSize = payload.length;
    final frame = <int>[
      // 'APIC'
      0x41, 0x50, 0x49, 0x43,
      // ID3v2.3 的帧长度是**普通大端 4 字节**（v2.4 才是 syncsafe）
      (frameSize >> 24) & 0xFF,
      (frameSize >> 16) & 0xFF,
      (frameSize >> 8) & 0xFF,
      frameSize & 0xFF,
      0x00, 0x00, // flags
      ...payload,
    ];

    final tagSize = frame.length;
    // 标签总长用 syncsafe 编码
    final size = <int>[
      (tagSize >> 21) & 0x7F,
      (tagSize >> 14) & 0x7F,
      (tagSize >> 7) & 0x7F,
      tagSize & 0x7F,
    ];

    return Uint8List.fromList(<int>[
      // 'ID3'
      0x49, 0x44, 0x33,
      0x03, // version 3
      0x00, // revision
      0x00, // flags
      ...size,
      ...frame,
    ]);
  }

  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('lxai_art_'));
  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  File writeFile(String name, Uint8List bytes) {
    final f = File('${tmp.path}${Platform.pathSeparator}$name');
    f.writeAsBytesSync(bytes);
    return f;
  }

  group('ID3v2 APIC', () {
    test('能从构造的标签里抠出图片字节', () {
      // 假的 JPEG 头部（FFD8FF）+ 一些填充，足够当"图片字节"比对
      final image = Uint8List.fromList(
        [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x99],
      );
      final f = writeFile('a.mp3', buildId3WithApic(image));

      final got = ArtworkReader.instance.read(f.path);
      expect(got, isNotNull, reason: 'APIC 帧没被解析出来');
      expect(got, equals(image), reason: '抠出来的字节和塞进去的不一致');
    });

    test('没有 ID3 头的文件返回 null（不抛）', () {
      final f = writeFile(
        'plain.mp3',
        Uint8List.fromList(List.filled(64, 0xAA)),
      );
      expect(ArtworkReader.instance.read(f.path), isNull);
    });

    test('不存在的文件返回 null', () {
      expect(
        ArtworkReader.instance.read('${tmp.path}${Platform.pathSeparator}nope.mp3'),
        isNull,
      );
    });

    test('空路径返回 null', () {
      expect(ArtworkReader.instance.read(''), isNull);
    });

    test('标签被截断时不崩（半截下载的真实情况）', () {
      final image = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0x11, 0x22]);
      final full = buildId3WithApic(image);
      // 只写前 12 字节 —— 头声明了很长的标签，实际内容远不够。
      final f = writeFile('truncated.mp3', Uint8List.sublistView(full, 0, 12));
      // 不抛异常，最多返回 null。
      expect(() => ArtworkReader.instance.read(f.path), returnsNormally);
    });

    test('同一文件重复读走缓存（结果一致）', () {
      final image = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0x42]);
      final f = writeFile('cache.mp3', buildId3WithApic(image));
      final a = ArtworkReader.instance.read(f.path);
      final b = ArtworkReader.instance.read(f.path);
      expect(a, equals(b));
      expect(a, equals(image));
    });
  });
}

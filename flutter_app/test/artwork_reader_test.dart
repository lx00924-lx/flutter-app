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
  // ⚠️ 必须初始化 binding：`scaleToPng` 用 `ui.instantiateImageCodec`，
  // 那依赖引擎的图片解码器。不初始化的话解码会报
  // "Invalid image data" —— 看起来像「PNG 字节错了」，其实是环境没起来。
  // （我第一版就是被这个假象骗了一轮，去重算 PNG 字节。）
  TestWidgetsFlutterBinding.ensureInitialized();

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

  // ───────────────────────────────────────────────────────────────────────
  // 缩放这一步的测试单独一组，因为它和「抠字节」是两件事：
  // 抠字节在后台 isolate 跑（不碰 dart:ui），缩放在主 isolate 跑。
  // ───────────────────────────────────────────────────────────────────────
  group('scaleToPng（RemoteViews 的尺寸约束）', () {
    // PNG 文件头是固定的 8 字节，用来确认产物确实是 PNG。
    bool isPng(Uint8List b) =>
        b.length > 8 &&
        b[0] == 0x89 &&
        b[1] == 0x50 &&
        b[2] == 0x4E &&
        b[3] == 0x47;

    test('合法 PNG 进来，出去还是 PNG', () async {
      // 1×1 红色 PNG。字节是用 Python 的 zlib + struct 现算出来的**真 PNG**，
      // 不是手敲的 —— 手敲的那种我在第一版里写错了一个长度字段，
      // 结果解码直接报 "Invalid image data"。
      final tiny = Uint8List.fromList([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, //
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, //
        0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, //
        0x54, 0x78, 0xDA, 0x63, 0xF8, 0xCF, 0xC0, 0xF0, //
        0x1F, 0x00, 0x05, 0x00, 0x01, 0xFF, 0x56, 0xC7, //
        0x2F, 0x0D, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, //
        0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
      ]);
      final out = await ArtworkReader.scaleToPng(tiny);
      expect(out, isNotNull, reason: '合法 PNG 不该缩失败');
      expect(isPng(out!), isTrue, reason: '产物不是 PNG');
    });

    test('垃圾字节返回 null（不抛）', () async {
      final junk = Uint8List.fromList(List.filled(64, 0xAB));
      final out = await ArtworkReader.scaleToPng(junk);
      // 解不出来就返回 null —— 宁可没封面，也不要塞原始字节进去撑爆 Binder。
      expect(out, isNull);
    });

    test('空字节返回 null', () async {
      expect(await ArtworkReader.scaleToPng(Uint8List(0)), isNull);
    });
  });
}

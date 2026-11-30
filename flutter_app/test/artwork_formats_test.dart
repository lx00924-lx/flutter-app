import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/services/artwork_reader.dart';

/// 封面提取器的**多格式**测试。
///
/// ## 为什么要有这一组
///
/// 2026-11-30 用户报「有的歌读不到封面」。查下来不是偶发，是**按格式整类失败**：
/// 第一版只写了 MP3 的 ID3v2 APIC，FLAC / M4A / OGG 的封面完全没解析。
/// 症状很迷惑人 —— 那些文件**能正常播放出声**（ExoPlayer 解码没问题），
/// 只是封面显示不出来，看起来像「有时候好有时候不好」。
///
/// ## 这些测试怎么造样本
///
/// 不依赖任何真实音频文件：直接在临时目录里**按规范拼出最小容器**，
/// 只包含「足够让解析器走到封面那一步」的结构。
/// 好处是测试可以精确指向某个格式的某个字节布局 —— 真实文件反而更难定位。
///
/// ⚠️ 每组都配一个「删掉关键字段就应当失败」的用例，
/// 防止测试变成「怎么写都过」的假绿。
void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('artwork_test_');
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// 一张最小的合法 PNG（1×1 透明）。用来当「封面字节」。
  final pngBytes = Uint8List.fromList(<int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
    0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
  ]);

  Uint8List be32(int v) => Uint8List.fromList(
      [(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF]);

  /// 造一个 FLAC `PICTURE` block 的 payload（不含 block header）。
  Uint8List flacPicturePayload(Uint8List image, {bool withMime = true}) {
    final mime = withMime ? utf8.encode('image/png') : <int>[];
    final desc = <int>[];
    final out = <int>[];
    out.addAll(be32(3)); // pictureType = front cover
    out.addAll(be32(mime.length));
    out.addAll(mime);
    out.addAll(be32(desc.length));
    out.addAll(desc);
    out.addAll(be32(1)); // width
    out.addAll(be32(1)); // height
    out.addAll(be32(24)); // depth
    out.addAll(be32(0)); // colors
    out.addAll(be32(image.length));
    out.addAll(image);
    return Uint8List.fromList(out);
  }

  File writeFile(String name, List<int> bytes) {
    final f = File('${tmp.path}/$name');
    f.writeAsBytesSync(bytes);
    return f;
  }

  group('FLAC', () {
    test('能从 PICTURE block 抠出封面', () {
      final pic = flacPicturePayload(pngBytes);
      final out = <int>[];
      out.addAll(utf8.encode('fLaC'));
      // 一个 STREAMINFO（type 0）先占位，模拟真实文件
      out.addAll([0x00, 0x00, 0x00, 0x22]); // not last, type 0, size 34
      out.addAll(List.filled(34, 0));
      // PICTURE（type 6），isLast = 1
      out.addAll([0x86, (pic.length >> 16) & 0xFF, (pic.length >> 8) & 0xFF, pic.length & 0xFF]);
      out.addAll(pic);
      final f = writeFile('a.flac', out);

      final got = ArtworkReader.instance.read(f.path);
      expect(got, isNotNull, reason: 'FLAC 的 PICTURE block 没解析出来');
      expect(got, equals(pngBytes));
    });

    test('没有 PICTURE block 时返回 null（不能瞎猜）', () {
      final out = <int>[];
      out.addAll(utf8.encode('fLaC'));
      out.addAll([0x80, 0x00, 0x00, 0x04]); // last, type 0, size 4
      out.addAll([0, 0, 0, 0]);
      final f = writeFile('nopic.flac', out);
      expect(ArtworkReader.instance.read(f.path), isNull);
    });
  });

  group('MP4 / M4A', () {
    /// 拼 box：size + type + payload
    List<int> box(String type, List<int> payload) {
      final out = <int>[];
      out.addAll(be32(8 + payload.length));
      out.addAll(utf8.encode(type));
      out.addAll(payload);
      return out;
    }

    test('能从 moov/udta/meta/ilst/covr 抠出封面', () {
      // data atom: size + "data" + type(4) + locale(4) + payload
      final dataPayload = <int>[
        ...be32(13), // type = 13 (JPEG) 随便给个值，解析器不看
        ...be32(0), // locale
        ...pngBytes,
      ];
      final dataAtom = box('data', dataPayload);
      final covr = box('covr', dataAtom);
      final ilst = box('ilst', covr);
      // meta 是 full box：payload 前面多 4 字节 version+flags
      final meta = box('meta', <int>[0, 0, 0, 0, ...ilst]);
      final udta = box('udta', meta);
      final moov = box('moov', udta);
      final ftyp = box('ftyp', utf8.encode('M4A '));

      final f = writeFile('a.m4a', [...ftyp, ...moov]);
      final got = ArtworkReader.instance.read(f.path);
      expect(got, isNotNull, reason: 'M4A 的 covr atom 没解析出来');
      expect(got, equals(pngBytes));
    });

    test('没有 covr 时返回 null', () {
      final ilst = box('ilst', <int>[]);
      final meta = box('meta', <int>[0, 0, 0, 0, ...ilst]);
      final moov = box('moov', box('udta', meta));
      final ftyp = box('ftyp', utf8.encode('M4A '));
      final f = writeFile('nopic.m4a', [...ftyp, ...moov]);
      expect(ArtworkReader.instance.read(f.path), isNull);
    });
  });

  group('OGG / Opus', () {
    test('能从 METADATA_BLOCK_PICTURE 的 Base64 抠出封面', () {
      final pic = flacPicturePayload(pngBytes);
      final b64 = base64Encode(pic);
      final out = <int>[];
      out.addAll(utf8.encode('OggS')); // 魔数
      out.addAll(List.filled(20, 0));
      // Vorbis comment 是明文，解析器靠搜标记
      out.addAll(utf8.encode('METADATA_BLOCK_PICTURE=$b64'));
      out.add(0); // 结束
      final f = writeFile('a.ogg', out);

      final got = ArtworkReader.instance.read(f.path);
      expect(got, isNotNull, reason: 'OGG 的 METADATA_BLOCK_PICTURE 没解析出来');
      expect(got, equals(pngBytes));
    });

    test('没有该标记时返回 null', () {
      final out = <int>[];
      out.addAll(utf8.encode('OggS'));
      out.addAll(List.filled(20, 0));
      out.addAll(utf8.encode('TITLE=no cover here'));
      final f = writeFile('nopic.ogg', out);
      expect(ArtworkReader.instance.read(f.path), isNull);
    });
  });

  group('按文件头分派（不看扩展名）', () {
    test('扩展名写错的 FLAC（叫 .mp3）也能认出来', () {
      final pic = flacPicturePayload(pngBytes);
      final out = <int>[];
      out.addAll(utf8.encode('fLaC'));
      out.addAll([0x86, (pic.length >> 16) & 0xFF, (pic.length >> 8) & 0xFF, pic.length & 0xFF]);
      out.addAll(pic);
      final f = writeFile('mislabeled.mp3', out);

      final got = ArtworkReader.instance.read(f.path);
      expect(got, isNotNull, reason: '按扩展名分派就会漏掉这种文件');
      expect(got, equals(pngBytes));
    });

    test('认不出的文件头返回 null，不抛异常', () {
      final f = writeFile('random.bin', List.filled(64, 0x41));
      expect(ArtworkReader.instance.read(f.path), isNull);
    });

    test('空文件返回 null', () {
      final f = writeFile('empty.mp3', <int>[]);
      expect(ArtworkReader.instance.read(f.path), isNull);
    });

    test('文件不存在返回 null', () {
      expect(ArtworkReader.instance.read('${tmp.path}/nope.flac'), isNull);
    });
  });
}

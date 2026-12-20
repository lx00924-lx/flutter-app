import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/services/lyrics_service.dart';

/// #75：歌词解码顺序（严格 UTF-8 优先 → 平台 GB18030 兜底 → 都失败才明确报错）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.lx.app/platform_paths');
  String? platformResult;
  Uint8List? captured;

  setUp(() {
    platformResult = null;
    captured = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'decodeGbkBytes') {
        final args = call.arguments as Map<dynamic, dynamic>;
        captured = args['bytes'] as Uint8List?;
        return platformResult;
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('UTF-8 正常解码，不调用平台兜底', () async {
    final bytes = Uint8List.fromList(
        [0xE4, 0xB8, 0xAD, 0xE6, 0x96, 0x87]); // 中文
    final text = await LyricsService.instance.decodeLrcBytes(bytes);
    expect(text, '中文');
    expect(captured, isNull);
  });

  test('非法 UTF-8 走平台 GBK 兜底并把原始字节交过去', () async {
    final bytes = Uint8List.fromList([0xD6, 0xD0, 0xCE, 0xC4]); // GBK「中文」
    platformResult = '[00:01.00]中文歌词';
    final text = await LyricsService.instance.decodeLrcBytes(bytes);
    expect(text, '[00:01.00]中文歌词');
    expect(captured, bytes);
  });

  test('平台也解不动时明确报 UTF-8/GBK 编码错误，不吐乱码', () async {
    final bytes = Uint8List.fromList([0xFF, 0xFF, 0x80]);
    platformResult = null;
    await expectLater(
      LyricsService.instance.decodeLrcBytes(bytes),
      throwsA(isA<LyricsEncodingException>().having(
        (e) => e.message,
        'message',
        contains('UTF-8 或 GBK'),
      )),
    );
  });
}

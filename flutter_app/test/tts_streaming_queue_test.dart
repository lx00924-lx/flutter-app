import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/app_settings.dart';
import 'package:lxai_app/services/tts_service.dart';

/// #56 流式朗读队列：用 mock 的 flutter_tts / audioplayers 通道验证
/// 系统 TTS 的「播完一句再取下一句」、stop 清空残留、begin 作废旧轮。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final spoken = <String>[];

  Future<void> completeTts() async {
    await messenger.handlePlatformMessage(
      'flutter_tts',
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('speak.onComplete'),
      ),
      (_) {},
    );
  }

  Future<void> pumpUntil(
    bool Function() condition, {
    String reason = '',
  }) async {
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('等待超时: $reason；当前 spoken=$spoken');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  setUpAll(() async {
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers.global'),
      (call) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers'),
      (call) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter_tts'),
      (call) async {
        if (call.method == 'speak') {
          final args = call.arguments;
          final text = args is String ? args : (args as Map)['text'] as String;
          spoken.add(text);
          return 1;
        }
        if (call.method == 'setLanguage' ||
            call.method == 'setSpeechRate' ||
            call.method == 'setPitch' ||
            call.method == 'setVolume') {
          return 1;
        }
        return 1;
      },
    );
  });

  tearDown(() async {
    await TtsService.instance.stop();
    spoken.clear();
    await Future<void>.delayed(const Duration(milliseconds: 10));
  });

  tearDownAll(() async {
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter_tts'),
      null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers'),
      null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/audioplayers.global'),
      null,
    );
  });

  final settings = AppSettings();

  test('播完第一句才取下一句，finish 才冲最后半句', () async {
    final tts = TtsService.instance;
    tts.beginResponseStream(settings);
    tts.feedResponseDelta('第一句。第二；');
    await pumpUntil(() => spoken.length == 1, reason: '应只开始读第一句');
    expect(spoken, ['第一句。']);

    // 第一句还没播完时新来的句子进队列，不抢播。
    tts.feedResponseDelta('第三句！最后半句');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(spoken, ['第一句。'], reason: '未收到 completion 前不能读下一句');

    await completeTts();
    await pumpUntil(() => spoken.length == 2, reason: '播完第一句应取第二句');
    expect(spoken, ['第一句。', '第二；']);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(spoken.length, 2, reason: '第二句也要等 completion');

    await completeTts();
    await pumpUntil(() => spoken.length == 3);
    expect(spoken[2], '第三句！');

    // 流已经结束但最后半句仍在播放；finish 只入队，不打断当前句。
    tts.finishResponseStream();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(spoken.length, 3, reason: 'finish 不能在第三句没播完时抢读尾句');

    await completeTts();
    await pumpUntil(() => spoken.length == 4, reason: '第三句播完应读 flush 尾句');
    expect(spoken[3], '最后半句');
    await completeTts();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(spoken.length, 4);
  });

  test('只有半句时 flush 前不朗读，flush 后读出', () async {
    final tts = TtsService.instance;
    tts.beginResponseStream(settings);
    tts.feedResponseDelta('还没有句号');
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(spoken, isEmpty);
    tts.finishResponseStream();
    await pumpUntil(() => spoken.length == 1);
    expect(spoken.single, '还没有句号');
  });

  test('stop() 后旧 completion 不会再念残留队列', () async {
    final tts = TtsService.instance;
    tts.beginResponseStream(settings);
    tts.feedResponseDelta('第一句。第二句。第三句。');
    await pumpUntil(() => spoken.length == 1);
    expect(spoken, ['第一句。']);

    await tts.stop();
    expect(spoken, ['第一句。']);
    // 旧引擎即使迟到完成事件，也不能把已清空的队列重新拉起来。
    await completeTts();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(spoken, ['第一句。'], reason: 'stop 后残留的句子不能再念');

    // stop 之后还能正常开新一轮。
    tts.beginResponseStream(settings);
    tts.feedResponseDelta('新一轮。');
    await pumpUntil(() => spoken.length == 2);
    expect(spoken.last, '新一轮。');
  });

  test('新一轮 begin 作废旧轮队列，只读新内容', () async {
    final tts = TtsService.instance;
    tts.beginResponseStream(settings);
    tts.feedResponseDelta('旧一轮。旧轮第二句。');
    await pumpUntil(() => spoken.length == 1);
    expect(spoken, ['旧一轮。']);

    tts.beginResponseStream(settings);
    tts.feedResponseDelta('新一轮。新轮第二句。');
    await pumpUntil(() => spoken.length == 2, reason: '新轮第一句应读出来');
    expect(spoken, ['旧一轮。', '新一轮。']);
    await completeTts();
    await pumpUntil(() => spoken.length == 3);
    expect(spoken, ['旧一轮。', '新一轮。', '新轮第二句。']);
    expect(spoken.contains('旧轮第二句。'), isFalse);
  });
}

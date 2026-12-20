import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/services/tts_service.dart';

/// #56 流式朗读：切句缓冲按句末标点/换行切分，半句留到下批增量。
void main() {
  group('TtsStreamSentenceBuffer 流式切句', () {
    test('半个句子留在缓冲，凑齐句末标点才吐出', () {
      final b = TtsStreamSentenceBuffer();
      expect(b.add('你好'), isEmpty);
      expect(b.add('，今天天气。明'), ['你好，今天天气。']);
      expect(b.add('天再见！'), ['明天再见！']);
      expect(b.flush(), isEmpty);
    });

    test('一次增量可吐多句（。！？；换行）并保留最后半句', () {
      final b = TtsStreamSentenceBuffer();
      expect(
        b.add('第一句。第二句！第三句？\n第四句；最后半句'),
        ['第一句。', '第二句！', '第三句？', '第四句；'],
      );
      expect(b.flush(), ['最后半句']);
      expect(b.flush(), isEmpty);
    });

    test('连续句末标点不拆成空句/碎句', () {
      final b = TtsStreamSentenceBuffer();
      expect(b.add('真的吗？！……好'), ['真的吗？！……']);
      expect(b.flush(), ['好']);
    });

    test('英文句号只在句末/后跟空白且非数字时切分', () {
      final b = TtsStreamSentenceBuffer();
      expect(b.add('Hello world. This is'), ['Hello world.']);
      expect(b.add(' fine!\nNext'), ['This is fine!']);
      expect(b.flush(), ['Next']);
    });

    test('小数和编号列表里的点不切句', () {
      final b = TtsStreamSentenceBuffer();
      expect(b.add('版本 1.2 已发布。'), ['版本 1.2 已发布。']);
      final c = TtsStreamSentenceBuffer();
      expect(c.add('1. 第一项'), isEmpty);
      expect(c.flush(), ['1. 第一项']);
    });

    test('围栏代码块跨增量拼接后整段丢弃，不朗读代码', () {
      final b = TtsStreamSentenceBuffer();
      expect(b.add('前面。```dart\nprint("x");\n'), ['前面。']);
      expect(b.add('```\n后面。'), ['后面。']);
      expect(b.flush(), isEmpty);
    });

    test('未闭合围栏到 flush 也丢弃', () {
      final b = TtsStreamSentenceBuffer();
      expect(b.add('开头。```\nint x = 1;'), ['开头。']);
      expect(b.flush(), isEmpty);
    });

    test('每句都会过 clean 回调（Markdown 粗体/行内代码）', () {
      final b = TtsStreamSentenceBuffer(
        clean: (s) => s.replaceAll('**', '').replaceAll('`', ''),
      );
      expect(
        b.add('这是**重点**。还有`代码`。'),
        ['这是重点。', '还有代码。'],
      );
    });

    test('空串 / 纯空白 / 纯换行不会产生空句', () {
      final b = TtsStreamSentenceBuffer();
      expect(b.add(''), isEmpty);
      expect(b.add('   \n\n  '), isEmpty);
      expect(b.flush(), isEmpty);
    });

    test('清理后为空的句子被跳过', () {
      final b = TtsStreamSentenceBuffer(clean: (_) => '');
      expect(b.add('句子一。句子二。'), isEmpty);
      expect(b.flush(), isEmpty);
    });
  });
}

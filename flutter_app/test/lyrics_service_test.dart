import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/services/lyrics_service.dart';

/// LRC 解析器的单元测试。
///
/// 为什么专门测它：这个解析器是纯函数（不碰文件系统、不依赖平台），是这一批
/// 功能里**唯一能在没有手机的情况下验对错**的东西。滚动歌词、桌面歌词都建在
/// 它上面 —— 它错了，上面两层全错，而症状是「歌词慢半拍」「高亮错一行」这种
/// 要盯屏幕才能发现、且很难判断是解析错还是时钟错的问题。
void main() {
  group('基本解析', () {
    test('一行一个时间标签', () {
      final l = parse('''
[00:01.00]第一句
[00:05.50]第二句
[00:12.30]第三句
''');
      expect(l.length, 3);
      expect(l.lines[0].text, '第一句');
      expect(l.lines[0].start, const Duration(seconds: 1));
      expect(l.lines[1].start, const Duration(seconds: 5, milliseconds: 500));
      expect(l.lines[2].start, const Duration(seconds: 12, milliseconds: 300));
    });

    test('毫秒用两位（百分秒）和三位都支持', () {
      final l = parse('[00:01.5]a\n[00:02.50]b\n[00:03.500]c');
      // .5 两位按百分秒 → 500ms；.50 两位 → 500ms；.500 三位 → 500ms
      expect(l.lines[0].start, const Duration(seconds: 1, milliseconds: 500));
      expect(l.lines[1].start, const Duration(seconds: 2, milliseconds: 500));
      expect(l.lines[2].start, const Duration(seconds: 3, milliseconds: 500));
    });

    test('冒号分隔的百分秒也认（有些老文件这么写）', () {
      final l = parse('[00:01:50]a');
      expect(l.lines.single.start,
          const Duration(seconds: 1, milliseconds: 500));
    });

    test('没有毫秒部分', () {
      final l = parse('[01:30]整句');
      expect(l.lines.single.start, const Duration(minutes: 1, seconds: 30));
    });

    test('空行和纯空白被跳过，不产生空行歌词', () {
      final l = parse('\n\n[00:01]a\n   \n\n[00:02]b\n');
      expect(l.length, 2);
    });

    test('没有时间标签的行被忽略（版权声明这类）', () {
      final l = parse('''
作词：某人
作曲：另一个人
[00:01.00]真正的歌词
''');
      expect(l.length, 1);
      expect(l.lines.single.text, '真正的歌词');
    });
  });

  group('一行多个时间标签（副歌复用）', () {
    test('同一句挂两个时间，产出两行', () {
      final l = parse('[00:10.00][01:20.00]副歌这句');
      expect(l.length, 2);
      expect(l.lines[0].start, const Duration(seconds: 10));
      expect(l.lines[1].start, const Duration(minutes: 1, seconds: 20));
      expect(l.lines[0].text, '副歌这句');
      expect(l.lines[1].text, '副歌这句');
    });

    test('挂三个时间也对', () {
      final l = parse('[00:05.00][00:30.00][01:00.00]重复句');
      expect(l.length, 3);
      expect(l.lines.map((e) => e.text).toSet(), {'重复句'});
    });
  });

  group('排序与去重', () {
    test('乱序输入按时间排好', () {
      final l = parse('[00:30]c\n[00:10]a\n[00:20]b');
      expect(l.lines.map((e) => e.text).toList(), ['a', 'b', 'c']);
    });

    test('同时间同文本只留一条（多标签 + 重复写的文件）', () {
      final l = parse('[00:10.00]同一句\n[00:10.00]同一句');
      expect(l.length, 1);
    });

    test('同时间不同文本都保留（对唱/双行）', () {
      final l = parse('[00:10.00]男：这句\n[00:10.00]女：那句');
      expect(l.length, 2);
    });
  });

  group('元信息', () {
    test('ti / ar 被读出来，且不算歌词行', () {
      final l = parse('''
[ti:歌名]
[ar:歌手]
[00:01.00]词
''');
      expect(l.title, '歌名');
      expect(l.artist, '歌手');
      expect(l.length, 1);
    });

    test('offset 正数让歌词提前（从每行时间上减掉）', () {
      final l = parse('''
[offset:+500]
[00:10.00]这句
''');
      expect(l.lines.single.start, const Duration(seconds: 9, milliseconds: 500));
    });

    test('offset 负数让歌词延后', () {
      final l = parse('''
[offset:-500]
[00:10.00]这句
''');
      expect(l.lines.single.start,
          const Duration(seconds: 10, milliseconds: 500));
    });

    test('offset 把时间推成负数时钳到 0（不产生负 Duration）', () {
      final l = parse('''
[offset:+5000]
[00:01.00]第一句
''');
      expect(l.lines.single.start, Duration.zero);
      expect(l.lines.single.start.isNegative, isFalse);
    });

    test('offset 是垃圾值就当没有', () {
      final l = parse('''
[offset:abc]
[00:10.00]这句
''');
      expect(l.lines.single.start, const Duration(seconds: 10));
    });
  });

  group('增强型 LRC（逐字时间）', () {
    test('行内 <mm:ss.xx> 切出词块，且行文本里不残留标签', () {
      final l = parse('[00:10.00]<00:10.00>今天<00:10.50>天气<00:11.20>不错');
      final line = l.lines.single;
      expect(line.text, '今天天气不错');
      expect(line.hasWords, isTrue);
      expect(line.words.length, 3);
      expect(line.words[0].text, '今天');
      expect(line.words[1].text, '天气');
      expect(line.words[2].text, '不错');
      expect(line.words[1].start,
          const Duration(seconds: 10, milliseconds: 500));
    });

    test('只有一个词标签时不算逐字（退回整行高亮）', () {
      final l = parse('[00:10.00]<00:10.00>只有一处');
      expect(l.lines.single.hasWords, isFalse);
    });

    test('逐字标签被 offset 一起修正', () {
      final l = parse('''
[offset:+1000]
[00:10.00]<00:10.00>甲<00:11.00>乙
''');
      final line = l.lines.single;
      expect(line.start, const Duration(seconds: 9));
      expect(line.words[0].start, const Duration(seconds: 9));
      expect(line.words[1].start, const Duration(seconds: 10));
    });
  });

  group('脏数据 / 边界', () {
    test('空字符串返回空歌词，不抛', () {
      expect(parse('').isEmpty, isTrue);
    });

    test('全是元信息没有歌词行，返回空', () {
      final l = parse('[ti:x]\n[ar:y]\n[al:z]');
      expect(l.isEmpty, isTrue);
      expect(l.title, 'x');
    });

    test('时间标签在行中间也能剥掉（写错的文件）', () {
      final l = parse('[00:10.00]前半[00:11.00]后半');
      expect(l.length, 2);
      // 两个标签都被剥掉，剩下的文本是「前半后半」
      expect(l.lines[0].text, '前半后半');
    });

    test('分钟数是三位（超长音频）也认', () {
      final l = parse('[100:00.00]一百分零秒');
      expect(l.lines.single.start, const Duration(minutes: 100));
    });

    test('CRLF 换行不影响解析', () {
      final l = parse('[00:01]a\r\n[00:02]b\r\n');
      expect(l.length, 2);
    });

    test('BOM 已在服务层剥掉，这里测的是纯文本路径', () {
      // 服务层 _decodeBytes 负责剥 BOM；解析器收到的是干净文本。
      final l = parse('[00:01]带 BOM 的文件在服务层已处理');
      expect(l.length, 1);
    });
  });

  group('sourcePath 透传', () {
    test('记下歌词来自哪个文件', () {
      final l = parse('[00:01]a', sourcePath: r'C:\Music\song.lrc');
      expect(l.sourcePath, r'C:\Music\song.lrc');
    });
  });
}
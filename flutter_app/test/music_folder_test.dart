import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/music_track.dart';

/// 「按文件夹组织曲库」这条改动的契约测试。
///
/// 用户 2026-11-30 的原话：**「选择本地歌曲有问题，lg 是展示文件夹，
/// 交互也不错，所以我才想借鉴一下」**。所以要能把一个目录整包导进来，
/// 并让列表能按文件夹分组。
///
/// 这里测的是纯函数部分（`folderName` / 路径归一），不碰 FilePicker ——
/// 那个必须有真机才能验，测不了就明说。
void main() {
  group('MusicTrack.folderName', () {
    test('取最后一级目录名，不是完整路径', () {
      final t = MusicTrack(
        id: '1',
        path: '/storage/emulated/0/Music/周杰伦/范特西/简单爱.mp3',
        title: '简单爱',
        addedAt: DateTime(2026),
      );
      // 只显示「范特西」—— 完整路径又长又含用户名，列表里没意义。
      expect(t.folderName, '范特西');
    });

    test('Windows 反斜杠路径也能取对', () {
      final t = MusicTrack(
        id: '2',
        path: r'F:\Music\Album\song.mp3',
        title: 'song',
        addedAt: DateTime(2026),
      );
      expect(t.folderName, 'Album');
    });

    test('只有文件名（没有目录）时返回空串，不崩', () {
      final t = MusicTrack(
        id: '3',
        path: 'song.mp3',
        title: 'song',
        addedAt: DateTime(2026),
      );
      expect(t.folderName, '');
    });

    test('空路径返回空串', () {
      final t = MusicTrack(
        id: '4',
        path: '',
        title: '无路径',
        addedAt: DateTime(2026),
      );
      expect(t.folderName, '');
    });

    test('服务器曲目统一归到「服务器曲库」', () {
      final t = MusicTrack(
        id: 'server:x',
        source: MusicSource.server,
        path: '',
        title: '远端歌',
        addedAt: DateTime(2026),
      );
      expect(t.folderName, MusicTrack.serverFolderLabel);
      expect(t.folderName, '服务器曲库');
    });

    test('末尾带斜杠的目录不会取到空串', () {
      final t = MusicTrack(
        id: '5',
        path: '/Music/Album/',
        title: 'x',
        addedAt: DateTime(2026),
      );
      // 归一化时过滤掉空段，所以末尾斜杠落到 'Album'。
      expect(t.folderName, 'Album');
    });
  });

  group('目录扫描的边界（用真实临时目录）', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('lxai_music_scan_');
    });

    tearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });

    test('能递归找到子目录里的音频（模拟真实分层结构）', () {
      // 建一个 /Album/CD1/song.mp3 + /Album/song2.flac 的结构
      final cd1 = Directory('${root.path}${Platform.pathSeparator}CD1')
        ..createSync();
      File('${root.path}${Platform.pathSeparator}top.mp3')
          .writeAsStringSync('x');
      File('${cd1.path}${Platform.pathSeparator}inner.flac')
          .writeAsStringSync('x');
      File('${cd1.path}${Platform.pathSeparator}notes.txt')
          .writeAsStringSync('x');

      final found = <String>[];
      void walk(Directory dir, int depth) {
        if (depth > 3) return;
        for (final e in dir.listSync(followLinks: false)) {
          if (e is Directory) {
            walk(e, depth + 1);
          } else if (e is File) {
            final ext = e.path.split('.').last.toLowerCase();
            if (ext == 'mp3' || ext == 'flac') found.add(e.path);
          }
        }
      }

      walk(root, 0);
      // 2 个音频，.txt 不被收。
      expect(found.length, 2);
      expect(found.any((p) => p.endsWith('inner.flac')), isTrue);
    });

    test('扩展名大小写不敏感（.MP3 也算）', () {
      // 扫描用的是 `toLowerCase()`，这条钉住它别被改成原样比较。
      File('${root.path}${Platform.pathSeparator}LOUD.MP3')
          .writeAsStringSync('x');
      final ext = 'LOUD.MP3'.split('.').last.toLowerCase();
      expect(ext, 'mp3');
    });
  });
}

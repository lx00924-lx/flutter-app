import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/services/image_storage_service.dart';
import 'package:lxai_app/services/storage_path_service.dart';

void main() {
  late Directory sandbox;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('lx_img_migration_test_');
  });

  tearDown(() async {
    try {
      if (await sandbox.exists()) {
        await sandbox.delete(recursive: true);
      }
    } catch (_) {}
  });

  Future<File> writeFile(String relativePath, List<int> bytes) async {
    final f = File('${sandbox.path}/$relativePath');
    await f.parent.create(recursive: true);
    await f.writeAsBytes(bytes, flush: true);
    return f;
  }

  group('LegacyImageMigrator 一次性迁移', () {
    test('旧 cache/images → 持久 images：移动不是复制，完成后清标记', () async {
      final oldRoot = Directory('${sandbox.path}/old_cache/images');
      final targetDir = Directory('${sandbox.path}/support/images');
      final marker =
          File('${sandbox.path}/support/${LegacyImageMigrator.markerFileName}');
      final a =
          await writeFile('old_cache/images/raw_img_1.jpg', utf8.encode('aaa'));
      final b = await writeFile(
          'old_cache/images/sub/raw_img_2.png', utf8.encode('bbb'));

      final progress = <String>[];
      final result = await LegacyImageMigrator.migrate(
        targetDir: targetDir,
        sourceDirs: [oldRoot],
        markerFile: marker,
        onProgress: (moved, total) => progress.add('$moved/$total'),
      );

      expect(result.completed, isTrue);
      expect(result.movedCount, 2);
      expect(result.totalCount, 2);
      expect(result.failedCount, 0);
      expect(progress.last, '2/2');
      expect(await marker.exists(), isFalse);
      expect(await a.exists(), isFalse);
      expect(await b.exists(), isFalse);
      expect(
        utf8.decode(
            await File('${targetDir.path}/raw_img_1.jpg').readAsBytes()),
        'aaa',
      );
      expect(
        utf8.decode(
            await File('${targetDir.path}/sub/raw_img_2.png').readAsBytes()),
        'bbb',
      );
    });

    test('无旧文件时零开销，不建标记', () async {
      final result = await LegacyImageMigrator.migrate(
        targetDir: Directory('${sandbox.path}/support/images'),
        sourceDirs: [Directory('${sandbox.path}/not_exist/images')],
        markerFile: File(
            '${sandbox.path}/support/${LegacyImageMigrator.markerFileName}'),
      );
      expect(result.completed, isTrue);
      expect(result.movedCount, 0);
      expect(
        await File(
                '${sandbox.path}/support/${LegacyImageMigrator.markerFileName}')
            .exists(),
        isFalse,
      );
    });

    test('标记里记录的旧源目录会继续搬（设置路径已变也能前滚）', () async {
      final oldRoot = '${sandbox.path}/old_cache/images';
      final marker =
          File('${sandbox.path}/support/${LegacyImageMigrator.markerFileName}');
      await marker.parent.create(recursive: true);
      await marker.writeAsString(
        jsonEncode({
          'version': 1,
          'sources': [oldRoot]
        }),
        flush: true,
      );
      final source = await writeFile(
          'old_cache/images/raw_img_2.jpg', utf8.encode('remaining'));
      final targetDir = Directory('${sandbox.path}/support/images');
      // 模拟上次已搬完第一张：目标已有，源已没。
      await writeFile('support/images/raw_img_1.jpg', utf8.encode('already'));

      final result = await LegacyImageMigrator.migrate(
        targetDir: targetDir,
        sourceDirs: const [], // 这次设置里没有旧路径，只能靠标记里的来源
        markerFile: marker,
      );

      expect(result.completed, isTrue);
      expect(result.movedCount, 1);
      expect(await source.exists(), isFalse);
      expect(await File('${targetDir.path}/raw_img_2.jpg').exists(), isTrue);
      expect(await marker.exists(), isFalse);
    });

    test('目标已有一致副本（上次复制后没删源）→ 校验一致后删源，不重复写', () async {
      final source = await writeFile(
          'old_cache/images/raw_img_3.jpg', utf8.encode('same-bytes'));
      final dest = await writeFile(
          'support/images/raw_img_3.jpg', utf8.encode('same-bytes'));
      final marker =
          File('${sandbox.path}/support/${LegacyImageMigrator.markerFileName}');

      final result = await LegacyImageMigrator.migrate(
        targetDir: Directory('${sandbox.path}/support/images'),
        sourceDirs: [Directory('${sandbox.path}/old_cache/images')],
        markerFile: marker,
      );

      expect(result.completed, isTrue);
      expect(await source.exists(), isFalse);
      expect(await dest.exists(), isTrue);
      expect(await marker.exists(), isFalse);
    });

    test('复制后残留的 .lximgpart 完整临时文件 → 直接改名并完成', () async {
      final source = await writeFile(
          'old_cache/images/raw_img_4.jpg', utf8.encode('complete-part'));
      final dest = File('${sandbox.path}/support/images/raw_img_4.jpg');
      final tmp = File('${dest.path}${LegacyImageMigrator.partSuffix}');
      await tmp.parent.create(recursive: true);
      await tmp.writeAsBytes(utf8.encode('complete-part'), flush: true);
      final marker =
          File('${sandbox.path}/support/${LegacyImageMigrator.markerFileName}');

      // 注意：这里走不到跨卷复制分支，但能验证残留 .part 不会让目标冲突或丢源。
      final result = await LegacyImageMigrator.migrate(
        targetDir: Directory('${sandbox.path}/support/images'),
        sourceDirs: [Directory('${sandbox.path}/old_cache/images')],
        markerFile: marker,
      );

      expect(result.completed, isTrue);
      expect(await source.exists(), isFalse);
      expect(await dest.exists(), isTrue);
      expect(await tmp.exists(), isFalse);
    });

    test('目标同名但内容不同：不覆盖、不删源、标记保留，可重试', () async {
      final source = await writeFile(
          'old_cache/images/raw_img_5.jpg', utf8.encode('source-v1'));
      final dest = await writeFile(
          'support/images/raw_img_5.jpg', utf8.encode('different-dest'));
      final marker =
          File('${sandbox.path}/support/${LegacyImageMigrator.markerFileName}');

      final first = await LegacyImageMigrator.migrate(
        targetDir: Directory('${sandbox.path}/support/images'),
        sourceDirs: [Directory('${sandbox.path}/old_cache/images')],
        markerFile: marker,
      );

      expect(first.completed, isFalse);
      expect(first.failedCount, 1);
      expect(first.errors.join(), contains('内容不同'));
      expect(await source.exists(), isTrue);
      expect(utf8.decode(await source.readAsBytes()), 'source-v1');
      expect(utf8.decode(await dest.readAsBytes()), 'different-dest');
      expect(await marker.exists(), isTrue);

      // 解决冲突后重试：源文件搬过去，标记清掉。
      await dest.delete();
      final second = await LegacyImageMigrator.migrate(
        targetDir: Directory('${sandbox.path}/support/images'),
        sourceDirs: [Directory('${sandbox.path}/old_cache/images')],
        markerFile: marker,
      );
      expect(second.completed, isTrue);
      expect(await source.exists(), isFalse);
      expect(utf8.decode(await dest.readAsBytes()), 'source-v1');
      expect(await marker.exists(), isFalse);
    });

    test('第二遍兜底会捞走迁移期间新落下的文件', () async {
      final oldRoot = Directory('${sandbox.path}/old_cache/images');
      await writeFile('old_cache/images/raw_img_6.jpg', utf8.encode('first'));
      final marker =
          File('${sandbox.path}/support/${LegacyImageMigrator.markerFileName}');
      var injected = false;

      final result = await LegacyImageMigrator.migrate(
        targetDir: Directory('${sandbox.path}/support/images'),
        sourceDirs: [oldRoot],
        markerFile: marker,
        onProgress: (moved, total) {
          if (!injected && moved == 1) {
            injected = true;
            // onProgress 是同步回调，这里只能同步写文件；用 writeAsBytesSync。
            File('${oldRoot.path}/raw_img_7.jpg')
              ..parent.createSync(recursive: true)
              ..writeAsBytesSync(utf8.encode('late'), flush: true);
          }
        },
      );

      expect(result.completed, isTrue);
      expect(result.movedCount, 2);
      expect(result.totalCount, 2);
      expect(await File('${oldRoot.path}/raw_img_7.jpg').exists(), isFalse);
      expect(
        await File('${sandbox.path}/support/images/raw_img_7.jpg').exists(),
        isTrue,
      );
      expect(await marker.exists(), isFalse);
    });
  });

  group('旧 localPath 路径解析', () {
    test('旧路径不存在、新目录有同名文件时映射到新路径', () async {
      await writeFile('support/images/raw_img_8.jpg', utf8.encode('x'));
      final resolved = resolveLegacyImagePathSync(
        rawPath: '${sandbox.path}/old_cache/images/raw_img_8.jpg',
        imagesDirPath: '${sandbox.path}/support/images',
        exists: (p) => File(p).existsSync(),
      );
      expect(File(resolved).existsSync(), isTrue);
      expect(resolved.endsWith('raw_img_8.jpg'), isTrue);
      expect(File(resolved).parent.path.replaceAll('\\', '/'),
          endsWith('/support/images'));
    });

    test('旧路径文件仍在时优先用原路径', () async {
      final oldFile =
          await writeFile('old_cache/images/raw_img_9.jpg', utf8.encode('old'));
      await writeFile('support/images/raw_img_9.jpg', utf8.encode('new'));
      final resolved = resolveLegacyImagePathSync(
        rawPath: oldFile.path,
        imagesDirPath: '${sandbox.path}/support/images',
        exists: (p) => File(p).existsSync(),
      );
      expect(resolved, oldFile.path);
    });

    test('不在 images 目录下的任意绝对路径不做尾名猜测', () async {
      await writeFile('support/images/raw_img_10.jpg', utf8.encode('x'));
      final raw = '${sandbox.path}/somewhere_else/raw_img_10.jpg';
      final resolved = resolveLegacyImagePathSync(
        rawPath: raw,
        imagesDirPath: '${sandbox.path}/support/images',
        exists: (p) => File(p).existsSync(),
      );
      expect(resolved, raw);
    });

    test('新目录也没有同名文件时原样返回，让调用方回退缩略图', () async {
      final raw = '${sandbox.path}/old_cache/images/raw_img_missing.jpg';
      final resolved = resolveLegacyImagePathSync(
        rawPath: raw,
        imagesDirPath: '${sandbox.path}/support/images',
        exists: (p) => File(p).existsSync(),
      );
      expect(resolved, raw);
    });
  });

  group('清缓存与缓存迁移不碰原图', () {
    test('clearCacheFilesInDirectory 删临时音频，但 images 子树原样保留', () async {
      final cacheRoot = Directory('${sandbox.path}/cache');
      final audio =
          await writeFile('cache/audio_msg_1.m4a', utf8.encode('audio'));
      final tts =
          await writeFile('cache/nested/tts_output_1.wav', utf8.encode('tts'));
      final original = await writeFile(
          'cache/images/raw_img_11.jpg', utf8.encode('original'));
      final nestedOriginal = await writeFile(
          'cache/images/sub/raw_img_12.png', utf8.encode('original2'));
      final notes = await writeFile('cache/notes.txt', utf8.encode('keep'));

      await clearCacheFilesInDirectory(cacheRoot);

      expect(await audio.exists(), isFalse);
      expect(await tts.exists(), isFalse);
      expect(await notes.exists(), isTrue);
      expect(await original.exists(), isTrue);
      expect(await nestedOriginal.exists(), isTrue);
    });

    test('images 相关相对路径识别（含反斜杠 / 大小写 / 子目录）', () {
      expect(isLegacyImagesSubtree('/images'), isTrue);
      expect(isLegacyImagesSubtree('/images/a.jpg'), isTrue);
      expect(isLegacyImagesSubtree('\\images\\sub\\a.jpg'), isTrue);
      expect(isLegacyImagesSubtree('images/a.png'), isTrue);
      expect(isLegacyImagesSubtree('/images_bak/a.png'), isFalse);
      expect(isLegacyImagesSubtree('/audio_msg_1.m4a'), isFalse);
    });
  });
}

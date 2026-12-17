import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/music_track.dart';
import 'package:lxai_app/services/music_download_service.dart';

/// 升级换默认下载目录后的未完成下载回归测试。
///
/// 这个文件会真的起一个本机 HTTP 服务并写临时文件，只测下载服务的真实链路，
/// 不碰 Hive / Provider / 用户目录。
void main() {
  final svc = MusicDownloadService.instance;

  Future<void> writePartial(
    Directory dir,
    String fileName,
    String serverId,
    String title, {
    required int total,
    required List<int> partBytes,
    String etag = '"etag-1"',
  }) async {
    final dest = '${dir.path}${Platform.pathSeparator}$fileName';
    await File('$dest.part').writeAsBytes(partBytes);
    await File('$dest.part.json').writeAsString(jsonEncode({
      'serverId': serverId,
      'title': title,
      'etag': etag,
      'total': total,
      'received': partBytes.length,
    }));
  }

  test('scanExistingDirs 扫旧默认目录，并取进度较大的同 id 残片', () async {
    final root = await Directory.systemTemp.createTemp('lx_dl_scan_');
    final current = Directory('${root.path}${Platform.pathSeparator}lx');
    final legacy = Directory('${root.path}${Platform.pathSeparator}Music');
    await current.create(recursive: true);
    await legacy.create(recursive: true);

    const name = '升级续传测试.flac';
    // 只存在旧默认目录里的一份（升级前下到一半）。
    await writePartial(
      legacy,
      name,
      'scan-legacy-only',
      '升级续传测试',
      total: 10,
      partBytes: [48, 49, 50, 51, 52],
    );
    // 同一个 id 在新旧目录各有一份：应选进度大的（旧目录 6 字节）。
    await writePartial(
      legacy,
      '两份都有.flac',
      'scan-duplicate',
      '两份都有',
      total: 10,
      partBytes: [48, 49, 50, 51, 52, 53],
    );
    await writePartial(
      current,
      '两份都有.flac',
      'scan-duplicate',
      '两份都有',
      total: 10,
      partBytes: [48, 49],
    );

    try {
      await svc.scanExistingDirs(<String>[current.path, legacy.path]);
      final onlyLegacy = svc.taskOf('scan-legacy-only');
      expect(onlyLegacy, isNotNull);
      expect(onlyLegacy!.state, DownloadState.paused);
      expect(onlyLegacy.received, 5);

      final duplicate = svc.taskOf('scan-duplicate');
      expect(duplicate, isNotNull);
      expect(duplicate!.state, DownloadState.paused);
      expect(duplicate.received, 6,
          reason: '两个目录都有残片时，应取 .part 实际字节数更大的那份');
    } finally {
      await svc.cancel('scan-legacy-only', deletePartial: false);
      await svc.cancel('scan-duplicate', deletePartial: false);
      await root.delete(recursive: true);
    }
  });

  test('旧目录的残片重新入队后仍写回旧目录，并向服务器要 Range', () async {
    final root = await Directory.systemTemp.createTemp('lx_dl_resume_');
    final current = Directory('${root.path}${Platform.pathSeparator}lx');
    final legacy = Directory('${root.path}${Platform.pathSeparator}Music');
    await current.create(recursive: true);
    await legacy.create(recursive: true);

    const id = 'resume-old-dir';
    const name = '测试续传.flac';
    const full = '0123456789';
    await writePartial(
      legacy,
      name,
      id,
      '测试续传',
      total: full.length,
      partBytes: utf8.encode(full.substring(0, 5)),
    );

    final requests = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      requests.add(range ?? '');
      final res = req.response;
      res.headers.set(HttpHeaders.etagHeader, '"etag-1"');
      if (range == 'bytes=5-') {
        res.statusCode = HttpStatus.partialContent;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes 5-9/10');
        final tail = utf8.encode(full.substring(5));
        res.contentLength = tail.length;
        res.add(tail);
      } else {
        // 没有按 Range 续传时返回整份，让测试明确失败而不是卡住重试。
        final all = utf8.encode(full);
        res.statusCode = HttpStatus.ok;
        res.contentLength = all.length;
        res.add(all);
      }
      await res.close();
    });

    final track = MusicTrack(
      id: id,
      source: MusicSource.server,
      path: '',
      title: '测试续传',
      addedAt: DateTime.now(),
      serverId: id,
      mime: 'audio/flac',
      sizeBytes: full.length,
    );

    try {
      await svc.scanExistingDirs(<String>[current.path, legacy.path]);
      expect(svc.taskOf(id)?.received, 5);

      // 模拟 provider.downloadTrack：传入的是**当前**默认目录；服务必须沿用
      // 扫描到的旧目录 destPath，否则会从 0 重下到 current。
      await svc.enqueue(
        track: track,
        url: 'http://127.0.0.1:${server.port}/stream',
        targetDir: current.path,
      );

      DownloadTask? task;
      for (var i = 0; i < 200; i++) {
        task = svc.taskOf(id);
        if (task != null &&
            (task.state == DownloadState.done ||
                task.state == DownloadState.failed)) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(task?.state, DownloadState.done, reason: '实际错误：${task?.error}');
      expect(requests, contains('bytes=5-'));

      final oldDest = File('${legacy.path}${Platform.pathSeparator}$name');
      expect(await oldDest.exists(), isTrue);
      expect(await oldDest.readAsString(), full);
      expect(
        await File('${current.path}${Platform.pathSeparator}$name').exists(),
        isFalse,
        reason: '续传不能在新目录另下一份',
      );
      expect(
        await File('${current.path}${Platform.pathSeparator}$name.part').exists(),
        isFalse,
      );
    } finally {
      await svc.cancel(id, deletePartial: false);
      await server.close(force: true);
      await root.delete(recursive: true);
    }
  });
}

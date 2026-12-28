import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/services/file_transfer_service.dart';

/// #69 文件互传客户端测试：
/// 1. 纯函数（分片规划 / Range 解析 / 文件名清洗 / 自动接收判定）；
/// 2. 本机 HttpServer 真实链路（分片上传 + 断点续传、Range 下载续传、失败如实报错、
///    Windows 自动接收去重与目录不可写提示）。
void main() {
  group('纯函数', () {
    test('分片规划：总片数 / 每片字节数 / 缺失片', () {
      expect(fileTransferTotalChunks(1, 8), 1);
      expect(fileTransferTotalChunks(8, 8), 1);
      expect(fileTransferTotalChunks(9, 8), 2);
      expect(fileTransferTotalChunks(8388609, 8388608), 2);
      expect(fileTransferTotalChunks(10737418240, 8388608), 1280);
      expect(fileTransferTotalChunks(0, 8), 0);

      expect(fileTransferChunkLength(0, 3, 10, 4), 4);
      expect(fileTransferChunkLength(1, 3, 10, 4), 4);
      expect(fileTransferChunkLength(2, 3, 10, 4), 2);
      expect(fileTransferChunkLength(3, 3, 10, 4), 0);
      expect(fileTransferChunkLength(-1, 3, 10, 4), 0);

      expect(fileTransferMissingChunks(5, [0, 2, 4]), [1, 3]);
      expect(fileTransferMissingChunks(3, [0, 1, 2]), isEmpty);
      expect(fileTransferMissingChunks(3, [9, -1]), [0, 1, 2]);
    });

    test('Content-Range / ETag 解析', () {
      expect(fileTransferContentRangeStart('bytes 5-9/10'), 5);
      expect(fileTransferContentRangeStart('bytes 0-0/1'), 0);
      expect(fileTransferContentRangeStart('bytes */10'), isNull);
      expect(fileTransferContentRangeStart(null), isNull);
      expect(fileTransferContentRangeTotal('bytes 5-9/10'), 10);
      expect(fileTransferContentRangeTotal('bytes */10'), 10);
      expect(fileTransferContentRangeTotal('bytes 5-9/*'), isNull);
      expect(fileTransferContentRangeTotal('garbage'), isNull);
      expect(fileTransferEtag('abc', 123), '"ft-abc-123"');
    });

    test('本地文件名清洗：路径穿越 / Windows 非法字符 / 末尾点空格 / 保留名', () {
      expect(sanitizeFileTransferFileName('../../evil.txt'), 'evil.txt');
      expect(sanitizeFileTransferFileName(r'C:\Users\x\照片 2026.jpg'), '照片 2026.jpg');
      expect(
        sanitizeFileTransferFileName('a/b\\c:d*e?f"g<h>i|j.txt'),
        'c_d_e_f_g_h_i_j.txt',
      );
      expect(sanitizeFileTransferFileName('  name.  '), 'name');
      expect(sanitizeFileTransferFileName(''), '未命名文件');
      expect(sanitizeFileTransferFileName('..'), '未命名文件');
      expect(sanitizeFileTransferFileName('CON.txt'), '_CON.txt');
      expect(sanitizeFileTransferFileName('nul'), '_nul');

      final longName = '${'a' * 300}.txt';
      final cleaned = sanitizeFileTransferFileName(longName);
      expect(cleaned.length, lessThanOrEqualTo(180));
      expect(cleaned.endsWith('.txt'), isTrue);
    });

    test('同名文件不覆盖：追加 (2)(3)', () {
      final existing = <String>{r'C:\tmp\a.txt', r'C:\tmp\a (2).txt'};
      expect(
        nextAvailableFilePath(r'C:\tmp\a.txt', existing.contains),
        r'C:\tmp\a (3).txt',
      );
      expect(
        nextAvailableFilePath(r'C:\tmp\b.txt', existing.contains),
        r'C:\tmp\b.txt',
      );
    });

    test('展示格式与 MIME 猜测', () {
      expect(formatFileTransferSize(0), '0 B');
      expect(formatFileTransferSize(1023), '1023 B');
      expect(formatFileTransferSize(1024), '1.0 KB');
      expect(formatFileTransferSize(1048576), '1.0 MB');
      expect(formatFileTransferSize(1073741824), '1.00 GB');
      expect(formatFileTransferSize(10737418240), '10.00 GB');

      expect(guessFileTransferMime('a.JPG'), 'image/jpeg');
      expect(guessFileTransferMime('a.apk'), 'application/vnd.android.package-archive');
      expect(guessFileTransferMime('noext'), 'application/octet-stream');
      expect(guessFileTransferMime('a.unknownext'), 'application/octet-stream');

      final t = DateTime(2026, 12, 29, 3, 5).millisecondsSinceEpoch;
      expect(formatFileTransferTime(t), '2026-12-29 03:05');
      expect(formatFileTransferTime(0), '');
    });

    test('自动接收判定：只收别的设备的 ready 文件且不重复', () {
      FileTransferRecord rec(String status, String? source) => FileTransferRecord(
            id: 'a' * 32,
            fileName: 'x.txt',
            size: 3,
            mime: 'text/plain',
            status: status,
            sourceDevice: source,
            createdAt: 1,
          );
      const me = 'Windows-host';
      expect(
        shouldAutoReceiveFileTransfer(
          record: rec('ready', 'Android-phone'),
          mySourceDevice: me,
          alreadyDownloaded: false,
          hasDownloadTask: false,
          attemptedThisSession: false,
        ),
        isTrue,
      );
      expect(
        shouldAutoReceiveFileTransfer(
          record: rec('ready', me),
          mySourceDevice: me,
          alreadyDownloaded: false,
          hasDownloadTask: false,
          attemptedThisSession: false,
        ),
        isFalse,
        reason: '本机自己上传的不该自动下载',
      );
      expect(
        shouldAutoReceiveFileTransfer(
          record: rec('uploading', 'Android-phone'),
          mySourceDevice: me,
          alreadyDownloaded: false,
          hasDownloadTask: false,
          attemptedThisSession: false,
        ),
        isFalse,
      );
      expect(
        shouldAutoReceiveFileTransfer(
          record: rec('ready', 'Android-phone'),
          mySourceDevice: me,
          alreadyDownloaded: true,
          hasDownloadTask: false,
          attemptedThisSession: false,
        ),
        isFalse,
        reason: '已下载过的不重复下载',
      );
      expect(
        shouldAutoReceiveFileTransfer(
          record: rec('ready', null),
          mySourceDevice: me,
          alreadyDownloaded: false,
          hasDownloadTask: false,
          attemptedThisSession: false,
        ),
        isTrue,
        reason: '来源未知的 ready 文件按别的设备处理',
      );
    });
  });

  group('真实 HTTP 链路', () {
    Future<void> waitUntil(
      bool Function() condition, {
      Duration timeout = const Duration(seconds: 10),
      String? reason,
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (!condition()) {
        if (DateTime.now().isAfter(deadline)) {
          fail(reason ?? '等待条件超时');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    Future<void> sendJson(
      HttpResponse res,
      Map<String, dynamic> body, {
      int status = 200,
    }) async {
      res.statusCode = status;
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode(body));
      await res.close();
    }

    Future<List<int>> readBody(HttpRequest req) async {
      final out = <int>[];
      await for (final chunk in req) {
        out.addAll(chunk);
      }
      return out;
    }

    test('分片上传：先 GET 状态，只补 missingChunks，complete 校验 sha256', () async {
      final tmp = await Directory.systemTemp.createTemp('lx_ft_upload_');
      final bytes = List<int>.generate(10, (i) => 65 + i);
      final file = File('${tmp.path}${Platform.pathSeparator}测试文件.bin');
      await file.writeAsBytes(bytes);
      final expectedSha = sha256.convert(bytes).toString();

      const uploadId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      final initBodies = <Map<String, dynamic>>[];
      final putIndices = <int>[];
      final putChunkBytes = <int, List<int>>{};
      final seenHeaders = <Map<String, String?>>[];
      var completeCalls = 0;

      server.listen((req) async {
        seenHeaders.add({
          'user': req.headers.value('x-user-id'),
          'session': req.headers.value('x-client-session-id'),
          'device': req.headers.value('x-device-type'),
          'ctype': req.headers.value('content-type'),
        });
        final path = req.uri.path;
        if (req.method == 'POST' && path == '/api/files/transfers/upload/init') {
          final body = jsonDecode(utf8.decode(await readBody(req))) as Map;
          initBodies.add(Map<String, dynamic>.from(body));
          await sendJson(req.response, {
            'ok': true,
            'uploadId': uploadId,
            'transferId': uploadId,
            'chunkSize': 4,
            'totalChunks': 3,
            'fileName': body['fileName'],
            'size': body['size'],
            'mime': body['mime'],
            'sha256': body['sha256'],
            'status': 'uploading',
            'createdAt': 1,
          });
          return;
        }
        if (req.method == 'GET' && path == '/api/files/transfers/upload/$uploadId') {
          await sendJson(req.response, {
            'ok': true,
            'uploadId': uploadId,
            'transferId': uploadId,
            'fileName': '测试文件.bin',
            'size': 10,
            'mime': 'application/octet-stream',
            'sha256': null,
            'status': 'uploading',
            'chunkSize': 4,
            'totalChunks': 3,
            'createdAt': 1,
            'uploadedAt': null,
            // 模拟服务端已经有第 0 片：客户端只能补 1、2
            'receivedChunks': [0],
            'missingChunks': [1, 2],
            'corruptChunks': [],
            'receivedBytes': 4,
          });
          return;
        }
        if (req.method == 'PUT' &&
            path.startsWith('/api/files/transfers/upload/$uploadId/chunk/')) {
          final index = int.parse(path.split('/').last);
          final body = await readBody(req);
          putIndices.add(index);
          putChunkBytes[index] = body;
          await sendJson(req.response, {
            'ok': true,
            'uploadId': uploadId,
            'index': index,
            'bytesReceived': body.length,
            'receivedChunks': 1 + putIndices.length,
            'totalChunks': 3,
            'complete': false,
          });
          return;
        }
        if (req.method == 'POST' &&
            path == '/api/files/transfers/upload/$uploadId/complete') {
          completeCalls++;
          final all = <int>[
            ...bytes.sublist(0, 4),
            ...?putChunkBytes[1],
            ...?putChunkBytes[2],
          ];
          final sha = sha256.convert(all).toString();
          await sendJson(req.response, {
            'ok': true,
            'transfer': {
              'id': uploadId,
              'fileName': '测试文件.bin',
              'size': 10,
              'mime': 'application/octet-stream',
              'status': 'ready',
              'sha256': sha,
              'sourceDevice': initBodies.first['sourceDevice'],
              'createdAt': 1,
              'uploadedAt': 2,
              'downloadUrl': '/api/files/transfers/$uploadId/download',
              'expiresAt': 999888777,
            },
          });
          return;
        }
        await sendJson(req.response, {'error': 'not found', 'code': 'NOT_FOUND'}, status: 404);
      });

      final service = FileTransferService(
        dio: Dio(),
        baseUrl: base,
        autoReceiveEnabled: false,
      );
      final completed = <FileTransferRecord>[];
      final completedCreds = <String>[];
      service.onUploadCompleted = (record, userId, clientSessionId) async {
        completed.add(record);
        completedCreds.add('$userId/$clientSessionId');
      };
      try {
        final n = service.enqueueUploads(
          paths: [file.path],
          userId: 'user1',
          clientSessionId: 'session-1',
        );
        expect(n, 1);
        await waitUntil(
          () => service.uploadTasks.isEmpty && service.records.length == 1,
          reason: '上传任务应完成并出现在记录里；任务=${service.uploadTasks.map((t) => '${t.state}:${t.error}').toList()}',
        );

        expect(initBodies, hasLength(1));
        expect(initBodies.first['fileName'], '测试文件.bin');
        expect(initBodies.first['size'], 10);
        expect(initBodies.first['sha256'], expectedSha);
        expect((initBodies.first['sourceDevice'] ?? '').toString(), isNotEmpty);

        expect(putIndices.toSet(), {1, 2}, reason: '已收到的第 0 片不能重传');
        expect(putChunkBytes[1], bytes.sublist(4, 8));
        expect(putChunkBytes[2], bytes.sublist(8, 10));
        expect(completeCalls, 1);

        // 所有请求都要带身份头；分片 PUT 必须是 application/octet-stream
        for (final h in seenHeaders) {
          expect(h['user'], 'user1');
          expect(h['session'], 'session-1');
          expect(h['device'], isNotNull);
        }
        final putHeader = seenHeaders.firstWhere((h) => h['ctype'] != null && h['ctype']!.contains('octet-stream'));
        expect(putHeader['ctype'], startsWith('application/octet-stream'));

        final rec = service.records.single;
        expect(rec.id, uploadId);
        expect(rec.isReady, isTrue);
        expect(rec.sha256, expectedSha);
        expect(rec.expiresAt, 999888777);
        await waitUntil(
          () => completed.isNotEmpty,
          reason: '上传完成应触发 onUploadCompleted 回调（用于生成文件消息）',
        );
        expect(completed.single.id, uploadId);
        expect(completed.single.expiresAt, 999888777);
        expect(completedCreds.single, 'user1/session-1');
      } finally {
        service.dispose();
        await server.close(force: true);
        await tmp.delete(recursive: true);
      }
    });

    test('complete 返回 SHA256_MISMATCH 时明确失败，不显示成成功', () async {
      final tmp = await Directory.systemTemp.createTemp('lx_ft_sha_');
      final file = File('${tmp.path}${Platform.pathSeparator}bad.bin');
      await file.writeAsBytes([1, 2, 3, 4, 5]);
      const uploadId = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      var putCount = 0;
      var completeCalls = 0;

      server.listen((req) async {
        final path = req.uri.path;
        if (req.method == 'POST' && path == '/api/files/transfers/upload/init') {
          await readBody(req);
          await sendJson(req.response, {
            'ok': true,
            'uploadId': uploadId,
            'transferId': uploadId,
            'chunkSize': 8,
            'totalChunks': 1,
            'fileName': 'bad.bin',
            'size': 5,
            'mime': 'application/octet-stream',
            'status': 'uploading',
            'createdAt': 1,
          });
          return;
        }
        if (req.method == 'GET' && path == '/api/files/transfers/upload/$uploadId') {
          await sendJson(req.response, {
            'ok': true,
            'uploadId': uploadId,
            'transferId': uploadId,
            'fileName': 'bad.bin',
            'size': 5,
            'mime': 'application/octet-stream',
            'status': 'uploading',
            'chunkSize': 8,
            'totalChunks': 1,
            'createdAt': 1,
            'uploadedAt': null,
            'receivedChunks': putCount > 0 ? [0] : <int>[],
            'missingChunks': putCount > 0 ? <int>[] : [0],
            'corruptChunks': <int>[],
            'receivedBytes': putCount > 0 ? 5 : 0,
          });
          return;
        }
        if (req.method == 'PUT' && path.contains('/chunk/')) {
          putCount++;
          await readBody(req);
          await sendJson(req.response, {
            'ok': true,
            'uploadId': uploadId,
            'index': 0,
            'bytesReceived': 5,
            'receivedChunks': 1,
            'totalChunks': 1,
            'complete': true,
          });
          return;
        }
        if (req.method == 'POST' && path.endsWith('/complete')) {
          completeCalls++;
          await readBody(req);
          await sendJson(
            req.response,
            {
              'error': 'sha256 校验失败，文件内容不一致',
              'code': 'SHA256_MISMATCH',
              'expectedSha256': 'a' * 64,
              'actualSha256': 'b' * 64,
            },
            status: 422,
          );
          return;
        }
        await sendJson(req.response, {'error': 'not found', 'code': 'NOT_FOUND'}, status: 404);
      });

      final service = FileTransferService(
        dio: Dio(),
        baseUrl: base,
        autoReceiveEnabled: false,
      );
      try {
        service.enqueueUploads(
          paths: [file.path],
          userId: 'u',
          clientSessionId: 's',
        );
        await waitUntil(
          () => service.uploadTasks.isNotEmpty &&
              service.uploadTasks.first.state == FileTransferUploadState.failed,
          reason: '应变成 failed',
        );
        final task = service.uploadTasks.first;
        expect(task.error, contains('SHA256 校验失败'));
        expect(completeCalls, 2, reason: '422 后应重传全部片并再 complete 一次');
        expect(putCount, 2, reason: '初次上传 1 次 + 重传 1 次');
        expect(service.records, isEmpty, reason: '失败不能进 ready 列表');
      } finally {
        service.dispose();
        await server.close(force: true);
        await tmp.delete(recursive: true);
      }
    });

    test('上传中途失败后重试：不重新 init，按 GET 状态只补缺失分片', () async {
      final tmp = await Directory.systemTemp.createTemp('lx_ft_retry_');
      final bytes = List<int>.generate(10, (i) => 97 + i);
      final file = File('${tmp.path}${Platform.pathSeparator}retry.bin');
      await file.writeAsBytes(bytes);
      final expectedSha = sha256.convert(bytes).toString();
      const uploadId = '99999999999999999999999999999999';
      final stored = <int, List<int>>{};
      var failIndex1Once = true;
      var initCount = 0;
      var statusCount = 0;
      var completeCount = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        final path = req.uri.path;
        if (req.method == 'POST' && path == '/api/files/transfers/upload/init') {
          initCount++;
          await readBody(req);
          await sendJson(req.response, {
            'ok': true,
            'uploadId': uploadId,
            'transferId': uploadId,
            'chunkSize': 4,
            'totalChunks': 3,
            'fileName': 'retry.bin',
            'size': 10,
            'mime': 'application/octet-stream',
            'status': 'uploading',
            'createdAt': 1,
          });
          return;
        }
        if (req.method == 'GET' && path == '/api/files/transfers/upload/$uploadId') {
          statusCount++;
          final received = stored.keys.toList()..sort();
          final missing = fileTransferMissingChunks(3, received);
          var receivedBytes = 0;
          for (final i in received) {
            receivedBytes += stored[i]!.length;
          }
          await sendJson(req.response, {
            'ok': true,
            'uploadId': uploadId,
            'transferId': uploadId,
            'fileName': 'retry.bin',
            'size': 10,
            'mime': 'application/octet-stream',
            'status': 'uploading',
            'chunkSize': 4,
            'totalChunks': 3,
            'createdAt': 1,
            'uploadedAt': null,
            'receivedChunks': received,
            'missingChunks': missing,
            'corruptChunks': <int>[],
            'receivedBytes': receivedBytes,
          });
          return;
        }
        if (req.method == 'PUT' && path.contains('/chunk/')) {
          final index = int.parse(path.split('/').last);
          final body = await readBody(req);
          if (index == 1 && failIndex1Once) {
            failIndex1Once = false;
            await sendJson(
              req.response,
              {'error': '分片写入失败', 'code': 'CHUNK_WRITE_FAILED'},
              status: 500,
            );
            return;
          }
          stored[index] = body;
          await sendJson(req.response, {
            'ok': true,
            'uploadId': uploadId,
            'index': index,
            'bytesReceived': body.length,
            'receivedChunks': stored.length,
            'totalChunks': 3,
            'complete': stored.length == 3,
          });
          return;
        }
        if (req.method == 'POST' && path.endsWith('/complete')) {
          completeCount++;
          await readBody(req);
          final all = <int>[
            ...?stored[0],
            ...?stored[1],
            ...?stored[2],
          ];
          final sha = sha256.convert(all).toString();
          await sendJson(req.response, {
            'ok': true,
            'transfer': {
              'id': uploadId,
              'fileName': 'retry.bin',
              'size': 10,
              'mime': 'application/octet-stream',
              'status': 'ready',
              'sha256': sha,
              'sourceDevice': 'Windows-test',
              'createdAt': 1,
              'uploadedAt': 2,
              'downloadUrl': '/api/files/transfers/$uploadId/download',
            },
          });
          return;
        }
        await sendJson(req.response, {'error': 'not found', 'code': 'NOT_FOUND'}, status: 404);
      });

      final service = FileTransferService(
        dio: Dio(),
        baseUrl: base,
        autoReceiveEnabled: false,
      );
      try {
        service.enqueueUploads(
          paths: [file.path],
          userId: 'u',
          clientSessionId: 's',
        );
        await waitUntil(
          () => service.uploadTasks.isNotEmpty &&
              service.uploadTasks.first.state == FileTransferUploadState.failed,
          reason: '第一次上传应因分片 1 失败而 failed',
        );
        final failed = service.uploadTasks.first;
        expect(failed.error, contains('分片写入失败'));
        expect(failed.uploadId, uploadId);
        expect(initCount, 1);

        service.retryUpload(failed.taskId);
        await waitUntil(
          () => service.uploadTasks.isEmpty && service.records.length == 1,
          reason: '重试后应完成；任务=${service.uploadTasks.map((t) => '${t.state}:${t.error}').toList()}',
        );
        expect(initCount, 1, reason: '断点续传不应重新 init 新上传');
        expect(statusCount, greaterThanOrEqualTo(2), reason: '重试前要 GET 状态拿缺失分片');
        expect(completeCount, 1);
        expect(service.records.single.sha256, expectedSha);
      } finally {
        service.dispose();
        await server.close(force: true);
        await tmp.delete(recursive: true);
      }
    });

    test('流式下载 + Range 续传：.part 完成后改名，内容完整', () async {
      final tmp = await Directory.systemTemp.createTemp('lx_ft_dl_');
      const full = '0123456789';
      const id = 'cccccccccccccccccccccccccccccccc';
      final requests = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        if (req.uri.path == '/api/files/transfers/$id/download') {
          final range = req.headers.value(HttpHeaders.rangeHeader);
          requests.add(range ?? '');
          final bytes = utf8.encode(full);
          final res = req.response;
          res.headers.set(HttpHeaders.etagHeader, '"ft-$id-${bytes.length}"');
          if (range == 'bytes=5-') {
            res.statusCode = HttpStatus.partialContent;
            res.headers.set(HttpHeaders.contentRangeHeader, 'bytes 5-9/10');
            final tail = bytes.sublist(5);
            res.contentLength = tail.length;
            res.add(tail);
          } else {
            res.statusCode = HttpStatus.ok;
            res.contentLength = bytes.length;
            res.add(bytes);
          }
          await res.close();
          return;
        }
        await sendJson(req.response, {'error': 'not found', 'code': 'NOT_FOUND'}, status: 404);
      });

      final dest = '${tmp.path}${Platform.pathSeparator}测试 文件.txt';
      await File('$dest.part').writeAsBytes(utf8.encode(full.substring(0, 5)));
      final record = FileTransferRecord(
        id: id,
        fileName: '测试 文件.txt',
        size: full.length,
        mime: 'text/plain',
        status: 'ready',
        sourceDevice: 'Android-phone',
        createdAt: 1,
        uploadedAt: 2,
        downloadUrl: '/api/files/transfers/$id/download',
      );
      final service = FileTransferService(
        dio: Dio(),
        baseUrl: base,
        autoReceiveEnabled: false,
      );
      try {
        final started = await service.enqueueDownload(
          record: record,
          targetDir: tmp.path,
          userId: 'u',
          clientSessionId: 's',
        );
        expect(started, isTrue);
        await waitUntil(
          () => service.downloadTaskOf(id)?.state == FileTransferDownloadState.done,
          reason: '下载应完成；状态=${service.downloadTaskOf(id)?.state} 错误=${service.downloadTaskOf(id)?.error}',
        );
        expect(requests, contains('bytes=5-'));
        expect(await File(dest).readAsString(), full);
        expect(await File('$dest.part').exists(), isFalse);
        final task = service.downloadTaskOf(id)!;
        expect(task.destPath, dest);
        expect(task.received, full.length);
      } finally {
        service.dispose();
        await server.close(force: true);
        await tmp.delete(recursive: true);
      }
    });

    test('下载完整性：同名同大小但内容不同不当作已完成，另存新文件且内容正确', () async {
      final tmp = await Directory.systemTemp.createTemp('lx_ft_dl_hash_existing_');
      const full = '0123456789';
      const id = 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        if (req.uri.path == '/api/files/transfers/$id/download') {
          final bytes = utf8.encode(full);
          final res = req.response;
          res.statusCode = HttpStatus.ok;
          res.contentLength = bytes.length;
          res.add(bytes);
          await res.close();
          return;
        }
        await sendJson(req.response, {'error': 'not found', 'code': 'NOT_FOUND'}, status: 404);
      });

      final existingPath = '${tmp.path}${Platform.pathSeparator}同名.txt';
      await File(existingPath).writeAsString('XXXXXXXXXX');
      final record = FileTransferRecord(
        id: id,
        fileName: '同名.txt',
        size: full.length,
        sha256: sha256.convert(utf8.encode(full)).toString(),
        mime: 'text/plain',
        status: 'ready',
        sourceDevice: 'Android-phone',
        createdAt: 1,
        uploadedAt: 2,
        downloadUrl: '/api/files/transfers/$id/download',
      );
      final service = FileTransferService(
        dio: Dio(),
        baseUrl: base,
        autoReceiveEnabled: false,
      );
      try {
        await service.enqueueDownload(
          record: record,
          targetDir: tmp.path,
          userId: 'u',
          clientSessionId: 's',
        );
        await waitUntil(
          () => service.downloadTaskOf(id)?.state == FileTransferDownloadState.done,
          reason: '下载应完成；状态=${service.downloadTaskOf(id)?.state} 错误=${service.downloadTaskOf(id)?.error}',
        );
        expect(await File(existingPath).readAsString(), 'XXXXXXXXXX');
        final saved = '${tmp.path}${Platform.pathSeparator}同名 (2).txt';
        expect(await File(saved).readAsString(), full);
        expect(service.downloadTaskOf(id)?.destPath, saved);
      } finally {
        service.dispose();
        await server.close(force: true);
        await tmp.delete(recursive: true);
      }
    });

    test('下载完整性：长度对但内容损坏的 .part 被删除并重新下载，最终文件通过 SHA256', () async {
      final tmp = await Directory.systemTemp.createTemp('lx_ft_dl_hash_part_');
      const full = '0123456789';
      const id = 'ffffffffffffffffffffffffffffffff';
      final requests = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        if (req.uri.path == '/api/files/transfers/$id/download') {
          requests.add(req.headers.value(HttpHeaders.rangeHeader) ?? '');
          final bytes = utf8.encode(full);
          final res = req.response;
          res.headers.set(HttpHeaders.etagHeader, '"ft-$id-${bytes.length}"');
          res.statusCode = HttpStatus.ok;
          res.contentLength = bytes.length;
          res.add(bytes);
          await res.close();
          return;
        }
        await sendJson(req.response, {'error': 'not found', 'code': 'NOT_FOUND'}, status: 404);
      });

      final dest = '${tmp.path}${Platform.pathSeparator}损坏测试.txt';
      await File('$dest.part').writeAsString('ZZZZZZZZZZ');
      final record = FileTransferRecord(
        id: id,
        fileName: '损坏测试.txt',
        size: full.length,
        sha256: sha256.convert(utf8.encode(full)).toString(),
        mime: 'text/plain',
        status: 'ready',
        sourceDevice: 'Android-phone',
        createdAt: 1,
        uploadedAt: 2,
        downloadUrl: '/api/files/transfers/$id/download',
      );
      final service = FileTransferService(
        dio: Dio(),
        baseUrl: base,
        autoReceiveEnabled: false,
      );
      try {
        await service.enqueueDownload(
          record: record,
          targetDir: tmp.path,
          userId: 'u',
          clientSessionId: 's',
        );
        await waitUntil(
          () => service.downloadTaskOf(id)?.state == FileTransferDownloadState.done,
          reason: '下载应完成；状态=${service.downloadTaskOf(id)?.state} 错误=${service.downloadTaskOf(id)?.error}',
        );
        expect(await File(dest).readAsString(), full);
        expect(await File('$dest.part').exists(), isFalse);
        // 坏 .part 被删掉后从头重下（不应带着坏字节发 Range）。
        expect(requests, isNotEmpty);
        expect(requests.every((r) => r.isEmpty), isTrue);
      } finally {
        service.dispose();
        await server.close(force: true);
        await tmp.delete(recursive: true);
      }
    });

    test('服务器回 200（忽略 Range）时清空 .part 重写，不拼出坏文件', () async {
      final tmp = await Directory.systemTemp.createTemp('lx_ft_dl200_');
      const full = 'abcdefghij';
      const id = 'dddddddddddddddddddddddddddddddd';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        if (req.uri.path == '/api/files/transfers/$id/download') {
          final bytes = utf8.encode(full);
          final res = req.response;
          res.statusCode = HttpStatus.ok;
          res.headers.set(HttpHeaders.etagHeader, '"ft-$id-${bytes.length}"');
          res.contentLength = bytes.length;
          res.add(bytes);
          await res.close();
          return;
        }
        await sendJson(req.response, {'error': 'not found', 'code': 'NOT_FOUND'}, status: 404);
      });
      final dest = '${tmp.path}${Platform.pathSeparator}fallback.txt';
      await File('$dest.part').writeAsBytes(utf8.encode('XXXXX'));
      final record = FileTransferRecord(
        id: id,
        fileName: 'fallback.txt',
        size: full.length,
        mime: 'text/plain',
        status: 'ready',
        createdAt: 1,
        downloadUrl: '/api/files/transfers/$id/download',
      );
      final service = FileTransferService(
        dio: Dio(),
        baseUrl: base,
        autoReceiveEnabled: false,
      );
      try {
        await service.enqueueDownload(
          record: record,
          targetDir: tmp.path,
          userId: 'u',
          clientSessionId: 's',
        );
        await waitUntil(
          () => service.downloadTaskOf(id)?.state == FileTransferDownloadState.done,
          reason: '状态=${service.downloadTaskOf(id)?.state} 错误=${service.downloadTaskOf(id)?.error}',
        );
        expect(await File(dest).readAsString(), full);
        expect(await File('$dest.part').exists(), isFalse);
      } finally {
        service.dispose();
        await server.close(force: true);
        await tmp.delete(recursive: true);
      }
    });

    test('下载失败如实报错（404 不显示成成功）', () async {
      final tmp = await Directory.systemTemp.createTemp('lx_ft_dl404_');
      const id = 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        await sendJson(req.response, {'error': '文件不存在', 'code': 'NOT_FOUND'}, status: 404);
      });
      final record = FileTransferRecord(
        id: id,
        fileName: 'gone.txt',
        size: 5,
        mime: 'text/plain',
        status: 'ready',
        createdAt: 1,
        downloadUrl: '/api/files/transfers/$id/download',
      );
      final service = FileTransferService(
        dio: Dio(),
        baseUrl: base,
        autoReceiveEnabled: false,
      );
      try {
        await service.enqueueDownload(
          record: record,
          targetDir: tmp.path,
          userId: 'u',
          clientSessionId: 's',
        );
        await waitUntil(
          () => service.downloadTaskOf(id)?.state == FileTransferDownloadState.failed,
          reason: '应变成 failed',
        );
        final task = service.downloadTaskOf(id)!;
        expect(task.error, isNotNull);
        expect(task.error, contains('不存在'));
        expect(service.isTransferExpiredOnServer(id), isTrue,
            reason: '下载 404 应标记为已过期（卡片显示「已过期」）');
        expect(service.isTransferDownloaded(id), isFalse);
        expect(await File('${tmp.path}${Platform.pathSeparator}gone.txt').exists(), isFalse);
      } finally {
        service.dispose();
        await server.close(force: true);
        await tmp.delete(recursive: true);
      }
    });

    test('删除：404 NOT_FOUND 视为已删除，500 如实报错且不移除本地记录', () async {
      final idOk = 'a' * 32;
      final idGone = 'b' * 32;
      final idFail = 'c' * 32;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      var listFails = false;
      Map<String, dynamic> rec(String id) => {
            'id': id,
            'fileName': '$id.txt',
            'size': 3,
            'mime': 'text/plain',
            'status': 'ready',
            'sourceDevice': 'Windows-self',
            'createdAt': 1,
            'uploadedAt': 2,
            'downloadUrl': '/api/files/transfers/$id/download',
          };
      server.listen((req) async {
        if (req.method == 'GET' && req.uri.path == '/api/files/transfers') {
          if (listFails) {
            await sendJson(req.response, {'error': '列表炸了', 'code': 'LIST_FAILED'}, status: 500);
            return;
          }
          await sendJson(req.response, {
            'ok': true,
            'transfers': [rec(idOk), rec(idGone), rec(idFail)],
            'hasMore': false,
            'nextBefore': null,
            'retentionDays': 90,
            'maxFileSize': 10737418240,
            'chunkSize': 8388608,
          });
          return;
        }
        if (req.method == 'DELETE' && req.uri.path.startsWith('/api/files/transfers/')) {
          final id = req.uri.path.split('/').last;
          if (id == idOk) {
            await sendJson(req.response, {'ok': true, 'deleted': id});
          } else if (id == idGone) {
            await sendJson(req.response, {'error': '文件不存在', 'code': 'NOT_FOUND'}, status: 404);
          } else {
            await sendJson(req.response, {'error': '删除失败，请稍后重试', 'code': 'DELETE_FAILED'}, status: 500);
          }
          return;
        }
        await sendJson(req.response, {'error': 'not found', 'code': 'NOT_FOUND'}, status: 404);
      });
      final service = FileTransferService(
        dio: Dio(),
        baseUrl: base,
        autoReceiveEnabled: false,
      );
      try {
        await service.refreshList(userId: 'u', clientSessionId: 's');
        expect(service.records.map((r) => r.id).toSet(), {idOk, idGone, idFail});

        await service.deleteRecord(userId: 'u', clientSessionId: 's', id: idOk);
        expect(service.records.map((r) => r.id).toSet(), {idGone, idFail});

        await service.deleteRecord(userId: 'u', clientSessionId: 's', id: idGone);
        expect(service.records.map((r) => r.id).toSet(), {idFail},
            reason: '404 NOT_FOUND = 服务器上已经没有了，按删除成功处理');

        await expectLater(
          service.deleteRecord(userId: 'u', clientSessionId: 's', id: idFail),
          throwsA(isA<FileTransferApiException>()
              .having((e) => e.message, 'message', contains('删除失败'))),
        );
        expect(service.records.map((r) => r.id).toSet(), {idFail},
            reason: '删除失败不能把本地记录移除（否则是假成功）');

        // 列表刷新失败：保留旧列表并给出错误提示。
        listFails = true;
        await service.refreshList(userId: 'u', clientSessionId: 's');
        expect(service.listError, contains('列表炸了'));
        expect(service.records.map((r) => r.id).toSet(), {idFail});
      } finally {
        service.dispose();
        await server.close(force: true);
      }
    });

    test('Windows 自动接收：别的设备发来的 ready 文件自动下载，刷新不重复下', () async {
      final tmp = await Directory.systemTemp.createTemp('lx_ft_auto_');
      const id = 'ffffffffffffffffffffffffffffffff';
      final content = utf8.encode('hello');
      var downloadCount = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        if (req.uri.path == '/api/files/transfers' && req.method == 'GET') {
          await sendJson(req.response, {
            'ok': true,
            'transfers': [
              {
                'id': id,
                'fileName': 'from-phone.txt',
                'size': content.length,
                'mime': 'text/plain',
                'status': 'ready',
                'sha256': null,
                'sourceDevice': 'Android-phone',
                'createdAt': 1,
                'uploadedAt': 2,
                'downloadUrl': '/api/files/transfers/$id/download',
              },
            ],
            'hasMore': false,
            'nextBefore': null,
            'retentionDays': 90,
            'maxFileSize': 10737418240,
            'chunkSize': 8388608,
          });
          return;
        }
        if (req.uri.path == '/api/files/transfers/$id/download') {
          downloadCount++;
          final res = req.response;
          res.statusCode = HttpStatus.ok;
          res.headers.set(HttpHeaders.etagHeader, '"ft-$id-${content.length}"');
          res.contentLength = content.length;
          res.add(content);
          await res.close();
          return;
        }
        await sendJson(req.response, {'error': 'not found', 'code': 'NOT_FOUND'}, status: 404);
      });

      final service = FileTransferService(
        dio: Dio(),
        baseUrl: base,
        autoReceiveEnabled: true,
        receiveDirResolver: () async => tmp.path,
      );
      try {
        await service.refreshList(userId: 'u', clientSessionId: 's');
        await waitUntil(
          () => service.downloadTaskOf(id)?.state == FileTransferDownloadState.done,
          reason: '自动接收应完成；状态=${service.downloadTaskOf(id)?.state} 错误=${service.downloadTaskOf(id)?.error}',
        );
        expect(service.autoReceiveError, isNull);
        final saved = File('${tmp.path}${Platform.pathSeparator}from-phone.txt');
        expect(await saved.readAsString(), 'hello');
        expect(service.downloadTaskOf(id)?.auto, isTrue);
        expect(downloadCount, 1);

        // 再刷新一次：已记录为已下载，不重复下载。
        await service.refreshList(userId: 'u', clientSessionId: 's');
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(downloadCount, 1, reason: '同一记录不应重复自动下载');
      } finally {
        service.dispose();
        await server.close(force: true);
        await tmp.delete(recursive: true);
      }
    });

    test('接收目录不可写时给出明确提示，且不下载', () async {
      final tmp = await Directory.systemTemp.createTemp('lx_ft_unwritable_');
      final blocker = File('${tmp.path}${Platform.pathSeparator}not_a_dir');
      await blocker.writeAsString('x');
      const id = '11111111111111111111111111111111';
      var downloadCount = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        if (req.uri.path == '/api/files/transfers') {
          await sendJson(req.response, {
            'ok': true,
            'transfers': [
              {
                'id': id,
                'fileName': 'x.txt',
                'size': 3,
                'mime': 'text/plain',
                'status': 'ready',
                'sourceDevice': 'Android-phone',
                'createdAt': 1,
                'uploadedAt': 2,
                'downloadUrl': '/api/files/transfers/$id/download',
              },
            ],
            'hasMore': false,
            'nextBefore': null,
            'retentionDays': 90,
            'maxFileSize': 10737418240,
            'chunkSize': 8388608,
          });
          return;
        }
        if (req.uri.path.endsWith('/download')) downloadCount++;
        await sendJson(req.response, {'error': 'not found', 'code': 'NOT_FOUND'}, status: 404);
      });
      final service = FileTransferService(
        dio: Dio(),
        baseUrl: base,
        autoReceiveEnabled: true,
        receiveDirResolver: () async =>
            '${blocker.path}${Platform.pathSeparator}sub',
      );
      try {
        await service.refreshList(userId: 'u', clientSessionId: 's');
        expect(service.autoReceiveError, isNotNull);
        expect(service.autoReceiveError, contains('不可写'));
        expect(downloadCount, 0);
        expect(service.downloadTaskOf(id), isNull);
      } finally {
        service.dispose();
        await server.close(force: true);
        await tmp.delete(recursive: true);
      }
    });
  });
}

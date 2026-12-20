import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';

import '../config/app_config.dart';
import '../models/app_settings.dart';
import '../models/music_track.dart';
import '../utils/http_client_helper.dart';
import 'lyrics_service.dart';

/// 服务器曲库的 HTTP 客户端。
///
/// 只做四件事：上传、列表、删除、拼播放地址。播放本身交给播放器 ——
/// 这样"曲库"和"播放器"不是一个东西，以后加同步/多端都对得上。
///
/// 身份一律走 `x-user-id` + `x-client-session-id`（服务端 `verifyUserIdentity`）。
/// **注意播放地址不带这两个头**：播放器发不了自定义头，所以服务端给的是
/// 一次性签名票据（`?t=...`，6 小时），身份写在票据里。这是刻意设计，
/// 不要把 clientSessionId 塞进 URL —— 那是能读改全部数据的登录凭证。
class MusicApiService {
  MusicApiService._();

  static final MusicApiService instance = MusicApiService._();

  final Dio _dio = Dio(
    BaseOptions(
      // 上传可能要几分钟（大文件 + 慢上行），别用默认值。
      connectTimeout: const Duration(seconds: 30),
      receiveTimeout: const Duration(minutes: 5),
      sendTimeout: const Duration(minutes: 10),
    ),
  );

  bool _configured = false;

  void _ensureConfigured() {
    if (_configured) return;
    _configured = true;
    HttpClientHelper.configureProxy(_dio);
  }

  String get _base => AppConfig.normalizedServerBaseUrl;

  // ---------------------------------------------------------------- 上传走哪条路
  //
  // 为什么要有这段（2026-12-13 实测，10 MB 文件、同一台中继）：
  //   http://127.0.0.1:3000          0.2 秒   45.4 MB/s
  //   https://www.lx00924ai.top    151.9 秒    0.07 MB/s
  // 中继可能就跑在同一台电脑上，绕公网隧道传 3.5 GB 要 15 小时；
  // 而公网那条路每首几十 MB 会先撞上 dio 的 sendTimeout，一首都传不完。
  //
  // 但**不做运行时探测**：服务不能指望每个部署都在本机（fork 的用户把中继放在服务器上，
  // 本机根本没有这个端口），探测等于猜，猜错会把文件传进另一个库。所以只认打包参数：
  //   有 -> 走指定地址；没有 -> 与以前完全一致走 [_base]。
  //
  // 打包：flutter build windows --release --dart-define=UPLOAD_BASE_URL=http://127.0.0.1:3000
  //
  // 只对上传生效：列表 / 播放 / 歌词仍走 [_base]（播放票据是按公网地址签的）。
  /// 上传专用的完整地址（打包期注入，空 = 不启用）。
  ///
  /// 为什么是完整 URL 而不是端口：打包时输入什么就用什么，代码不拼主机名 ——
  /// 否则等于把 127.0.0.1 写死在代码里，只是端口可变。
  /// 命名跟随项目已有的 SERVER_BASE_URL 一族（见 app_config.dart）。
  ///
  /// 打包示例：
  ///   桌面本机中继：--dart-define=UPLOAD_BASE_URL=http://127.0.0.1:3000
  ///   手机走局域网（将来）：--dart-define=UPLOAD_BASE_URL=http://192.168.2.101:3000
  ///   不传：与以前完全一致，上传走 [_base]
  static const String _uploadBaseUrl =
      String.fromEnvironment('UPLOAD_BASE_URL');

  /// 上传用的 base。没传参数 -> 公网 [_base]；传了 -> 就用那一整串。
  String get uploadBase => _uploadBaseUrl.isEmpty ? _base : _uploadBaseUrl;

  /// 本机直连专用的 Dio：**不过代理**。挂梯子的机器上把 127.0.0.1 也送进代理，
  /// 要么连不上、要么又绕一圈，正好把加速吃掉。sendTimeout 放宽到 1 小时：
  /// 单首 100+ MB 的 FLAC 在本机直连下秒传，但留足余量不让超时误杀。
  final Dio _localDio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 5),
      receiveTimeout: const Duration(minutes: 5),
      sendTimeout: const Duration(hours: 1),
    ),
  );

  Options _opts({required String userId, required String clientSessionId}) {
    return Options(headers: {
      'x-user-id': userId,
      'x-client-session-id': clientSessionId,
      // ⚠️ 不能写死 'mobile'：Windows 端登录槽位是 desktop，服务端按设备类型
      // 找槽位，写死 mobile 会让电脑端的每个音乐请求都被判 SESSION_INVALID
      // （2026-12-06 实测：Windows 拉曲库 401，手机正常）。
      'x-device-type': AppSettings.currentDeviceType,
    });
  }

  /// 拉曲库列表。
  ///
  /// 票据过期不在这里处理：每次拉列表都会拿到新票据，provider 在播放前
  /// 会按 [MusicTrack.ticketUsable] 判断要不要先刷新。
  Future<List<MusicTrack>> list({
    required String userId,
    required String clientSessionId,
  }) async {
    _ensureConfigured();
    final resp = await _dio.get<Map<String, dynamic>>(
      '$_base/api/music/list',
      queryParameters: {'userId': userId},
      options: _opts(userId: userId, clientSessionId: clientSessionId),
    );
    final data = resp.data;
    if (data == null || data['tracks'] is! List) return [];
    final maps = (data['tracks'] as List)
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    // 顺带记下哪些曲目在服务器上有歌词（服务端 publicTrack 只回 hasLyrics 布尔）。
    // 为什么记在这里而不是 MusicTrack 上：本批次不允许改模型文件；而列表每次刷新
    // 都会整份重建这张表，不会和服务端漂移。
    _serverIdsWithLyrics
      ..clear()
      ..addAll(maps
          .where((m) => m['hasLyrics'] == true)
          .map((m) => m['id']?.toString() ?? '')
          .where((id) => id.isNotEmpty));
    return maps.map(MusicTrack.fromServerJson).toList();
  }

  /// 最近一次拉列表时，服务器说「有歌词」的 serverId。
  final Set<String> _serverIdsWithLyrics = <String>{};

  /// 这首云端曲目在服务器上有没有歌词。
  ///
  /// 歌词查找链靠它决定要不要发 GET：false 就**不发请求**，
  /// 否则每首没歌词的歌每次播放都会白打一次服务器。
  bool serverHasLyrics(String serverId) =>
      _serverIdsWithLyrics.contains(serverId);

  /// 拉一首云端曲目的歌词正文。服务器说没有（404）返回 null；其它错误抛出。
  Future<String?> getLyrics({
    required String userId,
    required String clientSessionId,
    required String serverId,
  }) async {
    _ensureConfigured();
    try {
      final resp = await _dio.get<Map<String, dynamic>>(
        '$_base/api/music/$serverId/lyrics',
        queryParameters: {'userId': userId},
        options: _opts(userId: userId, clientSessionId: clientSessionId),
      );
      final lrc = resp.data?['lrc'];
      return lrc is String && lrc.isNotEmpty ? lrc : null;
    } on DioException catch (e) {
      // 只有服务端明确说「没有歌词」才当作「无歌词」；路由不存在等 404 照样抛，
      // 不把坏了的链路伪装成「这首歌没歌词」。
      final data = e.response?.data;
      if (e.response?.statusCode == 404 &&
          data is Map &&
          data['error'] == '这首歌没有歌词') {
        _serverIdsWithLyrics.remove(serverId);
        return null;
      }
      rethrow;
    }
  }

  /// 拉一首云端曲目的封面原图字节（2026-12-14）。
  ///
  /// 返回 null 只代表**服务器明确说没封面**（404 + `这首歌没有封面`）；
  /// 网络错误、路由不存在等一律抛出 —— 调用方据此决定「记负缓存」还是「下次再试」，
  /// 不能把断网伪装成「这首歌没封面」，否则恢复网络后也永远不会再去取。
  Future<Uint8List?> fetchCover({
    required String userId,
    required String clientSessionId,
    required String serverId,
  }) async {
    _ensureConfigured();
    try {
      final resp = await _dio.get<List<int>>(
        '$_base/api/music/$serverId/cover',
        queryParameters: {'userId': userId},
        options: _opts(userId: userId, clientSessionId: clientSessionId)
            .copyWith(responseType: ResponseType.bytes),
      );
      final data = resp.data;
      if (data == null || data.isEmpty) return null;
      return Uint8List.fromList(data);
    } on DioException catch (e) {
      // bytes 模式下错误正文也是字节，要自己解一次才能认出 error 标记。
      final raw = e.response?.data;
      var body = '';
      if (raw is List<int>) body = String.fromCharCodes(raw);
      if (raw is String) body = raw;
      if (e.response?.statusCode == 404 &&
          (body.contains('这首歌没有封面') || _utf8Contains(raw, '这首歌没有封面'))) {
        return null;
      }
      rethrow;
    }
  }

  static bool _utf8Contains(Object? raw, String needle) {
    if (raw is List<int>) {
      try {
        return utf8.decode(raw, allowMalformed: true).contains(needle);
      } catch (_) {
        return false;
      }
    }
    return raw is String && raw.contains(needle);
  }

  /// 把歌词存到服务器（跟曲目同一行，换设备还在）。
  ///
  /// 失败时抛出，异常信息里带服务端给的 error 文案（如「歌词文件过大」）。
  Future<void> putLyrics({
    required String userId,
    required String clientSessionId,
    required String serverId,
    required String lrc,
  }) async {
    _ensureConfigured();
    try {
      await _dio.put<Map<String, dynamic>>(
        '$_base/api/music/$serverId/lyrics',
        data: {'userId': userId, 'lrc': lrc},
        options: _opts(userId: userId, clientSessionId: clientSessionId),
      );
      _serverIdsWithLyrics.add(serverId);
    } on DioException catch (e) {
      final data = e.response?.data;
      final msg = data is Map && data['error'] is String
          ? data['error'] as String
          : '上传歌词失败（${e.response?.statusCode ?? e.type.name}）';
      throw Exception(msg);
    }
  }

  /// 清掉服务器上这首歌的歌词。
  Future<void> deleteLyrics({
    required String userId,
    required String clientSessionId,
    required String serverId,
  }) async {
    _ensureConfigured();
    await _dio.delete<Map<String, dynamic>>(
      '$_base/api/music/$serverId/lyrics',
      queryParameters: {'userId': userId},
      options: _opts(userId: userId, clientSessionId: clientSessionId),
    );
    _serverIdsWithLyrics.remove(serverId);
  }

  /// 拉服务端那份权威歌单（可能为空）。
  ///
  /// 返回原始 JSON 字符串而不是解析好的对象：解析交给 provider —— 它才知道
  /// 当前曲库里有哪些曲目、哪些 key 是本机没有的。`rev` 是服务端版本号，
  /// 用来丢弃乱序到达的旧响应（2026-12-16 服务器管理）。
  Future<({String? data, int updatedAt, int rev})> loadPlaylists({
    required String userId,
    required String clientSessionId,
  }) async {
    _ensureConfigured();
    final resp = await _dio.get<Map<String, dynamic>>(
      '$_base/api/music/playlists',
      queryParameters: {'userId': userId},
      options: _opts(userId: userId, clientSessionId: clientSessionId),
    );
    final data = resp.data;
    if (data == null) return (data: null, updatedAt: 0, rev: 0);
    final raw = data['data']?.toString();
    return (
      data: (raw == null || raw.isEmpty) ? null : raw,
      updatedAt: int.tryParse(data['updatedAt']?.toString() ?? '') ?? 0,
      rev: (data['rev'] as num?)?.toInt() ?? 0,
    );
  }

  /// 向服务器发**一条**歌单操作（2026-12-16 起服务器是唯一权威）。
  ///
  /// [op] 必须带 `type`（favorite / playlist_create / playlist_rename /
  /// playlist_cover / playlist_add_track / playlist_remove_track / playlist_delete /
  /// purge_track / bootstrap）及该操作自己的字段；`opId` 单独由这里放进 body，
  /// 服务端用它做幂等去重。
  ///
  /// 返回操作后的权威状态。**网络失败会原样抛出** —— 调用方必须明确告诉用户
  /// 「连不上服务器，暂时不能改」，不能先改本地假装成功（离线不允许操作）。
  Future<({int rev, int updatedAt, String? data, bool duplicate})> applyPlaylistOp({
    required String userId,
    required String clientSessionId,
    required String opId,
    required Map<String, dynamic> op,
  }) async {
    _ensureConfigured();
    // 这条是用户点一下就要立刻有回音的小请求：把超时压到 12 秒，
    // 别让离线时默认的 30 秒/5 分钟把「点红心」拖成没反应。
    final opts = _opts(userId: userId, clientSessionId: clientSessionId).copyWith(
      sendTimeout: const Duration(seconds: 12),
      receiveTimeout: const Duration(seconds: 12),
    );
    final resp = await _dio.post<Map<String, dynamic>>(
      '$_base/api/music/playlists/op',
      data: {...op, 'userId': userId, 'opId': opId},
      options: opts,
    );
    final data = resp.data;
    if (data == null || data['ok'] != true) {
      throw StateError('服务器没有返回歌单结果');
    }
    final raw = data['data']?.toString();
    return (
      rev: (data['rev'] as num?)?.toInt() ?? 0,
      updatedAt: (data['updatedAt'] as num?)?.toInt() ?? 0,
      data: (raw == null || raw.isEmpty) ? null : raw,
      duplicate: data['duplicate'] == true,
    );
  }

  /// 上传一首（或几首）本地文件到服务器曲库。
  ///
  /// 服务端按 `(user_id, sha256)` 去重：同一首歌传两次只占一份磁盘，
  /// 返回 `deduped: true`。所以这里不用自己算哈希去重。
  ///
  /// 返回成功上传/命中去重的曲目；失败的文件留在 [failed] 里给界面报出来。
  ///
  /// 2026-12-13 起：音频同目录有同名 `.lrc` 时，音频传成功后紧接着把歌词 PUT 上去
  /// （所有者 110 首歌 + 110 份同名 .lrc，逐首点不可接受）。
  /// - [lyricsUploaded]：歌词也传成功的首数；
  /// - [lyricsFailed]：音频传上去了、但歌词**没传**的，每项「文件名：原因」。
  ///   刻意单独一张清单而不是并进 [failed]：音频确实成功了，不能报成上传失败；
  ///   但也不能闷声只传音频 —— 否则用户以为歌词跟着上去了，播放时才发现没有。
  /// - 没有同名 `.lrc` 是正常情况，**不进任何清单**。
  Future<
      ({
        List<MusicTrack> uploaded,
        List<String> failed,
        List<String> lyricsFailed,
        int lyricsUploaded,
      })> upload({
    required String userId,
    required String clientSessionId,
    required List<PlatformFile> files,
    void Function(int sent, int total)? onProgress,
  }) async {
    _ensureConfigured();
    final uploaded = <MusicTrack>[];
    final failed = <String>[];
    final lyricsFailed = <String>[];
    var lyricsUploaded = 0;

    for (final file in files) {
      final path = file.path;
      if (path == null || path.isEmpty || !File(path).existsSync()) {
        failed.add(file.name);
        continue;
      }
      try {
        final form = FormData.fromMap({
          'file': await MultipartFile.fromFile(path, filename: file.name),
        });
        final resp = await _dio.post<Map<String, dynamic>>(
          '$_base/api/music/upload',
          data: form,
          options: _opts(userId: userId, clientSessionId: clientSessionId),
          onSendProgress: onProgress,
        );
        final track = resp.data?['track'];
        if (track is Map) {
          final serverTrack =
              MusicTrack.fromServerJson(Map<String, dynamic>.from(track));
          uploaded.add(serverTrack);
          // 歌词失败只记清单、不抛：音频已经在服务器上了，不能因为歌词把它算成失败。
          // uploadLyricsFile 自己吞掉所有异常并返回原因，所以不会落进下面的 catch。
          final lrcPath = findSidecarLrc(path);
          if (lrcPath != null) {
            final reason = await uploadLyricsFile(
              userId: userId,
              clientSessionId: clientSessionId,
              track: serverTrack,
              lrcPath: lrcPath,
            );
            if (reason == null) {
              lyricsUploaded++;
            } else {
              lyricsFailed.add('${file.name}：$reason');
            }
          }
        } else {
          failed.add(file.name);
        }
      } catch (e) {
        debugPrint('[MusicApi] 上传失败 ${file.name}: $e');
        failed.add(file.name);
      }
    }
    return (
      uploaded: uploaded,
      failed: failed,
      lyricsFailed: lyricsFailed,
      lyricsUploaded: lyricsUploaded,
    );
  }

  /// 上传**单首**（上传队列用），带进度回调、可中断。
  ///
  /// 与上面的批量 [upload] 的区别：失败**抛出**带原因的异常（队列要把原因写到那一行上），
  /// 取消时原样抛 [DioException]（队列据此标「已取消」）。
  /// 歌词规则沿用上一批：没有同名 `.lrc` 不算失败；有但没传上去的，原因放在 lyricsError，
  /// 音频照样算成功。
  Future<({MusicTrack track, bool lyricsUploaded, String? lyricsError})>
      uploadOne({
    required String userId,
    required String clientSessionId,
    required String path,
    required String fileName,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    _ensureConfigured();
    if (path.isEmpty || !File(path).existsSync()) {
      throw Exception('本地文件不存在或读不到');
    }
    // 指定了 UPLOAD_BASE_URL 时不走 _dio（它可能带代理），用不过代理的 _localDio。
    final useLocal = _uploadBaseUrl.isNotEmpty;
    final base = uploadBase;
    final dio = useLocal ? _localDio : _dio;
    // 每首都打一行：排障时要能看出这一首到底走的哪条路，否则又变成猜。
    debugPrint('[MusicUpload] $fileName 走 $base');
    final form = FormData.fromMap({
      'file': await MultipartFile.fromFile(path, filename: fileName),
    });
    final Response<Map<String, dynamic>> resp;
    try {
      resp = await dio.post<Map<String, dynamic>>(
        '$base/api/music/upload',
        data: form,
        // 鉴权头沿用 _opts；sendTimeout 单独放宽到 1 小时：公网回落时
        // 0.07 MB/s 下一首 40 MB 就要近 10 分钟，默认的 10 分钟会先把它掐死。
        options: _opts(userId: userId, clientSessionId: clientSessionId)
            .copyWith(sendTimeout: const Duration(hours: 1)),
        onSendProgress: onProgress,
        cancelToken: cancelToken,
      );
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) rethrow;
      final data = e.response?.data;
      final code = e.response?.statusCode;
      final msg = data is Map && data['error'] is String
          ? data['error'] as String
          : (code != null ? 'HTTP $code' : '网络错误（${e.type.name}）');
      throw Exception(msg);
    }
    final raw = resp.data?['track'];
    if (raw is! Map) throw Exception('服务器没有返回曲目信息');
    final serverTrack =
        MusicTrack.fromServerJson(Map<String, dynamic>.from(raw));
    final lrcPath = findSidecarLrc(path);
    if (lrcPath == null) {
      return (track: serverTrack, lyricsUploaded: false, lyricsError: null);
    }
    // uploadLyricsFile 自己吞掉所有异常并返回原因，歌词失败不会让音频变成失败。
    final reason = await uploadLyricsFile(
      userId: userId,
      clientSessionId: clientSessionId,
      track: serverTrack,
      lrcPath: lrcPath,
    );
    return (
      track: serverTrack,
      lyricsUploaded: reason == null,
      lyricsError: reason,
    );
  }

  /// 把一个本地 `.lrc` 读出来、过严格 UTF-8 检查后 PUT 到这首云端曲目上。
  ///
  /// 成功返回 null；失败返回**给人看的原因**（不抛）。之所以返回原因而不是抛：
  /// 批量场景（上传带歌词 / 批量导入）里一首失败不能打断后面的，
  /// 而调用方又必须拿到原因去汇总 —— 不能吞成「无歌词」。
  ///
  /// 编码检查复用 [LyricsService.decodeLrcBytes]，不另写一套：播放时和上传时
  /// 对「什么算合法 LRC」的判断必须是同一份，否则会出现「能传上去但显示不了」。
  /// 2026-12-20：不是 UTF-8 时由 [LyricsService.decodeLrcBytes] 走平台 GBK 兜底；
  /// 两者都不是才明确失败。
  Future<String?> uploadLyricsFile({
    required String userId,
    required String clientSessionId,
    required MusicTrack track,
    required String lrcPath,
  }) async {
    if (track.serverId.isEmpty) return '服务器没有返回曲目 id';
    final String text;
    try {
      final bytes = await File(lrcPath).readAsBytes();
      text = await LyricsService.instance.decodeLrcBytes(bytes);
    } on LyricsEncodingException {
      return '不是 UTF-8 或 GBK 编码';
    } catch (e) {
      return '读取歌词文件失败：$e';
    }
    try {
      await putLyrics(
        userId: userId,
        clientSessionId: clientSessionId,
        serverId: track.serverId,
        lrc: text,
      );
    } catch (e) {
      return '上传失败：${e.toString().replaceFirst('Exception: ', '')}';
    }
    // 服务器已存好，顺手覆盖本机缓存：去重命中的老曲目可能缓存过旧歌词，
    // 不覆盖的话本机会一直显示旧的，看着像「导入没生效」。
    await LyricsService.instance.writeServerCache(track, text);
    return null;
  }

  /// 路径里的文件名。兼容 `/` 与 `\`：Windows 上 file_picker 给的是反斜杠。
  static String _baseName(String path) {
    final i = path.lastIndexOf(RegExp(r'[\\/]'));
    return i >= 0 ? path.substring(i + 1) : path;
  }

  /// 去掉扩展名的文件名：`歌手 - 歌名.flac` → `歌手 - 歌名`。
  /// 批量导入歌词就拿它和服务器曲目 title **精确**比对。
  static String fileStem(String path) {
    final name = _baseName(path);
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  /// 找音频同目录、同 stem 的 `.lrc`；没有返回 null（没有不算错误）。
  ///
  /// 先试精确文件名，再列目录做一次大小写不敏感比对：Windows 文件系统本身
  /// 不分大小写，但 Android 分，`.LRC` 这种写法在那边要靠列目录才找得到。
  String? findSidecarLrc(String audioPath) {
    final i = audioPath.lastIndexOf(RegExp(r'[\\/]'));
    if (i < 0) return null;
    final dirPath = audioPath.substring(0, i);
    final stem = fileStem(audioPath);
    final exact = '${audioPath.substring(0, i + 1)}$stem.lrc';
    if (File(exact).existsSync()) return exact;
    final want = '$stem.lrc'.toLowerCase();
    try {
      for (final e in Directory(dirPath).listSync(followLinks: false)) {
        if (e is File && _baseName(e.path).toLowerCase() == want) return e.path;
      }
    } catch (e) {
      debugPrint('[MusicApi] 列目录找歌词失败 $dirPath: $e');
    }
    return null;
  }

  /// 递归列出目录下所有 `.lrc`（扩展名大小写不敏感），按路径排序保证每次顺序一致。
  Future<List<String>> listLrcFilesRecursive(String dir) async {
    final out = <String>[];
    await for (final e
        in Directory(dir).list(recursive: true, followLinks: false)) {
      if (e is File && e.path.toLowerCase().endsWith('.lrc')) out.add(e.path);
    }
    out.sort();
    return out;
  }

  /// 选一个歌词目录。用 `getDirectoryPath`，理由同 `music_library_service.pickAudioFolder`。
  /// 取消返回 null。
  Future<String?> pickLyricsFolder() async {
    final dir = await FilePicker.platform.getDirectoryPath();
    if (dir == null || dir.trim().isEmpty) return null;
    return dir;
  }

  /// 从服务器删掉一首（磁盘上的文件一起删）。
  Future<bool> delete({
    required String userId,
    required String clientSessionId,
    required String serverId,
  }) async {
    _ensureConfigured();
    try {
      await _dio.delete<void>(
        '$_base/api/music/$serverId',
        queryParameters: {'userId': userId},
        options: _opts(userId: userId, clientSessionId: clientSessionId),
      );
      return true;
    } on DioException catch (e) {
      // 404 = 服务器上本来就没有这首。对「删除」这个动作，目标状态已经达成，
      // 所以算**成功**，不是失败。
      //
      // 为什么必须单独判（2026-12-13 实测）：服务端 `DELETE /api/music/:id` 查不到行时
      // 返回 404 `{error:"曲目不存在"}`。客户端原来把**任何**非 2xx 都吞成 false，
      // 于是「删一首早就不在服务器上的歌」会弹「删除服务器曲目失败」—— 假失败。
      // 用户会因此重复点删除（当天就点了第二次）。
      // 这跟他那条「坏的链路假装自己是好的比崩溃更糟」是同一个形状的反面：
      // **已经好了的，不能报成坏了**。
      // ⚠️ 只认 404 不够：**路由不存在**也是 404（中继版本对不上、baseURL 写错、
      // 反代前缀配错时，Express 对未注册路径直接回 404，正文是 HTML 不是 JSON）。
      // 那种情况下歌其实还在服务器上，如果当成「已删」就是**假成功** ——
      // 本地记录删了、服务器还留着，正是我最该避免的形状。
      // 服务端删除路由查不到行时回的是 JSON：`{error:"曲目不存在"}`（server.ts:6182），
      // 所以用「状态码 + 正文里的 error 标记」双条件认定。
      final data = e.response?.data;
      final serverSaysGone = data is Map && data['error'] == '曲目不存在';
      if (e.response?.statusCode == 404 && serverSaysGone) {
        debugPrint('[MusicApi] 服务器上已无 $serverId（404 曲目不存在），按删除成功处理');
        return true;
      }
      debugPrint('[MusicApi] 删除失败 $serverId: $e');
      return false;
    } catch (e) {
      debugPrint('[MusicApi] 删除失败 $serverId: $e');
      return false;
    }
  }

  /// 把 `streamUrl`（相对路径）拼成完整地址。
  ///
  /// 票据是 URL 的一部分，所以**不要**缓存太久 —— 列表一刷新就换新的。
  String absoluteStreamUrl(MusicTrack track) {
    final path = track.streamPath;
    if (path.isEmpty) return '';
    if (path.startsWith('http://') || path.startsWith('https://')) return path;
    return '$_base$path';
  }

  /// 选本地文件（只挑音频扩展名）。走 file_picker，不复制文件。
  Future<List<PlatformFile>> pickAudioFiles() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const [
        'mp3',
        'm4a',
        'aac',
        'wav',
        'flac',
        'ogg',
        'opus',
      ],
      allowMultiple: true,
      withData: false,
    );
    return result?.files ?? const [];
  }

  /// 选一个本地 `.lrc` 歌词文件。
  ///
  /// 只挑单个：一首歌一份词，多选没有意义。`withData: false` 只要路径 ——
  /// 歌词由 `LyricsService` 自己读，读的时候还要处理 BOM / 编码。
  Future<List<PlatformFile>> pickLyricFiles() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['lrc', 'txt'],
      allowMultiple: false,
      withData: false,
    );
    return result?.files ?? const [];
  }
}

/// 把歌单操作的异常翻成给用户看的一句人话（2026-12-16）。
///
/// 新增歌单 / 改名 / 换封面 / 加歌 / 移歌 / 删歌单 / 点红心 —— 全部要求服务器
/// 在线且成功才算数。连不上时**必须**明确说「需要联网才能修改」，不能让界面
/// 看起来像操作成功了（旧版的假成功进货法）。
String describeMusicPlaylistFailure(Object error, {required String action}) {
  if (error is DioException) {
    final status = error.response?.statusCode;
    final data = error.response?.data;
    var serverMsg = '';
    if (data is Map && data['error'] != null) serverMsg = data['error'].toString().trim();
    if (status != null && status >= 400 && status < 500) {
      if (status == 401 || status == 403) {
        return serverMsg.isNotEmpty ? serverMsg : '登录状态已失效，暂时不能$action';
      }
      return serverMsg.isNotEmpty ? '${action}失败：$serverMsg' : '${action}失败（HTTP $status）';
    }
    if (status != null) {
      return '服务器暂时出错（HTTP $status），$action失败，请稍后重试';
    }
    return '连不上服务器，暂时不能$action — 歌单和红心需要联网后才能修改';
  }
  return '${action}失败：$error';
}

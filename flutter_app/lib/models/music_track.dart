import 'dart:io';

/// 曲目来源。
///
/// 用户 2026-11-29 定的口径是「**一个曲库、多个来源**」：歌可以存在服务器上，
/// 也可以是他设备上的本地文件，界面上是同一条列表，不该是两套播放器。
enum MusicSource {
  /// 设备上的文件（导入时记下路径，不复制）。
  local,

  /// 服务器曲库里的文件（按需流式播放 + 首播缓存）。
  server,
}

/// 一首曲目。
///
/// 两种来源共用这一个模型，播放器按 [source] 分派 —— 这样界面上那一份列表、
/// 那一套 上一首/下一首/随机/循环 都不需要区分来源。
class MusicTrack {
  final String id;
  final MusicSource source;

  /// 本地文件的绝对路径。服务器曲目在「还没缓存」时是空串。
  final String path;

  final String title;
  final String artist;
  final String album;
  final DateTime addedAt;

  /// 服务器曲目：服务端 `music_tracks.id`。
  final String serverId;

  /// 服务器曲目：带票据的播放地址（相对路径，拼在 baseUrl 后面）。
  ///
  /// ⚠️ 票据 6 小时后过期。播放前若发现过期会先刷新列表拿新票据 ——
  /// 直接拿旧 URL 去播会得到 403，而播放器的报错只是一句「source error」，
  /// 看不出是票据过期。
  final String streamPath;
  final DateTime? ticketExpiresAt;

  /// 内容哈希。服务器曲目用它做缓存键（换设备 / 重装 App 都能命中同一份缓存）；
  /// 本地文件暂时留空。
  final String sha256;

  final String mime;
  final int sizeBytes;
  final Duration? duration;

  /// 服务器曲目：服务端是否可能有封面（2026-12-14）。
  /// 只有服务端明确判过「没有内嵌图」才是 false；本地曲目恒为 true（本地走读文件）。
  /// 默认 true：老缓存里没有这个字段，宁可多请求一次，也不能把有图的歌当成没图。
  final bool hasCover;

  const MusicTrack({
    required this.id,
    this.source = MusicSource.local,
    required this.path,
    required this.title,
    this.artist = '',
    this.album = '',
    required this.addedAt,
    this.serverId = '',
    this.streamPath = '',
    this.ticketExpiresAt,
    this.sha256 = '',
    this.mime = '',
    this.sizeBytes = 0,
    this.duration,
    this.hasCover = true,
  });

  bool get isServer => source == MusicSource.server;

  /// 跨端稳定的身份。**歌单/红心一律存这个，不要存 [id]。**
  ///
  /// 三种前缀：
  /// - `s:<serverId>` —— 服务器曲目，两端同一个文件就是同一个 id；
  /// - `h:<sha256>` —— 本地曲目且算过内容哈希，同一份文件在另一台设备上也能对上；
  /// - `l:<id>` —— 本地曲目还没算哈希，**只在本机有效**，同步到另一端只能显示占位。
  ///
  /// [id] 是每端导入时随机生成的 uuid（服务器曲目也是本地生成的），
  /// 拿它当跨端身份会导致「同一首歌在两端是两个 id」—— 这正是歌单不能直接同步的原因。
  String get stableKey {
    if (serverId.isNotEmpty) return 's:$serverId';
    if (sha256.isNotEmpty) return 'h:$sha256';
    return 'l:$id';
  }

  /// 本地文件是否存在。服务器曲目恒为 false（文件在服务器上，不在本地）。
  bool get exists => !isServer && File(path).existsSync();

  /// 票据是否还有至少 10 分钟可用 —— 留出余量，避免唱到一半过期。
  bool get ticketUsable {
    if (!isServer) return true;
    final exp = ticketExpiresAt;
    if (exp == null) return streamPath.isNotEmpty;
    return DateTime.now().isBefore(exp.subtract(const Duration(minutes: 10)));
  }

  String get fileName {
    final normalized = path.replaceAll('\\', '/');
    if (normalized.isEmpty) return title;
    return normalized.split('/').last;
  }

  /// 这首歌所在的文件夹名（不含完整路径）。
  ///
  /// 用户 2026-11-30 提的「lg 是展示文件夹」—— 他的歌按专辑/歌手分目录放，
  /// 列表里要能按这个分组。服务器曲目没有本地路径，统一归到
  /// [serverFolderLabel]。
  ///
  /// 只取**最后一级目录名**而不是完整路径：完整路径又长又含用户名，
  /// 显示在列表里没意义，还有隐私味道。
  String get folderName {
    if (isServer) return serverFolderLabel;
    final normalized = path.replaceAll('\\', '/');
    // ⚠️ 末尾带斜杠时，最后一段**本身就是目录名**，不是文件名。
    //
    // 这个边界是单测抓出来的：`/Music/Album/` 过滤空段后是
    // `['Music','Album']`，若直接取 `[-2]` 会得到 `Music` —— 整整错一级。
    // 用户如果从「文件夹选择器」拿到的路径带尾斜杠，列表里的专辑名就全错了。
    final isDirLike = normalized.endsWith('/');
    final parts = normalized.split('/').where((s) => s.isNotEmpty).toList();
    if (parts.isEmpty) return '';
    if (isDirLike) return parts.last;
    // 最后一段是文件名，倒数第二段才是目录。
    if (parts.length < 2) return '';
    return parts[parts.length - 2];
  }

  /// 服务器曲目统一显示的「文件夹」名。
  static const String serverFolderLabel = '服务器曲库';

  MusicTrack copyWith({
    String? path,
    String? title,
    String? artist,
    String? album,
    String? streamPath,
    DateTime? ticketExpiresAt,
    Duration? duration,
    String? sha256,
  }) {
    return MusicTrack(
      id: id,
      source: source,
      path: path ?? this.path,
      title: title ?? this.title,
      artist: artist ?? this.artist,
      album: album ?? this.album,
      addedAt: addedAt,
      serverId: serverId,
      streamPath: streamPath ?? this.streamPath,
      ticketExpiresAt: ticketExpiresAt ?? this.ticketExpiresAt,
      sha256: sha256 ?? this.sha256,
      mime: mime,
      sizeBytes: sizeBytes,
      duration: duration ?? this.duration,
      hasCover: hasCover,
    );
  }

  Map<String, dynamic> toMap() => {
        'id': id,
        'source': source.name,
        'path': path,
        'title': title,
        'artist': artist,
        'album': album,
        'addedAt': addedAt.toIso8601String(),
        'serverId': serverId,
        'streamPath': streamPath,
        'ticketExpiresAt': ticketExpiresAt?.toIso8601String() ?? '',
        'sha256': sha256,
        'mime': mime,
        'sizeBytes': sizeBytes,
        'durationMs': duration?.inMilliseconds ?? 0,
        'hasCover': hasCover,
      };

  factory MusicTrack.fromMap(Map<dynamic, dynamic> map) {
    final rawDate = map['addedAt']?.toString() ?? '';
    final rawSource = map['source']?.toString() ?? '';
    final source = rawSource == MusicSource.server.name
        ? MusicSource.server
        : MusicSource.local;
    final rawTicket = map['ticketExpiresAt']?.toString() ?? '';
    final rawDuration = map['durationMs'];
    final durationMs = rawDuration is int
        ? rawDuration
        : int.tryParse(rawDuration?.toString() ?? '') ?? 0;
    final rawSize = map['sizeBytes'];
    final size = rawSize is int ? rawSize : int.tryParse(rawSize?.toString() ?? '') ?? 0;
    return MusicTrack(
      id: map['id']?.toString() ?? '',
      source: source,
      path: map['path']?.toString() ?? '',
      title: map['title']?.toString() ?? '未命名歌曲',
      artist: map['artist']?.toString() ?? '',
      album: map['album']?.toString() ?? '',
      addedAt: DateTime.tryParse(rawDate) ?? DateTime.now(),
      serverId: map['serverId']?.toString() ?? '',
      streamPath: map['streamPath']?.toString() ?? '',
      ticketExpiresAt: rawTicket.isEmpty ? null : DateTime.tryParse(rawTicket),
      sha256: map['sha256']?.toString() ?? '',
      mime: map['mime']?.toString() ?? '',
      sizeBytes: size,
      duration: durationMs > 0 ? Duration(milliseconds: durationMs) : null,
      hasCover: map['hasCover'] != false,
    );
  }

  /// 服务器返回的那一条 → 模型。`uploadedAt` 由服务端给毫秒时间戳。
  factory MusicTrack.fromServerJson(Map<String, dynamic> json) {
    final createdMs = (json['createdAt'] as num?)?.toInt() ?? 0;
    final expMs = (json['ticketExpiresAt'] as num?)?.toInt() ?? 0;
    final durationMs = (json['durationMs'] as num?)?.toInt() ?? 0;
    final serverId = json['id']?.toString() ?? '';
    return MusicTrack(
      // 本地主键与服务端 id 分开：同一首歌在两次「列表刷新」之间要能被认成同一项，
      // 所以 id 直接用 `server:<id>` 这种稳定前缀，而不是每次生成新 UUID。
      id: 'server:$serverId',
      source: MusicSource.server,
      path: '',
      title: json['title']?.toString() ?? '未命名歌曲',
      artist: json['artist']?.toString() ?? '',
      album: json['album']?.toString() ?? '',
      addedAt: createdMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(createdMs)
          : DateTime.now(),
      serverId: serverId,
      streamPath: json['streamUrl']?.toString() ?? '',
      ticketExpiresAt:
          expMs > 0 ? DateTime.fromMillisecondsSinceEpoch(expMs) : null,
      sha256: json['sha256']?.toString() ?? '',
      mime: json['mime']?.toString() ?? '',
      sizeBytes: (json['size'] as num?)?.toInt() ?? 0,
      duration: durationMs > 0 ? Duration(milliseconds: durationMs) : null,
      // 老中继不回这个字段 → 按 true 处理（会去请求一次，拿到 404 再记负缓存）。
      hasCover: json['hasCover'] != false,
    );
  }
}

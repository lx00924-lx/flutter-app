import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/music_track.dart';
import '../providers/music_player_provider.dart';
import '../widgets/lyrics_view.dart';

class MusicScreen extends StatefulWidget {
  const MusicScreen({super.key});

  @override
  State<MusicScreen> createState() => _MusicScreenState();
}

class _MusicScreenState extends State<MusicScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      context.read<MusicPlayerProvider>().init();
    });
  }

  @override
  Widget build(BuildContext context) {
    final player = context.watch<MusicPlayerProvider>();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final track = player.currentTrack;

    return Scaffold(
      appBar: AppBar(
        title: const Text('音乐'),
        actions: [
          IconButton(
            tooltip: '歌词',
            icon: Icon(
              player.lyrics.isEmpty
                  ? Icons.subtitles_off_outlined
                  : Icons.subtitles_outlined,
            ),
            onPressed: track == null ? null : () => _showLyricsSheet(context),
          ),
          if (player.hasServerAccess)
            IconButton(
              tooltip: '刷新服务器曲库',
              icon: player.isRefreshingLibrary
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.cloud_download_outlined),
              onPressed: player.isRefreshingLibrary
                  ? null
                  : () => player.refreshServerLibrary(),
            ),
          IconButton(
            tooltip: '清理不存在的文件',
            icon: const Icon(Icons.cleaning_services_outlined),
            onPressed:
                player.tracks.isEmpty ? null : () => _cleanMissing(context),
          ),
          IconButton(
            tooltip: '上传音乐到服务器',
            icon: const Icon(Icons.cloud_upload_outlined),
            onPressed: player.isBusy || !player.hasServerAccess
                ? null
                : () => _upload(context),
          ),
          IconButton(
            tooltip: '导入本地音乐（逐首选）',
            icon: const Icon(Icons.library_music_outlined),
            onPressed: player.isBusy ? null : player.importFiles,
          ),
          IconButton(
            // 用户 2026-11-30：歌是按专辑/歌手分文件夹放的，
            // 一首首挑几百次不现实，要能整目录导入。
            tooltip: '导入文件夹',
            icon: const Icon(Icons.folder_open_outlined),
            onPressed: player.isBusy ? null : () => _importFolder(context),
          ),
        ],
      ),
      body: Column(
        children: [
          _MusicHero(
            track: track,
            player: player,
            isDark: isDark,
          ),
          if (player.error != null) _ErrorBanner(message: player.error!),
          Expanded(
            child: player.tracks.isEmpty
                ? _EmptyMusicLibrary(onImport: player.importFiles)
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                    itemCount: player.tracks.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (context, index) {
                      final item = player.tracks[index];
                      return _TrackTile(
                        track: item,
                        selected: item.id == track?.id,
                        playing: item.id == track?.id && player.isPlaying,
                        cached: player.isCached(item),
                        onTap: () => player.playTrack(item),
                        onDelete: () => player.removeTrack(item),
                        onDownload: () async {
                          final saved =
                              await player.downloadToMusicFolder(item);
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context)
                            ..clearSnackBars()
                            ..showSnackBar(SnackBar(
                              content: Text(saved != null
                                  ? '已保存到 $saved'
                                  : (player.error ?? '下载失败')),
                            ));
                        },
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Future<void> _cleanMissing(BuildContext context) async {
    final player = context.read<MusicPlayerProvider>();
    await player.clearMissingFiles();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(const SnackBar(content: Text('已清理不存在的音乐文件')));
  }

  /// 整目录导入，并把结果说清楚。
  ///
  /// ⚠️ 必须区分「没找到音频」和「都在库里了」—— 用户点了按钮一首没加时，
  /// 如果只弹一句「完成」，他只会以为功能坏了。这两种情况的原因完全不同，
  /// 补救动作也不同（前者去换个目录，后者本来就没事）。
  Future<void> _importFolder(BuildContext context) async {
    final player = context.read<MusicPlayerProvider>();
    final before = player.tracks.length;
    await player.importFolder();
    if (!context.mounted) return;
    final after = player.tracks.length;
    final added = after - before;
    final String msg;
    if (player.error != null) {
      msg = player.error!;
    } else if (added > 0) {
      msg = '已导入 $added 首';
    } else {
      msg = '这个文件夹里没有新增音频（可能都已导入，或不含支持的格式）';
    }
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _upload(BuildContext context) async {
    final player = context.read<MusicPlayerProvider>();
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(const SnackBar(content: Text('正在上传，选完文件后请稍等')));
    await player.uploadToServer();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(player.error ?? '上传完成'),
      ));
  }

  /// 歌词面板：全屏滚动歌词 + 导入 / 删除 / 重读。
  ///
  /// 用 `showModalBottomSheet` 而不是新页面：歌词是「看一眼正在唱什么」，
  /// 不是一条独立的导航路径，退出去还得再找音乐页。
  Future<void> _showLyricsSheet(BuildContext context) async {
    final player = context.read<MusicPlayerProvider>();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) => ChangeNotifierProvider.value(
        value: player,
        child: _LyricsSheet(parentContext: context),
      ),
    );
  }
}

/// 歌词底部面板。
///
/// ⚠️ 这里 `watch` 的是**同一个** MusicPlayerProvider（上面用 `.value` 传进来），
/// 所以 position 一直在更新、高亮会跟着走；但 `sheetContext` 是独立的，
/// 关掉面板不会影响音乐页。
class _LyricsSheet extends StatelessWidget {
  const _LyricsSheet({required this.parentContext});

  /// 用来在面板里弹 SnackBar —— 面板自己的 context 关掉后就没了，
  /// 提示要挂在音乐页上才看得见。
  final BuildContext parentContext;

  @override
  Widget build(BuildContext context) {
    final player = context.watch<MusicPlayerProvider>();
    final track = player.currentTrack;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    final height = MediaQuery.of(context).size.height * 0.72;

    return SizedBox(
      height: height,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 12, 4),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        track?.title ?? '未在播放',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w700),
                      ),
                      Text(
                        player.lyricsLoading
                            ? '正在读取歌词…'
                            : (player.lyrics.isEmpty
                                ? '暂无歌词（可导入 .lrc）'
                                : '${player.lyrics.length} 行歌词'),
                        style: TextStyle(
                          fontSize: 11,
                          color: Theme.of(context).colorScheme.outline,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '导入 .lrc 歌词',
                  icon: const Icon(Icons.file_open_outlined),
                  onPressed: track == null
                      ? null
                      : () async {
                          final count = await player.importLyrics();
                          if (!parentContext.mounted) return;
                          final msg = switch (count) {
                            null => '已取消',
                            -1 => player.error ?? '导入失败',
                            _ => '已导入 $count 行歌词',
                          };
                          ScaffoldMessenger.of(parentContext)
                            ..clearSnackBars()
                            ..showSnackBar(SnackBar(content: Text(msg)));
                        },
                ),
                IconButton(
                  tooltip: '重新读取歌词',
                  icon: const Icon(Icons.refresh),
                  onPressed:
                      track == null ? null : () => player.reloadLyrics(),
                ),
                IconButton(
                  tooltip: '删除歌词',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: player.lyrics.isEmpty
                      ? null
                      : () async {
                          final ok = await player.removeLyrics();
                          if (!parentContext.mounted) return;
                          ScaffoldMessenger.of(parentContext)
                            ..clearSnackBars()
                            ..showSnackBar(SnackBar(
                              content: Text(ok ? '已删除歌词' : '删除失败'),
                            ));
                        },
                ),
              ],
            ),
          ),
          Divider(height: 1, color: accent.withValues(alpha: 0.18)),
          Expanded(
            child: LyricsView(
              lyrics: player.lyrics,
              // 时钟用真实播放位置。暂停时它不动，歌词也就停住 —— 这是对的。
              position: player.position,
              onSeek: player.seek,
              emptyPlaceholder:
                  '这首歌还没有歌词。\n点右上角文件夹图标导入一个 .lrc 文件；\n也可以把同名 .lrc 放在音频旁边，再点刷新。',
            ),
          ),
        ],
      ),
    );
  }
}

class _MusicHero extends StatelessWidget {
  const _MusicHero(
      {required this.track, required this.player, required this.isDark});

  final MusicTrack? track;
  final MusicPlayerProvider player;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final duration = player.duration.inMilliseconds;
    final position =
        player.position.inMilliseconds.clamp(0, duration > 0 ? duration : 1);
    final progress = duration > 0 ? position / duration : 0.0;
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 12),
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 12),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: isDark
              ? const [Color(0xFF164E63), Color(0xFF1E293B)]
              : const [Color(0xFFE0F2FE), Color(0xFFF8FAFC)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: accent.withOpacity(0.22)),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: accent.withOpacity(0.16),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Icon(Icons.album_outlined, size: 38, color: accent),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      track?.title ?? '还没有正在播放的音乐',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 18, fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      track == null
                          ? '导入本地音乐，或刷新服务器曲库'
                          : (track!.artist.isNotEmpty
                              ? track!.artist
                              : (track!.isServer ? '服务器曲库' : track!.fileName)),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: isDark ? Colors.white70 : Colors.black54),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: accent,
              inactiveTrackColor: accent.withOpacity(0.2),
              thumbColor: accent,
              overlayColor: accent.withOpacity(0.12),
              trackHeight: 3,
            ),
            child: Slider(
              value: progress,
              onChanged: track == null
                  ? null
                  : (value) {
                      final target =
                          Duration(milliseconds: (duration * value).round());
                      player.seek(target);
                    },
            ),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(_format(player.position),
                  style: const TextStyle(fontSize: 11)),
              Text(_format(player.duration),
                  style: const TextStyle(fontSize: 11)),
            ],
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                tooltip: player.shuffle ? '关闭随机播放' : '随机播放',
                onPressed: player.tracks.isEmpty ? null : player.toggleShuffle,
                icon:
                    Icon(Icons.shuffle, color: player.shuffle ? accent : null),
              ),
              IconButton(
                tooltip: '上一首',
                onPressed: player.tracks.isEmpty ? null : player.previous,
                icon: const Icon(Icons.skip_previous_rounded, size: 30),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  shape: const CircleBorder(),
                  padding: const EdgeInsets.all(15),
                  backgroundColor: accent,
                  foregroundColor: isDark ? Colors.black : Colors.white,
                ),
                onPressed:
                    player.tracks.isEmpty ? null : player.togglePlayPause,
                child: Icon(
                    player.isPlaying
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                    size: 28),
              ),
              IconButton(
                tooltip: '下一首',
                onPressed: player.tracks.isEmpty ? null : player.next,
                icon: const Icon(Icons.skip_next_rounded, size: 30),
              ),
              IconButton(
                tooltip: _repeatTooltip(player.repeatMode),
                onPressed:
                    player.tracks.isEmpty ? null : player.cycleRepeatMode,
                icon: Icon(
                  player.repeatMode == MusicRepeatMode.one
                      ? Icons.repeat_one
                      : Icons.repeat,
                  color:
                      player.repeatMode == MusicRepeatMode.all ? accent : null,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _repeatTooltip(MusicRepeatMode mode) => switch (mode) {
        MusicRepeatMode.all => '循环播放',
        MusicRepeatMode.one => '单曲循环',
        MusicRepeatMode.off => '播完停止',
      };

  String _format(Duration value) {
    final seconds = value.inSeconds;
    final minutes = seconds ~/ 60;
    return '$minutes:${(seconds % 60).toString().padLeft(2, '0')}';
  }
}

class _TrackTile extends StatelessWidget {
  const _TrackTile({
    required this.track,
    required this.selected,
    required this.playing,
    required this.onTap,
    required this.onDelete,
    required this.cached,
    required this.onDownload,
  });

  final MusicTrack track;
  final bool selected;
  final bool playing;
  final bool cached;
  final VoidCallback onTap;
  final VoidCallback onDelete;
  final Future<void> Function() onDownload;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final color = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    return Material(
      color: selected
          ? (isDark ? const Color(0xFF164E63) : const Color(0xFFE0F2FE))
          : (isDark ? const Color(0xFF1E293B) : Colors.white),
      borderRadius: BorderRadius.circular(16),
      child: ListTile(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        leading: CircleAvatar(
          backgroundColor: color.withOpacity(0.12),
          child: Icon(playing ? Icons.equalizer : Icons.music_note_outlined,
              color: color),
        ),
        title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Row(
          children: [
            Icon(
              track.isServer ? Icons.cloud_outlined : Icons.folder_outlined,
              size: 13,
              color: color.withOpacity(0.7),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                track.artist.isEmpty ? track.fileName : track.artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (cached) ...[
              const SizedBox(width: 6),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: color.withOpacity(0.12),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text('已缓存',
                    style: TextStyle(fontSize: 10, color: color)),
              ),
            ],
          ],
        ),
        trailing: IconButton(
          tooltip: '更多',
          icon: const Icon(Icons.more_vert),
          onPressed: () async {
            // 两个动作放一起：下载只在服务器曲目、且已缓存时有意义；
            // 本地文件本来就在磁盘上，不需要"下载"。
            final canDownload = track.isServer && cached;
            final action = await showModalBottomSheet<String>(
              context: context,
              builder: (context) => SafeArea(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (canDownload)
                      ListTile(
                        leading: const Icon(Icons.download_outlined),
                        title: const Text('下载到音乐目录'),
                        subtitle: const Text('存一份永久副本，不受缓存上限约束'),
                        onTap: () => Navigator.pop(context, 'download'),
                      ),
                    if (track.isServer && !cached)
                      const ListTile(
                        leading: Icon(Icons.cloud_download_outlined),
                        title: Text('先播放一遍才能下载'),
                        subtitle: Text('第一次播放会顺手缓存整首'),
                        enabled: false,
                      ),
                    ListTile(
                      leading: const Icon(Icons.remove_circle_outline),
                      title: const Text('从播放列表移除'),
                      subtitle: track.isServer
                          ? const Text('同时删掉服务器上这份')
                          : null,
                      onTap: () => Navigator.pop(context, 'remove'),
                    ),
                  ],
                ),
              ),
            );
            if (action == 'download') {
              await onDownload();
            } else if (action == 'remove') {
              onDelete();
            }
          },
        ),
        onTap: onTap,
      ),
    );
  }
}

class _EmptyMusicLibrary extends StatelessWidget {
  const _EmptyMusicLibrary({required this.onImport});

  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.library_music_outlined,
                size: 64, color: Theme.of(context).colorScheme.primary),
            const SizedBox(height: 16),
            const Text('播放列表还是空的',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            const Text(
                '导入本地音频文件（只记路径、不复制），或者把歌上传到服务器曲库、'
                '让它跟着账号走。',
                textAlign: TextAlign.center),
            const SizedBox(height: 20),
            FilledButton.icon(
                onPressed: onImport,
                icon: const Icon(Icons.add),
                label: const Text('导入音乐')),
          ],
        ),
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(horizontal: 16),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(message,
          style:
              TextStyle(color: Theme.of(context).colorScheme.onErrorContainer)),
    );
  }
}

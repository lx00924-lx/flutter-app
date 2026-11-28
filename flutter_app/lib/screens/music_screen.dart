import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/music_track.dart';
import '../providers/music_player_provider.dart';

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
            tooltip: '清理不存在的文件',
            icon: const Icon(Icons.cleaning_services_outlined),
            onPressed:
                player.tracks.isEmpty ? null : () => _cleanMissing(context),
          ),
          IconButton(
            tooltip: '导入本地音乐',
            icon: const Icon(Icons.library_music_outlined),
            onPressed: player.isBusy ? null : player.importFiles,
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
                        onTap: () => player.playTrack(item),
                        onDelete: () => player.removeTrack(item),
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
                          ? '导入本地音乐，建立你的播放列表'
                          : (track!.artist.isEmpty
                              ? track!.fileName
                              : track!.artist),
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
  });

  final MusicTrack track;
  final bool selected;
  final bool playing;
  final VoidCallback onTap;
  final VoidCallback onDelete;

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
        subtitle: Text(track.artist.isEmpty ? track.fileName : track.artist,
            maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: IconButton(
          tooltip: '从播放列表移除',
          icon: const Icon(Icons.more_vert),
          onPressed: () async {
            final shouldRemove = await showModalBottomSheet<bool>(
              context: context,
              builder: (context) => SafeArea(
                child: ListTile(
                  leading: const Icon(Icons.remove_circle_outline),
                  title: const Text('从播放列表移除'),
                  onTap: () => Navigator.pop(context, true),
                ),
              ),
            );
            if (shouldRemove == true) onDelete();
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
            const Text('从手机或电脑选择本地音频文件，音乐文件本身不会被复制。',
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

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../modules/module_registry.dart';
import '../providers/music_player_provider.dart';

/// 主界面 / 聊天页底部的紧凑播放条。
///
/// 只负责展示和快捷控制；完整播放列表由音乐模块负责。
///
/// ⚠️ 跳转走 [openModule] 而不是 `import 'music_screen.dart'` ——
/// 这个组件在聊天页里也用，直接 import 会把「聊天」和「音乐」重新焊在一起
/// （用户 2026-11-29 定的：模块之间不互相 import）。
class MusicMiniPlayer extends StatelessWidget {
  const MusicMiniPlayer({super.key});

  @override
  Widget build(BuildContext context) {
    final player = context.watch<MusicPlayerProvider>();
    final track = player.currentTrack;
    if (track == null) return const SizedBox.shrink();

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    final duration = player.duration.inMilliseconds;
    final position =
        player.position.inMilliseconds.clamp(0, duration > 0 ? duration : 1);
    final progress = duration > 0 ? position / duration : 0.0;

    return Material(
      color: isDark ? const Color(0xFF164E63) : const Color(0xFFE0F2FE),
      child: InkWell(
        onTap: () => openModule(context, 'music'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            LinearProgressIndicator(
              value: progress,
              minHeight: 2,
              backgroundColor: accent.withOpacity(0.14),
              valueColor: AlwaysStoppedAnimation<Color>(accent),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
              child: Row(
                children: [
                  Icon(Icons.music_note, color: accent, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '上一首',
                    icon: const Icon(Icons.skip_previous, size: 20),
                    onPressed: player.previous,
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: player.isPlaying ? '暂停' : '播放',
                    icon: Icon(
                        player.isPlaying ? Icons.pause : Icons.play_arrow,
                        size: 22),
                    onPressed: player.togglePlayPause,
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '下一首',
                    icon: const Icon(Icons.skip_next, size: 20),
                    onPressed: player.next,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

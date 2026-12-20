import 'dart:async';

import 'package:flutter/material.dart';

import '../services/image_storage_service.dart';

/// 全屏盖在 MaterialApp 之上的原图迁移进度 / 失败提示。
///
/// 为什么挂在 `MaterialApp.builder`：迁移是启动时自动触发的，此时还没有任何
/// 页面上下文；挂在这里不管当前在 Splash、登录页还是聊天页都能挡住操作，
/// 也不会被路由切换冲掉。没有待迁移文件时完全不显示，不增加启动噪音。
class ImageMigrationOverlay extends StatelessWidget {
  const ImageMigrationOverlay({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final service = ImageStorageService.instance;
    return AnimatedBuilder(
      animation: service,
      builder: (context, _) {
        final status = service.status;
        final showProgress =
            status.phase == ImageMigrationPhase.running && status.total > 0;
        final showError = status.phase == ImageMigrationPhase.failed &&
            status.error.isNotEmpty;
        if (!showProgress && !showError) return child;

        final isDark = Theme.of(context).brightness == Brightness.dark;
        return Stack(
          fit: StackFit.expand,
          children: [
            child,
            Positioned.fill(
              child: ColoredBox(
                color: Colors.black.withValues(alpha: 0.55),
              ),
            ),
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 28),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 380),
                  child: Material(
                    color: isDark ? const Color(0xFF1E293B) : Colors.white,
                    elevation: 12,
                    borderRadius: BorderRadius.circular(18),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(22, 22, 22, 18),
                      child: showError
                          ? _buildError(context, status)
                          : _buildProgress(context, status),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildProgress(BuildContext context, ImageMigrationStatus status) {
    final fraction =
        status.total <= 0 ? 0.0 : (status.moved / status.total).clamp(0.0, 1.0);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Row(
          children: [
            Icon(Icons.photo_library_outlined, color: Color(0xFF0284C7)),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                '正在迁移本地原图',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        LinearProgressIndicator(
          value: fraction,
          minHeight: 8,
          borderRadius: BorderRadius.circular(4),
          backgroundColor: const Color(0xFF0284C7).withValues(alpha: 0.15),
        ),
        const SizedBox(height: 12),
        Text(
          '已迁移 ${status.moved} / ${status.total} 张',
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        Text(
          '迁移期间请勿关闭 App。中途退出也没关系，下次启动会从断点继续，原图不会丢失。',
          style: TextStyle(
            fontSize: 12,
            height: 1.5,
            color:
                Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.65),
          ),
        ),
      ],
    );
  }

  Widget _buildError(BuildContext context, ImageMigrationStatus status) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Row(
          children: [
            Icon(Icons.error_outline, color: Colors.orangeAccent),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                '原图迁移未完成',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Text(
          status.error,
          maxLines: 5,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 13,
            height: 1.5,
            color:
                Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.8),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          status.total > 0
              ? '已迁移 ${status.moved} / ${status.total} 张；没搬完的文件仍在原处，没有丢。'
              : '原图仍在原处，没有丢；可以稍后重试。',
          style: TextStyle(
            fontSize: 12,
            height: 1.5,
            color:
                Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
        const SizedBox(height: 14),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            TextButton(
              onPressed: ImageStorageService.instance.dismissFailure,
              child: const Text('稍后'),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: () {
                unawaited(ImageStorageService.instance.startStartupMigration());
              },
              child: const Text('重试'),
            ),
          ],
        ),
      ],
    );
  }
}

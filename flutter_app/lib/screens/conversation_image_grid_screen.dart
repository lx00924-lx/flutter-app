import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';

import '../providers/chat_provider.dart';
import '../utils/image_picker_helper.dart';
import '../utils/gallery_saver.dart';
import '../widgets/image_viewer_dialog.dart';

/// 当前会话的本地图片缩略图；不读取服务端，也不解码整批原图。
class ConversationImageGridScreen extends StatefulWidget {
  const ConversationImageGridScreen({super.key});

  @override
  State<ConversationImageGridScreen> createState() =>
      _ConversationImageGridScreenState();
}

class _ConversationImageGridScreenState
    extends State<ConversationImageGridScreen> {
  bool _loaded = false;
  List<_ConversationImage> _images = const <_ConversationImage>[];
  List<_GalleryCell> _cells = const <_GalleryCell>[];
  List<_GalleryRowSpec> _rows = const <_GalleryRowSpec>[];
  final Set<int> _selectedIndices = <int>{};
  bool _selectionMode = false;

  bool get _hasSelection => _selectedIndices.isNotEmpty;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loaded) return;
    _loaded = true;
    _loadConversationImages();
  }

  void _loadConversationImages() {
    final chat = context.read<ChatProvider>();
    final currentSessionId = chat.currentSession?.id;
    final images = <_ConversationImage>[];

    for (final message in chat.messages) {
      if (currentSessionId != null && message.sessionId != currentSessionId) {
        continue;
      }

      for (final attachment in message.attachments ?? const <String>[]) {
        if (attachment.startsWith('data:audio/') ||
            attachment.startsWith('data:application/octet-stream')) {
          continue;
        }

        // 附件主体在 #localPath= 之前是轻量缩略图；只把这些字节交给网格。
        final Uint8List? thumbnailBytes =
            ImagePickerHelper.decodeBase64Image(attachment);
        final localPath =
            ImagePickerHelper.extractResolvedLocalPathFromAttachment(attachment);
        final localFile = localPath == null || localPath.isEmpty
            ? null
            : File(localPath);
        final hasLocalOriginal =
            localFile != null && localFile.existsSync();

        if (thumbnailBytes == null && !hasLocalOriginal) continue;

        // 用分支赋值而不是三元表达式：MemoryImage 是 ImageProvider<MemoryImage>、
        // FileImage 是 ImageProvider<FileImage>，三元表达式对这两个不同类型的
        // provider 推不出 ImageProvider<Object>（会退化成 Object，赋值直接报错）。
        final ImageProvider<Object> thumbnailProvider;
        if (thumbnailBytes != null) {
          thumbnailProvider = MemoryImage(thumbnailBytes);
        } else {
          thumbnailProvider = FileImage(localFile!);
        }
        final ImageProvider<Object> viewerProvider = hasLocalOriginal
            ? FileImage(localFile)
            : thumbnailProvider;

        images.add(
          _ConversationImage(
            createdAt: message.createdAt,
            thumbnailProvider: thumbnailProvider,
            viewerProvider: viewerProvider,
            isLocalOriginal: hasLocalOriginal,
            // 长按保存用：有原图给路径、没有就给手里这份缩略图字节。
            saveSource: GallerySaveSource(
              localPath: hasLocalOriginal ? localPath : null,
              bytes: hasLocalOriginal ? null : thumbnailBytes,
            ),
          ),
        );
      }
    }

    images.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    _images = List<_ConversationImage>.unmodifiable(images);
    _buildGridRows();
  }

  void _buildGridRows() {
    final today = DateUtils.dateOnly(DateTime.now());
    final yesterday = today.subtract(const Duration(days: 1));
    final imagesByDay = <DateTime, List<_IndexedConversationImage>>{};

    for (var index = 0; index < _images.length; index++) {
      final image = _images[index];
      final day = DateUtils.dateOnly(image.createdAt.toLocal());
      imagesByDay.putIfAbsent(day, () => <_IndexedConversationImage>[]).add(
            _IndexedConversationImage(index: index, image: image),
          );
    }

    final days = imagesByDay.keys.toList()..sort((a, b) => b.compareTo(a));
    final cells = <_GalleryCell>[];
    final rows = <_GalleryRowSpec>[];

    for (final day in days) {
      final images = imagesByDay[day]!;
      final headerIndex = cells.length;
      cells.add(_GalleryCell.header(_dateGroupTitle(day, today, yesterday)));
      rows.add(
        _GalleryRowSpec(
          firstChildIndex: headerIndex,
          childCount: 1,
          isHeader: true,
        ),
      );

      for (var start = 0; start < images.length; start += 4) {
        final end = (start + 4 < images.length) ? start + 4 : images.length;
        final firstChildIndex = cells.length;
        for (final image in images.sublist(start, end)) {
          cells.add(_GalleryCell.image(image));
        }
        rows.add(
          _GalleryRowSpec(
            firstChildIndex: firstChildIndex,
            childCount: end - start,
            isHeader: false,
          ),
        );
      }
    }

    _cells = List<_GalleryCell>.unmodifiable(cells);
    _rows = List<_GalleryRowSpec>.unmodifiable(rows);
  }

  String _dateGroupTitle(DateTime day, DateTime today, DateTime yesterday) {
    if (day == today) return '今天';
    if (day == yesterday) return '昨天';
    if (day.year == today.year) return '${day.month}月${day.day}日';
    return '${day.year}年${day.month}月${day.day}日';
  }

  void _openImage(int imageIndex) {
    final images = _images;
    ImageViewerDialog.show(
      context,
      imageProviders: images.map((image) => image.viewerProvider).toList(),
      initialIndex: imageIndex,
      isLocalOriginalByPage:
          images.map((image) => image.isLocalOriginal).toList(),
    );
  }

  /// 保存当前勾选的图片。
  Future<void> _saveSelectedToGallery(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final selected = _selectedIndices.toList()..sort();
    final total = selected.length;
    if (total == 0) return;

    int okOriginal = 0;
    int okThumbnail = 0;
    final List<String> failures = <String>[];

    for (var i = 0; i < total; i++) {
      messenger.showSnackBar(
        SnackBar(
          content: Text('正在保存 ${i + 1}/$total …'),
          duration: const Duration(seconds: 1),
        ),
      );
      final result = await GallerySaver.save(_images[selected[i]].saveSource);
      if (result.ok) {
        if (result.fromOriginal) {
          okOriginal++;
        } else {
          okThumbnail++;
        }
      } else {
        failures.add(result.message ?? '未知原因');
      }
    }

    final String text;
    if (failures.isEmpty) {
      // 全成功：如果里面有缩略图，必须单独说一句，不能笼统说"全部已保存"。
      text = okThumbnail == 0
          ? '已保存 $okOriginal 张到相册（原图）'
          : '已保存 $total 张到相册：$okOriginal 张原图、$okThumbnail 张缩略图（原图已清理）';
    } else {
      text = '保存完成：成功 ${okOriginal + okThumbnail} 张、失败 ${failures.length} 张'
          '（${failures.first}）';
    }
    messenger.showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 4)),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 背景跟主题走（用户 2026-11-27 定）：亮色模式白、暗色模式黑。
    // 之前两处都写死 Colors.black，白天打开像掉进另一个 App。
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color bg = isDark ? Colors.black : Colors.white;
    final Color fg = isDark ? Colors.white : Colors.black87;
    return PopScope(
      // ⚠️ 2026-12-03：用户报「多选时点返回键直接退出网格，应该先退出多选」。
      // 多选是我们自己加的一层状态，返回键应该先收这一层，再退出页面。
      // `canPop: false` + 手动 pop 的组合会吞掉真正的退出，所以这里只在
      // 多选态下拦，其余情况照常返回。
      canPop: !_selectionMode,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_selectionMode) {
          setState(() {
            _selectionMode = false;
            _selectedIndices.clear();
          });
        }
      },
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(
          backgroundColor: bg,
          foregroundColor: fg,
          title: const Text('图片'),
          actions: [
            if (_selectionMode)
              IconButton(
                tooltip: '退出多选',
                icon: const Icon(Icons.close),
                onPressed: () => setState(() {
                  _selectionMode = false;
                  _selectedIndices.clear();
                }),
              ),
          if (_selectionMode && _hasSelection)
            IconButton(
              tooltip: '保存选中图片',
              icon: const Icon(Icons.download_rounded),
              onPressed: () async {
                await _saveSelectedToGallery(context);
                if (mounted) setState(() {
                  _selectionMode = false;
                  _selectedIndices.clear();
                });
              },
            ),
          if (!_selectionMode && _images.isNotEmpty)
            IconButton(
              tooltip: '选择图片',
              icon: const Icon(Icons.checklist_rounded),
              onPressed: () => setState(() => _selectionMode = true),
            ),
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Center(
              child: Text(
                _selectionMode
                    ? '已选 ${_selectedIndices.length}/${_images.length}'
                    : '${_images.length} 张',
                style: TextStyle(
                  color: isDark ? Colors.white70 : Colors.black54,
                  fontSize: 14,
                ),
              ),
            ),
          ),
        ],
      ),
      body: _images.isEmpty
          ? Center(
              child: Text(
                '这个对话还没有图片',
                style: TextStyle(
                  color: isDark ? Colors.white70 : Colors.black54,
                  fontSize: 15,
                ),
              ),
            )
          : GridView.builder(
              padding: const EdgeInsets.fromLTRB(2, 8, 2, 20),
              itemCount: _cells.length,
              gridDelegate: _SectionedGalleryGridDelegate(rows: _rows),
              itemBuilder: (context, index) {
                final cell = _cells[index];
                if (cell.title != null) {
                  return Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 2, top: 4),
                      child: Text(
                        cell.title!,
                        style: TextStyle(
                          color: isDark ? Colors.white70 : Colors.black54,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  );
                }

                final indexedImage = cell.image!;
                final selected = _selectedIndices.contains(indexedImage.index);
                return GestureDetector(
                  onTap: () {
                    if (_selectionMode) {
                      setState(() {
                        if (selected) {
                          _selectedIndices.remove(indexedImage.index);
                        } else {
                          _selectedIndices.add(indexedImage.index);
                        }
                      });
                    } else {
                      _openImage(indexedImage.index);
                    }
                  },
                  onLongPress: () {
                    if (_selectionMode) {
                      setState(() => _selectedIndices.add(indexedImage.index));
                    } else {
                      GallerySaver.showActions(
                        context,
                        indexedImage.image.saveSource,
                      );
                    }
                  },
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: Image(
                      image: indexedImage.image.thumbnailProvider,
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      errorBuilder: (context, error, stackTrace) =>
                          const ColoredBox(
                        color: Color(0xFF202020),
                        child: Center(
                          child: Icon(
                            Icons.broken_image_outlined,
                            color: Colors.white38,
                          ),
                        ),
                      ),
                    ),
                      ),
                      if (selected)
                        Positioned.fill(
                          child: ColoredBox(
                            color: const Color(0xFF0284C7).withValues(alpha: 0.18),
                          ),
                        ),
                      if (_selectionMode)
                        Positioned(
                          top: 6,
                          right: 6,
                          child: Icon(
                            selected
                                ? Icons.check_circle
                                : Icons.radio_button_unchecked,
                            color: selected ? const Color(0xFF0284C7) : Colors.white70,
                            size: 24,
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
      ),
    );
  }
}

class _ConversationImage {
  const _ConversationImage({
    required this.createdAt,
    required this.thumbnailProvider,
    required this.viewerProvider,
    required this.isLocalOriginal,
    required this.saveSource,
  });

  final DateTime createdAt;
  final ImageProvider thumbnailProvider;
  final ImageProvider viewerProvider;
  final bool isLocalOriginal;

  /// 长按保存用的原料（原图路径或缩略图字节）。
  final GallerySaveSource saveSource;
}

class _IndexedConversationImage {
  const _IndexedConversationImage({required this.index, required this.image});

  final int index;
  final _ConversationImage image;
}

class _GalleryCell {
  const _GalleryCell.header(this.title) : image = null;
  const _GalleryCell.image(this.image) : title = null;

  final String? title;
  final _IndexedConversationImage? image;
}

class _GalleryRowSpec {
  const _GalleryRowSpec({
    required this.firstChildIndex,
    required this.childCount,
    required this.isHeader,
  });

  final int firstChildIndex;
  final int childCount;
  final bool isHeader;
}

class _PositionedGalleryRow {
  const _PositionedGalleryRow({
    required this.firstChildIndex,
    required this.childCount,
    required this.isHeader,
    required this.scrollOffset,
    required this.mainAxisExtent,
  });

  final int firstChildIndex;
  final int childCount;
  final bool isHeader;
  final double scrollOffset;
  final double mainAxisExtent;
}

class _SectionedGalleryGridDelegate extends SliverGridDelegate {
  const _SectionedGalleryGridDelegate({required this.rows});

  final List<_GalleryRowSpec> rows;
  static const int _crossAxisCount = 4;
  static const double _spacing = 2;
  static const double _headerExtent = 30;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) {
    final cellExtent =
        (constraints.crossAxisExtent - _spacing * (_crossAxisCount - 1)) /
            _crossAxisCount;
    var scrollOffset = 0.0;
    final positionedRows = <_PositionedGalleryRow>[];

    for (final row in rows) {
      final mainAxisExtent = row.isHeader ? _headerExtent : cellExtent;
      positionedRows.add(
        _PositionedGalleryRow(
          firstChildIndex: row.firstChildIndex,
          childCount: row.childCount,
          isHeader: row.isHeader,
          scrollOffset: scrollOffset,
          mainAxisExtent: mainAxisExtent,
        ),
      );
      scrollOffset += mainAxisExtent + _spacing;
    }

    return _SectionedGalleryGridLayout(
      rows: positionedRows,
      crossAxisExtent: constraints.crossAxisExtent,
      cellExtent: cellExtent,
      spacing: _spacing,
    );
  }

  @override
  bool shouldRelayout(covariant _SectionedGalleryGridDelegate oldDelegate) =>
      !identical(rows, oldDelegate.rows);
}

class _SectionedGalleryGridLayout extends SliverGridLayout {
  const _SectionedGalleryGridLayout({
    required this.rows,
    required this.crossAxisExtent,
    required this.cellExtent,
    required this.spacing,
  });

  final List<_PositionedGalleryRow> rows;
  final double crossAxisExtent;
  final double cellExtent;
  final double spacing;

  _PositionedGalleryRow _rowForChild(int index) {
    var low = 0;
    var high = rows.length - 1;
    while (low <= high) {
      final middle = (low + high) ~/ 2;
      final row = rows[middle];
      if (index < row.firstChildIndex) {
        high = middle - 1;
      } else if (index >= row.firstChildIndex + row.childCount) {
        low = middle + 1;
      } else {
        return row;
      }
    }
    throw RangeError.index(index, rows, 'index');
  }

  int _rowAtOrAfter(double scrollOffset) {
    var low = 0;
    var high = rows.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      final row = rows[middle];
      if (row.scrollOffset + row.mainAxisExtent <= scrollOffset) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low.clamp(0, rows.length - 1).toInt();
  }

  int _rowAtOrBefore(double scrollOffset) {
    var low = 0;
    var high = rows.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (rows[middle].scrollOffset <= scrollOffset) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return (low - 1).clamp(0, rows.length - 1).toInt();
  }

  @override
  int getMinChildIndexForScrollOffset(double scrollOffset) {
    if (rows.isEmpty) return 0;
    return rows[_rowAtOrAfter(scrollOffset)].firstChildIndex;
  }

  @override
  int getMaxChildIndexForScrollOffset(double scrollOffset) {
    if (rows.isEmpty) return 0;
    final row = rows[_rowAtOrBefore(scrollOffset)];
    return row.firstChildIndex + row.childCount - 1;
  }

  @override
  SliverGridGeometry getGeometryForChildIndex(int index) {
    final row = _rowForChild(index);
    final offsetInRow = index - row.firstChildIndex;
    return SliverGridGeometry(
      scrollOffset: row.scrollOffset,
      crossAxisOffset: row.isHeader ? 0 : offsetInRow * (cellExtent + spacing),
      mainAxisExtent: row.mainAxisExtent,
      crossAxisExtent: row.isHeader ? crossAxisExtent : cellExtent,
    );
  }

  @override
  double computeMaxScrollOffset(int childCount) {
    if (childCount <= 0 || rows.isEmpty) return 0;
    final lastRow = rows.last;
    return lastRow.scrollOffset + lastRow.mainAxisExtent;
  }
}

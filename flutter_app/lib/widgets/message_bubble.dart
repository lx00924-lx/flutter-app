import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
// Ticker：流式期间按固定速度匀出文字（见 _CollapsibleMarkdownBodyState）
import 'package:flutter/scheduler.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:provider/provider.dart';
import '../models/chat_message.dart';
import '../providers/chat_provider.dart';
import '../providers/settings_provider.dart';
import '../services/tts_service.dart';
import '../utils/image_picker_helper.dart';
import '../utils/image_size_probe.dart';
import 'app_avatar.dart';
import 'image_viewer_dialog.dart';
import '../screens/agent_execution_detail_screen.dart';
import 'reasoning_view.dart';
import 'text_selection_modal.dart';
import 'voice_message_bubble.dart';
import '../utils/app_colors.dart';
import '../utils/gallery_saver.dart';

class MessageBubble extends StatelessWidget {
  /// 语音气泡的 GlobalKey 表，按「消息id#第几条」索引。
  ///
  /// ⚠️ 为什么是静态表：`MessageBubble` 是 StatelessWidget，在 build 里 `GlobalKey()`
  /// 每次重建都会生成新实例，State 会被整条丢掉。所以 key 必须跨 build 稳定 ——
  /// 存到静态表里、按消息 id 复用。
  /// ⚠️ 为什么不清理：语音消息数量有限，且一条消息的 key 反复用是它的用途本身；
  /// 清早了反而会在长按重播时拿到一个已经失联的 key。
  static final Map<String, GlobalKey<VoiceMessageBubbleState>> _voiceKeys = {};

  static GlobalKey<VoiceMessageBubbleState> _voiceKeyFor(String id) =>
      _voiceKeys.putIfAbsent(id, () => GlobalKey<VoiceMessageBubbleState>());

  final ChatMessage message;

  /// 长按菜单里出不出「重新生成 / 重试」。
  ///
  /// 判断**不在这里做**：它取决于「这条是不是最后一轮」「这一轮是普通模式直连、
  /// 还是 Agent 真在电脑上执行过」「失败是不是确认没派发出去」。规则只放在
  /// `ChatProvider.canRegenerateMessage` 一处，界面只负责显示 —— 免得菜单和真正的
  /// 守卫各写一套、越走越偏。
  final bool canRegenerate;

  /// 是否与上一条同属一个"发送者分组"（同角色连续消息）：
  /// 用来收紧行间距，做出微信/QQ 那种一段一段的观感。
  final bool groupedWithPrev;

  static final Map<String, Uint8List> _attachmentBytesCache = {};
  static final Map<String, ImageProvider> _imageProviderCache = {};

  static bool isAudioAttachment(String att) {
    return att.startsWith('data:audio/');
  }

  static bool isFileAttachment(String att) {
    return att.startsWith('data:application/octet-stream');
  }

  static String getFileNameFromAttachment(String att) {
    try {
      final match = RegExp(r'name=([^;]+)').firstMatch(att);
      if (match != null) {
        return Uri.decodeComponent(match.group(1) ?? '文件');
      }
    } catch (_) {}
    return '文件';
  }

  static Uint8List? _getAttachmentBytes(String base64Str) {
    if (isAudioAttachment(base64Str) || isFileAttachment(base64Str)) return null;
    if (_attachmentBytesCache.containsKey(base64Str)) {
      return _attachmentBytesCache[base64Str];
    }
    final bytes = ImagePickerHelper.decodeBase64Image(base64Str);
    if (bytes != null) {
      if (_attachmentBytesCache.length > 50) {
        _attachmentBytesCache.remove(_attachmentBytesCache.keys.first);
      }
      _attachmentBytesCache[base64Str] = bytes;
    }
    return bytes;
  }

  static ImageProvider? _getImageProvider(String att) {
    final localPath = ImagePickerHelper.extractResolvedLocalPathFromAttachment(att);
    final isLocalFilePresent = localPath != null && localPath.isNotEmpty && File(localPath).existsSync();
    if (isLocalFilePresent) {
      return _imageProviderCache.putIfAbsent(localPath, () => FileImage(File(localPath)));
    }
    final bytes = _getAttachmentBytes(att);
    if (bytes != null) {
      return _imageProviderCache.putIfAbsent(att, () => MemoryImage(bytes));
    }
    return null;
  }

  const MessageBubble({
    super.key,
    required this.message,
    this.canRegenerate = false,
    this.groupedWithPrev = false,
  });

  /// 类似 Windows 右键的就地气泡菜单（弹出：引用、删除、朗读、选取文字、复制）
  void _showContextMenuAt(BuildContext context, Offset tapPosition) {
    FocusManager.instance.primaryFocus?.unfocus();
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;

    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final chat = context.read<ChatProvider>();
    final settings = context.read<SettingsProvider>().settings;

    // 这条消息里有没有语音附件 —— 决定菜单要不要出「重新播放」。
    final hasVoice =
        message.attachments?.any((att) => isAudioAttachment(att)) ?? false;

    // 有没有过程可看：落库的那份，或本轮正在实时收集的那份 —— 跑着的时候
    // agentExecution 还是空的，不能只判断它，否则菜单项会时有时无
    final hasTrace = (message.agentExecution?.timeline.isNotEmpty ?? false) ||
        (message.agentExecution?.steps.isNotEmpty ?? false) ||
        (message.isStreaming && (chat.liveTimeline.isNotEmpty || chat.liveSteps.isNotEmpty));

    showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        tapPosition & const Size(40, 40),
        Offset.zero & overlay.size,
      ),
      elevation: 6,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      color: isDark ? const Color(0xFF1E293B) : Colors.white,
      items: [
        PopupMenuItem<String>(
          value: 'quote',
          height: 40,
          child: Row(
            children: [
              Icon(Icons.reply, size: 18, color: isDark ? Colors.lightBlueAccent : const Color(0xFF0284C7)),
              const SizedBox(width: 10),
              const Text('引用', style: TextStyle(fontSize: 14)),
            ],
          ),
        ),
        // 语音消息才出「重新播放」（用户 2026-11-16 要的）。
        // 它和「朗读」相反：朗读是把文字念出来，这个是把那条语音从头再放一遍。
        if (hasVoice)
          PopupMenuItem<String>(
            value: 'replay',
            height: 40,
            child: Row(
              children: [
                Icon(Icons.replay_rounded, size: 18,
                    color: isDark ? Colors.lightBlueAccent : const Color(0xFF0284C7)),
                const SizedBox(width: 10),
                const Text('重新播放', style: TextStyle(fontSize: 14)),
              ],
            ),
          ),
        // 没有文字就没有可朗读的东西（纯语音、纯图片消息）——
        // 而且点了也不会有反应（TTS 拿不到文本），留着只会让人以为坏了。
        if (message.content.trim().isNotEmpty)
          PopupMenuItem<String>(
            value: 'read',
            height: 40,
            child: Row(
              children: [
                Icon(Icons.volume_up_outlined, size: 18, color: isDark ? Colors.amberAccent : Colors.orange),
                const SizedBox(width: 10),
                const Text('朗读', style: TextStyle(fontSize: 14)),
              ],
            ),
          ),
        if (hasTrace)
          PopupMenuItem<String>(
            value: 'trace',
            height: 40,
            child: Row(
              children: [
                Icon(Icons.account_tree_outlined, size: 18, color: isDark ? Colors.lightBlueAccent : const Color(0xFF0284C7)),
                const SizedBox(width: 10),
                const Text('执行详情', style: TextStyle(fontSize: 14)),
              ],
            ),
          ),
        PopupMenuItem<String>(
          value: 'select',
          height: 40,
          child: Row(
            children: [
              Icon(Icons.format_shapes, size: 18, color: isDark ? Colors.tealAccent : Colors.teal),
              const SizedBox(width: 10),
              const Text('选取文字', style: TextStyle(fontSize: 14)),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: 'copy',
          height: 40,
          child: Row(
            children: [
              Icon(Icons.copy, size: 18, color: isDark ? Colors.greenAccent : Colors.green.shade700),
              const SizedBox(width: 10),
              const Text('复制', style: TextStyle(fontSize: 14)),
            ],
          ),
        ),
        // 「重新生成 / 重试」由 ChatProvider.canRegenerateMessage 统一裁决（见字段注释）。
        //   · 普通模式的回答 → 跟以前一样，最后一轮才有「重新生成」；
        //   · Agent 模式 → 默认没有（任务真在电脑上执行过，重发 = 再执行一次），
        //     只有「确认没派发出去」的失败才有，文案换成「重试」—— 语义是"把一条根本
        //     没送到的任务重发一次"，不是"重新生成答案"。
        if (canRegenerate)
          PopupMenuItem<String>(
            value: 'regenerate',
            height: 40,
            child: Row(
              children: [
                Icon(Icons.refresh_rounded, size: 18, color: isDark ? Colors.cyanAccent : const Color(0xFF0284C7)),
                const SizedBox(width: 10),
                Text(
                  message.neverDispatched ? '重试' : '重新生成',
                  style: const TextStyle(fontSize: 14),
                ),
              ],
            ),
          ),
        const PopupMenuDivider(height: 1),
        PopupMenuItem<String>(
          value: 'delete',
          height: 40,
          child: Row(
            children: const [
              Icon(Icons.delete_outline, size: 18, color: Colors.redAccent),
              SizedBox(width: 10),
              Text('删除', style: TextStyle(fontSize: 14, color: Colors.redAccent)),
            ],
          ),
        ),
      ],
    ).then((selected) {
      FocusManager.instance.primaryFocus?.unfocus();
      if (selected == null) return;
      switch (selected) {
        case 'quote':
          chat.setQuotedMessage(message);
          ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
            const SnackBar(
              content: Text('已引用该消息'),
              duration: Duration(seconds: 1),
            ),
          );
          break;
        case 'replay':
          // 长按菜单在 StatelessWidget 里，拿不到语音气泡的 State ——
          // 所以走上面那张静态 GlobalKey 表（按「消息id#第几条」索引）去调公开的 replay()。
          final voiceState =
              MessageBubble._voiceKeys['${message.id}#0']?.currentState;
          if (voiceState == null) {
            ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
              const SnackBar(
                content: Text('这条语音还没加载出来，稍后再试'),
                duration: Duration(seconds: 2),
              ),
            );
          } else {
            voiceState.replay();
          }
          break;
        case 'read':
          context.read<SettingsProvider>().setAutoSpeakResponse(true);
          TtsService.instance.speak(message.content, settings);
          ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
            const SnackBar(
              content: Text('正在朗读消息...'),
              duration: Duration(seconds: 1),
            ),
          );
          break;
        case 'trace':
          showAgentExecutionDetail(context, message, chat: chat);
          break;
        case 'select':
          FocusManager.instance.primaryFocus?.unfocus();
          showModalBottomSheet(
            context: context,
            isScrollControlled: true,
            backgroundColor: Colors.transparent,
            builder: (ctx) => TextSelectionModal(message: message),
          ).then((_) {
            FocusManager.instance.primaryFocus?.unfocus();
          });
          break;
        case 'copy':
          Clipboard.setData(ClipboardData(text: message.content));
          break;
        case 'regenerate':
          chat.regenerateLatestAssistantMessage(message.id).then((ok) {
            // 点了没反应是最糟的沉默：连不上服务器 / 守卫判定不能重发，都要说一声。
            if (!ok && context.mounted) {
              ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                const SnackBar(
                  content: Text('没能重发：检查网络是否连通（这一轮也可能已经在电脑上执行过，不能再发一次）'),
                  duration: Duration(seconds: 3),
                ),
              );
            }
          });
          break;
        case 'delete':
          _confirmDeleteMessage(context, chat);
          break;
      }
    });
  }

  void _confirmDeleteMessage(BuildContext context, ChatProvider chat) {
    // 隐藏软键盘，避免操作弹窗关闭后键盘自动弹起
    FocusManager.instance.primaryFocus?.unfocus();

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除确认'),
        content: const Text('确定要删除这条消息吗？此操作无法撤销。'),
        actions: [
          TextButton(
            onPressed: () {
              FocusManager.instance.primaryFocus?.unfocus();
              Navigator.pop(ctx);
            },
            child: const Text('取消'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.redAccent,
              foregroundColor: Colors.white,
            ),
            onPressed: () async {
              FocusManager.instance.primaryFocus?.unfocus();
              Navigator.pop(ctx);
              // 删除需要服务器确认：删不掉就什么都别做，并如实说明。
              // 以前是本地先删、推送失败只打日志 —— 结果下次同步又把那条拉回来（复活）。
              final messenger = ScaffoldMessenger.of(context);
              final ok = await chat.deleteMessage(message.id);
              messenger.showSnackBar(
                SnackBar(
                  content: Text(ok ? '已删除该消息' : '删除失败：服务器不在线，请稍后再试'),
                  duration: const Duration(seconds: 2),
                ),
              );
            },
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
  }

  /// 格式化时间（24小时制，根据日期与时段精确拟人化）
  String _formatMessageTime(DateTime dt) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final msgDate = DateTime(dt.year, dt.month, dt.day);
    final diffDays = today.difference(msgDate).inDays;

    final hourStr = dt.hour.toString().padLeft(2, '0');
    final minStr = dt.minute.toString().padLeft(2, '0');
    final timeStr = '$hourStr:$minStr';

    // 判断时段：0-5 凌晨，6-10 早晨，11-13 中午，14-18 下午，19-23 夜晚
    String period;
    final h = dt.hour;
    if (h >= 0 && h < 6) {
      period = '凌晨';
    } else if (h >= 6 && h < 11) {
      period = '早晨';
    } else if (h >= 11 && h < 14) {
      period = '中午';
    } else if (h >= 14 && h < 19) {
      period = '下午';
    } else {
      period = '夜晚';
    }

    if (diffDays == 0) {
      return '$period $timeStr';
    } else if (diffDays == 1) {
      return '昨天 $timeStr';
    } else if (diffDays == 2) {
      return '前天 $timeStr';
    } else if (dt.year == now.year) {
      return '${dt.month}月${dt.day}日 $timeStr';
    } else {
      return '${dt.year}年${dt.month}月${dt.day}日 $timeStr';
    }
  }

  /// 把「原始像素宽高」换算成气泡里实际要占的尺寸。
  ///
  /// 规则必须和 `ConstrainedBox(maxWidth: 240, maxHeight: 220)` + `BoxFit.contain`
  /// 在宽松约束下的表现**完全一致**，否则占位框和真帧尺寸对不上，等于白占：
  /// 按比例缩到框内、小图保持原始尺寸不放大。
  static Size? _reserveSize(Size? intrinsic) {
    if (intrinsic == null) return null;
    final w = intrinsic.width;
    final h = intrinsic.height;
    if (w <= 0 || h <= 0) return null;
    const maxW = 240.0;
    const maxH = 220.0;
    final scale = math.min(1.0, math.min(maxW / w, maxH / h));
    // 至少 1 像素：极端长条（如 4000x20）缩完会不到 1 像素，交给框架量会得到 0
    return Size(math.max(1.0, w * scale), math.max(1.0, h * scale));
  }

  /// 渲染单张图片附件（优先加载本地原图，原图被清理或不存在时优雅回显缩略图并标注状态）
  Widget _buildImageAttachmentWidget(BuildContext context, String att, bool hasImagesOnly, bool isUser) {
    final localPath = ImagePickerHelper.extractResolvedLocalPathFromAttachment(att);
    final isLocalFilePresent = localPath != null && localPath.isNotEmpty && File(localPath).existsSync();
    final imgProvider = _getImageProvider(att);

    if (imgProvider == null) {
      return const SizedBox.shrink();
    }

    // ⚠️ **先把位置占好，再等帧**（2026-11-27 修「翻历史时图片像刚发出来一样弹一下」）。
    //
    // 根因：`Image` 解码是异步的。帧没到之前 `RenderImage` 量出来是 0 高，帧一到
    // 高度才变成按比例算出来的值 —— 在懒加载列表里，这一下高度突变同时造成两件事：
    //   ① 往上翻时每张图都「先空一块、再弹出来」，观感像刚发出去；
    //   ② `maxScrollExtent` 跟着变，首屏那套「跳到底→量差距→再跳」跑完 6 次之后
    //      图片还在陆续撑开，最后就停在离底部差一点的位置（用户说的「没正常拉到底」）。
    // 现在先只读文件头拿原始像素宽高（不解码、不占内存，见 `ImageSizeProbe`），
    // 按同一套「最大 240×220、小图不放大」的规则算出最终尺寸，**帧到达之前就占位**。
    // 探测不出来（格式认不得 / 头被截断）就退回旧行为：宁可偶发跳一次，也不要为了
    // 「一定拿到尺寸」去解码整张图。
    final intrinsic = localPath != null && localPath.isNotEmpty
        ? ImageSizeProbe.fromFile(localPath)
        : ImageSizeProbe.fromBytes(att, _getAttachmentBytes(att));
    final reservedSize = _reserveSize(intrinsic);

    Widget image = Image(
      image: imgProvider,
      fit: BoxFit.contain,
      gaplessPlayback: true,
      // 尺寸已知时框已经占好，这里只补一层淡入 —— 图从无到有不该是硬切。
      // ⚠️ 别在 `frame != null` 时提前 return child：那一帧正好是「图刚出现」，
      //    直接给最终态等于没有淡入。必须让它一直是 AnimatedOpacity，
      //    由 opacity 从 0 走到 1 才有过渡。
      //    同步命中缓存（wasSynchronouslyLoaded）例外：那种情况本来就该立刻可见。
      frameBuilder: (ctx, child, frame, wasSynchronouslyLoaded) {
        if (wasSynchronouslyLoaded) return child;
        return AnimatedOpacity(
          opacity: frame == null ? 0 : 1,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          child: child,
        );
      },
      errorBuilder: (ctx, err, stack) => Container(
        height: 120,
        alignment: Alignment.center,
        child: Icon(Icons.broken_image_outlined, color: AppColors.faint(context), size: 36),
      ),
    );

    if (reservedSize != null) {
      image = SizedBox(
        width: reservedSize.width,
        height: reservedSize.height,
        child: image,
      );
    }

    return GestureDetector(
      // 长按弹出图片操作菜单（2026-11-28 用户改的：长按不再直接存相册）。
      // 长按很容易误触，直接写相册等于把一次手滑变成一次副作用 —— 现在只弹菜单，
      // 真正落盘要再点一下「保存到相册」。
      onLongPress: () {
        final saveBytes =
            isLocalFilePresent ? null : _getAttachmentBytes(att);
        GallerySaver.showActions(
          context,
          GallerySaveSource(
            localPath: isLocalFilePresent ? localPath : null,
            bytes: saveBytes,
          ),
        );
      },
      onTap: () {
        // 连发图片要按附件顺序浏览，来源角标也要随当前页变化，所以同时收集图片和原图状态。
        final imageProviders = <ImageProvider>[];
        final localOriginalFlags = <bool>[];
        var initialIndex = 0;
        for (final candidate in message.attachments ?? const <String>[]) {
          if (isAudioAttachment(candidate) || isFileAttachment(candidate)) {
            continue;
          }
          final candidateProvider = _getImageProvider(candidate);
          if (candidateProvider == null) continue;

          if (candidate == att) initialIndex = imageProviders.length;
          imageProviders.add(candidateProvider);
          final candidatePath = ImagePickerHelper.extractResolvedLocalPathFromAttachment(candidate);
          localOriginalFlags.add(
            candidatePath != null &&
                candidatePath.isNotEmpty &&
                File(candidatePath).existsSync(),
          );
        }
        if (imageProviders.isEmpty) {
          imageProviders.add(imgProvider);
          localOriginalFlags.add(isLocalFilePresent);
        }

        ImageViewerDialog.show(
          context,
          imageProviders: imageProviders,
          initialIndex: initialIndex,
          isLocalOriginal: isLocalFilePresent,
          isLocalOriginalByPage: localOriginalFlags,
        );
      },
      child: Stack(
        children: [
          ClipRRect(
            // 「只有图」时圆角交给气泡统一裁切（气泡已设 clipBehavior），
            // 这里必须是 0 —— 否则两层圆角叠加，交汇处会露出气泡底色（蓝边）。
            // 图文混排时气泡有 14px padding，图片自己带 10 的圆角是合适的。
            borderRadius: hasImagesOnly ? BorderRadius.zero : BorderRadius.circular(10),
            // 缩略图尺寸按原图宽高比自适应（QQ/微信 那种）：
            // 最大 240 x 220，比这更小的图保持原始尺寸、不放大。
            // 不再用 `width: double.infinity` + `BoxFit.cover` —— 那会把横图裁成一条长条；
            // 也不给容器底色 —— 留白处会露出气泡色、看着像一圈蓝边。
            // ⚠️ 2026-11-27 起尺寸不再「等 RenderImage 量出来」：上面 `_reserveSize`
            //    已经按同一套规则算好并写进 SizedBox，这里只是给同一组上限兜底。
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 240, maxHeight: 220),
              child: image,
            ),
          ),
          // 状态标签：**只在手里真有原图时**显示（2026-11-27 改）。
          // 之前一律显示，收到的图本地本来就没有原图文件，于是每张都挂一个
          // 「缩略图」——用户反馈"图片怎么都变缩略图了"，其实是满屏噪声。
          // 「原图」这三个字有价值（说明本机有高清副本），「缩略图」不值得到处贴。
          if (isLocalFilePresent)
            Positioned(
            bottom: 6,
            right: 6,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(0.55),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    isLocalFilePresent ? Icons.hd_outlined : Icons.broken_image_outlined,
                    color: Colors.white70,
                    size: 11,
                  ),
                  const SizedBox(width: 3),
                  Text(
                    isLocalFilePresent ? '原图' : '缩略图',
                    style: const TextStyle(color: Colors.white70, fontSize: 10),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isUser = message.role == MessageRole.user;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    // 2026-12-30：电脑端整条气泡外层套 SelectionArea（见本方法末尾），鼠标可跨段拖动选中
    // 用户文字 / Markdown 正文 / 表格；手机端保持原来的长按菜单，不改变手势。
    final isDesktopPlatform =
        !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);
    // 2026-12-30：气泡只订阅真正影响自己外观的字段。以前 watch 整个 SettingsProvider，
    // 后台刷新在线状态等任何 notify 都会把全部可见气泡重建一遍。
    final bubbleSettings = context.select<SettingsProvider,
        ({double fontSize, String userName, String aiName, Uint8List? userAvatar, Uint8List? aiAvatar})>(
      (sp) => (
        fontSize: sp.settings.chatFontSize.toDouble(),
        userName: sp.settings.userName,
        aiName: sp.settings.aiName,
        userAvatar: sp.userAvatarBytes,
        aiAvatar: sp.aiAvatarBytes,
      ),
    );
    final chat = context.read<ChatProvider>();

    // 执行步骤：已完成的消息用自己那份记录；正在流式的用本轮实时收集的那份
    // （宿主是边跑边推的，agentExecution 要等 done 才有，中间这段时间界面得看得到）。
    // 详情（完整工具参数）与步骤一一对应，供点击展开。
    final liveSteps = message.isStreaming ? chat.liveSteps : const <String>[];
    final liveDetails = message.isStreaming ? chat.liveStepDetails : const <String>[];
    final liveTimeline = message.isStreaming ? chat.liveTimeline : const <Map<String, dynamic>>[];
    final steps = (message.agentExecution?.steps.isNotEmpty ?? false)
        ? message.agentExecution!.steps
        : liveSteps;
    final stepDetails = (message.agentExecution?.stepDetails.isNotEmpty ?? false)
        ? message.agentExecution!.stepDetails
        : liveDetails;
    // 有序时间线（思考/行动/原话交错）：优先用它渲染，旧消息退回步骤列表
    final timeline = (message.agentExecution?.timeline.isNotEmpty ?? false)
        ? message.agentExecution!.timeline
        : liveTimeline;

    final userAvatarBytes = bubbleSettings.userAvatar;
    final aiAvatarBytes = bubbleSettings.aiAvatar;

    final hasImagesOnly = (message.attachments != null &&
        message.attachments!.isNotEmpty &&
        message.attachments!.every((att) => !isAudioAttachment(att) && !isFileAttachment(att)) &&
        message.content.isEmpty &&
        (message.reasoningContent == null || message.reasoningContent!.isEmpty));

    // 纯语音消息（只有语音音频，没有文字/思考/其它附件）同样**不套气泡底**：
    // 理由与纯图消息一致 —— 外面那层气泡只会让"媒体本身"再套一层色，
    // 用户 2026-11-16 的要求是「语音的背景色和图片一样」。
    // 注意：混合消息（语音 + 文字，如语音转写附带的文字）仍然走正常气泡，
    // 因为那时候气泡的底色是给文字的，不是给媒体的。
    final hasVoiceOnly = (message.attachments != null &&
        message.attachments!.isNotEmpty &&
        message.attachments!.every((att) => isAudioAttachment(att)) &&
        message.content.isEmpty &&
        (message.reasoningContent == null || message.reasoningContent!.isEmpty));


    Offset? tapPosition;

    final Widget bubbleWidget = Padding(
      // 分组间距：同一发送者的连续消息贴紧，换人时留出更明显的间隔
      padding: EdgeInsets.fromLTRB(16, groupedWithPrev ? 2 : 8, 16, 4),
      child: Column(
        // 头像移到气泡**上方**单独一行：气泡因此能吃满可用宽度（用户要求：
        // "会话框生成在头像下面，以获取更宽的会话框宽度"）。同一发送者的连续消息
        // 只在分组第一条显示头像，避免每行都多占一行高度。
        crossAxisAlignment: isUser ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          if (!groupedWithPrev)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                // 名字紧挨着头像，但**朝气泡那一侧**：
                //   自己的消息右对齐 → 名字在头像左边
                //   AI 的消息左对齐 → 名字在头像右边
                // 这样读起来是「名字先出现、然后是这个人说的话」。
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: isUser
                    ? [
                        _buildSenderName(bubbleSettings.userName, isDark, isUser: true),
                        const SizedBox(width: 8),
                        _buildAvatar(isUser, userAvatarBytes, aiAvatarBytes, isDark),
                      ]
                    : [
                        _buildAvatar(isUser, userAvatarBytes, aiAvatarBytes, isDark),
                        const SizedBox(width: 8),
                        _buildSenderName(bubbleSettings.aiName, isDark, isUser: false),
                      ],
              ),
            ),
          Row(
            mainAxisAlignment: isUser ? MainAxisAlignment.end : MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (isUser && message.status == 'error')
                Padding(
                  padding: const EdgeInsets.only(right: 6, top: 10),
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    icon: const Icon(Icons.error, color: Colors.redAccent, size: 22),
                    tooltip: '发送失败，点击重新发送',
                    onPressed: () async {
                      final success = await chat.resendMessage(message.id);
                      if (!success && context.mounted) {
                        ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                          const SnackBar(
                            content: Text('网络仍未连接，请检查网络通畅度后重试'),
                            backgroundColor: Colors.redAccent,
                            duration: Duration(seconds: 2),
                          ),
                        );
                      }
                    },
                  ),
                ),
              Flexible(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment:
                      isUser ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                  children: [
                    GestureDetector(
              onTapDown: (details) {
                tapPosition = details.globalPosition;
              },
              onLongPress: () {
                final pos = tapPosition ??
                    Offset(
                      MediaQuery.of(context).size.width / 2,
                      MediaQuery.of(context).size.height / 2,
                    );
                _showContextMenuAt(context, pos);
              },
              // ⚠️ **气泡高度必须平滑增长**。
              //    流式时每 50ms 来一批字：没满一行高度不变、满了就跳一行，
              //    有气泡边框时那个"底边"就会一跳一跳 —— 读起来像打字机在刷新边界。
              //    Gemini 是整页滚动、没有气泡，所以没有这个问题；有气泡就必须补这一步。
              //    `alignment: topLeft` 是关键：默认 center 会让内容上下同时撑开。
              child: AnimatedSize(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOut,
                alignment: Alignment.topLeft,
                // ⚠️ 纯图片消息**不套气泡底**（2026-11-03 用户实测：图片底部露出一条
                //    气泡蓝边，上/左/右都没有 —— 气泡比图片高了约 6dp，露的是 #0284C7）。
                //    与其去追那 6dp 从哪算出来的，不如让纯图消息根本没有"底色"可露。
                //    ⚠️ 2026-11-23 起圆角不再由「整条消息一层」提供，而是**每张图各自一层**
                //    （见下面 hasImagesOnly 分支的注释：多图要能分开看）。
                //    子级 _buildImageAttachmentWidget 在 hasImagesOnly 时自己的圆角仍是 0，
                //    所以圆角始终只有一份来源，不会双重裁切。
                child: hasImagesOnly
                    // ⚠️ 2026-11-23 改：以前整条消息只套**一个** ClipRRect（圆角 16/4），
                    //    多张图直接塞进 Column、没有任何间距 —— 用户实测「一次连发两张
                    //    会拼接到一起，一次发一张不会」。两张图上下贴死、中间接缝是直角，
                    //    只有一个「原图」按钮，看着就是一整块。
                    //    现在改成**每张图各自一层圆角 + 中间 4dp 缝**，它们才是两条独立的图。
                    //    ⚠️ 不能用 Column 的 `spacing:` —— 那是 Flutter 3.27+ 才有的参数，
                    //    这里用 Padding 插缝，任何版本都能跑。
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: message.attachments!
                            .asMap()
                            .entries
                            .map((e) => Padding(
                                  padding: EdgeInsets.only(top: e.key == 0 ? 0 : 4),
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(12),
                                    // 子级在 hasImagesOnly 时自己的圆角是 0，
                                    // 所以圆角只有这一份来源，不会双重裁切。
                                    child: _buildImageAttachmentWidget(
                                      context,
                                      e.value,
                                      hasImagesOnly,
                                      isUser,
                                    ),
                                  ),
                                ))
                            .toList(),
                      )
                    : hasVoiceOnly
                        ? ClipRRect(
                            borderRadius: BorderRadius.only(
                              topLeft: const Radius.circular(16),
                              topRight: const Radius.circular(16),
                              bottomLeft: Radius.circular(isUser ? 16 : 4),
                              bottomRight: Radius.circular(isUser ? 4 : 16),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: message.attachments!
                                  .where((att) => isAudioAttachment(att))
                                  .toList()
                                  .asMap()
                                  .entries
                                  .map((e) => VoiceMessageBubble(
                                        key: _voiceKeyFor('${message.id}#${e.key}'),
                                        audioDataUri: e.value,
                                        isUser: isUser,
                                        bare: true,
                                      ))
                                  .toList(),
                            ),
                          )
                        : Container(
                constraints: BoxConstraints(
                  // 头像已经移到气泡上方单独一行，气泡可以用满宽度（用户要求"更宽"）：
                  // 以前是屏幕宽度的 78%，且还要让出头像那 46px。
                  maxWidth: MediaQuery.of(context).size.width - 44,
                ),
                padding: hasImagesOnly ? EdgeInsets.zero : const EdgeInsets.all(14),
                // ⚠️ 让气泡自己裁切子内容。以前图片自带一层 ClipRRect（圆角 16/10），
                //    和气泡的圆角（16/4）不一致，交汇处会露出气泡底色 ——
                //    用户看到的就是「图片下面有个蓝色的气泡边」。
                //    现在圆角只有一份来源（这个 Container），子内容不再画自己的框。
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: isUser
                      ? const Color(0xFF0284C7)
                      : (isDark ? const Color(0xFF1E293B) : const Color(0xFFFFFFFF)),
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(16),
                    topRight: const Radius.circular(16),
                    bottomLeft: Radius.circular(isUser ? 16 : 4),
                    bottomRight: Radius.circular(isUser ? 4 : 16),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.04),
                      blurRadius: 4,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // 附件渲染 (语音、通用文件、图片)
                    if (message.attachments != null && message.attachments!.isNotEmpty)
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // 1. 语音附件
                          ...message.attachments!
                              .where((att) => isAudioAttachment(att))
                              .toList()
                              .asMap()
                              .entries
                              .map((e) {
                            return Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: VoiceMessageBubble(
                                key: _voiceKeyFor('${message.id}#${e.key}'),
                                audioDataUri: e.value,
                                isUser: isUser,
                              ),
                            );
                          }),
                          // 2. 通用文件附件
                          ...message.attachments!.where((att) => isFileAttachment(att)).map((att) {
                            final fileName = getFileNameFromAttachment(att);
                            return Container(
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              decoration: BoxDecoration(
                                color: isUser
                                    ? Colors.white.withOpacity(0.18)
                                    : (isDark ? const Color(0xFF0F172A) : const Color(0xFFF1F5F9)),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: isUser
                                      ? Colors.white.withOpacity(0.3)
                                      : (isDark ? const Color(0xFF334155) : const Color(0xFFCBD5E1)),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.insert_drive_file_outlined,
                                    size: 20,
                                    color: isUser ? Colors.white : const Color(0xFF0284C7),
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      fileName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                        color: isUser
                                            ? Colors.white
                                            : (isDark ? const Color(0xFFF1F5F9) : const Color(0xFF1E293B)),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          }),
                          // 3. 图片附件 (支持原图优先与清理后缩略图降级回显)
                          ...message.attachments!
                              .where((att) => !isAudioAttachment(att) && !isFileAttachment(att))
                              .map((att) => _buildImageAttachmentWidget(context, att, hasImagesOnly, isUser)),
                          if (!hasImagesOnly && message.content.isNotEmpty)
                            const SizedBox(height: 8),
                        ],
                      ),

                    // 思考链 + 执行步骤（DSH 式：思考/行动按时间交错）
                    if ((message.reasoningContent != null &&
                            message.reasoningContent!.isNotEmpty) ||
                        steps.isNotEmpty ||
                        timeline.isNotEmpty)
                      ReasoningView(
                        reasoningText: message.reasoningContent ?? '',
                        isStreaming: message.isStreaming && message.content.isEmpty,
                        elapsedSeconds: message.elapsedSeconds,
                        steps: steps,
                        stepDetails: stepDetails,
                        timeline: timeline,
                        // 重内容（工具参数/输出）都在「执行详情」页，气泡里只留索引
                        onOpenDetail: (timeline.isNotEmpty || steps.isNotEmpty)
                            ? () => showAgentExecutionDetail(context, message, chat: chat)
                            : null,
                      ),

                    // 正文渲染
                    if (isUser)
                      if (message.content.isNotEmpty)
                        Text(
                          message.content,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: bubbleSettings.fontSize,
                            height: 1.5,
                          ),
                        )
                      else
                        const SizedBox.shrink()
                    else
                      _CollapsibleMarkdownBody(
                        data: message.content.isEmpty && message.isStreaming ? '正在思考中...' : message.content,
                        isDark: isDark,
                        // 流式期间不折叠：内容还在长，折起来反而看不清进度
                        collapsible: !message.isStreaming,
                        // 流式期间也不走 Markdown（半截语法会闪 + O(n²) 重解析）
                        //
                        // ⚠️ 必须**还有正文**才算流式：`streaming` 一开就会套上底部渐隐的
                        //    ShaderMask，而"正在思考中..."那种 7 个字的占位文本只有两行高，
                        //    整段都落在渐变段里 —— 用户看到的是一块发灰、像盖了层白蒙版的字。
                        //    蒙版只属于"正在往外长正文"的那个状态，占位提示不该有。
                        streaming: message.isStreaming && message.content.isNotEmpty,
                        // 气泡底色：折起来时底部渐隐要盖在它上面
                        fadeColor: isDark ? const Color(0xFF1E293B) : Colors.white,
                        builders: {
                          'pre': _CodeBlockBuilder(
                            isDark: isDark,
                            plainText: isDesktopPlatform,
                          ),
                          'table': _ScrollableTableBuilder(
                            isDark: isDark,
                            fontSize: bubbleSettings.fontSize,
                          ),
                        },
                        styleSheet: MarkdownStyleSheet(
                          p: TextStyle(
                            fontSize: bubbleSettings.fontSize,
                            height: 1.62,
                            color: isDark ? const Color(0xFFF1F5F9) : const Color(0xFF0F172A),
                          ),
                          // 标题层级：以前没配，全靠默认值 —— 手机上行距与正文不一致、
                          // 上下也不留白，长回答读起来"糊成一团"。
                          h1: TextStyle(
                            fontSize: bubbleSettings.fontSize + 4,
                            fontWeight: FontWeight.w700,
                            height: 1.4,
                            color: isDark ? const Color(0xFFF8FAFC) : const Color(0xFF0F172A),
                          ),
                          h2: TextStyle(
                            fontSize: bubbleSettings.fontSize + 2,
                            fontWeight: FontWeight.w700,
                            height: 1.4,
                            color: isDark ? const Color(0xFFF8FAFC) : const Color(0xFF0F172A),
                          ),
                          h3: TextStyle(
                            fontSize: bubbleSettings.fontSize + 1,
                            fontWeight: FontWeight.w600,
                            height: 1.4,
                            color: isDark ? const Color(0xFFF8FAFC) : const Color(0xFF0F172A),
                          ),
                          listBullet: TextStyle(
                            fontSize: bubbleSettings.fontSize,
                            height: 1.6,
                            color: isDark ? const Color(0xFFF1F5F9) : const Color(0xFF0F172A),
                          ),
                          // 段间距 / 列表缩进：让多段长回答有呼吸感（聊天阅读体验）
                          blockSpacing: 8,
                          listIndent: 20,
                          blockquotePadding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
                          blockquoteDecoration: BoxDecoration(
                            color: isDark ? const Color(0xFF0F172A) : const Color(0xFFF1F5F9),
                            borderRadius: BorderRadius.circular(6),
                            border: Border(
                              left: BorderSide(
                                color: isDark ? const Color(0xFF38BDF8) : const Color(0xFF0284C7),
                                width: 3,
                              ),
                            ),
                          ),
                          a: TextStyle(
                            color: isDark ? const Color(0xFF38BDF8) : const Color(0xFF0284C7),
                            decoration: TextDecoration.underline,
                          ),
                          code: TextStyle(
                            backgroundColor: isDark ? const Color(0xFF0F172A) : const Color(0xFFF1F5F9),
                            fontFamily: 'monospace',
                            fontSize: (bubbleSettings.fontSize - 2).clamp(11.0, 24.0),
                          ),
                          codeblockPadding: const EdgeInsets.all(10),
                          codeblockDecoration: BoxDecoration(
                            color: isDark ? const Color(0xFF0F172A) : const Color(0xFFF8FAFC),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0),
                            ),
                          ),
                        ),
                      ),
                    // 流式输出时的打字光标：比干巴巴一句"正在思考中..."更像在说话
                    if (!isUser && message.isStreaming) const _TypingCursor(),
                    const SizedBox(height: 6),
                  ],
                ),
              ),
              ),
                    ),
                    // 时间戳移出气泡：透明背景、跟在气泡下方（用户要求）
                    _buildTimeLabel(isDark, isUser),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
    // 2026-12-30：桌面端整条气泡包一层 SelectionArea，鼠标可从第一段拖到下一段，
    // 也能选中表格里的文字（MarkdownBody 自己的 selectable 只能单段选）。
    if (!isDesktopPlatform) return bubbleWidget;
    return SelectionArea(child: bubbleWidget);
  }

  /// 头像（从原来的内联写法抽出来，好和名字并排）。
  Widget _buildAvatar(bool isUser, Uint8List? userAvatarBytes, Uint8List? aiAvatarBytes, bool isDark) {
    return AppAvatar(
      imageBytes: isUser ? userAvatarBytes : aiAvatarBytes,
      radius: 18,
      fallbackIcon: isUser ? Icons.person : Icons.smart_toy_outlined,
      fallbackBgColor: isDark ? const Color(0xFF1E293B) : const Color(0xFFE0F2FE),
      fallbackIconColor: const Color(0xFF0284C7),
    );
  }

  /// 头像旁边的发送者名字（用户 2026-10-24 要求：画红框的位置补上名字）。
  ///
  /// 名字为空时**不占位**（返回 `SizedBox.shrink()` 而不是一个空 Text）——
  /// 否则会留出一段莫名的空白，看起来像对齐错了。
  /// 名字用比正文小一号、更淡的颜色：它是**标识**，不该和内容抢注意力。
  Widget _buildSenderName(String rawName, bool isDark, {required bool isUser}) {
    final name = rawName.trim();
    if (name.isEmpty) return const SizedBox.shrink();
    return Text(
      name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.2,
        color: isDark ? const Color(0xFFCBD5E1) : const Color(0xFF475569),
      ),
    );
  }

  /// 气泡外的时间戳（透明背景，不再是气泡里的一行）——用户要求：
  /// 时间应该在聊天框外面，且不要有任何底色。
  Widget _buildTimeLabel(bool isDark, bool isUser) {
    return Padding(
      padding: const EdgeInsets.only(top: 3, left: 4, right: 4),
      child: Text(
        _formatMessageTime(message.createdAt),
        textAlign: isUser ? TextAlign.right : TextAlign.left,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w500,
          letterSpacing: 0.2,
          // 用户要求：时间戳由灰色改为黑色。亮色模式下用近黑（与正文同色系，
          // 比纯黑更耐看）；暗色模式下纯黑会直接看不见，所以用浅色。
          color: isDark ? const Color(0xFFE2E8F0) : const Color(0xFF111827),
        ),
      ),
    );
  }
}

/// 超长回答先折起来：默认只露前 [collapsedHeight] 像素，底部渐隐 + 一个「展开全文」。
///
/// 各家客户端的常见做法：一屏读不完的长回答不让用户一路滑，想看全文点一下即可。
/// 折叠用"限高 + 裁剪"而不是截断文本，避免把 Markdown 语法从中间切断。
class _CollapsibleMarkdownBody extends StatefulWidget {
  const _CollapsibleMarkdownBody({
    required this.data,
    required this.styleSheet,
    required this.isDark,
    required this.fadeColor,
    this.builders = const {},
    this.collapsible = true,
    this.streaming = false,
  });

  final String data;
  final MarkdownStyleSheet styleSheet;
  final bool isDark;

  /// 气泡底色：折起来时底部渐隐要盖在它上面
  final Color fadeColor;
  final Map<String, MarkdownElementBuilder> builders;
  final bool collapsible;

  /// 正在流式接收 —— **这一路不解析 Markdown，直接显示纯文本**。
  ///
  /// ⚠️ 两个原因，都是实测的：
  /// 1. **半截语法会闪**：吐到 `**加粗` 还没等到收尾的 `**` 时，渲染器会把星号
  ///    原样露出来，下一帧又变粗 —— 看着就是文字在"抖"。
  /// 2. **它是 O(n²)**：每来一个 chunk 都整段重新解析，吐到 500 字时每个 chunk
  ///    都要把 500 字重解析一遍。这台机器是 2 核 4 线程，这是"一卡一卡"的大头，
  ///    比缺渐显动画严重得多。
  /// 收尾（`isStreaming=false`）后自然切回 Markdown，那一次解析是值得的。
  final bool streaming;

  /// 超过这么多字符才折（短回答折起来反而多一次点击）
  static const int threshold = 1200;
  static const double collapsedHeight = 340;

  @override
  State<_CollapsibleMarkdownBody> createState() => _CollapsibleMarkdownBodyState();
}

class _CollapsibleMarkdownBodyState extends State<_CollapsibleMarkdownBody>
    with
        SingleTickerProviderStateMixin,
        AutomaticKeepAliveClientMixin<_CollapsibleMarkdownBody> {
  /// 默认**展开**。
  ///
  /// ⚠️ 曾经是 false —— 超过 1200 字的长回复一生成完就自动折成 340 高，
  ///    用户说「生成完会自动收起消息，影响阅读」。折叠能力保留（按钮还在），
  ///    但默认不替用户做这个决定。
  bool _expanded = true;

  // ───────── 流式期间的「平滑队列」 ─────────
  //
  // 后端是 50ms 一批一批来的，前端**不立刻全放**，而是按固定速度匀出来。
  // 这样不管后端怎么抖，眼睛看到的永远是**匀速流动的一条线**。
  //
  // ⚠️ 这是"本来就应该是一起的"的正解：**分块淡入**（上一版）无论块多小，
  //    视觉上都还是"一批一批"；只有**整段一个 Text + 逐字匀出**才是连续的。
  //    第 3 点参考的是 Gemini 的说法：「前端加一个平滑队列，像挤牙膏一样匀出来」。
  String _shown = '';    // 已经匀出来的（**整段拼在一个 Text 里**，所以天然连续）
  String _pending = '';  // 还没匀出来的
  int _consumed = 0;     // 从 `widget.data` 读到哪个位置了

  /// 收尾中：`isStreaming` 已经变 false，但队列里还有字没吐完。
  ///
  /// ⚠️ 不能直接切 Markdown —— 那会让还没吐出来的字**瞬间全蹦出来**，
  ///    看起来就是"动画被一刀打断"，前功尽弃。
  ///    这里继续用 ticker 把剩下的吐完（最多多花一两百毫秒），再交回 Markdown。
  bool _draining = false;

  /// 上一帧拿到的完整内容。用来判断 `widget.data` 是**增长**还是**被整体换掉**。
  ///
  /// ⚠️ 实测踩到：开头显示占位符 `正在思考中...`，正文一到它不是"接在后面"，
  ///    而是**整段替换**。只看长度增长的话会把游标算错 —— 结果是
  ///    「正在思考中...正在思考中...」后面直接接上正文的中间一段（"供月"和"外"被跳过）。
  String _lastData = '';
  Ticker? _ticker;
  Duration _tickBase = Duration.zero;
  double _emitted = 0;   // 累计"应该吐出多少字"（浮点，避免每帧把零头丢掉）

  /// 出字速度（字符/秒）。
  ///
  /// 90 字/秒 ≈ 每 16ms 一个字，和模型吐字速度同量级：
  /// 太慢会追不上后端（收尾时突然跳一大段），太快就等于没匀（又变成"硬塞"）。
  static const double _charsPerSecond = 90;

  @override
  void initState() {
    super.initState();
    if (widget.streaming) {
      _enqueue(widget.data);
      // ⚠️ 必须记住"已经消费到哪" —— 漏了这一行，下一次 didUpdateWidget 会
      //    把同一份内容**再入队一遍**（实测：占位符"正在思考中..."出现了两次）。
      _consumed = widget.data.length;
      _lastData = widget.data;
      _startTicker();
    }
  }

  @override
  void dispose() {
    _ticker?.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _CollapsibleMarkdownBody old) {
    super.didUpdateWidget(old);
    if (!widget.streaming) {
      if (_pending.isNotEmpty) {
        // 还有字没吐完 → 继续吐（别一刀切），吐完再交回 Markdown
        _draining = true;
        _startTicker();
      } else {
        _finishDrain(notify: false);
      }
      return;
    }
    // ① 内容被整体换掉（占位符 → 正文）：前面吐出来的全作废，从头来
    if (!widget.data.startsWith(_lastData)) {
      _shown = '';
      _pending = '';
      _consumed = 0;
      _emitted = 0;
      _tickBase = Duration.zero;
    }
    _lastData = widget.data;

    // ② 正常增长：只把新到的那截入队
    if (widget.data.length > _consumed) {
      _enqueue(widget.data.substring(_consumed));
      _consumed = widget.data.length;
      _startTicker();
    }
  }

  /// 新到的内容进队列（**不直接显示**）。
  void _enqueue(String fresh) {
    if (fresh.isEmpty) return;
    _pending += fresh;
  }

  void _startTicker() {
    if (_ticker != null) return;
    _tickBase = Duration.zero;
    _emitted = 0;
    _ticker = createTicker(_onTick)..start();
  }

  void _onTick(Duration elapsed) {
    if (_pending.isEmpty) {
      // 队列空了：不重建（省一帧），下次有新内容时重新计时
      _tickBase = Duration.zero;
      _emitted = 0;
      return;
    }
    if (_tickBase == Duration.zero) _tickBase = elapsed;
    final seconds = (elapsed - _tickBase).inMicroseconds / 1000000.0;
    final want = seconds * _charsPerSecond - _emitted;
    if (want < 1) return; // 还没攒够一个字
    var n = want.floor();
    _emitted += n;
    if (n > _pending.length) n = _pending.length;
    setState(() {
      _shown += _pending.substring(0, n);
      _pending = _pending.substring(n);
    });
    if (_pending.isEmpty && !widget.streaming) _finishDrain();
  }

  /// 队列吐空、且已不在流式中 → 清状态，交给 Markdown 整段渲染。
  ///
  /// ⚠️ `notify: false` 用在 `didUpdateWidget` 里 —— 那是在 build 流程中调用的，
  ///    那里 setState 会抛 "setState() or markNeedsBuild() called during build"。
  ///    而 ticker 回调里必须 notify，否则界面停在纯文本、切不回 Markdown。
  void _finishDrain({bool notify = true}) {
    _draining = false;
    _ticker?.stop();
    _ticker?.dispose();
    _ticker = null;
    _shown = '';
    _pending = '';
    _consumed = 0;
    _emitted = 0;
    _tickBase = Duration.zero;
    if (notify && mounted) setState(() {});
  }

  bool get _foldable =>
      widget.collapsible &&
      !widget.streaming &&
      widget.data.length > _CollapsibleMarkdownBody.threshold;

  /// **只有「用户主动收起」这一种状态需要跨越回收继续存在。**
  ///
  /// ⚠️ 2026-11-25 真因：`_expanded` 原本只活在本 State 里，而 `ListView.builder`
  ///    会把滚出缓存区的项**回收重建**。于是「点收起 → 高度骤减 → 列表重排 →
  ///    这一项被回收 → 重建时 `_expanded` 回到默认的 true」，看起来就是
  ///    「点了没收起」。用户给的判据精确印证了这一点：**最新那条消息不犯，
  ///    只有列表中间的老消息才犯** —— 因为最后一项始终在缓存区里，不会被回收。
  ///
  /// 为什么条件是 `!_expanded` 而不是恒为 true：默认就是展开的，展开态丢了也无所谓
  /// （重建后还是展开，视觉一致）；只有折叠态丢了才出 bug。所以只在折叠时保活，
  /// 内存只花在「用户真的收起来的那些消息」上，不会把一个长会话的全部长回复都钉在
  /// 内存里。
  @override
  bool get wantKeepAlive => !_expanded;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    // 流式（或收尾吐字中）：**整段一个 Text**，内容由 ticker 匀速喂进来。
    // ⚠️ 不吃 Markdown：半截语法会闪，而且每帧整段重解析是 O(n²)。
    if (widget.streaming || _draining) {
      final text = (_shown.isEmpty && _pending.isEmpty) ? widget.data : _shown;
      return ShaderMask(
        // **底部渐隐**：越靠下越淡，新出现的字从"淡"过渡到"实"，
        // 看起来就像从底部涌出来、然后慢慢聚焦 —— 这就是"文字渐显"那层质感。
        //
        // ⚠️ 为什么用 ShaderMask 而不是给每个字加动画：
        //    整段是一个 Text，Flutter 没法对其中"某几个字符"单独做透明度动画；
        //    拆成多个 WidgetSpan 才能逐字动画，但那会参与排版、影响换行，
        //    中文长篇下既贵又容易断行错位。渐变蒙版是像素级的，零排版代价。
        shaderCallback: (bounds) => const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFFFFFFFF), Color(0xFFFFFFFF), Color(0x33FFFFFF)],
          stops: [0.0, 0.30, 1.0],
        ).createShader(bounds),
        blendMode: BlendMode.modulate,
        child: MarkdownBody(
          // 生成中也走 Markdown —— 用户要求「输出中的应该和输出完的一样」：
          // 纯文本会把 `# 供月` 原样露出 `#`，和收尾后的标题对不上。
          // 代价是半截语法会闪、整段重解析有开销（用户知情并同意先这样看效果）。
          data: text,
          selectable: false,
          styleSheet: widget.styleSheet,
          builders: widget.builders,
        ),
      );
    }
    final body = MarkdownBody(
      data: widget.data,
      selectable: false,
      styleSheet: widget.styleSheet,
      builders: widget.builders,
    );
    if (!_foldable || _expanded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          body,
          if (_foldable) _toggleButton(expand: false),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Stack(
          children: [
            SizedBox(
              height: _CollapsibleMarkdownBody.collapsedHeight,
              child: ClipRect(
                // MarkdownBody 默认 shrinkWrap；maxHeight 只提供上限，不会固定裁切
                // 视口。让正文按自然高度排版，再由这个 340px 视口统一裁掉下半段。
                child: OverflowBox(
                  alignment: Alignment.topLeft,
                  minHeight: 0,
                  maxHeight: double.infinity,
                  child: body,
                ),
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: 44,
              child: IgnorePointer(
                child: Container(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [widget.fadeColor.withAlpha(0), widget.fadeColor],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        _toggleButton(expand: true),
      ],
    );
  }

  Widget _toggleButton({required bool expand}) {
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          minimumSize: const Size(0, 30),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: () {
          setState(() => _expanded = expand);
          // ListView 可能因消息高度收缩而把滚动范围夹到新边界；切换后保持正文
          // 起始处可见，展开时也从正文开头进入。无需改父级 ListView。
          WidgetsBinding.instance.addPostFrameCallback((_) async {
            if (!mounted) return;
            await Scrollable.ensureVisible(
              context,
              alignment: 0,
              alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
              duration: Duration.zero,
            );
          });
        },
        icon: Icon(expand ? Icons.expand_more : Icons.expand_less, size: 16),
        label: Text(expand ? '展开全文' : '收起', style: const TextStyle(fontSize: 12.5)),
      ),
    );
  }
}

/// 代码块：等宽、灰底、**横向滚动不换行**，右上角一键复制。
///
/// 以前走默认渲染：长命令会被硬换行折断，也没法直接复制。
class _CodeBlockBuilder extends MarkdownElementBuilder {
  _CodeBlockBuilder({required this.isDark, this.plainText = false});

  final bool isDark;
  /// 桌面端整条气泡由 SelectionArea 接管选区；这里用普通 Text，
  /// 避免内嵌 SelectableText 与 SelectionArea 各自维护选区。
  final bool plainText;

  @override
  Widget? visitElementAfter(md.Element element, TextStyle? preferredStyle) {
    return _CodeBlockView(
      code: element.textContent.trimRight(),
      isDark: isDark,
      plainText: plainText,
    );
  }
}

class _CodeBlockView extends StatelessWidget {
  const _CodeBlockView({
    required this.code,
    required this.isDark,
    this.plainText = false,
  });

  final String code;
  final bool isDark;
  final bool plainText;

  @override
  Widget build(BuildContext context) {
    final muted = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final borderColor = isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF0F172A) : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const SizedBox(width: 10),
              Text('代码', style: TextStyle(fontSize: 11, color: muted)),
              const Spacer(),
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () {
                  Clipboard.setData(ClipboardData(text: code));
                  ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                    const SnackBar(content: Text('代码已复制'), duration: Duration(seconds: 1)),
                  );
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.copy_all_outlined, size: 13, color: muted),
                      const SizedBox(width: 4),
                      Text('复制', style: TextStyle(fontSize: 11.5, color: muted)),
                    ],
                  ),
                ),
              ),
            ],
          ),
          Divider(height: 1, thickness: 0.5, color: borderColor),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
            child: Builder(
              builder: (_) {
                final style = TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12.5,
                  height: 1.45,
                  color: isDark ? const Color(0xFFE2E8F0) : const Color(0xFF0F172A),
                );
                return plainText
                    ? Text(code, style: style)
                    : SelectableText(code, style: style);
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 宽表格：整张表套一层**横向滚动**，列多时不再被挤压/溢出屏幕。
///
/// 以前走 Markdown 默认渲染：列一多就挤成一团，长单元格要么折行折得看不懂、
/// 要么直接溢出（用户要求"宽表格横向滚动"）。这里自己把 `table` 元素渲染成
/// 等宽列 + 横向滚动，表头加底色。
class _ScrollableTableBuilder extends MarkdownElementBuilder {
  _ScrollableTableBuilder({required this.isDark, required this.fontSize});

  final bool isDark;
  final double fontSize;

  @override
  Widget? visitElementAfter(md.Element element, TextStyle? preferredStyle) {
    final rows = (element.children ?? const <md.Node>[])
        .whereType<md.Element>()
        .where((e) => e.tag == 'tr')
        .toList();
    if (rows.isEmpty) return null;
    return _ScrollableTable(rows: rows, isDark: isDark, fontSize: fontSize);
  }
}

class _ScrollableTable extends StatelessWidget {
  const _ScrollableTable({required this.rows, required this.isDark, required this.fontSize});

  final List<md.Element> rows;
  final bool isDark;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final borderColor = isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0);
    final headerBg = isDark ? const Color(0xFF16213A) : const Color(0xFFF1F5F9);
    final textColor = isDark ? const Color(0xFFF1F5F9) : const Color(0xFF0F172A);

    // 先按最大列数补齐：Table 要求每一行的格子数一致，缺了会直接抛异常
    final cellRows = <List<md.Element>>[
      for (final row in rows)
        (row.children ?? const <md.Node>[])
            .whereType<md.Element>()
            .where((c) => c.tag == 'td' || c.tag == 'th')
            .toList(),
    ];
    final columnCount = cellRows.fold<int>(0, (max, cells) => cells.length > max ? cells.length : max);
    if (columnCount == 0) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border.all(color: borderColor),
            borderRadius: BorderRadius.circular(8),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Table(
              defaultColumnWidth: const IntrinsicColumnWidth(),
              border: TableBorder.symmetric(inside: BorderSide(color: borderColor, width: 0.6)),
              children: [
                for (var r = 0; r < cellRows.length; r++)
                  TableRow(
                    decoration: r == 0 ? BoxDecoration(color: headerBg) : null,
                    children: [
                      for (var c = 0; c < columnCount; c++)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                          child: Text(
                            c < cellRows[r].length ? cellRows[r][c].textContent.trim() : '',
                            style: TextStyle(
                              fontSize: fontSize - 0.5,
                              height: 1.45,
                              fontWeight: r == 0 ? FontWeight.w600 : FontWeight.normal,
                              color: textColor,
                            ),
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 流式输出中的打字光标（各家大模型客户端的通用提示）。
///
/// 以前正文区只写一句静态的"正在思考中..."，看不出"还在继续输出"还是"卡住了"。
class _TypingCursor extends StatefulWidget {
  const _TypingCursor();

  @override
  State<_TypingCursor> createState() => _TypingCursorState();
}

class _TypingCursorState extends State<_TypingCursor> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 850),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: FadeTransition(
        opacity: Tween<double>(begin: 0.2, end: 1.0).animate(_controller),
        child: Container(
          width: 7,
          height: 14,
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF38BDF8) : const Color(0xFF0284C7),
            borderRadius: BorderRadius.circular(1.5),
          ),
        ),
      ),
    );
  }
}

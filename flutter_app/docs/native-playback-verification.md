# 原生播放交棒验证（C1 阶段 1）

## 链路

1. Dart 第一次调进原生通道（除 `isSupported`）→ `MusicPlaybackService.handoffToDart()`：owner 若为 NATIVE，停原生、位置写盘，返回位置。
2. `updateState` 返回 `{handoffPositionMs, handoffPath}`（`handoffPath` 取自 `NativePlaybackStore.lastPath`）。
3. `MusicNotificationService.sync` 解析返回值 → `onNativeHandoff(path, pos)`。
4. `MusicPlayerProvider.handleNativeHandoff`：
   - 按 `track.path == handoffPath` 找曲目，找不到只记 `[Music][WARN]`，不放；
   - `_busy` 时记入 `_pendingHandoff`，`_playIndex` 收尾时再接；
   - 同一首已加载 → `seek(pos)` + `play()`；否则 `_playIndex(idx, resumeAt: pos)`。
   - 收尾时用户点过的 `_pendingIndex` 优先于交棒。

## 手工验证步骤

| # | 操作 | 期望 |
| --- | --- | --- |
| 1 | 播本地曲到 ~1:00 → 强行停止 App → 点小组件播放 | 原生出声，从约 1:00 接着放 |
| 2 | 接 1，原生放到 ~1:30 → 打开 App | 原生停，Dart 从约 1:30 接着放；日志有 `[Music] 原生交棒` |
| 3 | 接 1，打开 App 后加载期间立刻点另一首 | 放的是点的那首，不被拉回原生那首 |
| 4 | 原生放着时把该文件从曲库删掉 → 打开 App | 不出声，日志有 `交棒的曲目在曲库里找不到` |
| 5 | 只用 Dart 播放（从没交给原生） | 行为与改动前一致，没有交棒日志 |

## 已知限制（阶段 1 接受）

- 冷启动时 `resumeForWidget` 先从 0 放出一瞬，再跳到交棒位置。彻底消除要在开放前先问原生要位置，留到阶段 3。

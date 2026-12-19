# B 缓存合并（第一批：原生 SimpleCache 的统计 / 标签 / 清理 / 上限）

> 2026-12-18 05:3x，在 B 切片与 B 队列之后。**还没真机验，也没做旧缓存迁移 / 删除。**

## 已做

1. `NativeMusicCache` 新增：
   - `snapshot(ctx)` → `Map<cacheKey, cachedBytes>`（只含 `music:` 前缀的 key）。
     Dart 用曲目 `sizeBytes` 比，**字节数 ≥ sizeBytes 才算已缓存**（半首不算）。
   - `totalBytes(ctx)`（`SimpleCache.cacheSpace`）、`clearAll(ctx, keepKey)`、`enforceCap(ctx, capBytes, keepKey)`。
   - `enforceCap` 按每个 key 的 `CacheSpan.lastTouchTimestamp` 最久没用优先整首踢，`keepKey`（正在播放）不删。
   - `DynamicLruEvictor`：把 `LeastRecentlyUsedCacheEvictor` 包一层，`setNativeAuth(cacheCapMb)` 时换阈值，
     **改上限不再要重启进程**（`setNativeAuth` 里调 `NativeMusicCache.onCapChanged`）。
2. 通道：`getNativeMusicCacheSnapshot` / `clearNativeMusicCache` / `enforceNativeMusicCacheCap`
   （Dart 侧在 `MusicNotificationService` 有同名方法；`MainActivity` 的 handoff 白名单也加上了）。
3. Dart（**2026-12-19 起按当前引擎一套，下面这条是现行口径**）：
   - `MusicPlayerProvider.refreshCacheFlags()`：**只读当前引擎** —— Android native 只读原生 SimpleCache 快照生成 `cachedKeys`（不再扫旧 `music_cache`）；Dart 回退才扫旧目录。
     ⚠️ 12-18 第一批曾无条件扫旧目录再叠原生快照（标签实际仍合并两套，和容量 / 清理口径矛盾）；12-19 23:5x 修掉：native 下不扫旧目录。
   - `MusicPlayerProvider.totalMusicCacheBytes()`：只算当前引擎（native 只算原生 SimpleCache；Dart 回退只算旧 `music_cache`）。
   - `_enforceCacheCap()`：只压当前引擎 —— native 只调原生 `enforceNativeMusicCacheCap`（带当前云歌 key），旧 `music_cache` 保留不动；Dart 回退才压旧缓存。
   - 原生引擎换到新曲目时（`_onEngineSnapshot` 里每首一次）延迟 5 秒 `refreshCacheFlags()`，已缓存标签会更新。
   - 设置页「音乐缓存」统计走 `player.totalMusicCacheBytes()`；「清理缓存」只清当前引擎（native 只清原生、保留当前曲目；Dart 回退清旧 Dart）。
4. 契约测试 `native_cloud_contract_test.dart` 增加 3 个头 + 3 个 Kotlin 函数的跨语言检查。

## 还没做 / 要注意

- **两套物理存储还在**：Dart `music_cache`（Dart/just_audio 回退用）和 `native_music_cache`（原生引擎用）。
  这第一批只是让可见的统计 / 标签 / 清理 / 上限都同时照顾到两边；真正的「单一 owner」要等原生成为默认、
  Dart 回退退场后删旧 `music_cache` 才算完成。
- **旧缓存迁移 / 删除要用户拍板**：本次没有移动、没有删除旧 `music_cache` 的任何文件。
- `downloadToMusicFolder()`（把旧缓存拷到系统音乐目录；目前 UI 没用它）还只看旧 `music_cache`；原生缓存导出未做。
- `MusicCacheService.isCached()` / `cachedPathOf()` 仍是旧缓存口径（只服务 Dart 回退）；UI 的 `provider.isCached()` 按当前引擎（native 只认原生快照）。
- 原生缓存「完整度」只按 `cachedBytes >= sizeBytes` 判；若服务端 size 缺失 / 为 0 就永远不标已缓存（宁可保守）。
- 以上编译过（`flutter build apk --release`、`flutter analyze` 0 error、`flutter test` 全过），**这一批还没模拟器 / 真机跑过 UI**。
- 2026-12-19：用户决定目前先按原生，Dart 回退与旧 `music_cache` 先保留、不删。随后同一批改成按当前引擎：native 默认下缓存上限 / 设置页统计 / 已缓存标签 / 清理缓存都只认原生 SimpleCache；旧 `music_cache` 不计入配额，也不会被后台淘汰或清理，等用户决定删时再提醒。

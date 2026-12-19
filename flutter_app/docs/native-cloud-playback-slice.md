# 原生云歌纵向切片（B 方案，2026-12-18）

> 目标：先验证「**一首**云歌在 Android 原生引擎里能自己取票 → 播放 → 缓存 → 重取票 → 强停续播」。
> 这一步**不碰队列、不碰 Windows、不改 Dart 旧缓存标签**。Windows 保持 just_audio。

## 这一版做了什么

1. **登录态交给原生（只交换票需要的）**
   - Dart `MusicPlayerProvider._applySettings()` → `MusicNotificationService.setNativeAuth()` →
     `NativePlaybackStore` 的 `auth_*` 字段（SharedPreferences，`commit()`）。
   - 字段：`userId`（= 设置里的 `loginAccount`）、`clientSessionId`、`baseUrl`、`deviceType`、`cacheCapMb`。
   - **不传密码**。退出登录 / 换账号时 `_applySettings()` 会再推一次（空值即清空）。
   - 服务器地址用 `AppConfig.normalizedServerBaseUrl`（手机包是 `http://104.168.30.71:16000`）。

2. **原生自己换票**：`NativeCloudTicket.fetch(ctx, serverId)`
   - `GET {base}/api/music/list?userId=...`，带 `x-user-id` / `x-client-session-id` / `x-device-type` 三个头。
   - 从返回的 `tracks[]` 里找 `id == serverId`，取 `streamUrl`（相对路径拼 base）、`sha256`、`ticketExpiresAt`。
   - 服务端每次 list 都会给这张票重签 6 小时。失败会抛带人话的异常（401 → 登录凭证失效；列表里没这首 → 已不在曲库）。

3. **原生播放**：`MusicPlaybackService.engineStartCloud(...)` → 后台线程换票 →
   `LxNativePlayer.playCloud(...)`
   - 用 `DefaultMediaSourceFactory(CacheDataSource.Factory)` 建 `MediaSource`，`player.setMediaSource(source, startMs)`。
   - 缓存是 **Media3 SimpleCache**：`{filesDir}/native_music_cache`；
     `LeastRecentlyUsedCacheEvictor(cacheCapMb 或 100GB 当 0=不限)`。
   - **缓存键 = `music:<sha256|serverId>`**（`MediaItem.Builder.setCustomCacheKey`）。
     不能拿 URL 当 key：URL 带一次性票，每次换票都变，等于永远 cache miss。
   - `CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR`：缓存读坏不拖死播放。

4. **强停续播**：`NativePlaybackStore.saveCloudTrack(...)` 写 `last_server_id` / `last_sha256` /
   `last_track_id` / `last_title` / `last_artist`，`last_path` 留空。
   - 强停后小组件点播放 → `startNativePlayback()` 看到 `tracksJson == null && lastServerId != ""`
     → 走 `startCloudPlayback()`（重新换票）→ 从 `last_position_ms` 接着放。
   - 切回本地曲目时 `engineStart()` 会 `clearCloud()`，避免把本地歌误当云歌。

5. **票过期重取**：`LxNativePlayer.onPlayerError` 沿 cause 链找
   `HttpDataSource.InvalidResponseCodeException`，401/403 才回调 `onTicketExpired()`；
   服务重新换票并 `playCloud(... startMs = 当前 position)` **重试一次**；再失败 → `onEngineError`。
   其它错误不自动恢复（用户定过：不要自动恢复/跳过）。

6. **失败要看得见**：`MusicNotificationBridge.sendEngineError` → Dart `onEngineError` →
   `MusicPlayerProvider._onNativeEngineError` 写 `_error` 并 `notifyListeners()`。
   App 不在时（widget 强停路径）失败退回 `launchAppForPlay`。

7. **切回 Dart 的补丁**：云歌没有本地 path，原 handoff 的 `handoffPath` 是空串，Dart 按 path 找不到它。
   `switchEngine('dart')` 里若原曲是云端，切完模式后由 Dart `_playIndex(index, resumeAt: 旧位置)` 重新加载。

## 这一版没做（下一步）

- **队列**：云歌没有进原生队列（`setQueue` 仍然只认本地文件）。native 引擎下点云歌 = 单曲，下一首/上一首不包含它；
  本地队列的行为没动。要铺开得把 `queue_json` 扩成可带云歌条目 + 每首重新换票。
- **缓存合并**：Dart 的 `music_cache/`（LockCachingAudioSource 的整文件缓存）还在；
  原生这套是 `native_music_cache/`。**「已缓存」标签、缓存大小、清理、上限还没切到原生这一套**。
  等切片真机通过后，需要定「旧缓存保留/迁移/清空」再合并成一个 owner。
- **云端封面**：原生云歌目前没有封面（`artPath = null` → 通知/小组件重画但没有图）。
  下一步走服务端 `/api/music/:id/cover` 拿图。
- **切 native 引擎**：当前仍要求当前曲是本地曲（原限制没改）；切片路径是：先本地曲切 native → 再点云歌。
- **改缓存上限**：`SimpleCache` 的 evictor 上限在第一次创建时定；之后改 `musicCacheCapMb` 不会立刻生效（重启进程才会）。
- **随机 / 循环 / 歌词**：云歌切片只保证出声/暂停/进度；其余沿用 Dart 快照驱动，未在真机验。

## 真机验收（待做，设备不在线）

| # | 操作 | 期望 / 日志 |
| --- | --- | --- |
| 1 | 登录 → 选一首本地曲 → 设置里切「原生播放引擎」 | 原流程成功，不触发 3 秒回滚 |
| 2 | 点一首云端曲目 | `[Music] 原生云歌: serverId=... @0ms cacheKey=music:...`；出声 |
| 3 | 看 `adb logcat` + `files/native_music_cache` | 出现该 key 的缓存文件；播完后再点同曲不再大量走网络 |
| 4 | 强停 App → 点小组件播放 | `owner=NATIVE (cloud)`；从上次位置继续，不拉起 App |
| 5 | 播云歌时切回 Dart 引擎 | Dart 从同一位置继续（不静音） |
| 6 | 构造过期票（需要临时把 TTL 改短或手工签一张过期票） | 401/403 → `云歌票据失效，重新换票重试` → 能继续播 |
| 7 | 断网后点云歌 | 明确错误（`换票失败：网络错误...`），不是「点了没反应」 |

> 已做：`flutter analyze` 0 error（只有原有 warning）、`flutter test` 193 项通过、
> `flutter build apk --release` 成功（94.3 MB，CN=test）。
> **真机行为还没验**（手机没插，adb devices 空）。

## 2026-12-18 03:xx 模拟器验证（Pixel_9_Pro_XL，Android 37，x86_64）

> 环境：debug APK（`SERVER_BASE_URL=http://10.0.2.2:3000`），用 `run-as` 往
> `shared_prefs/lx_native_playback.xml` 注入登录态与 `last_*`，用
> `run-as com.lx.app am start-foreground-service` 起服务。
> ⚠️ **不是**真机、**不是**小组件 PendingIntent；用的是账号 123 的 mobile 槽位
> 现有 `clientSessionId`（只读用，没登录、没改槽位）。

| 项 | 结果 |
| --- | --- |
| 取票 | 日志 `NativeCloudTicket: 取票成功 track=37afbd7f...`；本地中继 `/api/music/list` 200 |
| 播放 | ExoPlayer 1.4.1 init → MediaSession `state=PLAYING(3)`，MediaCodec 起 |
| 缓存 | `files/native_music_cache/6/...v3.exo` 涨到 3,410,704 B；重进时日志 `cached=3410704B` |
| 强停续播 | `am force-stop`（pid 空）→ 重开 MainActivity 让 UID 到 TOP → **不带 cloud_start** 起服务 → 日志 `原生云歌: ... @173262ms ... cached=3410704B` → PLAYING，position=173262 |
| 403 重试 | 本地假服务器回 403：`云歌票据失效，重新换票重试 @0ms` → 第二次 list → 又 403 → `云歌播放失败：播放地址已过期，重新换票后仍失败`；服务器日志 list 被请求 2 次 |
| 未验 | 断网提示、Dart `setNativeAuth` 真链路（prefs 是手写注入）、UI「已缓存」标签、切回 Dart、小组件 PendingIntent 那条真实强停入口 |

**结论**：最小纵向链路的原生部分在模拟器上走通（取票 → 播放 → 缓存 → 403 重试 → 强停后续播）。
**真机仍没插，真机行为待验。**

## 2026-12-18 05:1x 模拟器验证：B 队列（云歌进原生队列，`03a323c`）

环境同上（debug APK，`10.0.2.2:3000`，手写 prefs，**不是真机**）。手造一个 3 条混合队列：
`[local:test1（本地文件）, server:1f733…（云歌）, local:test2（同一个本地文件）]`，
用 `run-as am start-foreground-service --es tracks_json '…'` 启动。

| 项 | 结果 |
| --- | --- |
| 混合队列起播 | 日志 `原生队列 3 首，从第 0 首 @0ms`；MediaSession description=本地测试曲 |
| next：本地 → 云歌 | 广播 `com.lx.app.music.CONTROL`（command=next）→ prefs `queue_index=1`、`last_track_id=server:1f733…`、`last_server_id=1f733…`；description 变成「本兮 - 想要陪你一起旅行」，PLAYING；缓存出现新目录并增长 |
| next：云歌 → 本地 | 再 next → index=2、`last_track_id=local:test2`、**`last_server_id` 清空**；description=本地测试曲2，PLAYING |
| 强停后从 queue_json 重建 | `am force-stop` → 重开 MainActivity → 只 `ACTION_NATIVE_PLAY`（不带 tracks_json）→ `原生队列 3 首，从第 2 首 @16391ms`；PLAYING |
| 恢复后 previous 进云歌 | 广播 previous → index=1、`last_server_id=1f733…`，description=云歌，PLAYING |
| 队列内 403 只换当前条 | 把 queue_json 的云歌 URL 改成假 403、`auth_base_url` 指到假服务器并清掉 `native_music_cache` → `ERROR_CODE_IO_BAD_HTTP_STATUS` → `云歌票据失效，重新换票重试 @60733ms` → `原生队列 3 首，从第 1 首` → `云歌换票后继续: serverId=…` → 再 403 → `云歌播放失败：播放地址已过期，重新换票后仍失败`；假服务器 list 被请求 **1 次**（=只重试一次） |
| 备注 | 模拟器刚重启后的首次启动出现过一次 `Timeout executing service`（onStartCommand 20s 超时），之后日志仍打 `原生队列 3 首` 且 PLAYING；后面几次强停重启没再出现。真机需留意冷启动 main-thread 耗时。shuffle / repeat 与云歌的组合没单独验。 |

**结论**：B 队列的原生主链路在模拟器上走通：混合队列、next/prev 跨本地与云歌、云歌缓存、换歌时 lastServerId 清/设、强停后从 queue_json 恢复、队列内 403 只换当前条目且只重试一次。
**未验**：真机、Dart `_nativeQueueTracks` 的真实调用路径（本次队列 JSON 是手写的）、UI 的歌单/队列语义、从云歌直接切 native、shuffle/repeat 跨云歌。

## 2026-12-18 06:3x 原生云歌封面（`4993aa2`，编译过，未真机）

- 新增 `NativeCloudCover`：走 `GET /api/music/:id/cover?userId=…`，带 `x-user-id` / `x-client-session-id` / `x-device-type`；
  200 → 压成 ≤512 的 JPEG（通知栏 / 小组件的 Binder ~1MB 约束）；404 写 `.none` 负缓存；断网 / 5xx 不记负缓存。
- 与 Dart `MusicCoverCache` 共用落盘目录 `<filesDir>/music_covers/`（Dart 老封面文件直接复用；原生写的 `.png` 实际是 JPEG 字节，解码看内容不看扩展名）。
- `LxNativePlayer.onMediaItemTransition`：`isRemote` 时 `artPath=null` 后调 `loadCloudArtwork(serverId, mediaId)`；后台取，
  回主线程核对 `currentMediaItem.mediaId` 才写 `MusicNotificationBridge.artwork` + `MusicWidgetProviderBase.pushArtFromNative` + `onStateChanged()`。
- 注意：这一条只是**原生云歌**的封面；Dart 引擎的封面仍走 `MusicCoverCache`，同一个文件被两边共享。
- **未验**：真机 / 模拟器实际通知栏 / 小组件封面；404 负缓存；断网重试。

### 07:4x 模拟器实测（封面）

- 环境同上（debug APK `4993aa2`）；这轮 `10.0.2.2:3000` 连不上 relay，改用
  `adb reverse tcp:3000 tcp:3000` + `http://127.0.0.1:3000`（纯测试环境问题）。
- 播云歌 `738b0aa2…`（Awich - Frontiers）→ `files/music_covers/738b…png` 129,755 字节出现；
  `dumpsys notification --noredact` 的 `android.largeIcon=Icon(typ=BITMAP size=144x144)` → 通知栏拿到了封面。
- 冷启首次 `onStartCommand` 又一次 20s `Timeout executing service`（模拟器冷启动慢；之后仍 `原生队列 1 首`、owner=NATIVE、PLAYING）。
  **真机要留意首帧耗时**。
- 还没验：小组件封面（没看 HomeWidget SP 的图）、404 `.none` 负缓存、断网重试（本轮 `NativeCloudCover` 先失败于 connect、未写 `.none`，重试由下一次曲目加载触发）。

## 2026-12-18 15:40–16:07 V30 真机验证（账号 123）

设备 `LGH93008c273f8`（joan，Android 11）；APK 从 `http://104.168.30.71:16000` 取数。先装含 `28804d5` 的包，15:50 再装 `1d375d8`；`23ab14d` 的包 21:51 构建，22:17:54 补装并验过。

### 真机中发现并修掉的三处

| 提交 | 现象 / 根因 | 状态 |
| --- | --- | --- |
| `28804d5` | 切号后按返回直接退回桌面。`LoginScreen` 登录成功仍 `pushReplacement(ChatScreen)`（主界面改成 HomeScreen 前的旧写法），栈里只剩聊天页。改为回 `HomeScreen`。 | 真机过：15:40 启动落主界面；主界面→对话→返回→主界面。 |
| `1d375d8` | 账号 123 点云歌弹「切歌失败：原生播放引擎没有响应」。`MainActivity.engineStart` 只按 `path.isBlank()` 拒收；B 队列的云歌 path 本就为空，字段在 `tracksJson` 里（url/serverId/sha256）。改成 path 与 tracksJson 都空才拒。 | 真机过（下）。 |
| `23ab14d` | Dart 播云歌时打开原生引擎，3 秒后「原生引擎启动失败，切回 Dart」。`setQueue` 首次推快照时 owner 还是 DART，随后才 `setOwner(NATIVE)`；云歌缓冲超过 3 秒，等不到下一帧 owner=NATIVE。`setOwner` 后立刻 `announceOwnerNow()` 补推一帧。 | **真机过**：22:17:54 安装；Dart 播《张杰 - 这，就是爱》@62866ms 时开原生 → `原生队列 218 首，从第 111 首 @62866ms` → 紧接 `owner=NATIVE` 快照，无 3 秒回滚；6 秒后 `engine_mode=native` / `owner=NATIVE`，位置 92849→95854（3 秒 +3005），MediaSession PLAYING 同曲，设置开关已开。 |

### `1d375d8` 后的真机通过项

| 项 | 实测 |
| --- | --- |
| 云歌起播 | 点「自予 - 变调甜蜜Falling_Love的爱」→ `LxNativePlayer: 原生队列 218 首，从第 108 首 @0ms`；MediaSession `state=3`，description 对；SP `last_server_id=686134…`、`queue_index=108`；位置 67983→70982（3 秒） |
| 跨云歌 ↔ 本地 | `cmd media_session dispatch previous` → `queue_index=107`、`last_server_id` 清空，description=希望有羽毛和翅膀（本地）；再 `next` → 回 108、`last_server_id` 设回 686134… |
| 自动续播 | 播完自动 108→109（周笔畅）→110（张杰 - 夜空中最亮的星 (Live)）；`last_server_id` 跟着换 |
| 缓存合并 / 已缓存标签 | 首曲 206.47s / 26,132,843 B FLAC 播完后，列表首行出现「已缓存」；设置页「音乐缓存 50.4 MB」（之前 0.0），`native_music_cache` 34,832 KB；原生与旧 Dart 缓存都计入 |
| 清缓存 | 设置 → 清理缓存，确认框写约 50.4 MB → 清完显示 15.0 MB（保留正在播的《张杰》）；MediaSession 仍 PLAYING |
| 云歌封面（复用共享文件） | `dumpsys notification --noredact`：自予、张杰两首均 `android.largeIcon=Icon(typ=BITMAP size=512x512)`。`files/music_covers/` 的 5 个 png 是 15:40 Dart 拉列表时已写好的；本轮证明原生读共享封面并显示，**没验冷文件缺失时原生自己下载**（模拟器已验过） |
| 强停后 queue_json 恢复 | 停在 120480ms → `am force-stop com.lx.app` → `su -c am start-foreground-service -n com.lx.app/.MusicPlaybackService -a com.lx.app.music.NATIVE_PLAY`（不带 extras）→ `原生队列 218 首，从第 110 首 @120480ms`、owner=NATIVE、MediaSession PLAYING 同曲。**不是小组件 PendingIntent**（没点桌面小组件） |
| 原生 → Dart | 设置关掉原生引擎 → `engine_mode=dart`、owner=DART，MediaSession PLAYING 同曲；之后自动续到 111（张杰 - 这，就是爱）@11209ms。**通过** |

### 23:57–00:01 小组件 PendingIntent 真机补验（通过）

- V30 原来没有绑定小组件。MIUI 的入口是：长按桌面 → **添加小部件** → **全部应用** → 滑到底部 **安卓小部件** → 再往下滑到 **LxAI** 分组。这里有 4 个：`音乐（4×1）`、`音乐（2×1 迷你）`、`音乐（2×2 方形）`、`音乐（4×2 大号）`。23:57 已把 4×1 加到 V30 桌面。
- `am force-stop com.lx.app` 后点小组件播放键（PendingIntent）→ 日志 `owner=NATIVE 但原生播放器不在，命令 toggle 走兜底` → `原生队列 218 首，从第 113 首 @99281ms` → owner=NATIVE；5 秒后 `last_position_ms=103186`，MediaSession PLAYING，`mResumedActivity` 仍是 `com.miui.home/.launcher.Launcher`（没打开 App）。
- 再点小组件「下一首」→ `queue_index=114`、`last_title=澤田空海理 - us feat. ゆきな`、@1001ms；随后 pause 停在 36,238ms。**「小组件 PendingIntent 入口」真机过**。

### 这轮未验

- 改缓存上限（128 MB→别的值）、真 403 换票、断网提示、shuffle/repeat 跨云歌、无缓存时原生下载封面。

### 2026-12-19 默认播放引擎切 native（用户拍板）

- 用户决定：目前先按原生，Dart 以后要不要删再提醒他。
- `NativePlaybackStore.ENGINE_DEFAULT` 从 `ENGINE_DART` 改为 `ENGINE_NATIVE`；Dart 端 `_engineMode` 初始占位同步改 `'native'`。只影响从未写过 `engine_mode` 的安装，用户亲手切过 Dart 的保持 `dart`。设置里的开关继续保留。
- Dart 回退和旧 `music_cache` 暂不删。随后同一批把缓存口径接到当前引擎：native 默认下 `musicCacheCapMb` 的 128MB、设置页「音乐缓存」统计、「已缓存」标签和「清理缓存」都只认原生 SimpleCache。旧 Dart `music_cache` 仍在磁盘上，不参与配额、不会被后台淘汰或清理，等用户以后决定删。

### 2026-12-19 01:0x–01:37 真机收尾（V30 账号 123，原生默认）

- **缓存上限实际淘汰**：设置上限先改为「不限」，经小组件继续播，原生 `du` 到 132,312KB（超过 128MiB=131,072KB）；设置回 128MB 后立即触发：
  `NativeMusicCache: 超限淘汰缓存 15615517B，当前 124088602B，上限 134217728B`；随后 `du` 125,316KB、设置页只显示原生 118.x MB。旧 Dart `music_cache` 74,520KB 全程未动。
- **冷封面文件原生自取**：把当时云歌 `818ee9580a7c41318b0b2ef2512af413.png` 的共享封面（449,746B）移成 `.bak` → `am force-stop` → 点桌面小组件播放 → 01:13 出现新 `818e….png` **75,610B**（原生缩放后 JPEG）；`原生队列 218 首，从第 115 首 @76702ms`、owner=NATIVE。测试后删除该 .bak；误移的 `05cf…png.bak` 已原样恢复。
- **shuffle 跨云歌**：小组件上打开随机 → `queue_shuffle=true` → 点下一首：从 index 115《雨宮天…》跳到 **111《张杰 - 这，就是爱》**（云歌），`last_server_id` 跟着换，位置 44100→45416、MediaSession PLAYING；随后关回 false。
- **repeat 模式切换 + 自然曲尾**：同一首云歌播放中，小组件循环键 `all → one → off → all` 全部落盘生效。① repeat one：把 294.56s 的《张杰 - 这，就是爱》(index111) 放在 @291,000ms 起播，位置到 **293,907ms → 354ms** 回到同一首，index 仍 111、标题不变；② repeat all：把队尾 index217《Awich - Frontiers》(156.11s) 放在 @153,000ms 起播，**155,912ms → 692ms 自动绕回 index0《下雨天》**，`last_server_id` 清空并继续到 3,693ms。测试后恢复备份，最终 paused @40,891ms（index111, repeat all, shuffle false）。
- **断网（发现缺口并修掉）**：01:19 在旧包上断网后点未缓存云歌，ExoPlayer 报 `ERROR_CODE_IO_NETWORK_CONNECTION_FAILED`，但旧 `onPlayerError` 只 `publish()` 一个暂停态、没有 UI 错误（owner 还是 NATIVE）。修复 `9019986`：`LxNativePlayer` 新增 `onPlaybackError` 回调；401/403 继续走换票重试，其它错映射成可读原因交给 `MusicPlaybackService.onNativePlaybackError → failCloudPlayback`，且 `startNativePlayback` 的每条入口都更新 `cloudFromDart`。01:29:38 装入新包。01:33 在 App 云端列表开着时开飞行模式，点未缓存的《周笔畅 - 大家一起喜羊羊》→ 服务日志 `云歌播放失败：网络连接失败，请检查网络后重试` → Flutter `[Music][WARN] 原生引擎错误: 网络连接失败，请检查网络后重试` → 音乐页顶部红条显示 **「网络连接失败，请检查网络后重试」**，owner=NONE。
- **真 403 自动换票**：用本机主密钥签一张 `exp` 已过 60 秒的票据放进 queue_json 的 index 109（《周笔畅 - 大家一起喜羊羊》），并先向真实中继验证该 URL 返回 403。`am force-stop` 后由 `ACTION_NATIVE_PLAY` 冷启原生：`原生队列 218 首，从第 109 首 @0ms` → ExoPlayer `InvalidResponseCodeException: Response code: 403` → `云歌票据失效，重新换票重试 @0ms` → 重新 `原生队列 218 首，从第 109 首 @0ms` → owner=NATIVE / MediaSession PLAYING，位置随后到 38,998ms。**通过**。测试后已恢复测试前备份 prefs（sha256 核对一致）并重新起播。

### 2026-12-19 21:46–22:04 原生歌词接管（第 9 块收口）

- 代码 `1a9af94` + 编译修正 `b11f7fa`；APK 21:46:54 / 98,881,656 B / SHA256 `52DAAE12C77160B064936B3547C291630ED22B3FD13F97C4092285452858CCFC`，21:47:39 覆盖装 V30（首装时间仍是 2026-11-03 23:23:33）。
- 新增 `NativeLyrics.kt`：`NativeLyricsParser` 按 Dart `parse` 同口径解析（多时间标签、逐字标签、offset）；`NativeLyricsLoader` 读本地同名 `.lrc`、手动路径和云歌共享缓存，云歌缺缓存时用同一登录态 `GET /api/music/:id/lyrics` 并写回 `files/music_cache/lyrics_<serverId>.lrc`；`NativeLyricsController` 随播放位置算当前/下一句。`NativeLyricsSettings` 存原生可读的歌词设置镜像（小组件歌词开关、桌面歌词开关、字号、颜色、本地手动歌词路径）。
- native 模式下 Dart 不再写小组件歌词两键（移除 `syncLyricOnly` 调用）、不再调 `DesktopLyricsService.sync` 驱动浮窗；`_applySettings` 把设置/路径镜像给原生，`_loadLyrics` / 导入 / 删除通知原生重读；App 内 `LyricsView` 在 native 下优先用快照 `lyricIndex` 高亮。快照新增 `lyricLine` / `lyricNext` / `lyricIndex`。Dart 回退路径保持原样。顺带修正桌面歌词颜色：ARGB `0xFFFFFFFF` 走 Int64，Kotlin 用 `argument<Number>` 读取，不再被 `argument<Int>` 拒收。
- **真机（V30）**：先开 Music 页让 provider 初始化，原生设置文件写成 `widget_lyric_enabled=true / desktop_lyrics_enabled=false / text_scale=100 / color=-154449`；**强停 + 点小组件播放**（无 Flutter Activity，前台一直是 launcher）：`原生队列 218 首，从第 111 首 @40902ms`，日志 `NativeLyrics: 原生取歌词成功 track=75bd… bytes=2675`，生成 `lyrics_75bd….lrc`（2675 B）；小组件歌词从「挥不去的阴霾」自动更新到「这就是爱」，随后自动续到 index112《张杰 - 很奇怪我爱你》，歌词显示该曲首句并继续到「纵然那么骄傲爱也变得荒凉」。全程 `owner=NATIVE`，服务进程单独运行。
- **桌面歌词也由原生恢复**：在真实设置页把桌面歌词打开（镜像是 `desktop_lyrics_enabled=true`，`dumpsys window` 出现 `appop=SYSTEM_ALERT_WINDOW` 的 `com.lx.app` 窗口）；再强停 + 小组件起播，粉色浮窗显示当前句 + 下一句并跟随到下一句（「这就是爱」→「纵然那么骄傲爱也变得荒凉」+「却抵不过心灵的阻挡」），无需 Flutter。测完在设置页把桌面歌词关回 `false`：原生设置同步为 false、窗口消失、小组件 `music_lyrics_on=false`；小组件歌词保持原开启状态。最终 V30 暂停在 index113《张杰 - 爱，不解释》@50,814ms，owner=NATIVE / engine_mode=native。
- `flutter analyze` 104 issues / 0 error；`flutter test` 213 passed（新增 4 项原生歌词契约）。
- **本地曲目同名 `.lrc` 真机补验（22:43）**：在 `/storage/emulated/0/Music/下雨天.flac` 旁临时放同目录同名 `下雨天.lrc`（UTF-8，四句：0s/2s/5s/8s 各一句），把落盘队列切到 index 0（本地《下雨天》），`am force-stop` 后直接 `am start-foreground-service -a com.lx.app.music.NATIVE_PLAY`：日志 `原生队列 218 首，从第 0 首 @0ms`、owner=NATIVE；小组件 `music_lyric` 随位置 908→2899→4944→7955ms 依次变为「测试本地歌词第一句」→「第二句」→「第三句」→「第四句」，全程无 Flutter Activity。测试后删除临时 `.lrc`、恢复原云歌备份并重新暂停在《张杰 - 爱，不解释》@53,363ms。手动选择路径映射走同一个 `NativeLyricsLoader` 分支（读 `local_lyric_paths` 镜像），未逐一另测。

### 2026-12-19 22:55 Dart 回退继续保留（用户拍板）

- 用户明确：「先保留吧，代码上也做好注释方便以后」。Android 默认仍是原生；Dart `just_audio` 旧路径、旧 `music_cache`（约 72.8MB）继续保留，不删、不并入原生配额。
- 注释提交 `458ef18` 只改注释（不动可执行代码）：`NativePlaybackStore` 说明 Dart 回退是手动应急逃生舱 / 对照实现（Android 上 just_audio 底层同样是 ExoPlayer，不是第二个解码引擎）；`MusicPlayerProvider` 标明 `_player` 在 Windows 是唯一播放器、Android 仅 `engine=dart` 回退启用；`MusicCacheService` 标明旧缓存只服务 Dart 回退和 Windows；`DesktopLyricsService` / `MusicWidgetService` 标明 native 下歌词和浮窗归原生写、旧 `syncLyricOnly` 保留但 native 不再调用。
- 因改了 Kotlin 注释仍按规矩重打 release APK：23:08:35 / 98,881,656 B / SHA256 `949E411BC0C52D11AE3951F6CD07A3DE89D5EA0DDE05D3057A60DE2139B803EB`，23:09:06 覆盖装 V30（`firstInstallTime` 仍 2026-11-03 23:23:33）。`flutter analyze` 104 issues / 0 error，`flutter test` 213 passed。仅注释变化，未重跑播放场景。

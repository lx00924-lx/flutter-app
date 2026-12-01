#!/usr/bin/env python3
"""生成音乐桌面小组件的**预览图**（`android:previewImage`）。

## 为什么需要这个脚本（2026-12-01）

用户反馈：「选择小组件预览都是app图标，没有预览图」。

原因：`android:previewLayout` 是 **API 31** 引入的，而且**要启动器支持**才显示。
LG 的启动器（LG Home）不读它，于是一直回退到「显示应用图标」。

`android:previewImage` 是**所有版本都认**的兜底 —— 但它需要一张真实的 PNG。
这张图没法靠布局渲染出来（那是运行时的事），只能预先画。

## 画成什么样

不追求像素级还原（那要和 XML 布局同步维护，迟早漂移）。
目标是让用户在选择面板里**一眼认出这是哪种尺寸的音乐组件**：

- 灰色圆角底板（和 `music_widget_background.xml` 同色系）
- 深色方块 = 专辑封面
- 灰线条 = 歌名/歌手
- 深色圆点 = 控制按钮（数量按尺寸来）

## 尺寸

按各 `lx_music_widget_info*.xml` 的 `minWidth`/`minHeight`（dp），乘 3 倍密度
（LG V60 是 3x）后取整。放在 `drawable-nodpi/` 里避免被系统再缩放一次。

用法：`python tools/make_widget_previews.py`
"""

import os
import struct
import zlib

import numpy as np

# ---------- 配色（和真正的小组件保持一致）----------
BG = (0xF1, 0xF5, 0xF9, 0xE6)       # 灰白半透明底板
COVER = (0x0F, 0x17, 0x2A, 0xFF)    # 深藏青（默认封面底色，同 ic_stat_music）
TEXT = (0x47, 0x55, 0x69, 0xFF)     # 歌名/歌手
TEXT_DIM = (0x94, 0xA3, 0xB8, 0xFF) # 次要文字
ACCENT = (0x02, 0x84, 0xC7, 0xFF)   # 主色（播放键）

SCALE = 3  # dp -> px


def _rounded_mask(h, w, radius):
    """(h, w) 的圆角矩形遮罩，抗锯齿。

    做法是**有符号距离**：把每个像素「夹」到内缩矩形的范围内，算它到
    那个内缩点的距离 —— 内部为 0，越靠近角越大，超过半径就是外面。

    ⚠️ 第一版用的是「直边区取切比雪夫距离」，结果四个角画成了**十字形凹口**
    （切比雪夫在角区不收敛到圆弧）。这个写法才对。
    """
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float64)
    r = max(0.5, min(radius, h / 2.0, w / 2.0))
    # 把坐标夹到「内缩矩形」上：直边区的点夹完就是自己（距离 0），
    # 只有角区的点会离自己有距离。
    qx = np.clip(xx, r, w - 1 - r)
    qy = np.clip(yy, r, h - 1 - r)
    dist = np.sqrt((xx - qx) ** 2 + (yy - qy) ** 2)
    return np.clip(r - dist + 0.5, 0.0, 1.0)


def _fill(img, mask, color, opacity=1.0):
    """把 color 按 mask 混合进 img（img 是 (h,w,4) float）。"""
    a = (color[3] / 255.0) * mask * opacity
    for i in range(3):
        img[..., i] = img[..., i] * (1 - a) + (color[i] / 255.0) * a
    img[..., 3] = np.clip(img[..., 3] + a, 0.0, 1.0)


def _rect(img, x, y, w, h, color, radius=6):
    """在 (x,y) 画一个 w×h 的圆角矩形。"""
    H, W = img.shape[:2]
    x0, y0 = max(0, int(x)), max(0, int(y))
    x1, y1 = min(W, int(x + w)), min(H, int(y + h))
    if x1 <= x0 or y1 <= y0:
        return
    sub = np.zeros((y1 - y0, x1 - x0, 4), dtype=np.float64)
    sub[..., 3] = 0.0
    m = _rounded_mask(y1 - y0, x1 - x0, min(radius, (y1 - y0) // 2, (x1 - x0) // 2))
    _fill(sub, m, color)
    # 叠加到主图
    a = sub[..., 3]
    for i in range(4):
        img[y0:y1, x0:x1, i] = (
            img[y0:y1, x0:x1, i] * (1 - a) + sub[..., i] * a
        )


def _circle(img, cx, cy, r, color):
    """画一个实心圆（带抗锯齿）。"""
    H, W = img.shape[:2]
    yy, xx = np.mgrid[0:H, 0:W].astype(np.float64)
    d = np.sqrt((xx - cx) ** 2 + (yy - cy) ** 2)
    m = np.clip(r + 0.5 - d, 0.0, 1.0)
    _fill(img, m, color)


def png_bytes(arr):
    """把 (h,w,4) uint8 数组编码成 PNG。"""
    h, w = arr.shape[:2]
    raw = bytearray()
    for y in range(h):
        raw.append(0)  # filter type 0
        raw.extend(arr[y].tobytes())

    def chunk(tag, data):
        c = struct.pack(">I", len(data)) + tag + data
        return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw), 9))
        + chunk(b"IEND", b"")
    )


def render(kind):
    """按种类画一张预览图，返回 (w, h, arr)。"""
    # dp 尺寸（对应各 info xml 的 minWidth/minHeight）
    specs = {
        "mini":     (110, 40,  "row"),
        "square":   (110, 110, "column"),
        "standard": (250, 72,  "stack"),
        "large":    (250, 110, "stack"),
    }
    wdp, hdp, layout = specs[kind]
    W, H = wdp * SCALE, hdp * SCALE

    img = np.zeros((H, W, 4), dtype=np.float64)
    img[..., 3] = 0.0

    pad = 5 * SCALE
    # 底板
    _rect(img, pad, pad, W - pad * 2, H - pad * 2, BG, radius=14 * SCALE)

    inner_x = pad + 8 * SCALE
    inner_y = pad + 8 * SCALE
    inner_w = W - (pad + 8 * SCALE) * 2
    inner_h = H - (pad + 8 * SCALE) * 2

    if layout == "row":
        # 2x1 单行：左封面 + 中间歌名 + 右侧播放键。
        # （对应 lx_music_widget_mini.xml —— 那个布局就是一行）
        cover = min(inner_h, 32 * SCALE)
        _rect(img, inner_x, inner_y + (inner_h - cover) / 2, cover, cover,
              COVER, radius=max(3, min(5 * SCALE, cover * 0.22)))
        tx = inner_x + cover + 7 * SCALE
        line_h = max(2, int(2.5 * SCALE))
        _rect(img, tx, inner_y + inner_h * 0.30, inner_w * 0.52, line_h * 2,
              TEXT, radius=2)
        _rect(img, tx, inner_y + inner_h * 0.62, inner_w * 0.34, line_h,
              TEXT_DIM, radius=2)
        r = 8 * SCALE
        _circle(img, W - pad - 18 * SCALE, H / 2, r, ACCENT)

    elif layout == "stack":
        # 4x1 / 4x2：**上下两行** —— 上面封面+文字，下面一排按钮。
        # （对应 lx_music_widget.xml / lx_music_widget_large.xml 的 vertical 结构）
        info_h = inner_h * (0.58 if kind == "standard" else 0.66)
        cover = min(info_h, (44 if kind == "standard" else 64) * SCALE)
        _rect(img, inner_x, inner_y + (info_h - cover) / 2, cover, cover,
              COVER, radius=max(3, min(6 * SCALE, cover * 0.18)))
        tx = inner_x + cover + 9 * SCALE
        tw = inner_w - cover - 9 * SCALE
        line_h = max(2, int(2.8 * SCALE))
        _rect(img, tx, inner_y + info_h * 0.18, tw * 0.62, line_h * 2,
              TEXT, radius=2)
        _rect(img, tx, inner_y + info_h * 0.52, tw * 0.42, line_h,
              TEXT_DIM, radius=2)
        if kind == "large":
            # 4x2 多一行歌词（主色）
            _rect(img, tx, inner_y + info_h * 0.78, tw * 0.55, line_h,
                  ACCENT, radius=2)
        # 下面一排六颗按钮，居中铺开
        r = (7 if kind == "standard" else 8) * SCALE
        by = inner_y + info_h + (inner_h - info_h) / 2
        n = 6
        gap = inner_w / n
        for i in range(n):
            cx = inner_x + gap * (i + 0.5)
            _circle(img, cx, by, r, ACCENT if i == 1 else COVER)

    else:  # column（2x2）
        # 竖排：上面大封面 + 下面两条线 + 两个按钮
        cover_h = inner_h * 0.55
        _rect(img, inner_x, inner_y, inner_w, cover_h, COVER,
              radius=max(3, min(6 * SCALE, cover_h * 0.12)))
        line_h = max(2, int(2.5 * SCALE))
        _rect(img, inner_x, inner_y + cover_h + 5 * SCALE, inner_w * 0.8,
              line_h * 2, TEXT, radius=2)
        _rect(img, inner_x, inner_y + cover_h + 5 * SCALE + line_h * 3.4,
              inner_w * 0.5, line_h, TEXT_DIM, radius=2)
        r = 6 * SCALE
        by = H - pad - 14 * SCALE
        _circle(img, inner_x + inner_w * 0.32, by, r, ACCENT)
        _circle(img, inner_x + inner_w * 0.68, by, r, COVER)

    return W, H, (np.clip(img, 0, 1) * 255).astype(np.uint8)


def main():
    out_dir = os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
        "flutter_app", "android", "app", "src", "main", "res", "drawable-nodpi",
    )
    os.makedirs(out_dir, exist_ok=True)

    for kind in ("mini", "square", "standard", "large"):
        w, h, arr = render(kind)
        path = os.path.join(out_dir, f"widget_preview_{kind}.png")
        with open(path, "wb") as f:
            f.write(png_bytes(arr))
        print(f"  {os.path.basename(path):32} {w}x{h}px  {os.path.getsize(path):,} B")

    print("\n⚠️ 生成完还要在各 lx_music_widget_info*.xml 里加 android:previewImage")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright (C) 2026 lx00924-lx  <https://github.com/lx00924-lx/flutter-app>
#
# 这个脚本会被单独下载/导出后独立运行，所以在文件头直接标明许可与版权：
# 可自由使用、修改、分发（含闭源与商业用途），需保留本声明；不授予任何商标权。
# 完整条款见仓库根目录 LICENSE 与 NOTICE。
"""
本地 Agent 宿主安全反向桥接客户端 (LxAI Bridge v3.6 - 工业增强/双模高可用版)
======================================================================
核心特性：
1. 本地主动向上发起连接至 App 调度服务器（免公网 IP，免端口映射）。
2. 支持 HTTP 智能长轮询 (Long-Polling) 与 WebSocket 双通道自适应（完美兼容 Python 3.8 ~ 3.14+ 及各类云端反代网关）。
3. 严格安全接口白名单：只允许转发 /v1/chat/completions 标准对话推理，禁止系统管理与插件篡改。
4. 全程无状态纯内存转发：不持久化任何对话记录、不缓存密钥、不落盘日志。
5. 并发限制与资源管控（基于信号量控制最大并发任务数，避免显存爆仓）。
6. 严格任务生命周期与日志隔离（每条日志、步骤均携带唯一 taskId）。
7. 适配本地 Agent 宿主 (3080/v1) 的标准服务与权限沙箱隔离。

预填默认参数：
  • 调度服务器: https://www.lx00924ai.top
  • Harness地址: http://127.0.0.1:3080 (默认 3080/v1)

使用方式：
    pip install requests websockets
    python lxai_bridge.py --token YOUR_TOKEN
"""

import argparse
import asyncio
import base64
import contextvars
import hashlib
import hmac
from datetime import datetime
import json
import logging
import os
import re
import ssl
import sys
import threading
import time
import traceback
import urllib.request
import urllib.error
import urllib.parse
import uuid


# ============================================================================
# 宿主浏览器会话鉴权（自签 Cookie）
# ----------------------------------------------------------------------------
# 宿主 0.1.5 起，Web 服务对**所有真实路由**启用了浏览器会话鉴权：
#   dsh-client-connection → BrowserAuth.isAuthenticated() 只认签名 Cookie，
#   未携带时一律 401（这也是"桥接在线但取不到本地目录"的根因）。
#
# Cookie 算法（逆向自 dsh-client-connection/lib/index.js）：
#   名称  : "dsh-auth-" + base64url( sha256(authority) )
#   值    : "v1." + base64url(JSON{v,authority,issuedAt,expiresAt}) + "." + base64url(HMAC-SHA256)
#   密钥  : ~/.dsh/.credentials.yaml 中 client-connection/browser-session 的
#           payload.secret（base64url 编码的 32 字节，跨宿主重启持久）
#
# 由于 bridge 与宿主同机运行，这里直接读取该密钥在本地自签 Cookie，
# 无需浏览器参与、也不会把本机凭证上传到云端中继。
# ============================================================================

DSH_AUTH_RECORD_KEY = "client-connection/browser-session"
DSH_COOKIE_PREFIX = "dsh-auth-"
DSH_COOKIE_PAYLOAD_VERSION = 1
DSH_COOKIE_TTL_SECONDS = 30 * 24 * 3600  # 宿主默认 cookieMaxAgeDays = 30
_dsh_auth_cache = {"authority": None, "header": None, "expiresAt": 0}


def _b64url_encode(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def _b64url_decode(text: str):
    if not text:
        return None
    try:
        padding = "=" * ((4 - len(text) % 4) % 4)
        return base64.urlsafe_b64decode(text.replace("-", "+").replace("_", "/") + padding)
    except Exception:
        return None


# ============================================================================
# E2E 端到端签名（App ↔ 桥接）—— 完整协议见 docs/security-e2e.md
# ----------------------------------------------------------------------------
# 只依赖 Python 标准库：
#   · Ed25519：按 RFC 8032 自行实现（扩展坐标，纯整数运算，不引第三方包）。
#   · 规范化 JSON（CJSON）：键按 Unicode 码点升序、无空白、只允许整数、UTF-8 原文。
#   · App→桥接指令：设备私钥签名，桥接用可信设备公钥验签 + 每设备 seq/时间窗防重放。
#   · 桥接→App 结果/事件：桥接私钥签名（私钥只存本机 ~/.lxai_bridge/bridge_key.json）。
#   · 配对：二维码带 bkid/bk/ps（pairSecret 只在终端/本机日志出现，绝不发给中继），
#           App 用 ps 算 HMAC proof，桥接验过才把设备公钥写进 devices.json。
#   · 测试可用环境变量 LXAI_BRIDGE_HOME 指向临时目录，绝不碰真实密钥。
# ============================================================================

E2E_PROTO_VERSION = 1
E2E_CMD_DOMAIN = "lxai-e2e/cmd/v1"
E2E_RES_DOMAIN = "lxai-e2e/res/v1"
E2E_TS_WINDOW_MS = 300_000          # 指令时间戳允许偏差 ±5 分钟
E2E_SEQ_WINDOW = 64                 # App→桥接：允许并发 HTTP 请求乱序到达的 seq 窗口
E2E_SEQ_MAX_AHEAD = 1000            # seq 相对 lastSeq 的最大前跳（超过判为异常/伪造）
E2E_RES_SEQ_BLOCK = 1_000_000       # 每次启动为结果 seq 预留的段（跨重启保持严格递增）
E2E_RES_SEQ_FLUSH_EVERY = 256       # 结果 seq 高水位落盘间隔（条）
E2E_MAX_DEVICES = 32                # 单台桥接最多信任的设备数
E2E_BKID_RE = re.compile(r"^[0-9a-f]{16}$")
E2E_DEVICE_ID_RE = re.compile(r"^[A-Za-z0-9_.:-]{8,64}$")
E2E_B64URL_RE = re.compile(r"^[A-Za-z0-9_-]+$")

# 必须带签名（App→桥接）的指令类型。不在这张表、也不在 E2E_CONTROL_TYPES 里的一律拒绝。
E2E_SIGNED_COMMANDS = frozenset({
    "run_agent", "cancel_task", "abort_task", "agent_approve",
    "answer_question", "decline_question",
    "rename_session", "archive_session",
    "dsh_prompt", "dsh_cancel", "dsh_queue_action", "dsh_queue_state",
    "dsh_fetch_history", "dsh_rename_session", "dsh_archive_session", "dsh_unarchive_session",
    "agent_history", "agent_queue_state", "agent_prompt", "agent_cancel",
    "agent_queue_action", "agent_rename_session", "agent_archive_session", "agent_unarchive_session",
    "create_session", "apply_session_permission", "apply_session_model",
    "e2e_list_devices", "e2e_revoke_device",
})
# 中继控制消息（连接管理 / 只读刷新，不能驱动/修改 DSH）：允许不带签名。
E2E_CONTROL_TYPES = frozenset({
    "ping", "app_ping", "auth_error", "token_revoked", "bridge_too_old", "noop",
    "get_sessions", "get_models", "get_permission_presets",
})


# ---- Ed25519 (RFC 8032) 纯标准库实现 ----
_ED_Q = 2 ** 255 - 19
_ED_L = 2 ** 252 + 27742317777372353535851937790883648493


def _ed_inv(x):
    return pow(x, _ED_Q - 2, _ED_Q)


_ED_D = -121665 * _ed_inv(121666) % _ED_Q
_ED_I = pow(2, (_ED_Q - 1) // 4, _ED_Q)


def _ed_recover_x(y, sign):
    xx = (y * y - 1) * _ed_inv(_ED_D * y * y + 1) % _ED_Q
    x = pow(xx, (_ED_Q + 3) // 8, _ED_Q)
    if (x * x - xx) % _ED_Q != 0:
        x = (x * _ED_I) % _ED_Q
    if (x * x - xx) % _ED_Q != 0:
        return None
    if x == 0 and sign == 1:
        return None
    if x % 2 != sign:
        x = _ED_Q - x
    return x


def _ed_xrecover_even(y):
    xx = (y * y - 1) * _ed_inv(_ED_D * y * y + 1) % _ED_Q
    x = pow(xx, (_ED_Q + 3) // 8, _ED_Q)
    if (x * x - xx) % _ED_Q != 0:
        x = (x * _ED_I) % _ED_Q
    if x % 2 != 0:
        x = _ED_Q - x
    return x


_ED_BY = 4 * _ed_inv(5) % _ED_Q
_ED_BX = _ed_xrecover_even(_ED_BY)
_ED_B = (_ED_BX, _ED_BY, 1, (_ED_BX * _ED_BY) % _ED_Q)
_ED_IDENTITY = (0, 1, 1, 0)


def _ed_add(P, Q):
    A = (P[1] - P[0]) * (Q[1] - Q[0]) % _ED_Q
    B = (P[1] + P[0]) * (Q[1] + Q[0]) % _ED_Q
    C = 2 * P[3] * Q[3] * _ED_D % _ED_Q
    D = 2 * P[2] * Q[2] % _ED_Q
    E = B - A
    F = D - C
    G = D + C
    H = B + A
    return (E * F % _ED_Q, G * H % _ED_Q, F * G % _ED_Q, E * H % _ED_Q)


def _ed_mul(P, e):
    Q = _ED_IDENTITY
    while e > 0:
        if e & 1:
            Q = _ed_add(Q, P)
        P = _ed_add(P, P)
        e >>= 1
    return Q


_ED_B_POWERS = None


def _ed_mul_base(e):
    """[e]B：用预计算的 2^i·B 表省掉 256 次倍点（签名/验签都要用，纯 Python 提速约 40%）。"""
    global _ED_B_POWERS
    if _ED_B_POWERS is None:
        table = []
        P = _ED_B
        for _ in range(256):
            table.append(P)
            P = _ed_add(P, P)
        _ED_B_POWERS = table
    Q = _ED_IDENTITY
    i = 0
    while e > 0:
        if e & 1:
            Q = _ed_add(Q, _ED_B_POWERS[i])
        e >>= 1
        i += 1
    return Q


def _ed_encode(P):
    x, y, z, _t = P
    zi = _ed_inv(z)
    x = (x * zi) % _ED_Q
    y = (y * zi) % _ED_Q
    bits = [(y >> i) & 1 for i in range(255)] + [x & 1]
    return bytes(sum(bits[i * 8 + j] << j for j in range(8)) for i in range(32))


def _ed_decode(s):
    if not isinstance(s, (bytes, bytearray)) or len(s) != 32:
        return None
    y = int.from_bytes(bytes(s), "little") & ((1 << 255) - 1)
    sign = (s[31] >> 7) & 1
    if y >= _ED_Q:
        return None
    x = _ed_recover_x(y, sign)
    if x is None:
        return None
    return (x, y, 1, (x * y) % _ED_Q)


def ed25519_public_key(seed: bytes) -> bytes:
    """由 32 字节私钥种子派生 32 字节公钥（RFC 8032 §5.1.5）。"""
    if not isinstance(seed, (bytes, bytearray)) or len(seed) != 32:
        raise ValueError("ed25519 seed must be 32 bytes")
    h = hashlib.sha512(bytes(seed)).digest()
    a = int.from_bytes(h[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    return _ed_encode(_ed_mul_base(a))


def ed25519_sign(seed: bytes, message: bytes) -> bytes:
    """Ed25519 签名（RFC 8032 §5.1.6），返回 64 字节 R||S。"""
    if not isinstance(seed, (bytes, bytearray)) or len(seed) != 32:
        raise ValueError("ed25519 seed must be 32 bytes")
    h = hashlib.sha512(bytes(seed)).digest()
    a = int.from_bytes(h[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    prefix = h[32:]
    pub = _ed_encode(_ed_mul_base(a))
    r = int.from_bytes(hashlib.sha512(prefix + message).digest(), "little") % _ED_L
    r_point = _ed_encode(_ed_mul_base(r))
    k = int.from_bytes(hashlib.sha512(r_point + pub + message).digest(), "little") % _ED_L
    s = (r + k * a) % _ED_L
    return r_point + s.to_bytes(32, "little")


def ed25519_verify(public_key: bytes, message: bytes, signature: bytes) -> bool:
    """Ed25519 验签（RFC 8032 §5.1.7）。任何格式问题一律返回 False，不抛异常。"""
    try:
        if not isinstance(public_key, (bytes, bytearray)) or len(public_key) != 32:
            return False
        if not isinstance(signature, (bytes, bytearray)) or len(signature) != 64:
            return False
        public_key = bytes(public_key)
        signature = bytes(signature)
        a_point = _ed_decode(public_key)
        if a_point is None:
            return False
        r_bytes = signature[:32]
        s = int.from_bytes(signature[32:], "little")
        if s >= _ED_L:
            return False
        r_point = _ed_decode(r_bytes)
        if r_point is None:
            return False
        k = int.from_bytes(hashlib.sha512(r_bytes + public_key + message).digest(), "little") % _ED_L
        lhs = _ed_mul_base(s)
        rhs = _ed_add(r_point, _ed_mul(a_point, k))
        return _ed_encode(lhs) == _ed_encode(rhs)
    except Exception:
        return False


# ---- 规范化 JSON / base64url / 密钥 id ----

def _cjson_string(s: str) -> str:
    out = ['"']
    for ch in s:
        o = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\b":
            out.append("\\b")
        elif ch == "\f":
            out.append("\\f")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif o < 0x20:
            out.append("\\u%04x" % o)
        elif 0xD800 <= o <= 0xDFFF:
            raise ValueError("lone surrogate is not allowed in canonical JSON")
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def e2e_canonical_json(obj) -> str:
    """规范化 JSON：键按 Unicode 码点升序、无空白、只允许整数（禁浮点）、UTF-8 原文。

    与 docs/security-e2e.md 的定义逐字节一致；JS 侧实现必须产生同一字符串。
    """
    if obj is None:
        return "null"
    if obj is True:
        return "true"
    if obj is False:
        return "false"
    if isinstance(obj, int):
        if obj > 9007199254740991 or obj < -9007199254740991:
            raise ValueError("integer out of safe range")
        return str(obj)
    if isinstance(obj, float):
        raise ValueError("floats are not allowed in canonical JSON")
    if isinstance(obj, str):
        return _cjson_string(obj)
    if isinstance(obj, (list, tuple)):
        return "[" + ",".join(e2e_canonical_json(x) for x in obj) + "]"
    if isinstance(obj, dict):
        keys = []
        for k in obj.keys():
            if not isinstance(k, str):
                raise ValueError("object keys must be strings")
            keys.append(k)
        keys.sort()
        return "{" + ",".join(_cjson_string(k) + ":" + e2e_canonical_json(obj[k]) for k in keys) + "}"
    raise ValueError("unsupported type in canonical JSON: %r" % (type(obj),))


def e2e_b64url_encode(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def e2e_b64url_decode(text) -> bytes:
    """严格 base64url（无 padding、规范尾比特）；不合法返回 None。"""
    if not isinstance(text, str) or not text or not E2E_B64URL_RE.match(text):
        return None
    try:
        padding = "=" * ((4 - len(text) % 4) % 4)
        raw = base64.b64decode(text.replace("-", "+").replace("_", "/") + padding, validate=True)
    except Exception:
        return None
    if e2e_b64url_encode(raw) != text:
        return None
    return raw


def e2e_key_id(public_key_raw: bytes) -> str:
    """bkid = sha256(公钥原始 32 字节) 的前 16 位小写十六进制。"""
    return hashlib.sha256(public_key_raw).hexdigest()[:16]


def e2e_pair_proof(ps_b64: str, bkid: str, device_id: str, device_pub_b64: str) -> str:
    """配对 proof = base64url(HMAC-SHA256(key=ps 原始字节, msg="bkid|deviceId|devicePubKeyB64"))。"""
    ps = e2e_b64url_decode(ps_b64)
    if not ps:
        return ""
    message = ("%s|%s|%s" % (bkid, device_id, device_pub_b64)).encode("utf-8")
    return e2e_b64url_encode(hmac.new(ps, message, hashlib.sha256).digest())


def e2e_home() -> str:
    env = (os.getenv("LXAI_BRIDGE_HOME") or "").strip()
    if env:
        return env
    return os.path.join(os.path.expanduser("~"), ".lxai_bridge")


def _e2e_atomic_write_json(path: str, data) -> None:
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    tmp = "%s.tmp-%d-%d" % (path, os.getpid(), int(time.time() * 1000) % 1000000)
    text = json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True)
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(text)
        fh.flush()
        try:
            os.fsync(fh.fileno())
        except Exception:
            pass
    os.replace(tmp, path)
    try:
        os.chmod(path, 0o600)
    except Exception:
        pass


# 当前正在处理的指令引用（deviceId/seq/cmdId）：由 WS 主循环在验签通过后设置，
# SignedWS.send 会把它写进响应消息的 e2eRef（asyncio.create_task 自动继承 context）。
_E2E_CMD_REF = contextvars.ContextVar("lxai_e2e_cmd_ref", default=None)


class E2EManager:
    """桥接端 E2E 状态：本机密钥、可信设备表、配对 secret、防重放、结果签名。"""

    def __init__(self, home=None, now_fn=None):
        self.home = home or e2e_home()
        self.now_fn = now_fn or time.time
        self.key_path = os.path.join(self.home, "bridge_key.json")
        self.devices_path = os.path.join(self.home, "devices.json")
        self._lock = threading.RLock()
        self._key = None
        self._seed = None
        self._pub_raw = None
        self._devices = None
        self._res_seq = 0
        self._res_seq_since_flush = 0
        self.pair_secret_b64 = ""
        self.pair_gen = ""
        self.pair_open = False

    # ---- 时间 / 密钥 ----
    def _now_ms(self) -> int:
        return int(self.now_fn() * 1000)

    def _iso_now(self) -> str:
        return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(self.now_fn()))

    def ensure_key(self) -> dict:
        with self._lock:
            if self._key is not None:
                return self._key
            data = None
            if os.path.exists(self.key_path):
                try:
                    with open(self.key_path, "r", encoding="utf-8") as fh:
                        data = json.load(fh)
                except Exception:
                    data = None
            seed = None
            if isinstance(data, dict):
                seed = e2e_b64url_decode(data.get("privateKey"))
                if seed is not None and len(seed) != 32:
                    seed = None
            if seed is None:
                seed = os.urandom(32)
                pub = ed25519_public_key(seed)
                data = {
                    "v": E2E_PROTO_VERSION,
                    "alg": "ed25519",
                    "bkid": e2e_key_id(pub),
                    "publicKey": e2e_b64url_encode(pub),
                    "privateKey": e2e_b64url_encode(seed),
                    "createdAt": self._iso_now(),
                    "resSeqHigh": 0,
                }
                _e2e_atomic_write_json(self.key_path, data)
            else:
                pub = ed25519_public_key(seed)
                changed = False
                if data.get("publicKey") != e2e_b64url_encode(pub):
                    data["publicKey"] = e2e_b64url_encode(pub)
                    changed = True
                if data.get("bkid") != e2e_key_id(pub):
                    data["bkid"] = e2e_key_id(pub)
                    changed = True
                if data.get("v") != E2E_PROTO_VERSION:
                    data["v"] = E2E_PROTO_VERSION
                    changed = True
                if changed:
                    _e2e_atomic_write_json(self.key_path, data)
            self._key = data
            self._seed = seed
            self._pub_raw = pub
            # 结果 seq 预留：新进程从「落盘高水位 + 100 万」起跳，保证跨重启严格递增
            try:
                high = int(data.get("resSeqHigh") or 0)
            except Exception:
                high = 0
            self._res_seq = high + E2E_RES_SEQ_BLOCK
            data["resSeqHigh"] = self._res_seq
            _e2e_atomic_write_json(self.key_path, data)
            self._res_seq_since_flush = 0
            return self._key

    @property
    def bkid(self) -> str:
        self.ensure_key()
        return self._key["bkid"]

    @property
    def public_key_b64(self) -> str:
        self.ensure_key()
        return self._key["publicKey"]

    # ---- 设备表 ----
    def _load_devices_locked(self) -> dict:
        if self._devices is not None:
            return self._devices
        self.ensure_key()
        data = None
        if os.path.exists(self.devices_path):
            try:
                with open(self.devices_path, "r", encoding="utf-8") as fh:
                    data = json.load(fh)
            except Exception:
                data = None
        if not isinstance(data, dict) or not isinstance(data.get("devices"), list):
            data = {"v": E2E_PROTO_VERSION, "bkid": self._key["bkid"], "devices": [], "revoked": {}}
        data.setdefault("v", E2E_PROTO_VERSION)
        data["bkid"] = self._key["bkid"]
        data.setdefault("revoked", {})
        self._devices = data
        return data

    def _save_devices_locked(self) -> None:
        _e2e_atomic_write_json(self.devices_path, self._devices)

    def list_devices(self) -> list:
        with self._lock:
            data = self._load_devices_locked()
            out = []
            for d in data.get("devices", []):
                if not isinstance(d, dict):
                    continue
                out.append({
                    "deviceId": d.get("deviceId"),
                    "deviceName": d.get("deviceName"),
                    "publicKey": d.get("publicKey"),
                    "addedAt": d.get("addedAt"),
                    "lastSeq": d.get("lastSeq", 0),
                    "lastSeenAt": d.get("lastSeenAt"),
                })
            return out

    def revoke_device(self, device_id: str) -> bool:
        with self._lock:
            data = self._load_devices_locked()
            before = len(data.get("devices", []))
            data["devices"] = [d for d in data.get("devices", []) if d.get("deviceId") != device_id]
            removed = len(data["devices"]) != before
            data.setdefault("revoked", {})[device_id] = {
                "revokedAt": self._iso_now(),
                "pairGen": self.pair_gen or "",
            }
            self._save_devices_locked()
            return removed

    # ---- 配对 ----
    def rotate_pair_secret(self) -> str:
        """生成新的 pairSecret（只留在内存 + 本机二维码；绝不发给中继）。"""
        with self._lock:
            self.ensure_key()
            self.pair_secret_b64 = e2e_b64url_encode(os.urandom(32))
            self.pair_gen = os.urandom(8).hex()
            self.pair_open = True
            return self.pair_secret_b64

    def close_pairing(self) -> None:
        with self._lock:
            self.pair_open = False
            self.pair_secret_b64 = ""

    def build_pair_qr(self, server_base: str, auth_session: str = "", token: str = "") -> str:
        self.ensure_key()
        if not self.pair_open or not self.pair_secret_b64:
            self.rotate_pair_secret()
        params = [
            ("e2e", "1"),
            ("bkid", self._key["bkid"]),
            ("bk", self._key["publicKey"]),
            ("ps", self.pair_secret_b64),
        ]
        if auth_session:
            params.append(("authSession", auth_session))
        if token:
            params.append(("agentToken", token))
        return server_base.rstrip("/") + "?" + urllib.parse.urlencode(params)

    def verify_pair(self, pair: dict):
        """校验 App 的配对注册（HMAC proof）。返回 (ok, code, message, device_dict)。"""
        with self._lock:
            self.ensure_key()
            if not isinstance(pair, dict):
                return False, "E2E_PAIR_INVALID", "配对数据格式错误", None
            if pair.get("v") != E2E_PROTO_VERSION:
                return False, "E2E_PAIR_VERSION", "配对协议版本不支持，请升级 App/桥接", None
            bkid = str(pair.get("bkid") or "")
            if bkid != self._key["bkid"]:
                return False, "E2E_UNKNOWN_BRIDGE_KEY", "配对二维码与当前桥接密钥不匹配，请重新扫码", None
            device_id = str(pair.get("deviceId") or "")
            if not E2E_DEVICE_ID_RE.match(device_id):
                return False, "E2E_PAIR_BAD_DEVICE", "设备标识不合法", None
            device_name = str(pair.get("deviceName") or "").strip()[:64] or "未知设备"
            pub_b64 = str(pair.get("devicePubKey") or "")
            pub_raw = e2e_b64url_decode(pub_b64)
            if pub_raw is None or len(pub_raw) != 32:
                return False, "E2E_PAIR_BAD_PUBKEY", "设备公钥格式不合法", None
            proof_raw = e2e_b64url_decode(str(pair.get("proof") or ""))
            if proof_raw is None or len(proof_raw) != 32:
                return False, "E2E_PAIR_BAD_PROOF", "配对 proof 格式不合法", None
            if not self.pair_open or not self.pair_secret_b64:
                return False, "E2E_PAIR_CLOSED", "桥接配对窗口已关闭，请在电脑端重新生成二维码", None
            ps_raw = e2e_b64url_decode(self.pair_secret_b64)
            if not ps_raw:
                return False, "E2E_PAIR_CLOSED", "桥接配对窗口已关闭，请在电脑端重新生成二维码", None
            data = self._load_devices_locked()
            revoked = data.get("revoked") or {}
            tomb = revoked.get(device_id)
            if isinstance(tomb, dict) and tomb.get("pairGen") == self.pair_gen:
                return False, "E2E_DEVICE_REVOKED", "该设备已被撤销，需重启桥接生成新二维码后才能重新配对", None
            expected = hmac.new(
                ps_raw,
                ("%s|%s|%s" % (bkid, device_id, pub_b64)).encode("utf-8"),
                hashlib.sha256,
            ).digest()
            if not hmac.compare_digest(expected, proof_raw):
                return False, "E2E_PAIR_BAD_PROOF", "配对 proof 校验失败（二维码已过期或非本机二维码）", None
            devices = data.get("devices") or []
            existing = None
            for d in devices:
                if isinstance(d, dict) and d.get("deviceId") == device_id:
                    existing = d
                    break
            if existing is None and len(devices) >= E2E_MAX_DEVICES:
                return False, "E2E_TOO_MANY_DEVICES", "可信设备数量已达上限，请先撤销不用的设备", None
            now_iso = self._iso_now()
            if existing is None:
                existing = {
                    "deviceId": device_id,
                    "deviceName": device_name,
                    "publicKey": pub_b64,
                    "addedAt": now_iso,
                    "lastSeq": 0,
                    "seenSeqs": [],
                    "lastSeenAt": None,
                }
                devices.append(existing)
            else:
                existing["deviceName"] = device_name
                if existing.get("publicKey") != pub_b64:
                    # 同一 deviceId 换了密钥（重装/轮换）：以这次扫码为准，重置防重放状态
                    existing["publicKey"] = pub_b64
                    existing["addedAt"] = now_iso
                    existing["lastSeq"] = 0
                    existing["seenSeqs"] = []
            data["devices"] = devices
            self._save_devices_locked()
            return True, "OK", "设备配对成功", dict(existing)

    # ---- 结果签名（桥接 → App）----
    def _next_res_seq_locked(self) -> int:
        self._res_seq += 1
        self._res_seq_since_flush += 1
        if self._res_seq_since_flush >= E2E_RES_SEQ_FLUSH_EVERY:
            self._key["resSeqHigh"] = self._res_seq
            try:
                _e2e_atomic_write_json(self.key_path, self._key)
            except Exception:
                pass
            self._res_seq_since_flush = 0
        return self._res_seq

    def sign_outgoing(self, msg: dict, attach_ref: bool = True) -> dict:
        """给桥接→App 的消息挂 e2e 信封并签名（不修改入参）。"""
        with self._lock:
            self.ensure_key()
            out = dict(msg)
            out.pop("e2e", None)
            if attach_ref:
                ref = _E2E_CMD_REF.get()
                mtype = out.get("type")
                is_result = isinstance(mtype, str) and (
                    mtype.endswith("_result")
                    or mtype in ("agent_result", "agent_step", "agent_content", "agent_heartbeat", "waiting_approval")
                )
                if ref and is_result and "e2eRef" not in out:
                    out["e2eRef"] = dict(ref)
            seq = self._next_res_seq_locked()
            ts = self._now_ms()
            header = {"v": E2E_PROTO_VERSION, "bkid": self._key["bkid"], "seq": seq, "ts": ts}
            signing_input = (E2E_RES_DOMAIN + "\n" + e2e_canonical_json({"h": header, "m": out})).encode("utf-8")
            sig = ed25519_sign(self._seed, signing_input)
            out["e2e"] = {**header, "sig": e2e_b64url_encode(sig)}
            return out

    # ---- 指令验签 + 防重放（App → 桥接）----
    def verify_command(self, msg: dict):
        """校验 App 指令信封。返回 (ok, code, message, cmd, ref)。"""
        with self._lock:
            self.ensure_key()
            if not isinstance(msg, dict):
                return False, "E2E_REQUIRED", "缺少端到端签名信封（旧版 App 已停用，请升级 App）", None, None
            env = msg.get("e2e")
            if not isinstance(env, dict):
                return False, "E2E_REQUIRED", "缺少端到端签名信封（旧版 App 已停用，请升级 App）", None, None
            if env.get("v") != E2E_PROTO_VERSION:
                return False, "E2E_VERSION", "端到端签名协议版本不支持，请升级 App/桥接", None, None
            bkid = str(env.get("bkid") or "")
            if bkid != self._key["bkid"]:
                return False, "E2E_UNKNOWN_BRIDGE_KEY", "指令不是签给当前桥接密钥的（桥接密钥已更换？请重新扫码配对）", None, None
            device_id = str(env.get("deviceId") or "")
            if not E2E_DEVICE_ID_RE.match(device_id):
                return False, "E2E_BAD_DEVICE", "指令的设备标识不合法", None, None
            data = self._load_devices_locked()
            device = None
            for d in data.get("devices", []):
                if isinstance(d, dict) and d.get("deviceId") == device_id:
                    device = d
                    break
            if device is None:
                tomb = (data.get("revoked") or {}).get(device_id)
                if tomb:
                    return False, "E2E_DEVICE_REVOKED", "该设备已被撤销，请在电脑端重新配对", None, None
                return False, "E2E_DEVICE_NOT_PAIRED", "设备未配对：请先在电脑端扫码配对后再操作", None, None
            pub_raw = e2e_b64url_decode(device.get("publicKey"))
            if pub_raw is None or len(pub_raw) != 32:
                return False, "E2E_DEVICE_NOT_PAIRED", "设备公钥记录损坏，请重新配对", None, None
            seq = env.get("seq")
            ts = env.get("ts")
            if isinstance(seq, bool) or not isinstance(seq, int) or seq < 1:
                return False, "E2E_BAD_SEQ", "指令序号 seq 不合法", None, None
            if isinstance(ts, bool) or not isinstance(ts, int) or ts <= 0:
                return False, "E2E_BAD_TS", "指令时间戳不合法", None, None
            now = self._now_ms()
            if ts > now + E2E_TS_WINDOW_MS:
                return False, "E2E_TS_FUTURE", "指令时间戳超前过多（请校准本机时间后重试）", None, None
            if ts < now - E2E_TS_WINDOW_MS:
                return False, "E2E_TS_STALE", "指令已过期（时间窗 ±5 分钟），请重试", None, None
            cmd = env.get("cmd")
            if not isinstance(cmd, dict):
                return False, "E2E_BAD_CMD", "指令内容缺失", None, None
            cmd_type = cmd.get("type")
            if not isinstance(cmd_type, str) or cmd_type not in E2E_SIGNED_COMMANDS:
                return False, "E2E_UNSUPPORTED_CMD", "不支持的签名指令类型", None, None
            cmd_id = cmd.get("cmdId")
            if not isinstance(cmd_id, str) or not (8 <= len(cmd_id) <= 64):
                return False, "E2E_BAD_CMD_ID", "指令缺少合法 cmdId", None, None
            sig_raw = e2e_b64url_decode(env.get("sig"))
            if sig_raw is None or len(sig_raw) != 64:
                return False, "E2E_BAD_SIG", "指令签名格式不合法", None, None
            header = {
                "v": E2E_PROTO_VERSION,
                "bkid": bkid,
                "deviceId": device_id,
                "seq": seq,
                "ts": ts,
            }
            try:
                canonical = e2e_canonical_json({"h": header, "m": cmd})
            except Exception:
                return False, "E2E_BAD_CMD", "指令内容无法规范化（含浮点/非法字符）", None, None
            if not ed25519_verify(pub_raw, (E2E_CMD_DOMAIN + "\n" + canonical).encode("utf-8"), sig_raw):
                return False, "E2E_BAD_SIG", "指令签名校验失败（伪造或被篡改）", None, None
            # 验签通过后才检查/推进防重放状态
            last_seq = int(device.get("lastSeq") or 0)
            seen = device.get("seenSeqs") if isinstance(device.get("seenSeqs"), list) else []
            seen = [int(x) for x in seen if isinstance(x, int) and not isinstance(x, bool)]
            if seq > last_seq:
                if seq - last_seq > E2E_SEQ_MAX_AHEAD:
                    return False, "E2E_SEQ_AHEAD", "指令序号前跳过大（疑似异常），请重新配对或升级 App", None, None
                if last_seq >= 1:
                    seen.append(last_seq)
                last_seq = seq
                seen = [x for x in seen if x > last_seq - E2E_SEQ_WINDOW]
            else:
                if seq == last_seq or seq in seen or seq <= last_seq - E2E_SEQ_WINDOW:
                    return False, "E2E_REPLAY", "重复或过旧的指令（防重放已拒绝）", None, None
                seen.append(seq)
            device["lastSeq"] = last_seq
            device["seenSeqs"] = seen[-E2E_SEQ_WINDOW * 2:]
            device["lastSeenAt"] = self._iso_now()
            self._save_devices_locked()
            ref = {"deviceId": device_id, "seq": seq, "cmdId": cmd_id}
            return True, "OK", "", dict(cmd), ref


_E2E_SINGLETON = None


def get_e2e() -> E2EManager:
    global _E2E_SINGLETON
    if _E2E_SINGLETON is None:
        _E2E_SINGLETON = E2EManager()
    return _E2E_SINGLETON


def e2e_result_type_for(mtype) -> str:
    if mtype == "run_agent":
        return "agent_result"
    if isinstance(mtype, str) and mtype:
        if mtype.endswith("_result"):
            return mtype
        return mtype + "_result"
    return "e2e_error"


async def send_e2e_reject(ws, msg, code: str, message: str) -> None:
    """指令验签失败时回一条带桥接签名的错误结果（ws.send 由 SignedWS 自动签名）。"""
    mtype = msg.get("type") if isinstance(msg, dict) else ""
    task_id = msg.get("taskId") if isinstance(msg, dict) else None
    rtype = e2e_result_type_for(mtype)
    if rtype == "agent_result":
        payload = {
            "type": "agent_result",
            "taskId": task_id,
            "success": False,
            "steps": [],
            "output": "⛔ " + message + f"（{code}）",
            "code": code,
            "error": message,
            "timestamp": int(time.time() * 1000),
        }
    else:
        payload = {
            "type": rtype,
            "taskId": task_id,
            "success": False,
            "error": message,
            "code": code,
        }
    try:
        await ws.send(json.dumps(payload, ensure_ascii=False))
    except Exception:
        pass


class SignedWS:
    """包装 websockets 连接：所有 send(json) 自动挂 e2e 签名，且保证 seq 与线上顺序一致。"""

    def __init__(self, ws, e2e: E2EManager):
        self._ws = ws
        self._e2e = e2e
        self._send_lock = asyncio.Lock()

    async def send(self, data):
        async with self._send_lock:
            if isinstance(data, str):
                try:
                    obj = json.loads(data)
                    if isinstance(obj, dict):
                        obj = self._e2e.sign_outgoing(obj)
                        data = json.dumps(obj, ensure_ascii=False)
                except Exception:
                    pass
            return await self._ws.send(data)

    def __aiter__(self):
        return self._ws.__aiter__()

    def __getattr__(self, name):
        return getattr(self._ws, name)


async def e2e_post_pair_results(server_base: str, token: str, results: list):
    """把配对校验结果报给中继（App 轮询 /api/bridge/e2e-pair 取）。"""
    if not results:
        return
    url = f"{server_base}/api/bridge/e2e-pair-poll"
    loop = asyncio.get_running_loop()
    try:
        await loop.run_in_executor(
            None,
            lambda: http_post_json(url, {"token": token, "results": results}, timeout=10),
        )
    except Exception as e:
        print(f"\033[93m[E2E配对] 回传配对结果失败（不影响本地已登记的设备）: {e!r}\033[0m")


async def e2e_pair_loop(server_base: str, token: str):
    """--token 托管模式：轮询中继取配对请求 → 用本地 pairSecret 验 proof → 回传结果。"""
    e2e = get_e2e()
    loop = asyncio.get_running_loop()
    outbox = []
    done = {}
    while True:
        try:
            body = {"token": token}
            if outbox:
                body["results"] = outbox[:]
            raw = await loop.run_in_executor(
                None,
                lambda: http_post_json(f"{server_base}/api/bridge/e2e-pair-poll", body, timeout=10),
            )
            if outbox:
                outbox = []
            if isinstance(raw, dict):
                for req in (raw.get("requests") or []):
                    if not isinstance(req, dict):
                        continue
                    pair = req.get("e2ePair")
                    pair_id = str(req.get("pairId") or (pair or {}).get("pairId") or "")
                    if not pair_id or not isinstance(pair, dict):
                        continue
                    if pair_id in done:
                        outbox.append(done[pair_id])
                        continue
                    ok, code, msg, dev = e2e.verify_pair(pair)
                    result = {
                        "pairId": pair_id,
                        "ok": bool(ok),
                        "code": code,
                        "message": msg,
                        "deviceId": str(pair.get("deviceId") or ""),
                    }
                    if ok and isinstance(dev, dict):
                        result["deviceName"] = dev.get("deviceName") or ""
                        result["addedAt"] = dev.get("addedAt") or ""
                        print(f"\033[92m[E2E配对] 已登记可信设备: {dev.get('deviceName')} ({dev.get('deviceId')})\033[0m")
                    else:
                        print(f"\033[91m[E2E配对] 拒绝配对请求 {pair_id}: {code} {msg}\033[0m")
                    done[pair_id] = result
                    if len(done) > 256:
                        for k in list(done.keys())[:128]:
                            done.pop(k, None)
                    outbox.append(result)
            if outbox:
                continue
        except Exception:
            pass
        await asyncio.sleep(2.0)


def _dsh_home() -> str:
    """定位宿主主目录（环境变量优先，否则默认 ~/.dsh）。"""
    env_home = (os.getenv("DSH_HOME") or "").strip()
    if env_home and os.path.isdir(env_home):
        return env_home
    return os.path.join(os.path.expanduser("~"), ".dsh")


def _read_dsh_browser_session_secret():
    """
    从 .credentials.yaml 读取浏览器会话签名密钥。

    只做最小限度的 YAML 解析（不引入 PyYAML 依赖）：定位顶层 records 段下的
    client-connection/browser-session 记录，取其 payload.secret 字段。
    返回原始字节（32 字节）或 None。
    """
    path = os.path.join(_dsh_home(), ".credentials.yaml")
    if not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except Exception:
        # 本模块在 logger 初始化之前被定义，这里不做日志，交由调用方按 401 提示处理
        return None

    in_records = False
    in_record = False
    indent_record = None
    secret_text = None

    for raw_line in lines:
        if not raw_line.strip() or raw_line.lstrip().startswith("#"):
            continue
        indent = len(raw_line) - len(raw_line.lstrip(" "))
        stripped = raw_line.strip()

        if indent == 0:
            # 顶层键：只在 records 段内查找
            in_records = stripped.startswith("records:")
            in_record = False
            continue
        if not in_records:
            continue

        # records 下的一级键即记录名
        if indent_record is None or indent <= indent_record:
            if stripped.endswith(":"):
                record_name = stripped[:-1].strip().strip('"').strip("'")
                in_record = record_name == DSH_AUTH_RECORD_KEY
                indent_record = indent
                continue
        if in_record and stripped.startswith("secret:"):
            secret_text = stripped.split(":", 1)[1].strip().strip('"').strip("'")
            break

    if not secret_text:
        return None
    raw = _b64url_decode(secret_text)
    if not raw or len(raw) != 32:
        return None
    return raw


def _dsh_request_authority(url: str, explicit_authority: str = "") -> str:
    """计算 Cookie 绑定的 authority（即 Host 头内容，如 127.0.0.1:3080）。"""
    if explicit_authority:
        return explicit_authority
    try:
        parsed = urllib.parse.urlsplit(url if "//" in url else "//" + url)
        host = parsed.hostname or "127.0.0.1"
        port = parsed.port
        return f"{host}:{port}" if port else host
    except Exception:
        return ""


def _build_dsh_cookie_header(url: str, explicit_authority: str = ""):
    """
    生成可直接附加到请求上的 Cookie 头。

    成功返回 {"Cookie": "..."}；任何环节缺失（无凭据/无法解析 authority）返回 {}，
    使 bridge 退化为原行为（此时宿主会返回 401，日志中给出明确指引）。
    """
    secret = _read_dsh_browser_session_secret()
    if not secret:
        return {}
    authority = _dsh_request_authority(url, explicit_authority)
    if not authority:
        return {}

    now_ms = int(time.time() * 1000)
    if (
        _dsh_auth_cache["header"]
        and _dsh_auth_cache["authority"] == authority
        and _dsh_auth_cache["expiresAt"] - now_ms > 3600 * 1000
    ):
        return _dsh_auth_cache["header"]

    expires_at = now_ms + DSH_COOKIE_TTL_SECONDS * 1000
    payload = {
        "version": DSH_COOKIE_PAYLOAD_VERSION,
        "authority": authority,
        "issuedAt": now_ms,
        "expiresAt": expires_at,
    }
    body = _b64url_encode(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    signature = _b64url_encode(hmac.new(secret, body.encode("ascii"), hashlib.sha256).digest())
    cookie_name = DSH_COOKIE_PREFIX + _b64url_encode(
        hashlib.sha256(authority.encode("utf-8")).digest()
    )
    header = {"Cookie": f"{cookie_name}=v{DSH_COOKIE_PAYLOAD_VERSION}.{body}.{signature}"}
    _dsh_auth_cache.update(
        {"authority": authority, "header": header, "expiresAt": expires_at}
    )
    return header


def dsh_headers(url: str, extra=None):
    """
    构造发往宿主的请求头：在业务头基础上附加会话 Cookie。

    :param url: 目标地址（用于推导 Cookie 绑定的 authority）
    :param extra: 额外的业务头
    """
    headers = {"Content-Type": "application/json; charset=utf-8", "Accept": "application/json"}
    if extra:
        headers.update(extra)
    # 插件的 /v1/* 与 /health 路由走 DSH 自身鉴权（WebServer auth: 'required'）；
    # 这里附加自签的宿主会话 Cookie，不再使用额外的本地共享密钥文件。
    cookie = _build_dsh_cookie_header(url)
    if cookie:
        headers.update(cookie)
    return headers


def dsh_ws_connect(ws_url: str, **kwargs):
    """
    连接本地宿主的 WebSocket，并带上信任栅栏所需的 Cookie。

    宿主的 /v1 通道同时在 HTTP 与 WS 握手两道口子上校验浏览器信任 Cookie，
    少了它 WS 会直接被拒（表现为"握手受阻、退化到长轮询"）。

    不同 websockets 版本参数名不同（>=14 用 additional_headers，
    更早的用 extra_headers），这里两种都试。
    """
    http_url = ws_url.replace("wss://", "https://").replace("ws://", "http://")
    headers = dsh_headers(http_url, {})
    if headers:
        try:
            return websockets.connect(ws_url, additional_headers=headers, **kwargs)
        except TypeError:
            return websockets.connect(ws_url, extra_headers=headers, **kwargs)
    return websockets.connect(ws_url, **kwargs)


async def dsh_remote_rpc(harness_url: str, endpoint: str, args: dict, timeout: float = 6.0):
    """
    调用 DSH 0.3 的 HTTP unary Remote RPC（POST /api/<endpoint>）。

    与旧版本地 WS 的 client-request 不同：0.3 的 unary 方法（如 session/create、
    session/rename）由 Connection 的 /api FetchHandler 承载，请求体必须是
    {type:"client-request", rpcId, method, payload:{args:{...}}}，响应是
    {type:"server-response", rpcId, result:{ok:true,value}|{ok:false,error}}。
    返回 (ok, value_or_error_message)。
    """
    harness_base = harness_url.rstrip("/")
    url = f"{harness_base}/api/{endpoint}"
    rpc_id = f"rpc_{endpoint.replace('/', '_')}_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}"
    envelope = {
        "type": "client-request",
        "rpcId": rpc_id,
        "method": endpoint,
        "payload": {"args": args},
    }
    loop = asyncio.get_running_loop()

    def do_post():
        req = urllib.request.Request(
            url,
            data=json.dumps(envelope, ensure_ascii=False).encode("utf-8"),
            headers=dsh_headers(url, {"Content-Type": "application/json; charset=utf-8"}),
            method="POST",
        )
        try:
            with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=timeout) as resp:
                return resp.status, resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as he:
            try:
                body = he.read().decode("utf-8", "replace")
            except Exception:
                body = ""
            return he.code, body

    try:
        status, raw = await loop.run_in_executor(None, do_post)
    except Exception as e:
        return False, f"本地宿主无法连接（{e!r}）"

    try:
        data = json.loads(raw)
    except Exception:
        return False, f"宿主返回非 JSON（HTTP {status}）: {raw[:200]}"
    result = data.get("result") if isinstance(data, dict) else None
    if isinstance(result, dict) and result.get("ok") is True:
        return True, result.get("value")
    err = result.get("error") if isinstance(result, dict) else None
    if isinstance(err, dict):
        code = str(err.get("code") or "")
        msg = str(err.get("message") or "")
        detail = f"{code}: {msg}".strip(": ")
        return False, detail or f"宿主返回错误（HTTP {status}）"
    if status != 200:
        return False, f"宿主返回 HTTP {status}: {raw[:200]}"
    return False, "宿主返回格式异常"


def dsh_auth_status():
    """返回 (是否可用, 说明)，供启动自检打印。"""
    secret = _read_dsh_browser_session_secret()
    if not secret:
        return False, f"未找到宿主会话密钥（{os.path.join(_dsh_home(), '.credentials.yaml')}）"
    return True, "已加载宿主会话密钥，可为请求自签 Cookie"


# ============================================================================
# 关于 Token 的持久化：**本脚本刻意不落盘任何 Token**
# ----------------------------------------------------------------------------
# 原始设计（也是现在恢复的设计）：扫码得到的配对 Token 只存在于内存中，
# 关闭终端即刻失效，不在本机留下任何长期凭证。
#
# 历史上曾两次尝试"免二次扫码"的持久化方案，都因引入隐藏状态而被移除：
#   1) "装置凭证"机制：首次配对后领一枚长期凭证，启动或 token 被换发时用它
#      静默换取当前 token。它引入了三方状态（服务端 / 本机凭证文件 / App 本地
#      设置）互相覆盖，导致"重置后连不上、需要依次点停止-重置-启动"。
#   2) "配对凭证复用"：把最近一次的 token 存在 ~/.lxai_bridge/config.json，
#      下次启动直接复用。结果每次启动都跳过扫码，与"重置即重新配对"的语义冲突。
#
# 现在的语义简单且可预期：
#   · 带 --token 启动（App 托管场景）→ 直接用该 token，不扫码
#   · 不带 --token 启动（裸脚本场景）→ 打印二维码，等手机扫码完成三方配对
#   · 重置 token → 服务端作废旧 token 并通知本机 → 脚本退出 → 重新运行即再次扫码
# ============================================================================

def http_post_json_ex(url: str, data: dict, timeout: int = 15):
    """POST JSON 并返回 (http_status, 响应对象)，用于需要区分状态码的场景。"""
    try:
        req = urllib.request.Request(
            url,
            data=json.dumps(data, ensure_ascii=False).encode("utf-8"),
            headers={"Content-Type": "application/json; charset=utf-8"},
            method="POST",
        )
        with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", "replace")
            try:
                return resp.status, json.loads(raw)
            except Exception:
                return resp.status, {"raw": raw}
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read().decode("utf-8", "replace"))
        except Exception:
            return e.code, {}
    except Exception as e:
        return 0, {"error": str(e)}



# 强制标准输出为 UTF-8 编码并激活 Windows 控制台 ANSI 颜色与高对比度字符支持
if sys.platform == "win32":
    try:
        import ctypes
        kernel32 = ctypes.windll.kernel32
        hOut = kernel32.GetStdHandle(-11)
        mode = ctypes.c_ulong()
        kernel32.GetConsoleMode(hOut, ctypes.byref(mode))
        mode.value |= 0x0004
        kernel32.SetConsoleMode(hOut, mode)
    except Exception:
        pass

if sys.stdout and hasattr(sys.stdout, "reconfigure"):
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except Exception:
        pass

# 尝试安全引入 websockets，并修复 Python 3.14 下 connection_lost 的 ClientConnection.recv_messages bug
HAS_WEBSOCKETS = False
try:
    import websockets
    try:
        import websockets.asyncio.connection
        orig_conn_lost = getattr(websockets.asyncio.connection.Connection, "connection_lost", None)
        if orig_conn_lost:
            def safe_conn_lost(self, exc):
                try:
                    if not hasattr(self, "recv_messages") or self.recv_messages is None:
                        class DummyRecv:
                            def close(self): pass
                        self.recv_messages = DummyRecv()
                    orig_conn_lost(self, exc)
                except Exception:
                    pass
            websockets.asyncio.connection.Connection.connection_lost = safe_conn_lost
    except Exception:
        pass
    HAS_WEBSOCKETS = True
except ImportError:
    HAS_WEBSOCKETS = False

logging.basicConfig(
    level=logging.INFO,
    format="\033[90m%(asctime)s\033[0m %(message)s",
    datefmt="%H:%M:%S"
)
logger = logging.getLogger("LxAI-Bridge")

MAX_CONCURRENT_TASKS = 2

# 安全接口白名单：严格限制只允许转发标准对话推理端点
ALLOWED_FORWARD_ENDPOINTS = {
    "/v1/chat/completions",
    "/chat/completions"
}

# 本地地址白名单：防御 SSRF 与内网探针攻击，强制仅允许本地回环地址
ALLOWED_LOCAL_HOSTS = {
    "127.0.0.1",
    "localhost",
    "::1",
    "0.0.0.0"
}

# 报文体积上限（10MB）
MAX_PAYLOAD_BYTES = 10 * 1024 * 1024

def is_host_safe(url: str) -> bool:
    """防御 SSRF 攻击：严格限制目标服务地址只能是本地回环 (127.0.0.1 / localhost)"""
    try:
        parsed = urllib.parse.urlparse(url if "://" in url else f"http://{url}")
        hostname = (parsed.hostname or "").strip().lower()
        return hostname in ALLOWED_LOCAL_HOSTS
    except Exception:
        return False

def parse_args():
    parser = argparse.ArgumentParser(description="LxAI Bridge 本地反向桥接 v3.7")
    parser.add_argument("--token", type=str, default=os.getenv("AGENT_TOKEN", ""), help="App 中生成的配对 Token")
    parser.add_argument("--server", type=str, default=os.getenv("SERVER_URL", "https://www.lx00924ai.top"), help="App 调度服务器地址 (默认: https://www.lx00924ai.top)")
    parser.add_argument("--harness-url", type=str, default=os.getenv("HARNESS_URL", "http://127.0.0.1:3080"), help="本地 Agent 宿主 / Agent 服务地址 (默认: http://127.0.0.1:3080)")
    parser.add_argument("--harness-model", type=str, default=os.getenv("HARNESS_MODEL", "deepseek-v4-flash"), help="本地宿主模型名称 (默认: deepseek-v4-flash)")
    parser.add_argument("--chat-api-url", type=str, default=os.getenv("CHAT_API_URL", ""), help="可选：独立云端聊天推理接口 (如火山方舟 https://ark.cn-beijing.volces.com/api/v3)")
    parser.add_argument("--chat-api-key", type=str, default=os.getenv("CHAT_API_KEY", ""), help="可选：云端聊天 API Key")
    parser.add_argument("--chat-model", type=str, default=os.getenv("CHAT_MODEL", ""), help="可选：云端聊天模型名称 (如 deepseek-v4-pro-ga-260813)")
    parser.add_argument("--concurrency", type=int, default=MAX_CONCURRENT_TASKS, help="最大本地并发任务数 (默认 2)")
    parser.add_argument("--transport", type=str, default="auto", choices=["auto", "polling", "ws"], help="传输通信协议 (auto / polling / ws)")
    parser.add_argument("--no-proxy", action="store_true", help="强制 Direct 直连，忽略系统所有代理与 Clash 残留")
    parser.add_argument("--proxy", type=str, default=os.getenv("ALL_PROXY", os.getenv("HTTPS_PROXY", "")), help="手动指定代理服务器地址 (如 http://127.0.0.1:7890)")
    parser.add_argument("--log-file", type=str, default=os.getenv("BRIDGE_LOG_FILE", ""), help="把桥接输出同时落盘到这个文件（排查掉线/崩溃用；默认关闭）")
    parser.add_argument("--log-max-mb", type=float, default=float(os.getenv("BRIDGE_LOG_MAX_MB", "5")), help="落盘日志单文件上限 MB，超出自动轮转为 .1（默认 5）")
    parser.add_argument(
        "--insecure",
        action="store_true",
        default=os.getenv("LXAI_INSECURE_TLS", "").strip().lower() in ("1", "true", "yes", "on"),
        help="不校验对端 TLS 证书（自签名中继 / 企业 MITM 代理时才用；存在中间人风险，默认关闭）",
    )
    parser.add_argument("--list-e2e-devices", action="store_true", help="列出已配对的 E2E 可信设备后退出（本机管理用）")
    parser.add_argument("--revoke-e2e-device", type=str, default="", help="撤销某个已配对的 E2E 设备（传 deviceId）后退出")
    return parser.parse_args()

class _TeeSink:
    """
    桥接输出的"双写"目标：控制台照旧 + 一份落盘。

    为什么需要它：桥接是 App 用管道拉起来的，进程一崩（异常/硬崩溃）输出就随管道散了，
    现场只剩"App 里那几行滚动日志"甚至什么都没有 —— 之前 06:09 那次桥接凭空掉线
    就是这么查不下去的。

    落盘那份额外做两件事：
      1. 每行加 `[HH:MM:SS]` 前缀，便于和中继日志对时间线；
      2. 把 token 打码（扫码链接里的 agentToken / 命令行里的 --token）——
         日志会长期躺在磁盘上，不该留明文凭证。控制台那份保持原样，不影响扫码/点击。
    """

    def __init__(self, stream, path: str, max_bytes: int):
        self._stream = stream
        self._path = path
        self._max_bytes = max_bytes
        self._fh = open(path, "a", encoding="utf-8", errors="replace")
        try:
            self._size = os.path.getsize(path)
        except Exception:
            self._size = 0

    @property
    def file_handle(self):
        return self._fh

    def _mask(self, text: str) -> str:
        try:
            return re.sub(
                r"(agentToken=|--token\s+)([A-Za-z0-9_\-]{6,})",
                lambda m: m.group(1) + m.group(2)[:3] + "******",
                text,
            )
        except Exception:
            return text

    def _decorate(self, line: str) -> str:
        masked = self._mask(line)
        if masked.strip() and not masked.lstrip().startswith("["):
            masked = "[" + time.strftime("%H:%M:%S") + "] " + masked
        return masked

    def _rotate(self):
        try:
            self._fh.close()
            try:
                os.replace(self._path, self._path + ".1")
            except Exception:
                pass
            self._fh = open(self._path, "a", encoding="utf-8", errors="replace")
            self._size = 0
            self._fh.write("[" + time.strftime("%H:%M:%S") + "] [日志] 超过上限，已轮转（旧内容见 .1）\n")
            self._fh.flush()
        except Exception:
            pass

    def write(self, text):
        try:
            self._stream.write(text)
        except Exception:
            pass
        try:
            for line in str(text).splitlines(True):
                self._fh.write(self._decorate(line))
            self._fh.flush()
            self._size += len(str(text))
            if self._max_bytes > 0 and self._size > self._max_bytes:
                self._rotate()
        except Exception:
            pass
        return len(str(text))

    def flush(self):
        for target in (self._stream, self._fh):
            try:
                target.flush()
            except Exception:
                pass

    def isatty(self) -> bool:
        # 落盘后不再是终端：关掉花哨的进度/颜色分支判断
        return False

def setup_bridge_log(args):
    """
    按 `--log-file` 把 stdout/stderr 接到文件上（未指定则完全不改变行为）。

    另外挂两个兜底钩子：faulthandler 抓硬崩溃（段错误等），
    asyncio 的未处理任务异常在 run_bridge_client 里挂。
    """
    path = (getattr(args, "log_file", "") or "").strip()
    if not path:
        return None
    try:
        path = os.path.abspath(path)
        parent = os.path.dirname(path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        max_bytes = int(max(0.0, float(getattr(args, "log_max_mb", 5) or 0)) * 1024 * 1024)
        sink = _TeeSink(sys.stdout, path, max_bytes)
        sys.stdout = sink
        sys.stderr = sink
        try:
            import faulthandler
            faulthandler.enable(sink.file_handle)
        except Exception:
            pass
        print(f"\033[96m[日志] 桥接输出同时落盘: {path}（上限 {getattr(args, 'log_max_mb', 5)} MB，超出轮转为 .1；token 已打码）\033[0m")
        return sink
    except Exception as e:
        print(f"\033[93m[日志] 落盘失败，仅输出到控制台: {e}\033[0m")
        return None

def normalize_server_url(server_url: str) -> str:
    url = server_url.strip().rstrip("/")
    if not url.startswith("http://") and not url.startswith("https://") and not url.startswith("ws://") and not url.startswith("wss://"):
        url = "https://" + url
    if url.startswith("ws://"):
        url = "http://" + url[5:]
    elif url.startswith("wss://"):
        url = "https://" + url[6:]
    return url

def normalize_ws_url(server_url: str, token: str) -> str:
    url = server_url.strip().rstrip("/")
    if url.startswith("https://"):
        ws_url = "wss://" + url[8:]
    elif url.startswith("http://"):
        ws_url = "ws://" + url[7:]
    elif url.startswith("wss://") or url.startswith("ws://"):
        ws_url = url
    else:
        ws_url = "wss://" + url

    return f"{ws_url}/ws/agent?token={token}&clientName=LxAI-Bridge-Local"

# ======================================================================
# 零外部依赖纯 Python 终端二维码 (QR Code) 渲染引擎
# ======================================================================
class MiniQR:
    """轻量纯 Python QR 矩阵生成器 (支持字节模式与高对比度终端半块字符打印)"""
    EXP_TABLE = [0] * 512
    LOG_TABLE = [0] * 256
    
    @classmethod
    def _init_tables(cls):
        if cls.EXP_TABLE[1] != 0: return
        x = 1
        for i in range(255):
            cls.EXP_TABLE[i] = x
            cls.EXP_TABLE[i + 255] = x
            cls.LOG_TABLE[x] = i
            x <<= 1
            if x >= 256:
                x ^= 0x11D

    @classmethod
    def _gmult(cls, a, b):
        if a == 0 or b == 0: return 0
        return cls.EXP_TABLE[cls.LOG_TABLE[a] + cls.LOG_TABLE[b]]

    @classmethod
    def _rs_poly(cls, nsym):
        g = [1]
        for i in range(nsym):
            root = cls.EXP_TABLE[i]
            ng = [0] * (len(g) + 1)
            for j in range(len(g)):
                ng[j] ^= cls._gmult(g[j], root)
                ng[j + 1] ^= g[j]
            g = ng
        return g

    @classmethod
    def _rs_encode(cls, data_bytes, nsym):
        cls._init_tables()
        gen = cls._rs_poly(nsym)
        res = list(data_bytes) + [0] * nsym
        for i in range(len(data_bytes)):
            coef = res[i]
            if coef != 0:
                for j in range(1, len(gen)):
                    res[i + j] ^= cls._gmult(gen[len(gen) - 1 - j], coef)
        return res[len(data_bytes):]

    PARAMS = {
        1: {'size': 21, 'data_cw': 19, 'ec_cw': 7, 'align': []},
        2: {'size': 25, 'data_cw': 34, 'ec_cw': 10, 'align': [6, 18]},
        3: {'size': 29, 'data_cw': 55, 'ec_cw': 15, 'align': [6, 22]},
        4: {'size': 33, 'data_cw': 80, 'ec_cw': 20, 'align': [6, 26]},
        5: {'size': 37, 'data_cw': 108, 'ec_cw': 26, 'align': [6, 30]},
        6: {'size': 41, 'data_cw': 136, 'ec_cw': 36, 'align': [6, 34]},
    }

    @classmethod
    def encode(cls, text: str):
        cls._init_tables()
        data = text.encode('utf-8')
        data_len = len(data)
        
        ver = 1
        while ver in cls.PARAMS and data_len > cls.PARAMS[ver]['data_cw'] - 3:
            ver += 1
        if ver not in cls.PARAMS:
            ver = 6

        param = cls.PARAMS[ver]
        size = param['size']
        data_cw_count = param['data_cw']
        ec_cw_count = param['ec_cw']

        bits = []
        def append_bits(val, length):
            for i in range(length - 1, -1, -1):
                bits.append((val >> i) & 1)

        append_bits(0b0100, 4)
        append_bits(data_len, 8 if ver < 10 else 16)
        for b in data:
            append_bits(b, 8)
        
        rem_bits = (data_cw_count * 8) - len(bits)
        term_len = min(4, rem_bits) if rem_bits > 0 else 0
        append_bits(0, term_len)
        while len(bits) % 8 != 0:
            bits.append(0)

        pad_bytes = [0xEC, 0x11]
        pad_idx = 0
        while len(bits) < data_cw_count * 8:
            append_bits(pad_bytes[pad_idx % 2], 8)
            pad_idx += 1

        data_bytes = []
        for i in range(0, len(bits), 8):
            b = 0
            for j in range(8):
                b = (b << 1) | bits[i + j]
            data_bytes.append(b)

        ec_bytes = cls._rs_encode(data_bytes, ec_cw_count)
        final_cw = data_bytes + ec_bytes

        final_bits = []
        for b in final_cw:
            for i in range(7, -1, -1):
                final_bits.append((b >> i) & 1)

        matrix = [[None] * size for _ in range(size)]
        is_func = [[False] * size for _ in range(size)]

        def set_func(r, c, v):
            if 0 <= r < size and 0 <= c < size:
                matrix[r][c] = v
                is_func[r][c] = True

        for r0, c0 in [(0, 0), (0, size - 7), (size - 7, 0)]:
            for dr in range(7):
                for dc in range(7):
                    if dr in (0, 6) or dc in (0, 6) or (2 <= dr <= 4 and 2 <= dc <= 4):
                        set_func(r0 + dr, c0 + dc, 1)
                    else:
                        set_func(r0 + dr, c0 + dc, 0)
            for i in range(8):
                set_func(r0 - 1, c0 + i, 0)
                set_func(r0 + 7, c0 + i, 0)
                set_func(r0 + i, c0 - 1, 0)
                set_func(r0 + i, c0 + 7, 0)

        for i in range(8, size - 8):
            set_func(6, i, 1 if i % 2 == 0 else 0)
            set_func(i, 6, 1 if i % 2 == 0 else 0)

        align_pos = param['align']
        if align_pos:
            for ar in align_pos:
                for ac in align_pos:
                    if is_func[ar][ac]: continue
                    for dr in range(-2, 3):
                        for dc in range(-2, 3):
                            if max(abs(dr), abs(dc)) in (0, 2):
                                set_func(ar + dr, ac + dc, 1)
                            else:
                                set_func(ar + dr, ac + dc, 0)

        set_func(4 * ver + 9, 8, 1)

        format_bits = 0b111011111000100
        for i in range(6):
            set_func(8, i, (format_bits >> (14 - i)) & 1)
            set_func(size - 1 - i, 8, (format_bits >> (14 - i)) & 1)
        set_func(8, 7, (format_bits >> 8) & 1)
        set_func(8, 8, (format_bits >> 7) & 1)
        set_func(7, 8, (format_bits >> 6) & 1)
        set_func(8, size - 8, (format_bits >> 8) & 1)
        set_func(8, size - 7, (format_bits >> 7) & 1)
        set_func(size - 7, 8, (format_bits >> 6) & 1)
        for i in range(6):
            set_func(5 - i, 8, (format_bits >> (5 - i)) & 1)
            set_func(8, size - 6 + i, (format_bits >> (5 - i)) & 1)

        bit_idx = 0
        bit_total = len(final_bits)
        row = size - 1
        col = size - 1
        dir_up = True

        while col > 0:
            if col == 6: col -= 1
            for _ in range(size):
                for c in (col, col - 1):
                    if not is_func[row][c]:
                        val = final_bits[bit_idx] if bit_idx < bit_total else 0
                        bit_idx += 1
                        mask = 1 if (row + c) % 2 == 0 else 0
                        matrix[row][c] = val ^ mask
                row += -1 if dir_up else 1
            dir_up = not dir_up
            row = 0 if not dir_up else size - 1
            col -= 2

        qz = 2
        full_size = size + 2 * qz
        full_matrix = [[0] * full_size for _ in range(full_size)]
        for r in range(size):
            for c in range(size):
                full_matrix[r + qz][c + qz] = 1 if matrix[r][c] == 1 else 0

        return full_matrix

def print_terminal_qr(text: str):
    """在控制台终端直接打印高对比度字符二维码 (完美兼容 Windows CMD、PowerShell、Linux 终端)"""
    try:
        matrix = MiniQR.encode(text)
        h = len(matrix)
        w = len(matrix[0])
        print("\n    \033[97m[ 📱 手机扫码直连通道 ]\033[0m")
        print("    \033[90m请使用手机相机或扫码功能扫描下方二维码快速配对:\033[0m\n")
        
        print("    \033[47m" + "  " * (w + 2) + "\033[0m")
        for r in range(h):
            row_str = "  "
            for c in range(w):
                if matrix[r][c] == 1:
                    row_str += "  "
                else:
                    row_str += "██"
            row_str += "  "
            print(f"    \033[30m\033[47m{row_str}\033[0m")
        print("    \033[47m" + "  " * (w + 2) + "\033[0m\n")
        print(f"    \033[96m手机扫码/点击直连链接:\033[0m \033[97m{text}\033[0m\n")
    except Exception as e:
        print(f"\n    \033[96m手机扫码直连地址:\033[0m {text}\n")

# ======================================================================
# 工业级高容错 HTTP 通信引擎
# ======================================================================
FALLBACK_SERVERS = [
    "https://www.lx00924ai.top",
    "https://ais-pre-lswjsr25ivxdaulzx2iy3d-135884546184.asia-northeast1.run.app",
    "https://ais-dev-lswjsr25ivxdaulzx2iy3d-135884546184.asia-northeast1.run.app"
]

def is_cert_error(exc: BaseException) -> bool:
    """
    判断异常是不是「TLS 证书校验失败」。

    为什么要单独识别：证书问题**不是**"代理不通"，也不是"网络抖动" ——
    它需要完全不同的处置（要么修证书，要么用户显式降级），
    混在通用连接错误里只会得到一句看不懂的报错。
    """
    if isinstance(exc, ssl.SSLCertVerificationError):
        return True
    reason = getattr(exc, "reason", None)
    if isinstance(reason, ssl.SSLCertVerificationError):
        return True
    text = str(exc)
    return (
        "CERTIFICATE_VERIFY_FAILED" in text
        or "certificate verify failed" in text
        or "self signed certificate" in text
        or "self-signed certificate" in text
        or "certificate has expired" in text
        or "Hostname mismatch" in text
        or "IP address mismatch" in text
    )


def create_ssl_context(insecure: bool = False):
    """
    创建 HTTPS 用的 SSL 上下文。

    ⚠️ **默认校验证书与主机名**（`ssl.create_default_context()`）。

    历史上这里无条件返回 `check_hostname=False` + `verify_mode=CERT_NONE` 的上下文，
    等于**对中继的所有 HTTPS 请求都不校验任何证书**。能做中间人的攻击者
    （恶意 Wi-Fi、被劫持的代理、装了根证书的抓包工具）可以冒充中继，
    拿到的直接就是 Agent 配对 Token —— 也就是"能远程驱动用户电脑上的 Agent"。
    这个代价远大于"证书有问题时连不上"。

    需要放开的环境（自签名中继 / 企业 MITM 代理）走**显式**开关：
    命令行 `--insecure` 或环境变量 `LXAI_INSECURE_TLS=1`，且启动时打印醒目警告。
    这是刻意的：安全降级必须是用户明确要求的，不能悄悄发生。
    """
    if insecure:
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx
    return ssl.create_default_context()


def print_cert_error_help(target: str, err: BaseException):
    """证书校验失败时给出**可操作**的说明，而不是甩一句 traceback。"""
    print("\033[91m" + "=" * 70 + "\033[0m")
    print("\033[91m[✗ TLS 证书校验失败]\033[0m 无法确认对端就是真的中继服务器：")
    print(f"    目标: {target}")
    print(f"    原因: {err}")
    print("    可能有人在中间人劫持，也可能是对端证书过期 / 自签名。")
    print("    桥接已拒绝继续 —— 配对 Token 一旦泄露，对方就能驱动你这台电脑上的 Agent。")
    print("    怎么办：")
    print("      1) 首选：换个可信网络，或关掉正在做 HTTPS 拦截的代理 / 抓包工具；")
    print("      2) 若这是你自己部署的中继、确实用的自签名证书，确认无误后可显式放开：")
    print("         python lxai_bridge.py ... --insecure")
    print("         （等价于环境变量 LXAI_INSECURE_TLS=1；放开后本机对该中继不再校验证书）")
    print("\033[91m" + "=" * 70 + "\033[0m")


class ResilientHttpClient:
    def __init__(self, force_no_proxy: bool = False, custom_proxy: str = "", primary_server: str = "",
                 insecure_tls: bool = False):
        self.insecure_tls = insecure_tls
        self.ssl_ctx = create_ssl_context(insecure=insecure_tls)
        self.force_no_proxy = force_no_proxy
        self.custom_proxy = (custom_proxy or "").strip()
        self.primary_server = primary_server.rstrip("/") if primary_server else "https://www.lx00924ai.top"
        
        self.direct_opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({}),
            urllib.request.HTTPSHandler(context=self.ssl_ctx) if self.ssl_ctx else urllib.request.HTTPSHandler()
        )
        
        if self.custom_proxy:
            proxy_dict = {"http": self.custom_proxy, "https": self.custom_proxy}
            self.proxy_opener = urllib.request.build_opener(
                urllib.request.ProxyHandler(proxy_dict),
                urllib.request.HTTPSHandler(context=self.ssl_ctx) if self.ssl_ctx else urllib.request.HTTPSHandler()
            )
        else:
            self.proxy_opener = urllib.request.build_opener(
                urllib.request.ProxyHandler(),
                urllib.request.HTTPSHandler(context=self.ssl_ctx) if self.ssl_ctx else urllib.request.HTTPSHandler()
            )
        
        self.active_opener = self.direct_opener if force_no_proxy else self.proxy_opener
        self.has_switched_to_direct = False
        self.active_server_base = self.primary_server

    def get_candidate_urls(self, target_url: str):
        candidates = [target_url]
        for fb in FALLBACK_SERVERS:
            if fb not in target_url:
                parsed_fb = urllib.parse.urlparse(fb)
                parsed_target = urllib.parse.urlparse(target_url)
                fb_url = urllib.parse.urlunparse((
                    parsed_fb.scheme,
                    parsed_fb.netloc,
                    parsed_target.path,
                    parsed_target.params,
                    parsed_target.query,
                    parsed_target.fragment
                ))
                if fb_url not in candidates:
                    candidates.append(fb_url)
        return candidates

    def request(self, url: str, data: bytes = None, headers: dict = None, method: str = "GET", timeout: int = 30) -> str:
        base_headers = {
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36",
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
            "Connection": "close"
        }
        if headers:
            base_headers.update(headers)

        candidate_urls = self.get_candidate_urls(url)
        last_error = None

        for candidate_url in candidate_urls:
            req = urllib.request.Request(candidate_url, data=data, headers=base_headers, method=method)
            try:
                with self.active_opener.open(req, timeout=timeout) as response:
                    return response.read().decode("utf-8")
            except Exception as e:
                last_error = e
                err_str = str(e)
                cert_failed = is_cert_error(e)
                is_proxy_or_ssl_error = (
                    cert_failed or
                    "10061" in err_str or
                    "refused" in err_str.lower() or
                    "proxy" in err_str.lower() or
                    "UNEXPECTED_EOF" in err_str or
                    "EOF occurred" in err_str or
                    "timed out" in err_str.lower()
                )
                
                if is_proxy_or_ssl_error and self.active_opener != self.direct_opener:
                    if not self.has_switched_to_direct:
                        # 证书失败**也可能是代理在做 MITM**（换直连就正常），所以仍然试一次直连；
                        # 但措辞要区别开，不能像以前那样一律说成"代理不可用或 SSL 握手受阻"。
                        if cert_failed:
                            print("\033[93m[🛡️ 网络自愈] 证书校验失败 —— 先尝试绕开代理直连；"
                                  "若仍失败会明确报出证书问题（不会静默降级）\033[0m")
                        else:
                            print(f"\033[93m[🛡️ 网络自愈] 检测到系统代理不可用或 SSL 握手受阻，已自动熔断代理并切换至 Direct 直连！\033[0m")
                        self.has_switched_to_direct = True
                    self.active_opener = self.direct_opener
                    try:
                        with self.direct_opener.open(req, timeout=timeout) as response:
                            return response.read().decode("utf-8")
                    except Exception as retry_e:
                        last_error = retry_e
                        err_str = str(retry_e)

                is_dns_error = "11001" in err_str or "getaddrinfo failed" in err_str or "nodename nor servname" in err_str
                if is_dns_error and len(candidate_urls) > 1 and candidate_url != candidate_urls[-1]:
                    continue

        if last_error:
            # 证书问题单独给一份可操作的说明 —— 这是安全事件，不能混在通用网络错误里
            if is_cert_error(last_error):
                print_cert_error_help(url, last_error)
            raise last_error
        raise RuntimeError("所有网络候选节点均不可达")

GLOBAL_HTTP_CLIENT = ResilientHttpClient()

def init_global_http_client(force_no_proxy: bool = False, custom_proxy: str = "", primary_server: str = "",
                            insecure_tls: bool = False):
    global GLOBAL_HTTP_CLIENT
    GLOBAL_HTTP_CLIENT = ResilientHttpClient(force_no_proxy=force_no_proxy, custom_proxy=custom_proxy,
                                             primary_server=primary_server, insecure_tls=insecure_tls)

def http_post_json(url: str, data: dict, timeout: int = 15) -> dict:
    payload = json.dumps(data).encode("utf-8")
    resp_body = GLOBAL_HTTP_CLIENT.request(
        url,
        data=payload,
        headers={"Content-Type": "application/json; charset=utf-8"},
        method="POST",
        timeout=timeout
    )
    try:
        return json.loads(resp_body)
    except Exception:
        return {"raw": resp_body}

def http_get_json(url: str, timeout: int = 35) -> dict:
    resp_body = GLOBAL_HTTP_CLIENT.request(
        url,
        headers={"Accept": "application/json"},
        method="GET",
        timeout=timeout
    )
    try:
        return json.loads(resp_body)
    except Exception:
        return {"raw": resp_body}

LOCAL_SESSION_CACHE = []

# 会话行里**必须原样透传**的真实状态字段（由宿主插件从会话投影读出）。
# running/cwd/parentSessionId 是列表本身的信息，provider/model/reasoningEffort/permission
# 是"电脑端实际生效"的档位与权限 —— App 首启就靠它们对齐界面。
SESSION_STATE_KEYS = (
    "running",
    "cwd",
    "parentSessionId",
    "provider",
    "model",
    "reasoningEffort",
    "permission",
)


def merge_session_row(sessions, index, row):
    """
    把一行会话合并进结果列表：新 id 追加，已存在的只补它缺的字段。

    为什么不是"见过这个 id 就跳过"：WS RPC 通道先跑，它返回的行**没有**会话投影
    （拿不到模型档位/权限），若按 seen_ids 直接跳过，随后 HTTP 通道查到的真实状态
    就永远进不来，App 首启看到的仍是自己存的旧值。
    """
    sid = row.get("sessionId") or row.get("id")
    if not sid:
        return
    existing = index.get(sid)
    if existing is None:
        index[sid] = row
        sessions.append(row)
        return
    for key, value in row.items():
        if value is None or value == "":
            continue
        if key not in existing:
            existing[key] = value

def extract_plugin_error(obj) -> str:
    """从插件的响应体里挑出错误说明；没有错误就返回空串。

    插件的 promptStream 在 startTurn 抛错时返回的是 **HTTP 200** + 这样的 JSON：

        {"status":"error","error":{"code":"start-failed",
         "message":"prompt rejected","where":"at admit (...)"},"choices":[]}

    它既不是 SSE、也没有 HTTP 错误码，所以**必须显式识别** —— 否则
    "响应里没找到正文"这条判断会顺手把唯一的线索丢掉，用户只看到兜底的 404。
    （2026-10-03 实测：正是这个吞错误让"图片发不出去"排查多绕了一大圈。）
    """
    if not isinstance(obj, dict):
        return ""
    err = obj.get("error")
    if isinstance(err, dict):
        msg = str(err.get("message") or "").strip()
        code = str(err.get("code") or "").strip()
        where = str(err.get("where") or "").strip()
        if not msg and not code:
            return ""
        out = msg if msg else "（插件未给出说明）"
        if code:
            out += "  [" + code + "]"
        if where:
            out += "  " + where
        return out
    if isinstance(err, str) and err.strip():
        return err.strip()
    if str(obj.get("status") or "").lower() == "error":
        return "插件返回了错误但没有给出说明"
    return ""


def is_html_content(content: str) -> bool:
    if not content or not isinstance(content, str):
        return False
    c = content.strip().lower()
    return (
        c.startswith("<!doctype") or
        c.startswith("<html") or
        "<title>dsh" in c or
        "window.__moduleloader__" in c or
        "window.__dsh_boot__" in c
    )

def extract_text_from_obj(obj) -> str:
    if obj is None:
        return ""
    if isinstance(obj, str):
        if is_html_content(obj):
            return ""
        return obj
    if isinstance(obj, list):
        parts = [extract_text_from_obj(item) for item in obj]
        return "\n".join(filter(None, parts))
    if isinstance(obj, dict):
        # Prefer delta / text / content / output / result / message
        for key in ["delta", "text", "content", "output", "result", "message"]:
            if key in obj and obj[key]:
                val = extract_text_from_obj(obj[key])
                if val:
                    return val
        if "parts" in obj and isinstance(obj["parts"], list):
            return extract_text_from_obj(obj["parts"])
    return ""

def extract_dsh_sessions_and_workspaces(obj, default_ws=""):
    """
    从宿主的响应里提取工作区与会话。

    注意 default_ws 默认为空：此前默认填 "deepseek-agent"，而本地根本没有这个
    目录，结果 App 的工作区下拉里永远挂着一个并不存在的选项，用户选中它发消息
    必然失败。取不到工作区就留空，让 App 显示"暂无目录"。
    """
    workspaces = set()
    sessions = []

    if isinstance(obj, str) and is_html_content(obj):
        return list(workspaces), sessions

    def process_item(it):
        if not isinstance(it, dict):
            return
        sid = it.get("sessionId") or it.get("sessionID") or it.get("id") or it.get("session_id") or it.get("uuid")
        if sid:
            ws = it.get("workspace") or default_ws
            if ws:
                workspaces.add(ws)
            title = str(it.get("title") or it.get("name") or it.get("topic") or it.get("summary") or it.get("prompt") or f"会话_{str(sid)[:6]}")
            updated = it.get("updatedAt") or it.get("createdAt") or it.get("time") or int(time.time() * 1000)
            row = {
                "id": str(sid),
                "sessionId": str(sid),
                "title": title,
                "workspace": ws,
                "updatedAt": updated
            }
            # 会话的**真实状态**必须原样透传：插件从宿主会话投影里读出
            # provider/model/reasoningEffort/permission 放在同一行里，此前这里只保留 5 个
            # 字段，等于把它们全丢了 —— App 因此永远看不到电脑端实际生效的档位，
            # 首启时显示的是自己存的旧值，还会在下一条消息把旧值推回宿主覆盖设置。
            for key in SESSION_STATE_KEYS:
                if it.get(key) is not None:
                    row[key] = it.get(key)
            sessions.append(row)

    if isinstance(obj, list):
        for it in obj:
            process_item(it)
    elif isinstance(obj, dict):
        if obj.get("workspaces") and isinstance(obj["workspaces"], list):
            for w in obj["workspaces"]:
                if isinstance(w, str):
                    workspaces.add(w)
                elif isinstance(w, dict) and (w.get("name") or w.get("id")):
                    workspaces.add(str(w.get("name") or w.get("id")))

        for candidate_key in ["sessions", "result", "payload", "items", "data", "chats", "history"]:
            val = obj.get(candidate_key)
            if isinstance(val, list):
                for it in val:
                    process_item(it)
            elif isinstance(val, dict):
                process_item(val)
                if val.get("sessions") and isinstance(val["sessions"], list):
                    for it in val["sessions"]:
                        process_item(it)
                if val.get("items") and isinstance(val["items"], list):
                    for it in val["items"]:
                        process_item(it)
        
        # If the dict itself is a session object
        if obj.get("sessionId") or obj.get("id"):
            process_item(obj)

    return list(workspaces), sessions

async def query_dsh_workspaces_and_sessions(harness_url: str):
    global LOCAL_SESSION_CACHE
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    # 不再预置 "deepseek-agent"：本地没有这个工作区，预置会让 App 显示一个
    # 并不存在的选项。真实列表由下面的 session.list RPC 结果填充。
    workspaces = []
    sessions = []
    # sessionId → 已排进结果的那一行（重复出现时原地补字段，而不是整行丢弃）
    index = {}

    for s in LOCAL_SESSION_CACHE:
        merge_session_row(sessions, index, s)
        ws = s.get("workspace") or ""
        if ws and ws not in workspaces:
            workspaces.append(ws)

    rpc_list_payload = {
        "type": "client-request",
        "rpcId": f"rpc_list_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}",
        "mode": "steer",
        "method": "session.list",
        "payload": {}
    }

    rpc_list_ws_payload = {
        "type": "client-request",
        "rpcId": f"rpc_list_ws_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}",
        "mode": "steer",
        "method": "session.list",
        # 这里此前写死 "deepseek-agent"，等于拿一个不存在的目录去查，
        # 查不到还会把这个名字带进工作区列表。改为不指定工作区。
        "payload": {}
    }

    rpc_workspace_payload = {
        "type": "client-request",
        "rpcId": f"rpc_ws_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}",
        "mode": "steer",
        "method": "workspace.list",
        "payload": {}
    }

    # 尝试直接通过本地 WebSocket RPC 查询宿主会话
    if HAS_WEBSOCKETS and not harness_base.startswith("https://"):
        ws_probe_urls = [
            f"{harness_base.replace('http://', 'ws://')}/v1/agent",
            f"{harness_base.replace('http://', 'ws://')}/agent",
            f"{harness_base.replace('http://', 'ws://')}"
        ]
        for ws_probe_url in ws_probe_urls:
            try:
                async with dsh_ws_connect(ws_probe_url, open_timeout=1.5, close_timeout=1.5) as local_ws:
                    for p in [rpc_list_ws_payload, rpc_list_payload, rpc_workspace_payload]:
                        try:
                            await local_ws.send(json.dumps(p))
                            resp_raw = await asyncio.wait_for(local_ws.recv(), timeout=1.5)
                            if not is_html_content(resp_raw):
                                resp_obj = json.loads(resp_raw)
                                found_ws, found_sess = extract_dsh_sessions_and_workspaces(resp_obj)
                                for w in found_ws:
                                    if w and w not in workspaces:
                                        workspaces.append(w)
                                for s in found_sess:
                                    merge_session_row(sessions, index, s)
                        except Exception:
                            continue
                    if len(sessions) > 0:
                        break
            except Exception:
                continue

    endpoints = [
        (f"{harness_base}/v1/sessions", "GET", None),
        (f"{harness_base}/api/sessions", "GET", None),
        (f"{harness_base}/v1/chat/sessions", "GET", None),
        (f"{harness_base}/api/workspaces", "GET", None),
        (f"{harness_base}/api/v1/sessions", "GET", None),
        (f"{harness_base}/api/session.list", "POST", rpc_list_payload),
        (f"{harness_base}/api/session.list", "POST", rpc_list_ws_payload),
    ]

    # Also test 3081 adapter if harness_url is 3080/3081
    adapter_base = harness_base
    if "3080" in harness_base:
        adapter_base = harness_base.replace("3080", "3081")
    if adapter_base != harness_base:
        endpoints.insert(0, (f"{adapter_base}/v1/sessions", "GET", None))
        endpoints.insert(1, (f"{adapter_base}/api/sessions", "GET", None))

    for ep, mth, pld in endpoints:
        def do_req(url=ep, method=mth, data_dict=pld):
            req_data = json.dumps(data_dict).encode("utf-8") if data_dict is not None else None
            req = urllib.request.Request(
                url,
                data=req_data,
                headers=dsh_headers(url),
                method=method
            )
            with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=2) as response:
                return response.read().decode("utf-8")

        try:
            raw = await loop.run_in_executor(None, do_req)
            if is_html_content(raw):
                continue
            resp = json.loads(raw)
            found_ws, found_sess = extract_dsh_sessions_and_workspaces(resp)
            for w in found_ws:
                if w and w not in workspaces:
                    workspaces.append(w)
            for s in found_sess:
                merge_session_row(sessions, index, s)
        except Exception:
            continue

    if len(sessions) > 0:
        LOCAL_SESSION_CACHE = list(sessions)

    return workspaces, sessions

ACTIVE_SESSION_REGISTRY = {}

# 最近一次 WebSocket 失败的时间戳：轮询通道据此决定"是否可以立刻尝试切回长连接"。
# 平时冷却 60 秒，避免在 WS 真的不可用时（代理封 WS 等）在两条通道之间来回弹；
# 但若是"中继正在启动"这类**临时**失败（HTTP 503），冷却缩短到 15 秒，
# 否则中继重启后要白等一分钟才切回长连接（实测过一次）。
_last_ws_failure_at = 0.0
_last_ws_failure_transient = False
WS_RETRY_COOLDOWN_SEC = 60
WS_RETRY_COOLDOWN_TRANSIENT_SEC = 15


def mark_ws_failure(transient: bool = False) -> None:
    """记录一次长连接失败。

    transient=True 表示"中继正在启动（HTTP 503）"这类很快就能好的失败 ——
    这种不该让用户等满 60 秒，也不该提示他重新配对。
    """
    global _last_ws_failure_at, _last_ws_failure_transient
    _last_ws_failure_at = time.time()
    if transient:
        _last_ws_failure_transient = True


def mark_ws_connected() -> None:
    """长连接建立成功：清掉"临时失败"标记，下次断线回到默认冷却时长。"""
    global _last_ws_failure_transient
    _last_ws_failure_transient = False

# WS 通道里跑着的任务协程引用。
# 为什么要留着：asyncio 只对任务持弱引用，光 create_task 不保存引用的话，
# 任务可能跑到一半被 GC 回收（官方文档明确提醒过）。任务结束后由回调移除。
RUNNING_WS_TASKS = set()

async def query_dsh_models(harness_url: str):
    """从本地宿主 (3080/3081) 获取可用模型列表与各模型的思考深度(推理等级)"""
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    candidates = [f"{harness_base}/v1/models"]
    if "3080" in harness_base:
        candidates.append(f"{harness_base.replace('3080', '3081')}/v1/models")
    elif "3081" in harness_base:
        candidates.append(f"{harness_base.replace('3081', '3080')}/v1/models")

    for url in candidates:
        def do_req():
            req = urllib.request.Request(
                url,
                headers=dsh_headers(url, {"User-Agent": "AetherX-Bridge/3.7"}),
                method="GET"
            )
            with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=3) as resp:
                return resp.read().decode("utf-8")
        try:
            raw = await loop.run_in_executor(None, do_req)
            if is_html_content(raw):
                continue
            data = json.loads(raw)
            if isinstance(data, dict) and "models" in data:
                models = data.get("models") or []
                # 用 providers 对照表补可读的分组名（App 按 provider 分组，组名优先用 providerName）
                names = {}
                provs = data.get("providers")
                if isinstance(provs, dict):
                    for pid, pv in provs.items():
                        if isinstance(pv, dict):
                            names[str(pid)] = pv.get("name") or pv.get("label") or pv.get("displayName") or str(pid)
                        elif isinstance(pv, str):
                            names[str(pid)] = pv
                elif isinstance(provs, list):
                    for pv in provs:
                        if isinstance(pv, dict) and pv.get("id"):
                            names[str(pv["id"])] = pv.get("name") or pv.get("label") or pv.get("displayName") or str(pv["id"])
                for m in models:
                    if isinstance(m, dict) and m.get("provider") and not m.get("providerName"):
                        m["providerName"] = names.get(str(m["provider"]), str(m["provider"]))
                return models
            elif isinstance(data, list):
                return data
        except Exception:
            continue
    return []

async def abort_dsh_session(harness_url: str, session_id: str):
    """中止本地宿主正在运行的任务轮次 (POST /v1/sessions/:id/abort)"""
    if not session_id:
        return False, "缺少 sessionId"
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    candidates = [
        f"{harness_base}/v1/sessions/{urllib.parse.quote(session_id)}/abort",
        f"{harness_base}/v1/agent/abort"
    ]
    if "3080" in harness_base:
        candidates.append(f"{harness_base.replace('3080', '3081')}/v1/sessions/{urllib.parse.quote(session_id)}/abort")

    for url in candidates:
        def do_abort():
            req = urllib.request.Request(
                url,
                data=json.dumps({"sessionId": session_id, "reason": "user_cancelled"}).encode("utf-8"),
                headers=dsh_headers(url),
                method="POST"
            )
            with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=3) as resp:
                return resp.read().decode("utf-8")
        try:
            raw = await loop.run_in_executor(None, do_abort)
            return True, raw
        except Exception as e:
            continue
    return False, "未能连接到宿主中止接口"

async def approve_dsh_session(harness_url: str, session_id: str, approval_id: str, action: str = "allow"):
    """向本地宿主提交越权操作的审批结果 (POST /v1/sessions/:id/approve)"""
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    candidates = [
        f"{harness_base}/v1/sessions/{urllib.parse.quote(session_id)}/approve",
        f"{harness_base}/v1/agent/approve"
    ]
    if "3080" in harness_base:
        candidates.append(f"{harness_base.replace('3080', '3081')}/v1/sessions/{urllib.parse.quote(session_id)}/approve")

    for url in candidates:
        def do_approve():
            req = urllib.request.Request(
                url,
                data=json.dumps({"approvalId": approval_id, "action": action}).encode("utf-8"),
                headers=dsh_headers(url),
                method="POST"
            )
            with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=4) as resp:
                return resp.read().decode("utf-8")
        try:
            raw = await loop.run_in_executor(None, do_approve)
            return True, raw
        except Exception as e:
            continue
    return False, "提交审批失败"

async def fetch_pending_questions(harness_url: str):
    """
    读取本地宿主里挂起的选择框 (GET /v1/user-questions/pending)。

    返回 list（可能为空）；**返回 None 表示本地插件不支持这个接口或没起来** ——
    调用方据此判断"App 侧能不能接管选择框"，不要把它和"没有待答问题"混为一谈。
    """
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    candidates = [f"{harness_base}/v1/user-questions/pending"]

    def do_get(url: str):
        req = urllib.request.Request(url, headers=dsh_headers(url), method="GET")
        with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=4) as resp:
            return resp.read().decode("utf-8")

    for url in candidates:
        try:
            raw = await loop.run_in_executor(None, lambda u=url: do_get(u))
            data = json.loads(raw)
            items = data.get("questions")
            if isinstance(items, list):
                return items
        except Exception:
            continue
    return None

async def answer_dsh_question(harness_url: str, question_id: str, answers, decline: bool = False):
    """
    把 App 的答复写回本地宿主。

    decline=True → POST /v1/user-questions/decline（用户在 App 上点"在电脑上回答"，
    宿主侧会把这个选择框交回电脑端网页弹窗），否则 POST /v1/user-questions/answer。
    """
    if not question_id:
        return False, "缺少 questionId"
    harness_base = harness_url.rstrip("/")
    suffix = "decline" if decline else "answer"
    loop = asyncio.get_running_loop()
    body = {"questionId": question_id}
    if not decline:
        body["answers"] = answers or []
    candidates = [f"{harness_base}/v1/user-questions/{suffix}"]

    last_error = None
    for url in candidates:
        def do_post(target: str = url):
            req = urllib.request.Request(
                target,
                data=json.dumps(body).encode("utf-8"),
                headers=dsh_headers(target),
                method="POST"
            )
            with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=5) as resp:
                return resp.read().decode("utf-8")
        try:
            raw = await loop.run_in_executor(None, do_post)
            return True, raw
        except Exception as e:
            last_error = e
            continue
    return False, f"提交选择框答复失败: {last_error if last_error is not None else '未知错误'}"

async def poll_dsh_questions_loop(sender, harness_url: str):
    """
    每 1s 拉一次宿主里挂起的选择框，经 sender 转发给中继 → App。

    sender(payload: dict) 是个协程函数：WS 通道下就是 ws.send(json.dumps(...))，
    HTTP 轮询通道下就是 POST /api/agent/waiting-question。

    为什么用轮询而不是让插件主动推：插件跑在宿主进程里，它没有中继 Token、也
    不知道中继地址；而桥接脚本两样都有。**顺带**，这个轮询本身就是"App 侧在线"
    的心跳 —— 插件只在最近 15s 内被轮询过时才把问题交给 App（见插件里的
    QUESTION_ARM_MS），否则原样走电脑端网页弹窗，行为与装这个功能之前一致。
    """
    known: dict = {}
    not_ready_warned = False
    print("\033[96m[选择框] 轮询已启动：宿主里 ask_user_question 的提问会经中继转发到 App\033[0m")
    while True:
        try:
            items = await fetch_pending_questions(harness_url)
        except Exception:
            items = None
        if items is None:
            # 插件不支持/宿主没起来：慢一点重试，别刷屏（只提示一次）
            if not not_ready_warned:
                print("\033[93m[选择框] 本地宿主还没有 /v1/user-questions 接口（重启宿主让插件生效后即可转发）\033[0m")
                not_ready_warned = True
            await asyncio.sleep(3)
            continue
        not_ready_warned = False
        current = set()
        for item in items:
            if not isinstance(item, dict):
                continue
            qid = str(item.get("questionId") or "")
            if not qid:
                continue
            current.add(qid)
            # 状态机：pending（刚问不久）→ waiting（等超过 5 分钟但**仍在等**，本轮不会
            # 交给模型）→ orphaned（挂满 24h 已中止本轮，答复走续跑）。任一变化都推给
            # App，卡片文案跟着变；只有状态没变才跳过。
            state = str(item.get("state") or ("orphaned" if item.get("deferred") else "pending"))
            if qid in known and known[qid] == state:
                continue
            try:
                await sender({
                    "type": "waiting_question",
                    "questionId": qid,
                    "sessionId": item.get("sessionId"),
                    "questions": item.get("questions") or [],
                    "state": state,
                    "deferred": state == "orphaned",
                    "timestamp": int(time.time() * 1000)
                })
                known[qid] = state
                if state == "orphaned":
                    print(f"\033[93m[选择框] {qid} 已中止本轮、转为延后待答（答复将走续跑）\033[0m")
                elif state == "waiting":
                    print(f"\033[93m[选择框] {qid} 已等待较久，仍在挂起等答复（本轮不会交给模型）\033[0m")
                else:
                    print(f"\033[96m[选择框] 已把宿主的选择框转发给 App: {qid}\033[0m")
            except Exception:
                pass
        for qid in list(known.keys()):
            if qid in current:
                continue
            known.pop(qid, None)
            try:
                await sender({
                    "type": "question_resolved",
                    "questionId": qid,
                    "reason": "closed",
                    "timestamp": int(time.time() * 1000)
                })
            except Exception:
                pass
        await asyncio.sleep(1)

async def fetch_pending_approvals(harness_url: str):
    """
    读取本地宿主里挂起的审批 (GET /v1/agent/approvals/pending)。

    返回 list（可能为空）；**返回 None 表示插件不支持这个接口或没起来** ——
    调用方据此区分"App 侧能不能接管审批"与"当前没有待审批"。
    """
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    candidates = [f"{harness_base}/v1/agent/approvals/pending"]

    def do_get(url: str):
        req = urllib.request.Request(url, headers=dsh_headers(url), method="GET")
        with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=4) as resp:
            return resp.read().decode("utf-8")

    for url in candidates:
        try:
            raw = await loop.run_in_executor(None, lambda u=url: do_get(u))
            data = json.loads(raw)
            items = data.get("approvals")
            if isinstance(items, list):
                return items
        except Exception:
            continue
    return None

async def approve_dsh_approval(harness_url: str, approval_id: str, action: str = "allow"):
    """
    按 approvalId 直接答复一个审批 (POST /v1/agent/approve)。

    为什么需要它（而不是只走任务注册表）：审批并不一定发生在"App 发起的那一轮"里 ——
    宿主网页端自己跑的任务、文件沙箱越权升级（sandbox_permissions）都会产生审批，
    这些审批没有 taskId，注册表里查不到，旧逻辑直接静默丢弃，用户只看到电脑端一直卡着。
    """
    if not approval_id:
        return False, "缺少 approvalId"
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    body = {"approvalId": approval_id, "action": action or "allow"}
    candidates = [f"{harness_base}/v1/agent/approve"]

    last_error = None
    for url in candidates:
        def do_post(target: str = url):
            req = urllib.request.Request(
                target,
                data=json.dumps(body).encode("utf-8"),
                headers=dsh_headers(target),
                method="POST"
            )
            with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=5) as resp:
                return resp.read().decode("utf-8")

        try:
            raw = await loop.run_in_executor(None, do_post)
            return True, raw
        except Exception as e:
            last_error = e
            continue
    return False, f"提交审批决定失败: {last_error if last_error is not None else '未知错误'}"

async def poll_dsh_approvals_loop(sender, harness_url: str):
    """
    每 1s 拉一次宿主里挂起的审批，经 sender 转发给中继 → App 卡片。

    与 poll_dsh_questions_loop 完全对称（sender 的两种形态、心跳语义都相同）。
    存在的意义：审批原先只在"手机发起那一轮的 SSE 流"里出现，换个场景（网页端跑的任务、
    文件沙箱升级）手机永远收不到，而插件侧还会一直挂着等 —— 两边都卡住。
    """
    known: dict = {}
    not_ready_warned = False
    print("\033[96m[审批] 轮询已启动：宿主的授权请求（含文件沙箱升级）会经中继转发到 App\033[0m")
    while True:
        try:
            items = await fetch_pending_approvals(harness_url)
        except Exception:
            items = None
        if items is None:
            if not not_ready_warned:
                print("\033[93m[审批] 本地宿主还没有 /v1/agent/approvals 接口（重启宿主让插件生效后即可转发）\033[0m")
                not_ready_warned = True
            await asyncio.sleep(3)
            continue
        not_ready_warned = False
        current = set()
        for item in items:
            if not isinstance(item, dict):
                continue
            aid = str(item.get("approvalId") or "")
            if not aid:
                continue
            current.add(aid)
            state = str(item.get("state") or ("orphaned" if item.get("deferred") else "pending"))
            # 与选择框同一套状态机（pending / waiting / orphaned），变了才推
            if aid in known and known[aid] == state:
                continue
            try:
                await sender({
                    "type": "approval_requested",
                    "approvalId": aid,
                    "sessionId": item.get("sessionId"),
                    "tool": item.get("tool") or "tool",
                    "reason": item.get("reason") or "",
                    "state": state,
                    "deferred": state == "orphaned",
                    "timestamp": int(time.time() * 1000)
                })
                known[aid] = state
                if state == "orphaned":
                    print(f"\033[93m[审批] {aid} 已中止本轮、转为延后待批（批准将走续跑）\033[0m")
                elif state == "waiting":
                    print(f"\033[93m[审批] {aid} 已等待较久，仍在挂起等决定（本轮不会交给模型）\033[0m")
                else:
                    print(f"\033[96m[审批] 已把宿主的授权请求转发给 App: {aid}（{item.get('tool') or 'tool'}）\033[0m")
            except Exception:
                pass
        for aid in list(known.keys()):
            if aid in current:
                continue
            known.pop(aid, None)
            try:
                await sender({
                    "type": "approval_closed",
                    "approvalId": aid,
                    "reason": "resolved",
                    "timestamp": int(time.time() * 1000)
                })
            except Exception:
                pass
        await asyncio.sleep(1)


async def rename_dsh_session(harness_url: str, session_id: str, title: str):
    """重命名本地宿主会话（DSH 0.3：HTTP unary Remote RPC `session/rename`）。

    旧的 PATCH /v1/sessions/:id 是 0.2 时代的路由，0.3 已移除；继续走它会让
    App 上的改名永远到不了 DSH。标题是 DSH 的会话投影，改完由目录同步带回 App。
    """
    if not session_id or not title:
        return False, "缺少会话ID或标题"
    sid = str(session_id).strip()
    if sid.startswith("dsh:"):
        sid = sid[4:]
    clean_title = str(title).strip()[:200]
    if not sid or not clean_title:
        return False, "缺少会话ID或标题"
    ok, val = await dsh_remote_rpc(
        harness_url,
        "session/rename",
        {"request": {"sessionId": sid, "title": clean_title}},
        timeout=6.0,
    )
    if ok:
        return True, val
    return False, str(val)

async def apply_dsh_session_permission(harness_url: str, session_id: str, preset: str):
    """
    立即切换某个宿主会话的权限预设 (POST /v1/session/permission)。

    为什么要看回执而不是只看 HTTP 200：插件早先那版是"往会话排一条 /permission 文本"
    然后无条件回 applied:true —— 宿主并不把排队文本当命令，于是 App 上"切换成功"
    是假的（会话日志里 permission/preset 事件始终只有建会话那一条）。现在插件返回
    真实结果，这里必须解析 applied/current，避免再把假成功透传给 App。
    """
    if not session_id or not preset:
        return False, "缺少会话ID或权限预设"
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    candidates = [f"{harness_base}/v1/session/permission"]
    if "3080" in harness_base:
        candidates.append(f"{harness_base.replace('3080', '3081')}/v1/session/permission")

    for url in candidates:
        def do_post():
            req = urllib.request.Request(
                url,
                data=json.dumps({"sessionId": session_id, "preset": preset}).encode("utf-8"),
                headers=dsh_headers(url, {"Content-Type": "application/json; charset=utf-8"}),
                method="POST"
            )
            with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=6) as resp:
                return resp.read().decode("utf-8")
        try:
            raw = await loop.run_in_executor(None, do_post)
            try:
                payload = json.loads(raw)
            except Exception:
                return True, raw
            if payload.get("applied") is False:
                current = payload.get("current")
                return False, (
                    f"宿主未应用该预设（当前实际为 {current or '未知'}）"
                    if current else "宿主未应用该预设"
                )
            return True, raw
        except urllib.error.HTTPError as he:
            # 4xx 是"预设名不合法"这类业务错误：把宿主的原话带回去，
            # 别笼统说成"接口不可用"，否则用户不知道错在哪
            try:
                detail = he.read().decode("utf-8", "replace")
            except Exception:
                detail = f"HTTP {he.code}"
            return False, detail
        except Exception:
            continue
    return False, "权限切换失败：本地宿主未响应（可能插件版本过旧，缺少 /v1/session/permission）"

async def query_dsh_session_permission(harness_url: str, session_id: str):
    """
    读取会话**真实生效**的权限预设 (GET /v1/session/permission)。

    用于对账：App 显示的是本地设置，电脑端可能被别处改过；有了这个接口就能
    以宿主为准回写，而不是各说各话。
    """
    if not session_id:
        return None
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    quoted = urllib.parse.quote(session_id, safe="")
    candidates = [f"{harness_base}/v1/session/permission?sessionId={quoted}"]
    if "3080" in harness_base:
        candidates.append(f"{harness_base.replace('3080', '3081')}/v1/session/permission?sessionId={quoted}")

    def do_get(url: str):
        req = urllib.request.Request(url, headers=dsh_headers(url), method="GET")
        with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=6) as resp:
            return resp.read().decode("utf-8")

    for url in candidates:
        try:
            raw = await loop.run_in_executor(None, lambda u=url: do_get(u))
            data = json.loads(raw)
            preset = data.get("preset")
            if isinstance(preset, str) and preset:
                return preset
        except Exception:
            continue
    return None

async def apply_dsh_session_model(harness_url: str, session_id: str, model: str, reasoning_effort: str):
    """
    立即切换某个宿主会话的模型档位/思考深度 (POST /v1/session/model)。

    对应宿主的 sessionController.selectModel —— 官方接口，不需要重启会话即可
    生效；以前只在"下一轮对话开始时"调用一次，所以 App 上切换看着不实时。
    """
    if not session_id:
        return False, "缺少会话ID"
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    candidates = [f"{harness_base}/v1/session/model"]
    if "3080" in harness_base:
        candidates.append(f"{harness_base.replace('3080', '3081')}/v1/session/model")

    if not model:
        # 宿主 selectModel 必须带 model，只给档位必然 400 model-required
        return False, "切换失败：App 未传 model（宿主要求必须同时指定模型 ID）"

    body = {"sessionId": session_id, "model": model}
    if reasoning_effort and reasoning_effort != "default":
        body["reasoningEffort"] = reasoning_effort

    last_conn_err = None
    for url in candidates:
        def do_post(url=url):
            req = urllib.request.Request(
                url,
                data=json.dumps(body).encode("utf-8"),
                headers=dsh_headers(url, {"Content-Type": "application/json; charset=utf-8"}),
                method="POST"
            )
            with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=3) as resp:
                return resp.read().decode("utf-8")
        try:
            raw = await loop.run_in_executor(None, do_post)
            try:
                logger.info(f"[session/model] OK model={model} effort={reasoning_effort} -> {raw[:200]}")
            except Exception:
                pass
            return True, raw
        except urllib.error.HTTPError as e:
            # 宿主已响应但拒绝：把真实原因带回 App，不再尝试其它端口
            detail = ""
            try:
                text = e.read().decode("utf-8", "replace")
                try:
                    err = (json.loads(text) or {}).get("error") or {}
                    detail = f"{err.get('code', '')}: {err.get('message', '')}".strip(": ")
                except Exception:
                    detail = text[:300]
            except Exception:
                pass
            msg = f"切换失败：宿主返回 HTTP {e.code}" + (f"（{detail}）" if detail else "") + f"，model={model}"
            try:
                logger.warning(f"[session/model] {msg}")
            except Exception:
                pass
            return False, msg
        except Exception as e:
            last_conn_err = e
            continue
    return False, f"切换失败：本地宿主无法连接（{last_conn_err!r}）"

async def query_dsh_permission_presets(harness_url: str):
    """读取本地宿主真实可用的权限预设列表 (GET /v1/permission-presets)。"""
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    candidates = [f"{harness_base}/v1/permission-presets"]
    if "3080" in harness_base:
        candidates.append(f"{harness_base.replace('3080', '3081')}/v1/permission-presets")
    for url in candidates:
        def do_get():
            req = urllib.request.Request(url, headers=dsh_headers(url), method="GET")
            with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=5) as resp:
                return resp.read().decode("utf-8")
        try:
            raw = await loop.run_in_executor(None, do_get)
            parsed = json.loads(raw)
            presets = parsed.get("presets") if isinstance(parsed, dict) else None
            if isinstance(presets, list):
                return True, presets
        except Exception:
            continue
    return False, []


async def try_handle_dsh_command(prompt: str, session_id: str, harness_url: str):
    """
    把 App 里敲的宿主斜杠命令**当命令执行**，而不是丢给 Agent 当提示词。

    背景：在 App 聊天框里发 `/permission danger-full-access`，走的是提示词通道，
    宿主只会把它当成一句话交给模型 —— 权限一点没变，用户却以为命令生效了。
    这里在派发任务前拦一道：整条消息就是一条已知命令时，直接调对应接口执行，
    并把结果作为本轮回复返回。

    目前接管 /permission（本地插件已有即时接口）。返回 (success, output) 表示
    已接管；返回 None 表示不是已知命令，按普通任务继续走。
    """
    text = (prompt or "").strip()
    if not text.startswith("/"):
        return None
    # 只处理"整条消息就是一条命令"，避免误伤正文里带斜杠的正常提问
    if len(text.splitlines()) > 1:
        return None

    parts = text.split()
    name = parts[0][1:].lower()
    if name != "permission":
        return None

    if not session_id:
        return False, "❌ 需要先在 App 里选择一个会话，才能切换权限预设"

    arg = parts[1].strip() if len(parts) > 1 else ""

    # 不带参数：列出当前可用预设
    if not arg:
        ok, presets = await query_dsh_permission_presets(harness_url)
        if not ok or not presets:
            return False, "❌ 读取权限预设失败：请确认本地宿主与 app-bridge 插件正常"
        names = "、".join(str(p.get("id")) for p in presets if p.get("id"))
        return True, f"可用权限预设：{names}\n用法：/permission <预设名>"

    ok, raw = await apply_dsh_session_permission(harness_url, session_id, arg)
    detail = raw if isinstance(raw, str) else str(raw)
    if ok and '"success"' in detail:
        return True, f"✅ 已把当前会话的权限预设切换为「{arg}」"
    return False, f"❌ 切换权限预设失败：{detail}"

async def dsh_set_session_archived(harness_url: str, session_id: str, archived: bool):
    """DSH 0.3 归档 / 取消归档（HTTP unary Remote RPC：workspace/archiveSession | unarchiveSession）。

    旧的 DELETE /v1/sessions/:id 是 0.2 时代的东西，0.3 已没有这个路由；
    归档只是从工作区分组里隐藏，会话本身和文件都不动。返回 (ok, 响应或错误串)。
    """
    if not session_id:
        return False, "缺少会话ID"
    method = "workspace/archiveSession" if archived else "workspace/unarchiveSession"
    # 归档正在跑的会话会被 DSH 拒绝（workspace/session-active）；这里不传 stopActivity，
    # 失败就把原因原样带回 App，不替用户把正在跑的任务停掉。
    ok, val = await dsh_remote_rpc(
        harness_url, method, {"request": {"sessionId": session_id}}, timeout=8.0
    )
    if ok and isinstance(val, dict):
        return True, val
    return False, str(val)


async def dsh_get_archived_session_ids(harness_url: str):
    """读 DSH 当前的归档集合（id 集合）；失败返回 None。

    DSH 0.3 只把归档集合放在 workspace/follow 的流式基线里，没有独立的 unary 读接口。
    `workspace/unarchiveSession` 对「没归档 / 不存在」的 id 是幂等的 no-op，响应里会带
    完整的 archivedSessionIds —— 所以拿一个绝不可能存在的哨兵 id 去调一次，只读不写。
    """
    ok, val = await dsh_remote_rpc(
        harness_url,
        "workspace/unarchiveSession",
        {"request": {"sessionId": "__lxai_read_archived_probe__"}},
        timeout=5.0,
    )
    if ok and isinstance(val, dict) and isinstance(val.get("archivedSessionIds"), list):
        return {str(x) for x in val.get("archivedSessionIds") if x}
    return None


async def archive_dsh_session(harness_url: str, session_id: str):
    """归档本地宿主会话（改走 DSH 0.3 的 workspace/archiveSession）。"""
    ok, val = await dsh_set_session_archived(harness_url, session_id, True)
    if ok:
        return True, json.dumps(val, ensure_ascii=False)
    return False, val

# 工具参数摘要按这个顺序找第一个有值的键（不同工具关心的键不一样）
_TOOL_SUMMARY_KEYS = (
    "command", "file_path", "filePath", "path", "pattern", "query", "url",
    "prompt", "title", "sessionId", "session_id",
)

# 工具输出（tool/result）与工具参数随 step 上报时的长度上限：够看清报错与回显，
# 又不至于把消息体积顶爆（它会被折进行动行、跟着消息落库上云）。
TOOL_OUTPUT_MAX_CHARS = 16000
TOOL_INPUT_MAX_CHARS = 16000


def prettify_tool_input(tool_input) -> str:
    """把工具参数整成**可读的多行 JSON**。

    插件给过来的是模型原始产出的 `arguments` —— 一个 JSON **字符串**。以前的写法是
    "是字符串就原样用"，于是 App 的展开里是一整行几百字的 JSON（用户实测："pwsh 没排版"）。
    这里先尝试解析成对象再缩进输出；解析不了就原样返回。
    """
    if isinstance(tool_input, (dict, list)):
        try:
            return json.dumps(tool_input, ensure_ascii=False, indent=2)
        except Exception:
            return str(tool_input)
    text = tool_input if isinstance(tool_input, str) else str(tool_input)
    stripped = text.strip()
    if stripped[:1] in ("{", "["):
        try:
            return json.dumps(json.loads(stripped), ensure_ascii=False, indent=2)
        except Exception:
            pass
    return text


def summarize_tool_input(tool_name: str, tool_input) -> str:
    """把工具参数压成**一行**摘要，供 App 的「执行步骤」显示。

    以前是把参数 JSON 原样截 120 字符丢给界面 —— `ask_user_question` 那类工具会糊出
    一整屏 JSON（用户实测反馈："执行步骤里应该精简一下"）。这里改成取一个关键值做摘要；
    完整参数仍会随同一条 step 的 `detail` 字段发上去，App 里点一下就能展开看。

    返回空串 = 没有可展示的参数（调用方只显示工具名）。
    """
    try:
        data = tool_input
        if isinstance(data, str):
            text = data.strip()
            if not text:
                return ""
            try:
                data = json.loads(text)
            except Exception:
                return text.splitlines()[0][:100]
        if not isinstance(data, dict):
            return str(data)[:100]

        if tool_name == "ask_user_question" and isinstance(data.get("questions"), list):
            heads = []
            for item in data["questions"][:3]:
                if isinstance(item, dict):
                    head = str(item.get("header") or item.get("question") or "").strip()
                    if head:
                        heads.append(head[:16])
            suffix = f"：{' / '.join(heads)}" if heads else ""
            return f"{len(data['questions'])} 个问题{suffix}"

        # 工具自己的 description 最贴近"这一步在干什么"（DSH 网页端显示的就是它），
        # 优先于命令行原文 —— 否则 pwsh 那一行会把整条命令铺满。
        description = str(data.get("description") or "").strip()
        if description:
            return description if len(description) <= 96 else description[:96] + "…"

        for key in _TOOL_SUMMARY_KEYS:
            value = data.get(key)
            if value is None or value == "":
                continue
            if isinstance(value, (dict, list)):
                value = json.dumps(value, ensure_ascii=False)
            text = " ".join(str(value).split())
            if not text:
                continue
            return text if len(text) <= 96 else text[:96] + "…"

        for key, value in data.items():
            if value in (None, "", [], {}):
                continue
            text = " ".join(str(value).split())
            if not text:
                continue
            return f"{key}={text if len(text) <= 80 else text[:80] + '…'}"
    except Exception:
        pass
    return ""


async def execute_dsh_sse_stream(
    harness_base: str,
    target_workspace: str,
    model_name: str,
    active_session_id: str,
    prompt: str,
    reasoning_effort: str,
    permission: str,
    on_step_callback,
    extra_chat_config: dict = None,
    on_approval_callback = None,
    on_content_callback = None,
    images: list = None
):
    """
    通过宿主 3080 SSE 流式端点 (POST /v1/agent/prompt/stream) 执行任务并实时推送思考与工具事件

    on_content_callback: 宿主正在产出的**正文**（assistant 的 text 块）增量。
    为什么要单独一路：以前正文只在整轮结束时才作为 output 回传，于是「宿主在等用户
    拍板」的那段时间里，App 上只有思考与工具步骤、看不到 Agent 说的任何一句话
    （用户实测反馈："没有展示你给我发的内容"）。
    """
    loop = asyncio.get_running_loop()
    # ⚠️ 只在「设置里填的那个宿主地址」上、只调插件提供的这一条执行端点
    #    （2026-10-25 用户决定去掉降级链：要可预测、失败立刻暴露）。
    #    以前这里还有 /v1/agent/prompt 和一个 3081 适配器候选，而 3081 在本机根本
    #    不存在 —— 每个候选都要等一次失败超时，用户感知成"卡很久然后报 HTTP 404"。
    endpoints = [f"{harness_base}/v1/agent/prompt/stream"]

    real_session_id = None
    if active_session_id and active_session_id not in ("__auto__", "__auto_new__", "default_session", "none", "null"):
        real_session_id = active_session_id

    payload = {
        "prompt": prompt or "",
        "model": model_name or "deepseek-v4-flash",
        "workspace": target_workspace or ""
    }
    # 图片原样透传给插件：插件会用 `ctx.attachments.admitPromptContent()` 校验、持久化，
    # 再换成宿主认的持久引用。**桥接这一层不做任何解码/重编码** —— 宿主要求 base64 规范，
    # 动一个字节就会 INVALID_IMAGE_BASE64。
    if isinstance(images, list) and len(images) > 0:
        payload["images"] = images
    if real_session_id:
        payload["sessionId"] = real_session_id
    if reasoning_effort and reasoning_effort != "default":
        payload["reasoningEffort"] = reasoning_effort
        payload["reasoning_effort"] = reasoning_effort

    # 执行权限：**不再**把 permission 塞进 payload。
    #
    # 以前带上它，插件就会"往会话里排一条 `/permission <preset>` 文本"来生效 —— 而宿主
    # 不会把排队文本当命令执行：用户每从手机发一条消息，会话里就多一条 /permission 垃圾
    # （和正文同一秒进同一个 turn，在 GUI 队列里看着就是"成对消息"），权限却从未真正改变。
    # 现在改由桥接直接调插件的真接口即时切换（与 WS 通道同一套做法）。
    if permission and real_session_id:
        try:
            perm_ok, perm_res = await apply_dsh_session_permission(harness_base, real_session_id, permission)
            if not perm_ok:
                await on_step_callback(f"⚠️ 执行权限未切换：{perm_res}")
        except Exception as perm_err:
            await on_step_callback(f"⚠️ 执行权限下发异常（忽略，继续本轮）：{perm_err}")
    # 没有会话 id 时不再回填默认权限：那只会让插件又排一条无效的 /permission 文本

    # 流真断了时的补账基准：已知真实会话就先记下当前游标；新会话等插件发 started 事件再填。
    recovery_session_id = real_session_id or ""
    recovery_baseline_seq = None
    if real_session_id:
        try:
            st_ok, st_val = await dsh_session_state_snapshot(harness_base, real_session_id, timeout=4.0)
            if st_ok and isinstance(st_val, dict) and isinstance(st_val.get("cursor"), int):
                recovery_baseline_seq = int(st_val["cursor"])
        except Exception:
            pass

    req_data = json.dumps(payload).encode("utf-8")

    for target_url in endpoints:
        def stream_request_worker(q: asyncio.Queue):
            # 必须带宿主的自签 Cookie：宿主的 /v1 通道在「浏览器信任栅栏」之下，
            # 少了它一律 401 —— 主通道会静默失败、然后退化到备用通道也 401，
            # 用户看到的就是"发消息必失败"。这里以前是自己拼 headers，漏了 Cookie。
            headers = dsh_headers(target_url, {
                "Content-Type": "application/json; charset=utf-8",
                "Accept": "text/event-stream, application/json",
                "User-Agent": "AetherX-Bridge/3.7",
            })
            auth_key = (extra_chat_config or {}).get("apiKey")
            if auth_key:
                headers["Authorization"] = f"Bearer {auth_key}"

            req = urllib.request.Request(target_url, data=req_data, headers=headers, method="POST")
            try:
                with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=600) as response:
                    content_type = response.headers.get("Content-Type", "")
                    if "text/event-stream" not in content_type and "json" in content_type:
                        # 非 SSE，按普通 JSON 读取
                        raw_body = response.read().decode("utf-8")
                        loop.call_soon_threadsafe(q.put_nowait, ("sync_json", raw_body))
                        return

                    current_event = "message"
                    data_lines = []

                    while True:
                        raw_line = response.readline()
                        if not raw_line:
                            break
                        line = raw_line.decode("utf-8", errors="replace")
                        line_s = line.strip()

                        # 心跳保持：把注释行也投进队列当作活动信号（以前直接丢掉，
                        # 首个事件等待会把“还活着但沉默”的长任务误判成超时）。
                        if line_s.startswith(":"):
                            loop.call_soon_threadsafe(q.put_nowait, ("heartbeat", None))
                            continue

                        if line_s.startswith("event:"):
                            current_event = line_s[6:].strip()
                        elif line_s.startswith("data:"):
                            data_lines.append(line_s[5:].strip())
                        elif line_s == "":
                            # 空行标志着一次 SSE 数据块完成
                            if data_lines:
                                chunk_data = "\n".join(data_lines)
                                loop.call_soon_threadsafe(q.put_nowait, (current_event, chunk_data))
                                data_lines = []
                                current_event = "message"

                    loop.call_soon_threadsafe(q.put_nowait, ("stream_end", None))
            except Exception as e:
                loop.call_soon_threadsafe(q.put_nowait, ("stream_error", str(e)))

        msg_queue = asyncio.Queue()
        stream_thread = threading.Thread(target=stream_request_worker, args=(msg_queue,), daemon=True)
        stream_thread.start()

        accumulated_content = []
        accumulated_reasoning = []
        saw_done = False

        while True:
            try:
                # 等待事件本身不再设“首事件 600 秒 / 静默 20 秒”硬截止：
                # 插件每 5 秒都会发 `: keep-alive`，这里把心跳当活动信号，
                # 只要负责读流的线程还活着就继续等 —— 长任务可以跑数小时。
                ev_type, ev_data = await asyncio.wait_for(msg_queue.get(), timeout=20.0)
            except asyncio.TimeoutError:
                if stream_thread.is_alive():
                    continue
                break

            if ev_type == "heartbeat":
                continue

            if ev_type == "started":
                try:
                    started_json = json.loads(ev_data) if ev_data else {}
                except Exception:
                    started_json = {}
                if isinstance(started_json.get("sessionId"), str) and started_json["sessionId"]:
                    recovery_session_id = started_json["sessionId"]
                if isinstance(started_json.get("sinceSeq"), int):
                    recovery_baseline_seq = int(started_json["sinceSeq"])
                continue

            if ev_type == "stream_error":
                break

            if ev_type == "stream_end":
                break

            if ev_type == "sync_json":
                try:
                    j = json.loads(ev_data)
                    # ⚠️ 插件在 startTurn 抛错时返回的是 **HTTP 200 + `{status:'error',
                    #    error:{code,message}}`**（不是 SSE，也不是 4xx/5xx）。以前这里只找正文，
                    #    错误信息被整个吞掉 —— 用户只看到兜底的"HTTP 404 (Not Found)"，
                    #    真因（2026-10-03 那次是 `prompt rejected`）永远浮不出来，
                    #    排查时白绕一大圈。所以先把错误挑明。
                    plugin_err = extract_plugin_error(j)
                    if plugin_err:
                        await on_step_callback(f"❌ 宿主拒绝了本轮任务：{plugin_err}")
                        return False, f"宿主拒绝本轮任务：{plugin_err}"
                    extracted = extract_text_from_obj(j)
                    if extracted and not is_html_content(extracted):
                        return True, extracted
                except Exception:
                    pass
                break

            # 处理 SSE 结构
            try:
                parsed_json = json.loads(ev_data) if ev_data else {}
            except Exception:
                parsed_json = {"raw": ev_data}

            if ev_type == "reasoning":
                txt = parsed_json.get("content", "")
                if txt:
                    accumulated_reasoning.append(txt)
                    # kind=thinking：App 按类型分行渲染（思考行 / 行动行），
                    # 不再靠 emoji 前缀猜
                    await on_step_callback(txt, "", "thinking")
            elif ev_type == "content":
                txt = parsed_json.get("content", "")
                if txt:
                    accumulated_content.append(txt)
                    if on_content_callback:
                        try:
                            await on_content_callback(txt)
                        except Exception:
                            pass
            elif ev_type == "tool_start":
                tool_name = parsed_json.get("tool", "工具")
                tool_input = parsed_json.get("input", "")
                call_id = str(parsed_json.get("id", "") or "")
                # 摘要进"执行步骤"（一行），完整参数走 detail 随同一条 step 发上去，
                # 由 App 折叠展示 —— 参数先整成多行 JSON，别让整条命令糊成一行。
                summary = summarize_tool_input(tool_name, tool_input)
                detail = prettify_tool_input(tool_input)
                if len(detail) > TOOL_INPUT_MAX_CHARS:
                    detail = detail[:TOOL_INPUT_MAX_CHARS] + "\n…（已截断）"
                step_line = f"🔧 [执行工具] {tool_name} · {summary}" if summary else f"🔧 [执行工具] {tool_name}"
                await on_step_callback(step_line, detail, "action", tool_name, "", call_id)
            elif ev_type == "tool_end":
                tool_name = parsed_json.get("tool", "工具")
                status = parsed_json.get("status", "success")
                call_id = str(parsed_json.get("id", "") or "")
                # 工具输出以前**被直接丢掉**（App 只能看到"✓ 工具完成"一行），
                # 这里原样带上去，由 App 折进对应行动行的展开内容 ——
                # DSH 里工具输入与输出也是同一行的展开，用户要的就是"保真转发"。
                output = parsed_json.get("output", "")
                if not isinstance(output, str):
                    output = json.dumps(output, ensure_ascii=False, indent=2) if output else ""
                if len(output) > TOOL_OUTPUT_MAX_CHARS:
                    output = output[:TOOL_OUTPUT_MAX_CHARS] + "\n…（已截断）"
                await on_step_callback(
                    f"✓ [工具完成] {tool_name} (状态: {status})",
                    output,
                    "result",
                    tool_name,
                    status,
                    call_id,
                )
            elif ev_type == "waiting_approval":
                approval_id = parsed_json.get("approvalId")
                tool_name = parsed_json.get("tool", "越权操作")
                await on_step_callback(f"⚠️ [等待审批] 本地 Agent 正在请求执行敏感操作: {tool_name} (审批ID: {approval_id})")
                if on_approval_callback:
                    await on_approval_callback(parsed_json)
            elif ev_type == "approval_resolved":
                outcome = parsed_json.get("outcome", "")
                await on_step_callback(f"✓ [审批结果] 操作已被裁决: {outcome}")
            elif ev_type == "done":
                saw_done = True
                await on_step_callback(f"✅ [执行完成] 本地智能体已完成本轮所有操作")
                break
            elif ev_type == "error":
                err_msg = parsed_json.get("message", ev_data)
                await on_step_callback(f"❌ [宿主报错] {err_msg}")
                break

        final_content = "".join(accumulated_content).strip()

        # 流在 turn/end 之前断了（插件/网络/旧版 10 分钟超时都算）：不直接把整轮判失败。
        # 只要知道是哪个 DSH 会话、从哪个 seq 起算本轮，就等 DSH 自己跑完，再从会话事件
        # 里把本轮最终 assistant 正文补回来 —— 手机端最终仍能拿到完整回答。
        if not saw_done and recovery_session_id and recovery_baseline_seq is not None:
            await on_step_callback("⚠️ 流式连接中断，正在等待电脑端 DSH 完成并补回本轮结果…")
            recovered = await recover_session_turn_text(
                harness_base, recovery_session_id, recovery_baseline_seq
            )
            if recovered:
                await on_step_callback("✅ 已从 DSH 会话事件补回本轮最终回答")
                return True, recovered

        if final_content and not is_html_content(final_content):
            return True, final_content

        # ⚠️ 2026-12-24：**绝不能把思考过程当成正式回答回传**。
        # 长任务时 SSE 可能在思考阶段就断开（正文事件还没到），以前这里用
        # `【思考过程】\n...` 兜底当结果，手机 App 就会把模型的英文思考过程
        # 显示成助手回复，而电脑端 DSH 里其实有正式回答。思考过程已经通过
        # on_step_callback(..., 'thinking') 作为过程步骤展示；没有正文就明确报错。
        if accumulated_reasoning:
            await on_step_callback(
                "⚠️ 本轮只收到思考过程，没有收到正式回答（可能是长任务期间流式连接中断）"
            )
            return False, (
                "❌ 本轮没有收到正式回答：只收到了思考/工具过程，可能是长任务期间流式连接中断。\n"
                "   任务可能仍在电脑端继续执行，请稍后到电脑端 DSH 查看结果，或重新发送。"
            )

    return False, None

async def create_dsh_session_explicit(harness_url: str, workspace: str = "", title: str = None, model: str = "deepseek-chat"):
    global LOCAL_SESSION_CACHE
    harness_base = harness_url.rstrip("/")
    loop = asyncio.get_running_loop()
    from datetime import datetime
    session_title = title or f"对话_{datetime.now().strftime('%m%d_%H%M%S')}"
    # 不再回退到本地并不存在的 "deepseek-agent"：留空表示用宿主的默认工作区
    target_ws = (workspace or "").strip()

    # DSH 0.3：新建会话是 HTTP unary Remote RPC（POST /api/session/create），
    # 请求体是 {type:"client-request", rpcId, method:"session/create", payload:{args:{request:{...}}}}；
    # 旧的本地 WS session.create 在 0.3 已失效，只留给旧宿主兜底。
    #
    # ⚠️ 2026-12-23：带工作区路径时**必须**先换成 workspaceId 再传给 session/create。
    # session/create 的 cwd 是「不加入任何工作区时该会话独占的目录」——传 cwd 建出来的会话
    # 在 DSH 侧边栏落在「未分组」；只有传 workspaceId，DSH 才会把它挂进对应工作区。
    workspace_id = ""
    if target_ws:
        ws_ok, ws_val = await dsh_remote_rpc(
            harness_url,
            "workspace/create",
            {"request": {"path": target_ws}},
            timeout=6.0,
        )
        ws_obj = ws_val.get("workspace") if ws_ok and isinstance(ws_val, dict) else None
        if isinstance(ws_obj, dict):
            workspace_id = str(ws_obj.get("workspaceId") or "").strip()
        if not workspace_id:
            err_msg = f"无法解析工作区「{target_ws}」：{ws_val}"
            print(f"[create_session] {err_msg}", flush=True)
            return False, "", {"error": err_msg}
    create_request = {"workspaceId": workspace_id} if workspace_id else {}
    rpc_ok, rpc_val = await dsh_remote_rpc(
        harness_url,
        "session/create",
        {"request": create_request},
        timeout=6.0,
    )
    if rpc_ok and isinstance(rpc_val, dict) and rpc_val.get("sessionId"):
        sid = str(rpc_val["sessionId"])
        # ⚠️ 2026-12-23：这里**不要再**调 session/rename 写「新对话 HH:mm」。
        # DSH 的标题规则是：显式用户改名会把标题钉死（user-sourced），之后首条消息
        # 不再触发生成自动标题。新建时保持无标题，让 DSH 自己显示「新会话」并在
        # 第一条消息后自动生成标题；桥接目录同步再把 DSH 的标题带回 App。
        # 2026-12-27：不再把空会话登记进目录同步的保留名单 —— 空会话不进目录
        # （见 dsh_sync_tick 的目录段）；App 本地自己插草稿，发第一条消息后 DSH 才把它变非空。
        session_info = {
            "id": sid,
            "sessionId": sid,
            "title": session_title,
            "workspace": target_ws,
            "updatedAt": int(time.time() * 1000)
        }
        if rpc_val.get("agentPreset") is not None:
            session_info["agentPreset"] = rpc_val.get("agentPreset")
        LOCAL_SESSION_CACHE = [session_info] + [s for s in LOCAL_SESSION_CACHE if (s.get("sessionId") or s.get("id")) != sid]
        return True, sid, session_info

    legacy_allowed = True
    if not rpc_ok:
        rpc_msg = str(rpc_val or "")
        print(f"[create_session] /api/session/create 失败: {rpc_msg}", flush=True)
        # 只有宿主明显没有新接口或连不上时才试旧 WS；业务拒绝（workspace/cwd 不合法等）直接失败。
        if "HTTP 404" not in rpc_msg and "无法连接" not in rpc_msg:
            legacy_allowed = False
    else:
        print(f"[create_session] /api/session/create 未返回 sessionId: {rpc_val!r}", flush=True)
        legacy_allowed = False

    # 只有在确实知道工作区时才带上它；留空则让宿主用默认工作区，
    # 避免拿一个空字符串（或以前那个并不存在的 deepseek-agent）去建会话。
    create_payloads = []
    if target_ws:
        create_payloads.append({
            "type": "client-request",
            "rpcId": f"rpc_create_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}",
            "mode": "steer",
            "method": "session.create",
            "payload": {
                "workspace": target_ws,
                "title": session_title
            }
        })
        create_payloads.append({
            "type": "client-request",
            "rpcId": f"rpc_create_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}",
            "mode": "steer",
            "method": "session.create",
            "payload": {
                "workspace": target_ws
            }
        })
    create_payloads.append({
        "type": "client-request",
        "rpcId": f"rpc_create_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}",
        "mode": "steer",
        "method": "session.create",
        "payload": {"title": session_title}
    })
    create_payloads.append({
        "type": "client-request",
        "rpcId": f"rpc_create_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}",
        "mode": "steer",
        "method": "session.create",
        "payload": {}
    })

    # 旧版宿主兜底：通过本地 WebSocket 创建会话（0.3 正常走上面的 /api/session/create）
    if legacy_allowed and HAS_WEBSOCKETS and not harness_base.startswith("https://"):
        ws_probe_urls = [
            f"{harness_base.replace('http://', 'ws://')}/v1/agent",
            f"{harness_base.replace('http://', 'ws://')}/agent",
            f"{harness_base.replace('http://', 'ws://')}"
        ]
        for ws_url in ws_probe_urls:
            try:
                async with dsh_ws_connect(ws_url, open_timeout=2.0, close_timeout=2.0) as local_ws:
                    for pld in create_payloads:
                        try:
                            await local_ws.send(json.dumps(pld))
                            # 监听可能的多条事件或响应
                            for _ in range(5):
                                resp_raw = await asyncio.wait_for(local_ws.recv(), timeout=2.0)
                                if is_html_content(resp_raw):
                                    continue
                                resp = json.loads(resp_raw)
                                if isinstance(resp, dict) and resp.get("ok") is not False:
                                    s_id = None
                                    for loc in [resp.get("result"), resp.get("payload"), resp.get("data"), resp.get("details"), resp]:
                                        if isinstance(loc, dict):
                                            s_id = loc.get("sessionId") or loc.get("sessionID") or loc.get("id") or loc.get("session_id")
                                            if s_id:
                                                break
                                        elif isinstance(loc, str) and len(loc) >= 8 and not loc.startswith("{"):
                                            s_id = loc
                                            break
                                    if s_id:
                                        session_info = {
                                            "id": str(s_id),
                                            "sessionId": str(s_id),
                                            "title": session_title,
                                            "workspace": target_ws,
                                            "updatedAt": int(time.time() * 1000)
                                        }
                                        LOCAL_SESSION_CACHE = [session_info] + [s for s in LOCAL_SESSION_CACHE if (s.get("sessionId") or s.get("id")) != str(s_id)]
                                        return True, str(s_id), session_info
                        except Exception as _exc:
                            print(f"[create_session] 发 session.create 失败({ws_url}): {_exc!r}", flush=True)
                            continue
            except Exception as _exc:
                print(f"[create_session] 连宿主 WS 失败({ws_url}): {_exc!r}", flush=True)
                continue

    fallback_id = str(uuid.uuid4())
    fallback_session = {
        "id": fallback_id,
        "sessionId": fallback_id,
        "title": session_title,
        "workspace": target_ws,
        "updatedAt": int(time.time() * 1000)
    }
    LOCAL_SESSION_CACHE = [fallback_session] + [s for s in LOCAL_SESSION_CACHE if (s.get("sessionId") or s.get("id")) != fallback_id]
    print("[create_session] 所有通道都没拿到真实会话 id，返回 fallback", flush=True)
    return False, fallback_id, fallback_session

def is_harness_error_response(resp_obj):
    if not isinstance(resp_obj, dict):
        return False
    if resp_obj.get("ok") is False:
        return True
    if "error" in resp_obj and resp_obj["error"] is not None and resp_obj["error"] is not False:
        return True
    return False

async def execute_dsh_via_ws(
    harness_url: str,
    target_workspace: str,
    model_name: str,
    active_session_id: str,
    content_list: list,
    prompt: str,
    on_step_callback,
    permission: str = ""
):
    harness_base = harness_url.rstrip("/")
    ws_urls = [
        f"{harness_base.replace('http://', 'ws://')}/v1/agent",
        f"{harness_base.replace('http://', 'ws://')}/agent",
        f"{harness_base.replace('http://', 'ws://')}"
    ]

    for ws_url in ws_urls:
        try:
            async with dsh_ws_connect(
                ws_url,
                open_timeout=3.0,
                close_timeout=3.0,
                max_size=30 * 1024 * 1024
            ) as dsh_ws:
                cur_session_id = active_session_id
                
                # 若需要先注册会话
                if not cur_session_id or cur_session_id in ("__auto__", "__auto_new__", "default_session") or cur_session_id.startswith("session_"):
                    create_rpc_id = f"rpc_create_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}"
                    create_msg = {
                        "type": "client-request",
                        "rpcId": create_rpc_id,
                        "mode": "steer",
                        "method": "session.create",
                        "payload": {
                            "workspace": target_workspace,
                            "title": f"任务_{create_rpc_id[-6:]}"
                        }
                    }
                    await dsh_ws.send(json.dumps(create_msg))
                    
                    for _ in range(8):
                        try:
                            raw = await asyncio.wait_for(dsh_ws.recv(), timeout=2.5)
                            if is_html_content(raw):
                                continue
                            data = json.loads(raw)
                            if isinstance(data, dict):
                                sid = None
                                for loc in [data.get("result"), data.get("payload"), data.get("data"), data.get("details"), data]:
                                    if isinstance(loc, dict):
                                        sid = loc.get("sessionId") or loc.get("sessionID") or loc.get("id") or loc.get("session_id")
                                        if sid:
                                            break
                                if sid:
                                    cur_session_id = str(sid)
                                    await on_step_callback(f"✨ 本地宿主服务端已分配会话 ID ({cur_session_id[:8]}...)，正在下发指令")
                                    break
                        except Exception:
                            break
                
                if not cur_session_id:
                    cur_session_id = str(uuid.uuid4())

                # 执行权限：走插件的真实接口立即切换（POST /v1/session/permission）。
                #
                # 历史教训：这里原本是往会话里排一条 `/permission <preset>` 文本，以为
                # 宿主会把它当命令执行。实际它只是一条普通用户消息 —— 表现就是用户在
                # 宿主队列里看到"成对消息"：一条 /permission 垃圾 + 一条自己真正发的
                # 内容；而权限预设从未真正改变（会话日志里 permission/preset 事件始终
                # 只有建会话那一条）。现在改为调用真接口，并把真实结果回报到步骤里。
                if permission:
                    try:
                        perm_ok, perm_res = await apply_dsh_session_permission(
                            harness_url, cur_session_id, permission
                        )
                        if perm_ok:
                            await on_step_callback(f"🔐 已切换会话执行权限：{permission}")
                        else:
                            await on_step_callback(f"⚠️ 执行权限未切换：{perm_res}")
                    except Exception as perm_err:
                        await on_step_callback(f"⚠️ 执行权限下发失败（已忽略）：{perm_err}")

                # 发送提示词任务
                prompt_rpc_id = f"rpc_prompt_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}"
                prompt_msg = {
                    "type": "client-request",
                    "rpcId": prompt_rpc_id,
                    "mode": "steer",
                    "method": "session.prompt",
                    "payload": {
                        "sessionId": cur_session_id,
                        "sessionID": cur_session_id,
                        "workspace": target_workspace,
                        "mode": "steer",
                        "prompt": content_list,
                        "parts": content_list,
                        "content": content_list,
                        "text": prompt or "",
                        "model": model_name or "deepseek-chat"
                    }
                }
                
                await dsh_ws.send(json.dumps(prompt_msg))
                await on_step_callback("⚡ 已向本地宿主智能体发送 WebSocket 指令，等待推理返回...")

                accumulated_text = []
                start_t = time.time()

                while time.time() - start_t < 180:
                    try:
                        raw = await asyncio.wait_for(dsh_ws.recv(), timeout=12.0)
                        if is_html_content(raw):
                            continue
                        msg = json.loads(raw)
                        if not isinstance(msg, dict):
                            continue

                        # 检查错误
                        if msg.get("ok") is False or ("error" in msg and msg["error"]):
                            err_info = msg.get("error", {})
                            err_str = json.dumps(err_info, ensure_ascii=False) if isinstance(err_info, dict) else str(err_info)
                            if "session-not-found" in err_str or "not found" in err_str.lower():
                                await on_step_callback("🔄 检测到会话不存在，正在自动重新创建会话...")
                                new_create_rpc_id = f"rpc_rec_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}"
                                await dsh_ws.send(json.dumps({
                                    "type": "client-request",
                                    "rpcId": new_create_rpc_id,
                                    "mode": "steer",
                                    "method": "session.create",
                                    "payload": {"workspace": target_workspace}
                                }))
                                for _ in range(5):
                                    r_raw = await asyncio.wait_for(dsh_ws.recv(), timeout=2.0)
                                    r_data = json.loads(r_raw)
                                    sid = None
                                    for loc in [r_data.get("result"), r_data.get("payload"), r_data]:
                                        if isinstance(loc, dict):
                                            sid = loc.get("sessionId") or loc.get("id")
                                            if sid: break
                                    if sid:
                                        cur_session_id = str(sid)
                                        break
                                prompt_msg["payload"]["sessionId"] = cur_session_id
                                prompt_msg["payload"]["sessionID"] = cur_session_id
                                prompt_msg["rpcId"] = f"rpc_reprompt_{int(time.time() * 1000)}"
                                await dsh_ws.send(json.dumps(prompt_msg))
                                continue
                            else:
                                await on_step_callback(f"⚠️ 宿主状态: {err_str[:60]}")

                        mtype = msg.get("type", "")
                        event_name = msg.get("event", "")
                        
                        extracted = extract_text_from_obj(msg)
                        if extracted and not is_html_content(extracted):
                            if not accumulated_text or extracted not in accumulated_text[-1]:
                                accumulated_text.append(extracted)

                        if event_name in ("session.turn.finish", "turn.finish", "turn.end", "session.finish") or msg.get("status") in ("finished", "completed"):
                            break

                        if mtype in ("client-response", "response") and msg.get("rpcId") == prompt_msg.get("rpcId"):
                            res_obj = msg.get("result") or msg.get("payload")
                            if res_obj:
                                res_txt = extract_text_from_obj(res_obj)
                                if res_txt and not is_html_content(res_txt):
                                    accumulated_text.append(res_txt)
                            break

                    except asyncio.TimeoutError:
                        if accumulated_text:
                            break
                        continue
                    except Exception:
                        break

                final_output = "\n".join(accumulated_text).strip()
                if final_output and not is_html_content(final_output):
                    return True, final_output

        except Exception:
            continue

    return False, None

async def execute_local_harness(
    task_id: str,
    prompt: str,
    messages: list,
    harness_url: str,
    model_name: str,
    session_id: str,
    on_step_callback,
    extra_chat_config: dict = None,
    target_workspace: str = "",
    on_approval_callback = None,
    on_content_callback = None,
    images: list = None
):
    harness_base = harness_url.rstrip("/")
    extra_chat_config = extra_chat_config or {}
    target_workspace = (target_workspace or "").strip()
    
    is_cloud_api = harness_base.startswith("https://") or "volces.com" in harness_base or "deepseek.com" in harness_base or "openai.com" in harness_base
    if not is_cloud_api and not is_host_safe(harness_base):
        err_msg = f"🛡️ [SSRF 安全拦截] 目标服务地址 ({harness_base}) 非本地回环地址 (127.0.0.1 / localhost)，禁止发起非本地请求。"
        await on_step_callback(f"❌ [Task:{task_id[:6]}] SSRF 安全拦截")
        return False, err_msg

    await on_step_callback(f"🚀 [1/3] 已接收到任务，正在调用本地 Agent 宿主的模型 ({model_name})...")

    active_session_id = (session_id or "").strip()
    real_session_id = None
    if active_session_id and active_session_id not in ("__auto__", "__auto_new__", "default_session", "none", "null"):
        real_session_id = active_session_id

    # 登记当前运行中的任务以支持一键中止 (Abort)
    ACTIVE_SESSION_REGISTRY[task_id] = {
        "harness_url": harness_url,
        "session_id": real_session_id or active_session_id
    }

    try:
        # 0. 最优先尝试宿主 3080/3081 原生 SSE 流式端点 (/v1/agent/prompt/stream)
        reasoning_effort = extra_chat_config.get("reasoningEffort") or extra_chat_config.get("reasoning_effort") or ""
        permission = extra_chat_config.get("permission") or "workspace-write"
        sse_ok, sse_out = await execute_dsh_sse_stream(
            harness_base,
            target_workspace,
            model_name,
            active_session_id,
            prompt,
            reasoning_effort=reasoning_effort,
            permission=permission,
            on_step_callback=on_step_callback,
            extra_chat_config=extra_chat_config,
            on_approval_callback=on_approval_callback,
            on_content_callback=on_content_callback,
            images=images
        )
        if sse_ok and sse_out and not is_html_content(sse_out):
            await on_step_callback("✅ [3/3] 本地 Agent 宿主智能体已完成本轮所有操作，正在向 App 调度中心回传结果...")
            return True, str(sse_out)
        if sse_out and not sse_ok:
            # execute_dsh_sse_stream 已经给出了明确原因（例如宿主拒绝、只有思考没有正文），
            # 直接把它透出去，别再套用下面那句误导性的「没有受理本轮任务」。
            await on_step_callback(str(sse_out))
            return False, str(sse_out)
        # ⚠️ 不降级（2026-10-25 用户决定）：SSE 是唯一正确的执行通道
        #    （POST /v1/agent/prompt/stream，由 dsh-app-bridge 插件提供，已实测连通）。
        #    原先后面那条降级链（3081 适配器 / /v1/chat/completions / /api/chat）对
        #    `dsh web` 全是 404，而且最坏的情况是：任务其实已经送进宿主并开始执行，
        #    桥接却判失败再去重复投递 —— 用户看到的是一句"HTTP 404"和一条不知道
        #    从哪冒出来的结果。宁可明确报错，也不要静默走错路。
        return False, (
            "❌ 本地 Agent 宿主没有受理本轮任务。\n"
            f"   已尝试: POST {harness_base}/v1/agent/prompt/stream\n"
            "   💡 排查:\n"
            "   1. 确认宿主在跑（dsh web，默认 3080）；\n"
            "   2. 确认 dsh-app-bridge 插件已安装且已加载（这个端点由插件提供）；\n"
            "   3. 设置里的宿主地址要和实际一致。"
        )
    except Exception as sse_e:
        logger.debug(f"SSE 流式尝试失败（不再降级）: {sse_e}")
        return False, f"❌ 调用本地 Agent 宿主失败: {sse_e}"

    # 图片只有 SSE 主通道送得进去（走插件的 admitPromptContent）。备用通道是
    # /v1/chat/completions 那种纯文本接口，塞不进 ImageBlock。不吭声的话用户会以为
    # "图发出去了"，实际上模型根本没看到 —— 这种静默降级必须说出来。
    if isinstance(images, list) and len(images) > 0:
        await on_step_callback(
            f"⚠️ 主通道不可用，已回退备用通道：本轮附带的 {len(images)} 张图片**不会送达模型**"
            "（备用通道不支持图片）。请检查宿主 3080 的 /v1/agent/prompt/stream 是否正常。"
        )

    # ⚠️ content_list 是**原生 WebSocket RPC 通道**的 payload（execute_dsh_via_ws 会把它
    #    塞进 "prompt"/"parts"/"content" 三个字段），那条通道**只认纯文本块**
    #    `{type:'text', text}`。
    #
    #    2026-10-01 在这里踩过一次大坑：为了"让备用通道也能带图"，往这个列表追加了
    #    `{type:'image', data, mediaType}`。而这条 WS 通道位于候选循环**之前**、是最先
    #    尝试的一条 —— 它一因非法块挂掉，整轮就往后降级，用户看到"主通道不可用"并落到
    #    备用通道，图片反倒永远走不到真正能处理它的 HTTP 通道；更糟的是连正常的文字消息
    #    和预设切换都被牵连。最后只能把整个图片功能回退掉。
    #
    #    图片只走两处 HTTP body：上面的 `payload["images"]`（SSE）与
    #    `prompt_payload["images"]`（同步端点）—— 那才是插件按 `body.images` 读的地方。
    content_list = []
    if messages and isinstance(messages, list):
        for msg in messages:
            if isinstance(msg, dict):
                text_val = msg.get("content", "")
                if text_val:
                    content_list.append({"type": "text", "text": str(text_val)})
            elif isinstance(msg, str) and msg:
                content_list.append({"type": "text", "text": str(msg)})
    
    if not content_list:
        content_list = [{"type": "text", "text": str(prompt or "")}]

    # 备用通道（适配器 / WS RPC）拿不到宿主的 selectModel，思考深度改不了。
    # 这里如实告知，避免用户以为"选了没生效"是 App 的问题。
    if reasoning_effort and reasoning_effort != "default":
        await on_step_callback(
            f"⚠️ 主通道不可用，已回退备用通道：本轮「思考深度={reasoning_effort}」不会应用"
            "（备用通道不支持切换模型档位），「执行权限」仍会照常下发"
        )

    # 1. 尝试本地 3081/3080 HTTP 适配器
    adapter_base = harness_base
    if "3080" in harness_base:
        adapter_base = harness_base.replace("3080", "3081")

    candidate_endpoints = []
    
    # 构造规范的 sessionId（过滤占位符）
    chat_completion_payload = {
        "model": model_name or "deepseek-chat",
        "messages": messages if messages else [{"role": "user", "content": prompt}],
        "stream": False
    }
    if real_session_id:
        chat_completion_payload["sessionId"] = real_session_id

    prompt_payload = {
        "prompt": prompt or (messages[-1].get("content", "") if messages else ""),
        "workspace": target_workspace,
        "model": model_name or "deepseek-chat"
    }
    if real_session_id:
        prompt_payload["sessionId"] = real_session_id
    # 图片的两个正确落点之一（另一个是上面 SSE 的 payload）。
    # 这两个都是**发给插件 HTTP 端点**的 JSON body，插件按 `body.images` 读。
    #
    # ⚠️ 千万别往 content_list 里塞图片块 —— 那是「原生 WebSocket RPC 通道」的 payload，
    #    它只认 {type:'text', text}。2026-10-01 踩过：那条通道位于候选循环之前、最先尝试，
    #    一挂就整轮降级，连正常的文字消息和预设切换都被牵连，最后只能整体回退。
    if isinstance(images, list) and len(images) > 0:
        prompt_payload["images"] = images

    candidate_endpoints.append((
        f"{adapter_base}/v1/chat/completions",
        chat_completion_payload,
        "宿主 3081 HTTP 适配器 (/v1/chat/completions)"
    ))
    candidate_endpoints.append((
        f"{adapter_base}/v1/agent/prompt",
        prompt_payload,
        "宿主 3081 HTTP 适配器 (/v1/agent/prompt)"
    ))
    candidate_endpoints.append((
        f"{adapter_base}/api/session.prompt",
        prompt_payload,
        "宿主 3081 HTTP 适配器 (/api/session.prompt)"
    ))

    # 2. 原生 WebSocket 通道
    if HAS_WEBSOCKETS and not harness_base.startswith("https://"):
        ws_ok, ws_output = await execute_dsh_via_ws(
            harness_url, target_workspace, model_name, active_session_id, content_list, prompt, on_step_callback,
            permission=permission
        )
        if ws_ok and ws_output and not is_html_content(ws_output):
            await on_step_callback("✅ [3/3] 本地宿主智能体通过 WebSocket RPC 执行完毕，正在向 App 调度中心回传结果...")
            return True, str(ws_output)

    # 3. HTTP 标准接口
    candidate_endpoints.append((f"{harness_base}/v1/chat/completions", {
        "model": model_name or "deepseek-chat",
        "messages": messages if messages else [{"role": "user", "content": prompt}],
        "stream": False,
        "temperature": 0.7
    }, "OpenAI 兼容接口 (/v1/chat/completions)"))
    candidate_endpoints.append((f"{harness_base}/api/chat", {
        "prompt": prompt,
        "model": model_name or "deepseek-chat",
        "messages": messages if messages else [{"role": "user", "content": prompt}]
    }, "本地 Agent 接口 (/api/chat)"))

    await on_step_callback("⚡ [2/3] 本地模型/Agent 正在进行深度推理与任务执行...")

    loop = asyncio.get_running_loop()
    last_err = None
    output_content = None
    success_endpoint_name = ""

    for target_url, payload, ep_name in candidate_endpoints:
        req_data = json.dumps(payload).encode("utf-8")
        if len(req_data) > MAX_PAYLOAD_BYTES:
            continue

        def do_request(url=target_url, data=req_data):
            # 同样要带宿主信任栅栏的 Cookie，否则本机回环请求也会被 401 拒绝
            headers = dsh_headers(url, {
                "Content-Type": "application/json; charset=utf-8",
                "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36",
            })
            auth_key = extra_chat_config.get("apiKey")
            if auth_key:
                headers["Authorization"] = f"Bearer {auth_key}"

            req = urllib.request.Request(url, data=data, headers=headers, method="POST")
            with GLOBAL_HTTP_CLIENT.direct_opener.open(req, timeout=600) as response:
                return response.read().decode("utf-8")

        try:
            raw_resp = await loop.run_in_executor(None, do_request)
            if is_html_content(raw_resp):
                continue
            try:
                resp_json = json.loads(raw_resp)
                if isinstance(resp_json, dict):
                    if is_harness_error_response(resp_json):
                        err_detail = resp_json.get("error", resp_json)
                        last_err = json.dumps(err_detail, ensure_ascii=False)
                        continue

                    # 1. 优先提取 dsh-rest-adapter 或标准接口的 result 字段
                    if "result" in resp_json and resp_json["result"]:
                        res_val = resp_json["result"]
                        if isinstance(res_val, str) and not is_html_content(res_val):
                            output_content = res_val
                        elif isinstance(res_val, dict) or isinstance(res_val, list):
                            extracted = extract_text_from_obj(res_val)
                            if extracted and not is_html_content(extracted):
                                output_content = extracted

                    # 2. 提取 choices 标准返回
                    if output_content is None and "choices" in resp_json and len(resp_json["choices"]) > 0:
                        choice_msg = resp_json["choices"][0].get("message", {})
                        if isinstance(choice_msg, dict) and choice_msg.get("content"):
                            output_content = choice_msg.get("content", "")

                    # 3. 通用递归提取
                    if output_content is None:
                        txt = extract_text_from_obj(resp_json)
                        if txt and not is_html_content(txt):
                            output_content = txt
                else:
                    output_content = str(resp_json)
            except Exception:
                if not is_html_content(raw_resp):
                    output_content = raw_resp

            if output_content is not None and not is_html_content(output_content):
                success_endpoint_name = ep_name
                break

        except urllib.error.HTTPError as he:
            last_err = f"HTTP {he.code} ({he.reason})"
            continue
        except urllib.error.URLError as ue:
            last_err = str(ue.reason if hasattr(ue, "reason") else ue)
            continue
        except Exception as ex:
            last_err = str(ex)
            continue

    if output_content is not None and not is_html_content(output_content):
        await on_step_callback(f"✅ [3/3] 本地宿主智能体通过 {success_endpoint_name} 执行完毕，正在向 App 调度中心回传结果...")
        return True, str(output_content)

    error_tip = (
        "❌ 连接本地 Agent 宿主服务失败 (" + str(harness_base) + ")。\n"
        "   最近一次尝试报错: " + str(last_err) + "\n"
        "   💡 排查指南:\n"
        "   1. 请确认本地 3081 适配器服务在运行 (http://127.0.0.1:3081)；\n"
        "   2. 若使用其他端口，可在启动命令加上 --harness-url http://127.0.0.1:端口。"
    )
    await on_step_callback(f"❌ 本地服务连接失败: {last_err or '所有端点均不可达'}")
    return False, error_tip

running_tasks = {}
# assistantMessageId -> 中继 taskId（run_agent 时登记；signed cancel_task 靠它找回要中止的任务）
TASK_BY_ASSISTANT = {}

async def run_polling_bridge(args, token: str, server_base: str, concurrency_limit: int):
    """
    HTTP 长轮询通道。

    返回 True 表示"中继已经重启过，建议切回 WebSocket"（调用方据此重连长连接）；
    返回 None/False 表示正常退出（例如 token 被注销），调用方也应当结束。
    """
    register_url = f"{server_base}/api/agent/register"
    poll_url = f"{server_base}/api/agent/poll"
    step_url = f"{server_base}/api/agent/step"
    result_url = f"{server_base}/api/agent/result"
    heartbeat_url = f"{server_base}/api/agent/heartbeat"

    semaphore = asyncio.Semaphore(concurrency_limit)
    loop = asyncio.get_running_loop()
    # 记录当前中继实例的 bootId：一旦变化就说明中继重启过，
    # 此时应当切回 WebSocket（长轮询只是兜底通道，能力更弱）。
    seen_boot_id = None

    try:
        init_workspaces, init_sessions = await query_dsh_workspaces_and_sessions(args.harness_url)
        init_models = await query_dsh_models(args.harness_url)

        def _register(tk: str):
            _e2e = get_e2e()
            _msg = _e2e.sign_outgoing({
                "type": "register",
                "clientInfo": {
                    "name": "LxAI-Bridge-Local",
                    "version": "3.7.0",
                    "harnessUrl": args.harness_url,
                    "model": args.harness_model,
                    "platform": sys.platform,
                    "pid": os.getpid(),
                    "concurrency": concurrency_limit,
                    "mode": "polling",
                    "models": init_models,
                    "e2e": True,
                    "e2eVersion": E2E_PROTO_VERSION,
                },
            }, attach_ref=False)
            _msg["token"] = tk
            return http_post_json_ex(register_url, _msg, timeout=15)

        status, reg_body = await loop.run_in_executor(None, lambda: _register(token))

        if status == 200:
            print(f"\033[92m[✓ 注册成功] 已通过 HTTP 调度网关认证！发现 {len(init_sessions)} 个本地会话，{len(init_models)} 个可用模型。\033[0m")
        else:
            hint = reg_body.get("error") if isinstance(reg_body, dict) else ""
            print(f"\033[91m[✗ 注册被拒] HTTP {status} {hint}\033[0m")
            # 判定"token 真失效"必须**只有中继自己说了才算**。
            #
            # 实测（02:50:17 拿到 403，而中继 02:50:21 才开始监听）：中继下线期间，
            # 公网边缘（Cloudflare/隧道）会自己回 403/502/522 之类，正文不是中继的 JSON。
            # 旧代码把任何 401/403 都当"token 失效"并打印"请重新扫码配对"，
            # 把用户引到完全错误的方向（其实只需等中继起来）。
            err_text = hint if isinstance(hint, str) else ""
            relay_confirmed_invalid = ("未绑定" in err_text) or ("无效" in err_text) or ("不存在" in err_text)
            if status in (401, 403) and relay_confirmed_invalid:
                # 中继明确说这个 token 无效/未绑定（通常是被 App 重置过）：
                # 不静默换 token，明确提示用户按"重新配对"流程处理。
                print("\033[93m  💡 该 Token 已失效。请在电脑上重新运行本脚本并【用手机扫码】完成配对：\033[0m")
                print(f"\033[90m     python lxai_bridge.py --harness-url \"{args.harness_url}\"\033[0m")
            else:
                # 其余（中继启动中的 503、边缘网关的 403/502/522、空正文……）都按**临时**处理：
                # Token 没问题，缩短冷却尽快重试，并且不吓唬用户。
                mark_ws_failure(transient=True)
                wait_s = 3
                if isinstance(reg_body, dict):
                    try:
                        wait_s = max(1, int(int(reg_body.get("retryAfterMs", 3000)) / 1000))
                    except Exception:
                        wait_s = 3
                print(f"\033[93m  💡 中继/网关暂时不可用（HTTP {status}），{wait_s} 秒后自动重试，Token 无需重新配对。\033[0m")

        try:
            _sync_msg = get_e2e().sign_outgoing({
                "type": "sync_sessions",
                "workspaces": init_workspaces,
                "sessions": init_sessions,
                "models": init_models,
            }, attach_ref=False)
            _sync_msg["token"] = token
            await loop.run_in_executor(
                None,
                lambda: http_post_json(f"{server_base}/api/agent/sync-sessions", _sync_msg, timeout=5)
            )
        except Exception:
            pass
    except Exception as e:
        print(f"\033[93m[注册告警] 首次注册响应: {e}，将直接进入长轮询调度...\033[0m")

    stop_heartbeat = False
    def heartbeat_worker():
        while not stop_heartbeat:
            try:
                _hb = get_e2e().sign_outgoing({"type": "agent_heartbeat", "timestamp": int(time.time() * 1000)}, attach_ref=False)
                _hb["token"] = token
                http_post_json(heartbeat_url, _hb, timeout=10)
            except Exception:
                pass
            time.sleep(15)

    hb_thread = threading.Thread(target=heartbeat_worker, daemon=True)
    hb_thread.start()

    print(f"\033[92m[✓ 监听中] 正在待命监听 App 派发任务 (HTTP Long-Polling 模式)...\033[0m")

    async def handle_task(task_data):
        task_id = task_data.get("taskId")
        assistant_mid = str(task_data.get("assistantMessageId") or "")
        if assistant_mid:
            TASK_BY_ASSISTANT[assistant_mid] = task_id
        prompt = task_data.get("prompt", "")
        messages = task_data.get("messages", [])
        harness_url = task_data.get("harnessUrl", args.harness_url)
        model_name = task_data.get("model", args.harness_model)
        session_id = task_data.get("agentSessionId") or task_data.get("sessionId", "default_session")
        target_ws = task_data.get("agentWorkspace") or task_data.get("workspace") or ""
        # 图片附件（App 侧 {data, mediaType, name?}）。
        # ⚠️ 以前这里**根本没有 images** —— 中继明明把图下发下来了，桥接却当它不存在，
        #    于是"App 发了图、宿主完全不知道"。三处（中继 → 桥接 → 插件）缺一不可。
        images = task_data.get("images") or []
        # #7：这一轮是 App 发起的 —— 同步循环先别导入这个会话，结果由 App 自己收
        dsh_sync_note_dispatch(session_id, True)

        print(f"\n\033[94m[收到任务] TaskID: {task_id} | 工作区: {target_ws} | 图片: {len(images)} 张 | 提示词: {prompt[:40]}...\033[0m")
        steps_collected = []

        async def on_step(step_text: str, detail: str = "", kind: str = "note", tool: str = "", status: str = "", call_id: str = ""):
            steps_collected.append(step_text)
            print(f"\033[90m  └─ {step_text}\033[0m")
            try:
                _msg = {
                    "type": "agent_step",
                    "taskId": task_id,
                    "step": step_text,
                    "kind": kind,
                    "timestamp": int(time.time() * 1000),
                }
                if detail:
                    _msg["detail"] = detail
                if tool:
                    _msg["tool"] = tool
                if status:
                    _msg["status"] = status
                if call_id:
                    _msg["callId"] = call_id
                payload = get_e2e().sign_outgoing(_msg, attach_ref=False)
                payload["token"] = token
                await loop.run_in_executor(
                    None,
                    lambda: http_post_json(step_url, payload, timeout=5)
                )
            except Exception:
                pass

        async def on_approval(approval_data: dict):
            try:
                _wa = get_e2e().sign_outgoing({
                    "type": "waiting_approval",
                    "taskId": task_id,
                    "approval": approval_data,
                    "timestamp": int(time.time() * 1000),
                }, attach_ref=False)
                _wa["token"] = token
                await loop.run_in_executor(
                    None,
                    lambda: http_post_json(f"{server_base}/api/agent/waiting-approval", _wa, timeout=5)
                )
            except Exception:
                pass

        extra_config = {
            "apiEndpoint": task_data.get("apiEndpoint") or getattr(args, "chat_api_url", ""),
            "apiKey": task_data.get("apiKey") or getattr(args, "chat_api_key", ""),
            "chatModel": task_data.get("chatModel") or getattr(args, "chat_model", ""),
            "reasoningEffort": task_data.get("reasoningEffort") or task_data.get("reasoning_effort") or "",
            "permission": task_data.get("permission") or "workspace-write",
        }

        try:
            async with semaphore:
                # 先看是不是宿主斜杠命令：是就直接执行，不丢给模型
                handled = await try_handle_dsh_command(prompt, session_id, harness_url)
                if handled is not None:
                    success, output = handled
                    await on_step(output)
                else:
                    success, output = await execute_local_harness(
                        task_id, prompt, messages, harness_url, model_name, session_id, on_step, extra_config, target_workspace=target_ws, on_approval_callback=on_approval, images=images
                    )
        except Exception as task_err:
            success = False
            output = f"本地执行异常: {task_err}"
            await on_step(f"❌ 任务发生未捕获异常: {task_err}")
        finally:
            ACTIVE_SESSION_REGISTRY.pop(task_id, None)
            if assistant_mid and TASK_BY_ASSISTANT.get(assistant_mid) == task_id:
                TASK_BY_ASSISTANT.pop(assistant_mid, None)
            dsh_sync_note_dispatch(session_id, False)

        status_tag = "✓ 任务完成" if success else "✗ 任务异常"
        color = "\033[92m" if success else "\033[91m"
        print(f"{color}[{status_tag}] 回传结果 TaskID: {task_id}\033[0m")

        try:
            _res_msg = get_e2e().sign_outgoing({
                "type": "agent_result",
                "taskId": task_id,
                "success": success,
                "steps": steps_collected,
                "output": output,
                "timestamp": int(time.time() * 1000),
            }, attach_ref=False)
            _res_msg["token"] = token
            await loop.run_in_executor(
                None,
                lambda: http_post_json(result_url, _res_msg, timeout=10)
            )
        except Exception as e:
            logger.error(f"回传任务结果失败: {e}")

        try:
            cur_ws, cur_sess = await query_dsh_workspaces_and_sessions(harness_url)
            cur_mods = await query_dsh_models(harness_url)
            _sync2 = get_e2e().sign_outgoing({
                "type": "sync_sessions",
                "workspaces": cur_ws,
                "sessions": cur_sess,
                "models": cur_mods,
            }, attach_ref=False)
            _sync2["token"] = token
            await loop.run_in_executor(
                None,
                lambda: http_post_json(f"{server_base}/api/agent/sync-sessions", _sync2, timeout=5)
            )
        except Exception:
            pass

    # HTTP 轮询通道下的选择框转发：与 WS 通道同构，只是 sender 换成 POST 中继。
    async def http_question_sender(payload: dict):
        body = get_e2e().sign_outgoing(dict(payload), attach_ref=False)
        body["token"] = token
        await loop.run_in_executor(
            None,
            lambda: http_post_json(f"{server_base}/api/agent/waiting-question", body, timeout=5)
        )

    # 审批转发：同一个通道，只是接口/事件名不同（见 poll_dsh_approvals_loop）
    async def http_approval_sender(payload: dict):
        body = get_e2e().sign_outgoing(dict(payload), attach_ref=False)
        body["token"] = token
        await loop.run_in_executor(
            None,
            lambda: http_post_json(f"{server_base}/api/agent/approval-event", body, timeout=5)
        )

    # 注意：这个作用域里没有 harness_url 这个名字（只有 args.harness_url）。
    # 之前这里写成 harness_url → NameError → 一旦从 WS 回退到轮询通道，桥接进程
    # 直接崩掉、App 上显示"桥接离线"。现在取值改对，并且整段用 try 兜住：
    # 选择框轮询只是附加功能，绝不能因为它把桥接主循环带走。
    try:
        question_task = asyncio.create_task(
            poll_dsh_questions_loop(http_question_sender, args.harness_url)
        )
    except Exception as q_err:
        print(f"\033[93m[选择框] 轮询任务启动失败（已忽略，不影响主流程）: {q_err}\033[0m")
        question_task = None

    try:
        approval_task = asyncio.create_task(
            poll_dsh_approvals_loop(http_approval_sender, args.harness_url)
        )
    except Exception as a_err:
        print(f"\033[93m[审批] 轮询任务启动失败（已忽略，不影响主流程）: {a_err}\033[0m")
        approval_task = None

    poll_fail_count = 0
    while True:
        # 冷却期一过就**立刻**切回长连接。
        #
        # 关键点：长轮询会阻塞 25 秒，所以"只在循环里判断"是不够的 —— 实测中继重启后
        # 恢复要 35.8 秒，其中约 20 秒就是干等这次长轮询返回（`timeout=25`）。
        # 因此冷却窗口内主动改用**短轮询**（见下面的 poll_wait），让循环转起来，
        # 冷却一到就能在下一次迭代开头切回，而不是等长轮询自然返回。
        # `_last_ws_failure_at > 0` 不能省：没失败过时它是 0.0，
        # 不加会把"刚进轮询"误判成"冷却已过"，立刻返回 True 造成来回切换。
        _ws_cooldown = WS_RETRY_COOLDOWN_TRANSIENT_SEC if _last_ws_failure_transient else WS_RETRY_COOLDOWN_SEC
        _since_failure = time.time() - _last_ws_failure_at if _last_ws_failure_at > 0 else float("inf")
        if (args.transport != "polling"
                and _last_ws_failure_at > 0
                and _since_failure > _ws_cooldown):
            print("\033[92m[↻ 恢复] 冷却已过，立即切回 WebSocket 长连接...\033[0m")
            if question_task:
                question_task.cancel()
            if approval_task:
                approval_task.cancel()
            return True
        # 还在冷却窗口内：短轮询（临时失败 2 秒、其它失败 8 秒），
        # 免得长轮询把"冷却已过"的时机一直堵到 25 秒之后。
        poll_wait = 25 if _since_failure > _ws_cooldown else (2 if _last_ws_failure_transient else 8)
        try:
            target_poll_url = f"{poll_url}?token={urllib.parse.quote(token)}&timeout={poll_wait}"
            resp = await loop.run_in_executor(None, lambda: http_get_json(target_poll_url, timeout=poll_wait + 5))
            poll_fail_count = 0
            # 中继每次启动都会带上新的 bootId：发现变了就说明它重启过 ——
            # 长轮询只是兜底通道（会话不同步、能力更弱），此时应当切回 WebSocket。
            boot_id = resp.get("bootId")
            # WebSocket 是主通道：只要轮询通了、且距上次 WS 失败已过冷却期，就尝试切回。
            # **每次轮询都判断**（不是只在第一次），否则第一次轮询正好撞上冷却期，
            # 就再也不会切回、永久停在轮询模式（表现为会话列表一直是 0 条）。
            if args.transport != "polling" and time.time() - _last_ws_failure_at > _ws_cooldown:
                print("\033[92m[↻ 恢复] 轮询通道正常，尝试切回 WebSocket 长连接...\033[0m")
                if question_task:
                    question_task.cancel()
                if approval_task:
                    approval_task.cancel()
                return True
            if isinstance(boot_id, str) and boot_id:
                if seen_boot_id is None:
                    seen_boot_id = boot_id
                elif boot_id != seen_boot_id:
                    print("\033[92m[↻ 恢复] 中继已重启（bootId 变化），切回 WebSocket 长连接...\033[0m")
                    if question_task:
                        question_task.cancel()
                    if approval_task:
                        approval_task.cancel()
                    return True
            mtype = resp.get("type")
            if mtype == "bridge_too_old":
                print(f"\033[91m[❌ 桥接版本过旧] 中继要求端到端签名（E2E），请更新电脑端 App / 桥接脚本: {resp.get('message', '')}\033[0m")
                return
            if mtype and mtype not in E2E_CONTROL_TYPES:
                # 轮询通道同样必须先过 E2E 验签（旧版 App 的未签名指令一律拒绝）
                _p_ok, _p_code, _p_msg, _p_cmd, _p_ref = get_e2e().verify_command(resp)
                if not _p_ok:
                    print(f"\033[91m[E2E 拒绝] 轮询指令 {mtype} 验签失败: {_p_code} {_p_msg}\033[0m")
                    if mtype == "run_agent":
                        _rej = get_e2e().sign_outgoing({
                            "type": "agent_result",
                            "taskId": resp.get("taskId"),
                            "success": False,
                            "steps": [],
                            "output": "⛔ " + _p_msg + f"（{_p_code}）",
                            "code": _p_code,
                            "error": _p_msg,
                            "timestamp": int(time.time() * 1000),
                        }, attach_ref=False)
                        _rej["token"] = token
                        try:
                            await loop.run_in_executor(None, lambda: http_post_json(result_url, _rej, timeout=10))
                        except Exception:
                            pass
                    await asyncio.sleep(1)
                    continue
                _p_outer = resp.get("taskId")
                _p_outer_sid = resp.get("sessionId")
                resp = dict(_p_cmd)
                if _p_outer and not resp.get("taskId"):
                    resp["taskId"] = _p_outer
                if resp.get("type") == "run_agent" and not str(resp.get("sessionId") or "").strip() and _p_outer_sid:
                    resp["sessionId"] = _p_outer_sid
                mtype = resp.get("type")
            if mtype == "run_agent":
                t_id = resp.get("taskId", f"task_{int(time.time()*1000)}")
                t_coro = asyncio.create_task(handle_task(resp))
                running_tasks[t_id] = t_coro
            elif mtype in ("cancel_task", "abort_task"):
                c_task_id = resp.get("taskId") or TASK_BY_ASSISTANT.get(str(resp.get("assistantMessageId") or ""))
                reg_info = ACTIVE_SESSION_REGISTRY.get(c_task_id)
                if reg_info:
                    await abort_dsh_session(reg_info["harness_url"], reg_info["session_id"])
                    print(f"\033[93m[一键中止] 已向本地宿主发起中止轮次请求: {reg_info['session_id']}\033[0m")
            elif mtype in ("answer_question", "decline_question"):
                q_id = resp.get("questionId")
                q_decline = mtype == "decline_question"
                q_ok, q_raw = await answer_dsh_question(
                    harness_url, q_id, resp.get("answers") or [], decline=q_decline
                )
                tag = "已交回电脑端" if q_decline else "已提交答复"
                color = "\033[92m" if q_ok else "\033[91m"
                print(f"{color}[选择框] {tag} {q_id} → {'成功' if q_ok else q_raw}\033[0m")
            elif mtype == "agent_approve":
                a_task_id = resp.get("taskId")
                a_appr_id = resp.get("approvalId")
                a_act = resp.get("action", "allow")
                reg_info = ACTIVE_SESSION_REGISTRY.get(a_task_id)
                if reg_info:
                    await approve_dsh_session(reg_info["harness_url"], reg_info["session_id"], a_appr_id, a_act)
                    print(f"\033[92m[审批裁决] 已提交审批 {a_appr_id} -> {a_act}\033[0m")
                elif a_appr_id:
                    # 签名指令里通常只有 approvalId（App 不知道中继 taskId）：走独立审批通道
                    ap_ok, ap_raw = await approve_dsh_approval(args.harness_url, a_appr_id, a_act)
                    if ap_ok:
                        print(f"\033[92m[审批裁决] 已提交审批(独立通道) {a_appr_id} -> {a_act}\033[0m")
                    else:
                        print(f"\033[91m[审批裁决] 提交失败: {ap_raw}\033[0m")
            elif mtype == "rename_session":
                s_id = resp.get("sessionId")
                s_title = resp.get("title")
                await rename_dsh_session(args.harness_url, s_id, s_title)
            elif mtype == "archive_session":
                s_id = resp.get("sessionId")
                await archive_dsh_session(args.harness_url, s_id)
            elif mtype == "token_revoked":
                # 服务端作废了本机 Token（用户在 App 点了"重新生成"）。
                # 按原始设计：**立即停止脚本**，由用户重新运行并扫码完成三方配对。
                # 这样旧 Token 立刻失效、连接立刻切断，且不引入任何隐藏状态。
                print("\033[91m[权限注销] 当前配对 Token 已在 App 端被重置。桥接程序已停止。\033[0m")
                print("\033[93m  💡 重新配对：在电脑上重新运行本脚本，并用手机扫描新生成的二维码 ——\033[0m")
                print(f"\033[90m     python lxai_bridge.py --harness-url \"{args.harness_url}\"\033[0m")
                return
        except Exception as e:
            poll_fail_count += 1
            # 不再做任何"静默换 token"的自愈：注册/轮询被拒时交由用户按
            # "重新运行 + 扫码"流程处理，行为可预期、状态不漂移。
            await asyncio.sleep(3)

async def request_device_auth_session(server_base: str):
    """向云端中继申请一次性扫码授权临时 Session Code"""
    api_url = f"{server_base}/api/bridge/auth-session"
    loop = asyncio.get_running_loop()
    
    def _do():
        return GLOBAL_HTTP_CLIENT.request(
            api_url,
            data=json.dumps({}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
            timeout=10
        )
    try:
        raw = await loop.run_in_executor(None, _do)
        data = json.loads(raw)
        if data.get("success"):
            return data.get("sessionCode"), data.get("expiresIn", 120)
    except Exception as e:
        logger.error(f"申请扫码授权会话异常: {e}")
    return None, 0

async def poll_device_auth_token(server_base: str, session_code: str, timeout_seconds: int = 120):
    """轮询云端等待手机 App 扫码确认并获取真实 Token"""
    poll_url = f"{server_base}/api/bridge/auth-poll?sessionCode={urllib.parse.quote(session_code)}"
    loop = asyncio.get_running_loop()
    start_time = time.time()
    
    while time.time() - start_time < timeout_seconds:
        def _do():
            return GLOBAL_HTTP_CLIENT.request(
                poll_url,
                method="GET",
                timeout=10
            )
        try:
            raw = await loop.run_in_executor(None, _do)
            data = json.loads(raw)
            status = data.get("status")
            if status == "confirmed":
                token = data.get("token")
                account = data.get("account")
                # E2E 配对注册信息（中继只转发，不含 pairSecret；proof 由本地 pairSecret 验）
                return token, account, data.get("e2ePair")
            elif status == "expired":
                return None, "expired", None
        except Exception:
            pass
        await asyncio.sleep(1.8)
    return None, "timeout", None

# ==================== #7 电脑端 DSH 对话同步到 App ====================
#
# DSH 0.3 提供 HTTP unary Remote RPC：session/list（会话摘要，含标题 / updatedAt）、
# session/events（按会话读事件页，可 beforeSeq 往回翻）。2026-12-24 起改成事件驱动：
# 桥接通过 DSH 的 WebSocket 多路复用流 /api/remote.mux 订阅 workspace/follow（工作区成员、
# 归档变化）和 session/control（所有活动会话的投影变化：标题、消息统计、活动状态等），
# 一有事件就立刻唤醒 dsh_sync_tick 拉 session/list + 新事件并推给 App；
# DSH_SYNC_POLL_SECONDS 只作为长连接断开时的低频兜底核对。同步流程仍然是：
#   · 只要 source.kind == "user" 的用户消息（time-context / model-selection /
#     plugin:* 这些注入块全部跳过）；助手只取 assistant/message 里的 text 块
#     （reasoning / tool-call 不导入）。
#   · 转成 App 的 ChatMessage 形状 POST 到中继 /api/agent/import-dsh；App 侧会话 id 是
#     `dsh:<dshSessionId>`，消息 id 是 `dsh:<dshSessionId>:<seq>`（幂等）。
#   · 首次启动：最近 7 天有活动的会话回填最近 DSH_SYNC_BACKFILL_MAX_MESSAGES 条；
#     更老的会话只把游标记到当前位置，不灌一堆旧消息进 App。
#   · 桥接自己往某个会话派任务（App 发起的 run_agent）时，那一轮 App 自己会收结果：
#     dsh_sync_note_dispatch() 在派发期间压制该会话的导入，结束后把游标直接推到最新，
#     避免同一条消息在 App 里出现两份。
# 2026-12-24：主链路改为 DSH WebSocket 事件驱动（见 dsh_event_stream_loop），
# 这里是长连接断开/异常时的兜底核对间隔。
DSH_SYNC_POLL_SECONDS = 10.0
# 事件密集（一轮里连续追加多个事件）时的最小 tick 间隔，防止把 2 核电脑压满。
DSH_SYNC_EVENT_MIN_INTERVAL = 0.25
DSH_SYNC_MAX_PAGES_PER_TICK = 6
DSH_SYNC_EVENT_PAGE_MESSAGES = 60
DSH_SYNC_HISTORY_DEFAULT_LIMIT = 60
# 空会话（blank）一律不进目录（2026-12-27 用户报「手机新建会话后什么都不做、返回其他会话，
# 空会话还留着」）：DSH 自己的侧边栏就过滤 blank 草稿（发第一条消息后才算会话），
# App 同步的是 DSH 列表，也该一样。App 点「新建会话」时本地自己先插一条草稿会话，
# 发第一条消息后 DSH 把 blank 翻成 false，下一轮目录同步自然会把它带上来。
# 下面两个常量保留但不再用于「保留空会话」。
DSH_SYNC_BLANK_GRACE_MS = 24 * 60 * 60 * 1000
DSH_SYNC_KEEP_BLANK = set()

_dsh_sync_state = {
    "initialized": False,
    "dir_initialized": False,  # 首次目录同步是否已成功送达中继
    "dir_sig": {},             # dsh sessionId -> 目录签名（标题/更新时间/cwd/归档），变了才重发目录
    "archived_ids": set(),     # 最近一次从 DSH workspace registry 读到的归档会话 id 集合
    "seen_updated": {},        # dsh sessionId -> 上次看到的 updatedAt(ms)
    "last_seq": {},            # dsh sessionId -> 已转发/已跳过的最新 seq 游标
    "suppress_until": {},      # dsh sessionId -> 压制到期时间（float("inf") = 派发中）
    "skip_to_latest": set(),   # 压制结束后需要把游标直接推到最新、不转发的会话
    "was_running": set(),      # 上一轮 running=true 的会话：跑完那一轮还要再补拉一次事件
}
_DSH_SYNC_TASK = None
_DSH_EVENT_TASK = None
_dsh_event_state = {"wake": None}
_DSH_LIVE_FOLLOWED = set()
_DSH_LIVE_FOLLOW_TASKS = {}


def dsh_sync_request_wake():
    """DSH 事件流收到变化时调用：唤醒同步循环立刻跑一轮 tick。"""
    ev = _dsh_event_state.get("wake")
    if ev is not None:
        ev.set()


def dsh_sync_note_dispatch(session_id, active: bool):
    """桥接自己在向某个 DSH 会话派任务时调用，防止同步循环把这一轮再导入一遍。"""
    sid = str(session_id or "").strip()
    if not sid or sid == "default_session":
        return
    if active:
        _dsh_sync_state["suppress_until"][sid] = float("inf")
        # App 自己派发的 run_agent 走插件 SSE 过程流；镜像旁观流先停掉，避免两份。
        _stop_dsh_live_follow(sid)
    else:
        _dsh_sync_state["suppress_until"][sid] = time.time() + 3.0


def dsh_sync_text_of_content(content) -> str:
    """把 DSH 消息的 content 块数组里的 text 块拼成正文（其它块一律忽略）。"""
    if isinstance(content, str):
        return content.strip()
    if not isinstance(content, list):
        return ""
    parts = []
    for block in content:
        if isinstance(block, dict) and block.get("type") == "text":
            t = block.get("text")
            if isinstance(t, str) and t.strip():
                parts.append(t.strip())
    return "\n\n".join(parts).strip()


def _dsh_now_iso_time() -> str:
    now = time.time()
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(now)) + ".%03dZ" % (int((now % 1.0) * 1000))


def _dsh_iso_time(ev: dict) -> str:
    ts = ev.get("time") if isinstance(ev, dict) else None
    if isinstance(ts, (int, float)) and ts > 0:
        return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(ts / 1000.0)) + ".%03dZ" % (int(ts) % 1000)
    return _dsh_now_iso_time()


def _dsh_visible_user_text(data: dict) -> str:
    text = dsh_sync_text_of_content(data.get("content"))
    if not text:
        blocks = data.get("content")
        if isinstance(blocks, list) and any(
            isinstance(b, dict) and b.get("type") != "text" for b in blocks
        ):
            # 纯图片/附件没有文字块：给占位正文，用户图片仍可在电脑端看。
            text = "（图片）"
    return text


def _dsh_format_tool_call(data: dict):
    tool_name = str(data.get("name") or "工具")
    tool_input = data.get("arguments")
    summary = summarize_tool_input(tool_name, tool_input)
    detail = prettify_tool_input(tool_input)
    if len(detail) > TOOL_INPUT_MAX_CHARS:
        detail = detail[:TOOL_INPUT_MAX_CHARS] + "\n…（已截断）"
    step_line = f"🔧 [执行工具] {tool_name} · {summary}" if summary else f"🔧 [执行工具] {tool_name}"
    return tool_name, step_line, detail


def _dsh_format_tool_result(data: dict, tool_name: str):
    msg = data.get("message") if isinstance(data.get("message"), dict) else {}
    output = dsh_sync_text_of_content(msg.get("content"))
    if not output:
        blocks = msg.get("content")
        if isinstance(blocks, list) and any(
            isinstance(b, dict) and b.get("type") != "text" for b in blocks
        ):
            output = "（图片）"
    if len(output) > TOOL_OUTPUT_MAX_CHARS:
        output = output[:TOOL_OUTPUT_MAX_CHARS] + "\n…（已截断）"
    failed = bool(data.get("error")) or msg.get("isError") is True
    status = "error" if failed else "success"
    return f"✓ [工具完成] {tool_name} (状态: {status})", output, status


def _dsh_segment_id(session_id: str, turn: int, owner_seq) -> str:
    if owner_seq is not None:
        return f"dsh:{session_id}:seg:t{turn}:u{owner_seq}"
    return f"dsh:{session_id}:seg:t{turn}"


def dsh_sync_messages_from_events(session_id: str, events: list) -> list:
    """DSH 事件 → App 消息。

    用户消息只留 source.kind=='user'；紧跟在用户消息后的若干助手步骤合成一条
    「过程 + 正文」消息（agentExecution.timeline 带思考/工具行动/工具结果），
    与 DSH 网页一样：插话用户消息会把本轮助手内容切成前后两个气泡，前面已经
    执行过的步骤保留在前一个气泡里。新消息的 sessionId 直接是 App 的
    `dsh:<sid>`，历史按需拉取与实时转发共用同一种消息形状。
    """
    out = []
    ctx = {
        "turn": None,
        "has_assistant": False,
        "pending_owner_seq": None,
        "seg_id": None,
    }
    segments = {}
    segment_order = []
    turn_status = {}

    def _seg_for(turn_val, seq):
        turn = int(turn_val) if isinstance(turn_val, (int, float)) else int(ctx.get("turn") or 0)
        if ctx.get("turn") != turn:
            ctx.update(turn=turn, has_assistant=False, pending_owner_seq=None, seg_id=None)
        if ctx.get("seg_id") is None:
            owner = ctx.get("pending_owner_seq") if ctx.get("has_assistant") else None
            sid_seg = _dsh_segment_id(session_id, turn, owner)
            ctx["pending_owner_seq"] = None
            ctx["seg_id"] = sid_seg
            if sid_seg not in segments:
                segments[sid_seg] = {
                    "turn": turn, "seqs": [], "texts": [], "timeline": [],
                    "reasoning": [], "actions": {}, "created": None, "time": 0,
                    "owner_seq": owner, "first_time": None,
                }
                segment_order.append(sid_seg)
        ctx["has_assistant"] = True
        return ctx["seg_id"]

    def _ensure_seg_dict(sid_seg, ev):
        seg = segments.get(sid_seg)
        if seg is None:
            seg = {
                "turn": ctx.get("turn") or 0, "seqs": [], "texts": [], "timeline": [],
                "reasoning": [], "actions": {}, "created": None, "time": 0,
                "owner_seq": None, "first_time": None,
            }
            segments[sid_seg] = seg
            segment_order.append(sid_seg)
        ts = ev.get("time")
        if seg["created"] is None:
            seg["created"] = _dsh_iso_time(ev)
        if isinstance(ts, (int, float)):
            if seg.get("first_time") is None:
                seg["first_time"] = ts
            seg["time"] = ts
        return seg

    for ev in events:
        if not isinstance(ev, dict):
            continue
        etype = ev.get("type")
        seq = ev.get("seq")
        if not isinstance(seq, int):
            continue
        data = ev.get("data") or {}
        if not isinstance(data, dict):
            continue

        if etype == "turn/start":
            turn = int(data.get("turn") or 0)
            if ctx.get("turn") != turn:
                ctx.update(turn=turn, has_assistant=False, pending_owner_seq=None, seg_id=None)
            continue

        if etype == "user/message":
            src = data.get("source") or {}
            if isinstance(src, dict) and src.get("kind") == "user":
                text = _dsh_visible_user_text(data)
                if not text:
                    continue
                out.append({
                    "id": f"dsh:{session_id}:{seq}",
                    "sessionId": f"dsh:{session_id}",
                    "role": "user",
                    "content": text,
                    "createdAt": _dsh_iso_time(ev),
                })
                if ctx.get("has_assistant"):
                    # 本轮助手已经产出过步骤 → 这条是插话（steer）：下一段助手
                    # 用 u<seq> 开新气泡，前一个气泡及其中过程保持不动。
                    ctx["pending_owner_seq"] = seq
                    ctx["seg_id"] = None
            continue

        if etype == "turn/end":
            t = data.get("turn")
            if isinstance(t, (int, float)):
                reason = data.get("reason") if isinstance(data.get("reason"), dict) else {}
                kind = str(reason.get("kind") or "completed")
                turn_status[int(t)] = (
                    "completed" if kind == "completed"
                    else ("cancelled" if kind in ("aborted", "cancelled") else "error")
                )
            continue

        turn_val = data.get("turn")
        if etype == "assistant/message":
            msg = data.get("message") or {}
            if not isinstance(msg, dict) or msg.get("role") != "assistant":
                continue
            sid_seg = _seg_for(turn_val, seq)
            seg = _ensure_seg_dict(sid_seg, ev)
            seg["seqs"].append(seq)
            blocks = msg.get("content") or []
            if isinstance(blocks, list):
                for block in blocks:
                    if not isinstance(block, dict):
                        continue
                    btype = block.get("type")
                    if btype == "reasoning":
                        txt = str(block.get("text") or "").strip()
                        if txt:
                            seg["reasoning"].append(txt)
                            seg["timeline"].append({
                                "kind": "thinking", "text": txt, "tool": "",
                                "detail": "", "step": data.get("step"),
                            })
                    elif btype == "text":
                        txt = str(block.get("text") or "").strip()
                        if txt:
                            seg["texts"].append(txt)
            continue

        if etype == "tool/call":
            sid_seg = _seg_for(turn_val, seq)
            seg = _ensure_seg_dict(sid_seg, ev)
            seg["seqs"].append(seq)
            tool_name, step_line, detail = _dsh_format_tool_call(data)
            call_id = str(data.get("callId") or "")
            entry = {
                "kind": "action", "text": step_line, "tool": tool_name,
                "detail": detail, "callId": call_id, "result": "", "status": "",
                "step": data.get("step"),
            }
            seg["timeline"].append(entry)
            if call_id:
                seg["actions"][call_id] = entry
            continue

        if etype == "tool/result":
            sid_seg = _seg_for(turn_val, seq)
            seg = _ensure_seg_dict(sid_seg, ev)
            seg["seqs"].append(seq)
            msg = data.get("message") if isinstance(data.get("message"), dict) else {}
            call_id = str(msg.get("toolCallId") or (msg.get("source") or {}).get("callId") or data.get("callId") or "")
            entry = seg["actions"].get(call_id)
            tool_name = entry.get("tool") if isinstance(entry, dict) else "工具"
            step_line, output, status = _dsh_format_tool_result(data, tool_name)
            if isinstance(entry, dict):
                entry["result"] = output
                entry["status"] = status
            else:
                seg["timeline"].append({
                    "kind": "note", "text": step_line, "tool": tool_name,
                    "detail": output, "callId": call_id, "status": status,
                    "step": data.get("step"),
                })

    def _dsh_step_count(timeline: list) -> int:
        steps = {
            str(e.get("step"))
            for e in timeline
            if isinstance(e, dict) and e.get("kind") != "divider" and e.get("step") is not None
        }
        if steps:
            return len(steps)
        return sum(1 for e in timeline if isinstance(e, dict) and e.get("kind") == "action")

    def _build_assistant_message(item: dict) -> dict:
        seg = item["seg"]
        content = item["content"]
        timeline = item["timeline"]
        reasoning = item["reasoning"]
        # 与 App 的过程气泡形状对齐：行动行自身带 output 字段名 result，
        # 详情页/展开只看 detail/result；steps/stepDetails 只作旧版兜底。
        steps = [str(e.get("text") or "") for e in timeline if e.get("kind") != "divider" and e.get("text")]
        details = [str(e.get("detail") or "") for e in timeline if e.get("kind") != "divider" and e.get("text")]
        status = turn_status.get(seg["turn"], "completed")
        msg = {
            "id": item["id"],
            "sessionId": f"dsh:{session_id}",
            "role": "assistant",
            "content": content,
            "reasoningContent": reasoning or None,
            "createdAt": seg["created"] or time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "isAgentMode": True,
            "status": status,
            "agentExecution": {
                "status": status,
                "steps": steps,
                "stepDetails": details,
                "timeline": timeline,
                "rawOutput": content,
                "timestamp": seg["created"],
            },
            "dshEventSeqs": seg["seqs"],
        }
        first_t = seg.get("first_time")
        last_t = seg.get("time")
        if isinstance(first_t, (int, float)) and isinstance(last_t, (int, float)) and last_t >= first_t:
            msg["elapsedSeconds"] = max(1, int(round((last_t - first_t) / 1000.0)))
        return msg

    built = []
    for sid_seg in segment_order:
        seg = segments[sid_seg]
        content = "\n\n".join(t for t in seg["texts"] if t)
        reasoning = "\n\n".join(t for t in seg["reasoning"] if t)
        timeline = [dict(entry) for entry in seg["timeline"]]
        if not content and not timeline and not reasoning:
            continue
        built.append({
            "id": sid_seg, "seg": seg, "content": content,
            "timeline": timeline, "reasoning": reasoning,
        })

    # 插话前只有思考/工具、没有正文的助手段不单独留空气泡：把它的时间线并入
    # 同一 turn 后面那段助手（正文所在）的顶部，并标出「插话前 / 插话后」。
    # 同一 turn 最后仍是空正文的段（被停止/无最终回答）也不输出空气泡。
    assistant_out = []
    i = 0
    while i < len(built):
        turn = built[i]["seg"]["turn"]
        group = []
        while i < len(built) and built[i]["seg"]["turn"] == turn:
            group.append(built[i])
            i += 1
        pending_empty = []
        for item in group:
            if item["content"].strip():
                if pending_empty:
                    old_timeline = []
                    old_reasoning = []
                    old_seqs = []
                    start_time = None
                    for old in pending_empty:
                        old_timeline.extend(old["timeline"])
                        if old["reasoning"]:
                            old_reasoning.append(old["reasoning"])
                        old_seqs.extend(old["seg"]["seqs"])
                        ft = old["seg"].get("first_time")
                        if isinstance(ft, (int, float)) and (start_time is None or ft < start_time):
                            start_time = ft
                    step_n = _dsh_step_count(old_timeline)
                    item["timeline"] = (
                        [{
                            "kind": "divider",
                            "text": f"插话前 · 已执行 {step_n} 步",
                            "tool": "", "detail": "",
                        }]
                        + old_timeline
                        + [{
                            "kind": "divider",
                            "text": "插话后",
                            "tool": "", "detail": "",
                        }]
                        + item["timeline"]
                    )
                    item["reasoning"] = "\n\n".join(
                        [r for r in old_reasoning if r]
                        + ([item["reasoning"]] if item["reasoning"] else [])
                    )
                    seqs = []
                    seen = set()
                    for s in old_seqs + item["seg"]["seqs"]:
                        if s not in seen:
                            seen.add(s)
                            seqs.append(s)
                    item["seg"]["seqs"] = seqs
                    if start_time is not None:
                        item["seg"]["first_time"] = start_time
                assistant_out.append(_build_assistant_message(item))
                pending_empty = []
            else:
                pending_empty.append(item)
    out.extend(assistant_out)
    return out


async def dsh_live_post_stream(server_base: str, token: str, session_id: str, events: list) -> bool:
    """把 DSH 镜像会话的实时过程帧发给中继，由中继 socket 广播给在线 App（不落库）。"""
    if not events:
        return True
    url = f"{server_base.rstrip('/')}/api/agent/dsh-stream"
    loop = asyncio.get_running_loop()
    try:
        # E2E：对逻辑消息 {type:"dsh_stream", sessionId, events} 签名，中继原样转发给 App 验签
        signed = get_e2e().sign_outgoing({
            "type": "dsh_stream",
            "sessionId": session_id,
            "events": events,
        }, attach_ref=False)
        signed["token"] = token
        status, _body = await loop.run_in_executor(
            None,
            lambda: http_post_json_ex(
                url,
                signed,
                timeout=12,
            ),
        )
        return status == 200
    except Exception as e:
        print(f"\033[93m[DSH实况] 转发失败（下批继续）: {e!r}\033[0m")
        return False


def _dsh_live_new_ctx(sid: str, baseline_seq: int) -> dict:
    return {
        "sid": sid,
        "last_seq": int(baseline_seq) if isinstance(baseline_seq, int) else -1,
        "turn": None,
        "turn_has_assistant": False,
        "pending_owner_seq": None,
        "seg_id": None,
        "announced_steps": set(),
        "attempts": {},
        "call_names": {},
    }


def _dsh_live_reset_turn(ctx: dict, turn) -> None:
    ctx.update(turn=turn, turn_has_assistant=False, pending_owner_seq=None,
               seg_id=None, announced_steps=set(), attempts={}, call_names={})


def _dsh_live_ensure_segment(ctx: dict, turn, mark_assistant: bool = True) -> str:
    sid = ctx["sid"]
    t = int(turn) if isinstance(turn, (int, float)) else int(ctx.get("turn") or 0)
    if ctx.get("turn") != t:
        _dsh_live_reset_turn(ctx, t)
    if ctx.get("seg_id") is None:
        owner = ctx.get("pending_owner_seq") if ctx.get("turn_has_assistant") else None
        ctx["seg_id"] = _dsh_segment_id(sid, t, owner)
        ctx["pending_owner_seq"] = None
    if mark_assistant:
        ctx["turn_has_assistant"] = True
    return ctx["seg_id"]


def _dsh_live_handle_durable(ev: dict, ctx: dict, out: list) -> None:
    """把一条 durable DSH 事件翻译成 App 的 dsh_stream 增量（追加到 out）。"""
    sid = ctx["sid"]
    etype = ev.get("type")
    seq = ev.get("seq")
    data = ev.get("data") or {}
    if not isinstance(seq, int) or not isinstance(data, dict):
        return
    ctx["last_seq"] = max(int(ctx.get("last_seq", -1)), seq)

    if etype == "turn/start":
        turn = int(data.get("turn") or 0)
        if ctx.get("turn") != turn:
            _dsh_live_reset_turn(ctx, turn)
        return

    if etype == "step/start":
        turn = data.get("turn")
        if isinstance(turn, (int, float)) and ctx.get("turn") != int(turn):
            _dsh_live_reset_turn(ctx, int(turn))
        # 注意：step/start 在 user/message 之前，不能在这里先开助手气泡（否则
        # 占位会跑到用户消息上面）；等 user/message 之后再开。
        return

    if etype == "user/message":
        src = data.get("source") or {}
        if not (isinstance(src, dict) and src.get("kind") == "user"):
            return
        text = _dsh_visible_user_text(data)
        if not text:
            return
        out.append({
            "kind": "user",
            "seq": seq,
            "id": f"dsh:{sid}:{seq}",
            "content": text,
            "turn": ctx.get("turn"),
            "createdAt": _dsh_iso_time(ev),
        })
        if ctx.get("turn_has_assistant"):
            # 本轮已经跑过助手步骤：这条是插话；下一段助手开新气泡。
            ctx["pending_owner_seq"] = seq
            ctx["seg_id"] = None
        return

    if etype == "assistant/message":
        turn = data.get("turn")
        seg = _dsh_live_ensure_segment(ctx, turn)
        msg = data.get("message") or {}
        blocks = msg.get("content") if isinstance(msg, dict) else []
        reasoning_parts = []
        if isinstance(blocks, list):
            for block in blocks:
                if isinstance(block, dict) and block.get("type") == "reasoning":
                    txt = str(block.get("text") or "").strip()
                    if txt:
                        reasoning_parts.append(txt)
        out.append({
            "kind": "assistant_message",
            "segmentId": seg,
            "seq": seq,
            "turn": turn,
            "step": data.get("step"),
            "reasoning": "\n\n".join(reasoning_parts),
            "text": dsh_sync_text_of_content(blocks) if isinstance(blocks, list) else "",
            "createdAt": _dsh_iso_time(ev),
        })
        return

    if etype == "tool/call":
        turn = data.get("turn")
        seg = _dsh_live_ensure_segment(ctx, turn)
        tool_name, step_line, detail = _dsh_format_tool_call(data)
        call_id = str(data.get("callId") or "")
        if call_id:
            ctx["call_names"][call_id] = tool_name
        out.append({
            "kind": "tool_call",
            "segmentId": seg,
            "seq": seq,
            "turn": turn,
            "step": data.get("step"),
            "callId": call_id,
            "tool": tool_name,
            "stepText": step_line,
            "detail": detail,
            "createdAt": _dsh_iso_time(ev),
        })
        return

    if etype == "tool/result":
        turn = data.get("turn")
        seg = _dsh_live_ensure_segment(ctx, turn)
        msg = data.get("message") if isinstance(data.get("message"), dict) else {}
        call_id = str(msg.get("toolCallId") or (msg.get("source") or {}).get("callId") or data.get("callId") or "")
        tool_name = ctx["call_names"].get(call_id, "工具")
        step_line, output, status = _dsh_format_tool_result(data, tool_name)
        out.append({
            "kind": "tool_result",
            "segmentId": seg,
            "seq": seq,
            "turn": turn,
            "step": data.get("step"),
            "callId": call_id,
            "tool": tool_name,
            "stepText": step_line,
            "detail": output,
            "status": status,
            "createdAt": _dsh_iso_time(ev),
        })
        return

    if etype == "turn/end":
        reason = data.get("reason") if isinstance(data.get("reason"), dict) else {}
        kind = str(reason.get("kind") or "completed")
        status = "completed" if kind == "completed" else ("cancelled" if kind in ("aborted", "cancelled") else "error")
        out.append({
            "kind": "turn_end",
            "turn": data.get("turn"),
            "segmentId": ctx.get("seg_id") or "",
            "status": status,
            "createdAt": _dsh_iso_time(ev),
        })


def _dsh_live_mark_ctx_only(ev: dict, ctx: dict) -> None:
    """只推进上下文（不发射），用于 snapshot 里 baseline 之前的记录。"""
    sid = ctx["sid"]
    etype = ev.get("type")
    seq = ev.get("seq")
    data = ev.get("data") or {}
    if not isinstance(seq, int) or not isinstance(data, dict):
        return
    if etype == "turn/start":
        turn = int(data.get("turn") or 0)
        if ctx.get("turn") != turn:
            _dsh_live_reset_turn(ctx, turn)
        return
    if etype == "user/message":
        src = data.get("source") or {}
        if isinstance(src, dict) and src.get("kind") == "user" and ctx.get("turn_has_assistant"):
            ctx["pending_owner_seq"] = seq
            ctx["seg_id"] = None
        return
    if etype in ("assistant/message", "tool/call", "tool/result"):
        _dsh_live_ensure_segment(ctx, data.get("turn"))


async def dsh_live_follow_loop(harness_url: str, server_base: str, token: str,
                               session_id: str, baseline_seq: int, state: dict) -> None:
    """镜像旁观流：跟在 DSH 的 session/follow 后面，把耗时任务的过程/思考/正文
    实时发给手机（电脑端 DSH 自己发起的轮次也能看到占位、思考、工具步骤）。
    """
    global HAS_WEBSOCKETS
    if not HAS_WEBSOCKETS:
        return
    base = harness_url.rstrip("/")
    ws_url = base.replace("https://", "wss://").replace("http://", "ws://") + "/api/remote.mux"
    stream_id = f"lxai-live-{session_id[-12:]}-{int(time.time() * 1000) % 100000}"
    ctx = _dsh_live_new_ctx(session_id, baseline_seq)
    pending = []
    last_flush = time.monotonic()
    turn_ended_at = None
    normal_exit = False

    async def flush(force=False):
        nonlocal last_flush
        if not pending:
            return
        if not force and len(pending) < 16 and (time.monotonic() - last_flush) < 0.08:
            return
        batch = pending[:]
        pending.clear()
        last_flush = time.monotonic()
        await dsh_live_post_stream(server_base, token, session_id, batch)

    try:
        headers = dsh_headers(base, {})
        headers.pop("Content-Type", None)
        headers.pop("Accept", None)
        kwargs = dict(open_timeout=5, ping_interval=20, ping_timeout=15, max_size=16 * 1024 * 1024)
        try:
            conn = websockets.connect(ws_url, additional_headers=headers, **kwargs)
        except TypeError:
            conn = websockets.connect(ws_url, extra_headers=headers, **kwargs)
        async with conn as ws:
            await ws.send(json.dumps({
                "type": "open",
                "streamId": stream_id,
                "endpoint": "session/follow",
                "payload": {"args": {"request": {
                    "address": {"kind": "session", "sessionId": session_id},
                    "assistantStream": True,
                    "maxMessages": 200,
                }}},
            }))
            while True:
                await flush()
                if turn_ended_at is not None and (time.monotonic() - turn_ended_at) >= 2.0:
                    normal_exit = True
                    break
                try:
                    raw = await asyncio.wait_for(ws.recv(), timeout=0.1)
                except asyncio.TimeoutError:
                    if turn_ended_at is not None and (time.monotonic() - turn_ended_at) >= 2.0:
                        normal_exit = True
                        break
                    continue
                if isinstance(raw, (bytes, bytearray)):
                    raw = raw.decode("utf-8", "replace")
                try:
                    frame = json.loads(raw)
                except Exception:
                    continue
                if not isinstance(frame, dict):
                    continue
                ftype = frame.get("type")
                if ftype == "item":
                    if frame.get("streamId") != stream_id:
                        continue
                    value = frame.get("value") or {}
                    if not isinstance(value, dict):
                        continue
                    vtype = value.get("type")
                    if vtype == "snapshot":
                        records = dsh_sync_collect_records(value)
                        cur = value.get("cursor")
                        effective_baseline = ctx["last_seq"]
                        if effective_baseline < 0:
                            # 没有同步游标（例如桥接刚启动）：只看当前 turn；找不到
                            # 当前 turn 就只把游标定到最新，不灌历史。
                            last_turn_seq = None
                            for rec in records:
                                if rec.get("type") == "turn/start" and isinstance(rec.get("seq"), int):
                                    last_turn_seq = rec["seq"]
                            if last_turn_seq is not None:
                                effective_baseline = last_turn_seq - 1
                            elif isinstance(cur, int):
                                effective_baseline = cur
                            else:
                                effective_baseline = -1
                        # 先无发射地恢复 baseline 之前的 turn/segment 上下文
                        for rec in records:
                            rseq = rec.get("seq")
                            if isinstance(rseq, int) and rseq <= effective_baseline:
                                _dsh_live_mark_ctx_only(rec, ctx)
                        for rec in records:
                            rseq = rec.get("seq")
                            if isinstance(rseq, int) and rseq > effective_baseline:
                                _dsh_live_handle_durable(rec, ctx, pending)
                        # activeAttempt 的 stream 是压缩记录，不回放；但可以续上
                        # 后续 chunk 的 attemptId → turn/step 映射。
                        astream = value.get("assistantStream") if isinstance(value.get("assistantStream"), dict) else {}
                        active = astream.get("activeAttempt") if isinstance(astream.get("activeAttempt"), dict) else None
                        if active and isinstance(active.get("attemptId"), str):
                            aturn = int(active.get("turn") or ctx.get("turn") or 0)
                            astep = int(active.get("step") or 0)
                            seg = _dsh_live_ensure_segment(ctx, aturn)
                            ctx["attempts"][active["attemptId"]] = (aturn, astep, seg)
                            ctx["announced_steps"].add((aturn, astep))
                            pending.append({
                                "kind": "step_start", "segmentId": seg,
                                "turn": aturn, "step": astep,
                                "createdAt": _dsh_now_iso_time(),
                            })
                        await flush()
                    elif vtype == "event":
                        ev = value.get("event")
                        if isinstance(ev, dict):
                            _dsh_live_handle_durable(ev, ctx, pending)
                            if ev.get("type") == "turn/end":
                                turn_ended_at = time.monotonic()
                            elif ev.get("type") == "turn/start":
                                turn_ended_at = None
                            await flush()
                    elif vtype == "assistant-stream":
                        af = value.get("frame") if isinstance(value.get("frame"), dict) else {}
                        aft = af.get("type")
                        if aft == "start":
                            attempt = str(af.get("attemptId") or "")
                            aturn = int(af.get("turn") or ctx.get("turn") or 0)
                            astep = int(af.get("step") or 0)
                            seg = _dsh_live_ensure_segment(ctx, aturn)
                            if attempt:
                                ctx["attempts"][attempt] = (aturn, astep, seg)
                            if (aturn, astep) not in ctx["announced_steps"]:
                                ctx["announced_steps"].add((aturn, astep))
                                pending.append({
                                    "kind": "step_start", "segmentId": seg,
                                    "turn": aturn, "step": astep,
                                    "createdAt": _dsh_now_iso_time(),
                                })
                        elif aft == "chunk":
                            attempt = str(af.get("attemptId") or "")
                            mapped = ctx["attempts"].get(attempt)
                            if mapped is not None:
                                aturn, astep, seg = mapped
                                chunk = af.get("chunk") if isinstance(af.get("chunk"), dict) else {}
                                ctype = chunk.get("type")
                                txt = chunk.get("text")
                                if isinstance(txt, str) and txt and ctype in ("reasoning-delta", "text-delta"):
                                    pending.append({
                                        "kind": "delta",
                                        "segmentId": seg,
                                        "turn": aturn,
                                        "step": astep,
                                        "channel": "reasoning" if ctype == "reasoning-delta" else "text",
                                        "text": txt,
                                    })
                        elif aft == "end":
                            ctx["attempts"].pop(str(af.get("attemptId") or ""), None)
                        await flush()
                elif ftype in ("end", "error") and frame.get("streamId") == stream_id:
                    break
    except asyncio.CancelledError:
        try:
            await flush(force=True)
        except Exception:
            pass
        raise
    except Exception as e:
        if not normal_exit:
            print(f"\033[93m[DSH实况] 会话 {session_id[:16]}… 旁观流异常（回退普通同步）: {e!r}\033[0m")
            _DSH_LIVE_RETRY_AFTER[session_id] = time.time() + 3.0
    finally:
        try:
            await flush(force=True)
        except Exception:
            pass
        cur_last = state["last_seq"].get(session_id, -1)
        if ctx["last_seq"] > (cur_last if isinstance(cur_last, int) else -1):
            state["last_seq"][session_id] = ctx["last_seq"]
        state["was_running"].discard(session_id)
        _DSH_LIVE_FOLLOWED.discard(session_id)
        _DSH_LIVE_FOLLOW_TASKS.pop(session_id, None)
        dsh_sync_request_wake()


_DSH_LIVE_RETRY_AFTER = {}


def _start_dsh_live_follow(harness_url: str, server_base: str, token: str,
                           session_id: str, state: dict) -> None:
    if not HAS_WEBSOCKETS or session_id in _DSH_LIVE_FOLLOWED:
        return
    if time.time() < float(_DSH_LIVE_RETRY_AFTER.get(session_id, 0) or 0):
        return
    if session_id in state.get("suppress_until", {}):
        return
    base_seq = state["last_seq"].get(session_id, -1)
    _DSH_LIVE_FOLLOWED.add(session_id)
    task = asyncio.create_task(dsh_live_follow_loop(
        harness_url, server_base, token, session_id,
        base_seq if isinstance(base_seq, int) else -1, state,
    ))
    _DSH_LIVE_FOLLOW_TASKS[session_id] = task


def _stop_dsh_live_follow(session_id: str) -> None:
    task = _DSH_LIVE_FOLLOW_TASKS.get(session_id)
    _DSH_LIVE_FOLLOWED.discard(session_id)
    if task is not None and not task.done():
        task.cancel()


async def dsh_sync_fetch_events(harness_url: str, session_id: str, max_messages: int, before_seq=None):
    """读一页 session/events；失败返回 None。"""
    req = {
        "address": {"kind": "session", "sessionId": session_id},
        "maxMessages": int(max_messages),
    }
    if before_seq is not None:
        req["beforeSeq"] = int(before_seq)
    # 久不用的旧会话可能已冷归档，DSH 需要从头解压/校验整条日志；12 秒在双核机器上容易超时。
    ok, val = await dsh_remote_rpc(harness_url, "session/events", {"request": req}, timeout=25.0)
    if not ok or not isinstance(val, dict):
        return None
    return val


def _dsh_queue_items(raw_queue) -> list:
    """把 DSH session/state 的 inbox 队列规整成 App 能直接渲染的形状。

    只保留用户可见的 queued / steering 项；placement=context 是系统注入的
    上下文消息，不当作排队消息显示。
    """
    items = []
    if not isinstance(raw_queue, list):
        return items
    for item in raw_queue:
        if not isinstance(item, dict):
            continue
        placement = str(item.get("placement") or "")
        if placement == "context":
            continue
        rpc_id = str(item.get("rpcId") or "")
        # 只把客户端用户消息（session/prompt 入队，带 rpcId）暴露给 App 的排队条；
        # 插件定时器（日记提醒等）用 agent.followup 塞进来的系统消息没有 rpcId，
        # 不应当成用户排队消息显示、更不能被当成“可插话”的用户输入。
        if not rpc_id:
            continue
        content = item.get("content")
        items.append({
            "id": str(item.get("id") or ""),
            "placement": placement,
            "rpcId": rpc_id,
            "content": content if isinstance(content, list) else [],
        })
    return items


async def dsh_session_state_snapshot(harness_url: str, session_id: str, timeout: float = 8.0):
    """直接读 DSH 0.3 的 session/state（HTTP unary Remote RPC）。

    返回 (ok, state_or_error)。state 含 running / queue，用来让 App 显示与
    DSH 网页一致的排队消息列表。不依赖 app-bridge 插件，因此插件无需重启。
    """
    ok, val = await dsh_remote_rpc(
        harness_url,
        "session/state",
        {"request": {"sessionId": session_id}},
        timeout=timeout,
    )
    if not ok:
        return False, str(val)
    if not isinstance(val, dict):
        return False, "session/state 返回格式异常"
    return True, {
        "sessionId": session_id,
        "cursor": val.get("cursor"),
        "active": bool(val.get("active")),
        "running": bool(val.get("running")),
        "queue": _dsh_queue_items(val.get("queue")),
        "pendingInput": val.get("pendingInput") or [],
    }


def _dsh_prompt_blocks(prompt: str, images) -> list:
    """构造 session/prompt 的 content 块。纯图片消息不塞空 text 块。"""
    content = []
    text = str(prompt or "")
    if text.strip():
        content.append({"type": "text", "text": text})
    if isinstance(images, list):
        for item in images:
            if not isinstance(item, dict):
                continue
            data = str(item.get("data") or "").strip()
            media = str(item.get("mediaType") or item.get("media_type") or "").strip().lower()
            if not data or media not in ("image/png", "image/jpeg", "image/webp"):
                continue
            block = {"type": "image", "mediaType": media, "data": data}
            name = item.get("name")
            if isinstance(name, str) and name.strip():
                block["name"] = name.strip()
            content.append(block)
    return content


async def dsh_prompt_direct(harness_url: str, session_id: str, prompt: str, images, attachments=None, mode: str = "queue", timeout: float = 20.0):
    """直接调 DSH session/prompt 入队/插话。

    mode=queue → agent.followup（下一条排队消息）；mode=steer → agent.steer
    （当前 running turn 的下一步边界注入）。返回 (ok, value_or_error)。
    attachments 仅保留给 App 本地附件气泡；DSH prompt 协议当前只定义 text/image 块。
    """
    content = _dsh_prompt_blocks(prompt, images)
    if not content:
        return False, "缺少 prompt 或图片"
    actual_mode = "steer" if str(mode or "").strip().lower() == "steer" else "queue"
    request = {
        "requestId": str(uuid.uuid4()),
        "sessionId": session_id,
        "mode": actual_mode,
        "content": content,
    }
    ok, val = await dsh_remote_rpc(
        harness_url,
        "session/prompt",
        {"request": request},
        timeout=timeout,
    )
    if not ok:
        return False, str(val)
    return True, val if isinstance(val, dict) else {"accepted": True}


async def dsh_update_queue_direct(harness_url: str, session_id: str, item_id: str, action, timeout: float = 10.0):
    """调 DSH session/updateQueue；返回 (ok, value_or_error, error_code)。"""
    if not isinstance(action, dict):
        return False, "无效的队列操作", "gateway/bad-request"
    kind = str(action.get("kind") or "")
    if kind not in ("steer", "remove", "edit"):
        return False, f"不支持的队列操作: {kind}", "gateway/bad-request"
    ok, val = await dsh_remote_rpc(
        harness_url,
        "session/updateQueue",
        {"request": {"sessionId": session_id, "itemId": item_id, "action": action}},
        timeout=timeout,
    )
    if ok:
        return True, val if isinstance(val, dict) else {"accepted": True}, ""
    err = str(val)
    code = ""
    if ":" in err:
        cand = err.split(":", 1)[0].strip()
        if "/" in cand:
            code = cand
    return False, err, code


async def dsh_cancel_direct(harness_url: str, session_id: str, timeout: float = 10.0):
    """调 DSH session/cancel 终止当前正在跑的一轮（保留待处理队列，不删排队消息）。"""
    if not session_id:
        return False, "缺少 sessionId"
    ok, val = await dsh_remote_rpc(
        harness_url,
        "session/cancel",
        {"request": {"sessionId": session_id}},
        timeout=timeout,
    )
    if not ok:
        return False, str(val)
    return True, val if isinstance(val, dict) else {"cancelled": True}


# ==================== 通用 Agent 后端适配层 ====================
# App / 中继只认通用协议（agent_* 消息 + `<backend>:<sid>` 会话 id），
# 新增框架时实现一个 AgentBackendAdapter 并注册到 AGENT_BACKENDS 即可。
class AgentBackendAdapter:
    id = ""
    capabilities = {}

    async def history(self, harness_url: str, session_id: str, limit: int):
        raise NotImplementedError

    async def prompt(self, harness_url: str, session_id: str, prompt: str,
                     images, attachments, mode: str):
        raise NotImplementedError

    async def cancel(self, harness_url: str, session_id: str):
        raise NotImplementedError

    async def state(self, harness_url: str, session_id: str):
        raise NotImplementedError

    async def queue_action(self, harness_url: str, session_id: str,
                           item_id: str, action):
        """返回 (ok, value_or_error, error_code) 三元组。"""
        raise NotImplementedError

    async def rename(self, harness_url: str, session_id: str, title: str):
        raise NotImplementedError

    async def archive(self, harness_url: str, session_id: str, archived: bool):
        raise NotImplementedError


class DshBackendAdapter(AgentBackendAdapter):
    id = "dsh"
    capabilities = {
        "steer": True, "queue": True, "cancel": True, "history": True,
        "rename": True, "archive": True, "images": True, "attachments": True,
    }

    async def history(self, harness_url: str, session_id: str, limit: int):
        fetch_limit = max(200, min(1000, int(limit) * 2))
        page = await dsh_sync_fetch_events(harness_url, session_id, fetch_limit)
        if page is None:
            return False, "电脑端读取这条 DSH 会话失败"
        msgs = dsh_sync_messages_from_events(session_id, dsh_sync_collect_records(page))
        return True, msgs[-int(limit):]

    async def prompt(self, harness_url: str, session_id: str, prompt: str,
                     images, attachments, mode: str):
        return await dsh_prompt_direct(
            harness_url, session_id, prompt, images,
            attachments=attachments, mode=mode,
        )

    async def cancel(self, harness_url: str, session_id: str):
        return await dsh_cancel_direct(harness_url, session_id)

    async def state(self, harness_url: str, session_id: str):
        return await dsh_session_state_snapshot(harness_url, session_id)

    async def queue_action(self, harness_url: str, session_id: str,
                           item_id: str, action):
        """返回 (ok, value_or_error, error_code) 三元组。"""
        return await dsh_update_queue_direct(harness_url, session_id, item_id, action)

    async def rename(self, harness_url: str, session_id: str, title: str):
        return await rename_dsh_session(harness_url, session_id, title)

    async def archive(self, harness_url: str, session_id: str, archived: bool):
        return await dsh_set_session_archived(harness_url, session_id, archived)


AGENT_BACKENDS = {"dsh": DshBackendAdapter()}


def get_agent_backend(name):
    key = str(name or "dsh").strip().lower()
    return AGENT_BACKENDS.get(key)


def dsh_sync_collect_records(page: dict) -> list:
    """把一页里的 records 摊平成事件列表（保持原顺序）。"""
    out = []
    for r in (page.get("records") or []):
        if isinstance(r, dict) and r.get("type") == "event" and isinstance(r.get("event"), dict):
            out.append(r["event"])
    return out


async def recover_session_turn_text(harness_url: str, session_id: str, baseline_seq: int) -> str:
    """SSE 流断了时的补账：等 DSH 这一轮跑完，再从会话事件里读回本轮最终 assistant 正文。

    只为“流断了但电脑端任务仍在跑/已跑完”的情况服务；不产生新消息、不改会话。
    长任务可能跑数小时 —— 这里一直等到 running=false（桥接对外的任务心跳仍在续）。
    """
    fail_count = 0
    while True:
        ok, val = await dsh_session_state_snapshot(harness_url, session_id, timeout=6.0)
        if ok and isinstance(val, dict):
            fail_count = 0
            if val.get("running") is not True:
                break
        else:
            fail_count += 1
            if fail_count >= 15:  # 约 30 秒连不上 DSH：放弃补账，让上层报错
                return ""
        await asyncio.sleep(2.0)

    page = await dsh_sync_fetch_events(harness_url, session_id, 200)
    if not isinstance(page, dict):
        return ""
    recovered = ""
    for ev in dsh_sync_collect_records(page):
        seq = ev.get("seq")
        if not isinstance(seq, int) or seq <= int(baseline_seq):
            continue
        if ev.get("type") != "assistant/message":
            continue
        data = ev.get("data") or {}
        msg = data.get("message") if isinstance(data, dict) else None
        if not isinstance(msg, dict) or msg.get("role") != "assistant":
            continue
        text = dsh_sync_text_of_content(msg.get("content")).strip()
        if text:
            recovered = text
    return recovered


async def dsh_sync_post_directory(server_base: str, token: str, sessions: list, full: bool = True) -> bool:
    """把 DSH 会话目录（标题/工作区/更新时间/归档）发给中继 —— 中继只存这份目录。"""
    url = f"{server_base}/api/agent/import-dsh"
    loop = asyncio.get_running_loop()
    try:
        # E2E：中继要求桥接事件带签名信封（旧桥接会被 426 BRIDGE_TOO_OLD 拒绝）；
        # 目录属于中继落库存储的数据，App 端不做逐条验签（见协议文档「范围」）。
        signed = get_e2e().sign_outgoing({
            "type": "dsh_directory",
            "sessions": sessions,
            "full": bool(full),
        }, attach_ref=False)
        signed["token"] = token
        status, body = await loop.run_in_executor(
            None,
            lambda: http_post_json_ex(url, signed, timeout=25),
        )
    except Exception as e:
        print(f"\033[93m[DSH同步] 目录同步请求失败（网络）: {e!r}\033[0m")
        return False
    if status == 200:
        return True
    hint = body.get("error") if isinstance(body, dict) else str(body)[:120]
    print(f"\033[93m[DSH同步] 目录同步被拒 HTTP {status}: {hint}\033[0m")
    return False


async def dsh_sync_post_live(server_base: str, token: str, session_id: str, messages: list) -> bool:
    """把电脑端新产生的 DSH 消息推给中继实时转发（中继不落库，只发给在线设备）。"""
    if not messages:
        return True
    url = f"{server_base}/api/agent/dsh-live"
    loop = asyncio.get_running_loop()
    try:
        signed = get_e2e().sign_outgoing({
            "type": "dsh_messages",
            "sessionId": session_id,
            "messages": messages,
        }, attach_ref=False)
        signed["token"] = token
        status, body = await loop.run_in_executor(
            None,
            lambda: http_post_json_ex(
                url, signed, timeout=20
            ),
        )
    except Exception as e:
        print(f"\033[93m[DSH同步] 消息实时转发失败（网络）: {e!r}\033[0m")
        return False
    if status == 200:
        return True
    hint = body.get("error") if isinstance(body, dict) else str(body)[:120]
    print(f"\033[93m[DSH同步] 实时转发被拒 HTTP {status}: {hint}\033[0m")
    return False


def _dsh_dir_sig(title: str, updated, cwd: str, archived: bool) -> str:
    return f"{title}\x1f{updated}\x1f{cwd}\x1f{1 if archived else 0}"


async def dsh_sync_tick(harness_url: str, server_base: str, token: str):
    """一轮同步（2026-12-23 口径）：中继只存会话目录；消息实时转发不落库，历史由 App 点开时按需取。

    · 目录：所有非空、顶层 DSH 会话（不限于最近 7 天）的 标题 / cwd / updatedAt / 归档状态；
      任何一项变了就把完整目录发一次（full=True，中继据此清掉电脑端已删掉的会话）。
    · 消息：只转发「这一轮新产生的」——首次见到某个会话只把游标定到最新，不灌历史；
      之后 updatedAt 变了 / 正在跑 / 刚跑完，就用 session/events 拉游标之后的事件，转成
      App 消息形状 POST /api/agent/dsh-live，由中继实时转发给在线 App（中继不保存）。
    · 桥接自己替 App 派任务（run_agent）时，派发期间压制该会话的转发，结束后游标推到最新，
      这一轮由 App 自己收结果，避免出现两份。
    """
    state = _dsh_sync_state
    ok, val = await dsh_remote_rpc(harness_url, "session/list", {"_request": {}}, timeout=8.0)
    if not ok or not isinstance(val, dict):
        return
    items = val.get("items") or []
    now = time.time()

    # 压制到期的会话 → 下一轮把游标直接推到最新（派发期间那几轮由 App 自己收，不重复转发）
    for sid in list(state["suppress_until"].keys()):
        until = state["suppress_until"].get(sid, 0)
        if isinstance(until, (int, float)) and until > now:
            continue
        state["suppress_until"].pop(sid, None)
        state["skip_to_latest"].add(sid)

    # 归档集合（DSH 权威，存在 workspace registry；归档不改变会话的 updatedAt，所以每轮都读）
    archived = await dsh_get_archived_session_ids(harness_url)
    if archived is not None:
        state["archived_ids"] = archived
    archived_ids = state.get("archived_ids") or set()

    # ---- 1) 目录（所有非空顶层会话）----
    dir_rows = []
    new_sig = {}
    for it in items:
        if not isinstance(it, dict):
            continue
        sid = str(it.get("sessionId") or "").strip()
        if not sid:
            continue
        if it.get("parentSessionId") or it.get("origin") in ("subagent", "side"):
            continue
        updated = it.get("updatedAt") or 0
        if it.get("blank"):
            # 2026-12-27：空会话（DSH 里还没发过消息的草稿）一律不进目录。
            # DSH 自己的侧边栏就过滤 blank（发第一条消息后 blank 才翻成 false）；
            # App 同步的是 DSH 列表，原先这里把 24h 内的 blank / 桥接代建的 blank
            # 也发上去，App 就多出一条永远不消失的「新会话」。
            continue
        proj = ((it.get("projections") or {}).get("values") or {})
        # 与 DSH 侧边栏的显示规则一致：空白会话叫「新会话」，还没有标题的非空会话叫「未命名」。
        title = str(proj.get("title") or ("新会话" if it.get("blank") else "未命名"))
        cwd = str(it.get("cwd") or "")
        is_arch = sid in archived_ids
        new_sig[sid] = _dsh_dir_sig(title, updated, cwd, is_arch)
        dir_rows.append({"id": sid, "title": title, "updatedAt": updated, "cwd": cwd, "archived": is_arch})
    if (not state["dir_initialized"]) or new_sig != state["dir_sig"]:
        posted = await dsh_sync_post_directory(server_base, token, dir_rows, full=True)
        if posted:
            if not state["dir_initialized"]:
                print(f"\033[96m[DSH同步] 会话目录已同步：{len(dir_rows)} 个会话（中继只存目录，不存消息）\033[0m")
            state["dir_sig"] = new_sig
            state["dir_initialized"] = True

    # ---- 1.5) 正在跑的会话：开一条 session/follow 旁观流，把思考/正文/工具
    # 实时发给 App（电脑端 DSH 自己发起的轮次也能看到占位和过程）。这条会话
    # 在有旁观流期间跳过下面的普通增量转发，避免同一轮出两份消息。
    for it in items:
        if not isinstance(it, dict):
            continue
        sid = str(it.get("sessionId") or "").strip()
        if not sid or it.get("parentSessionId") or it.get("origin") in ("subagent", "side"):
            continue
        if not it.get("running"):
            continue
        if sid in state["suppress_until"]:
            continue
        if sid not in _DSH_LIVE_FOLLOWED:
            _start_dsh_live_follow(harness_url, server_base, token, sid, state)

    # ---- 2) 新消息：实时转发，不落中继 ----
    for it in items:
        if not isinstance(it, dict):
            continue
        sid = str(it.get("sessionId") or "").strip()
        if not sid:
            continue
        if it.get("parentSessionId") or it.get("origin") in ("subagent", "side"):
            continue  # 子代理 / 旁支会话不是用户在电脑端的对话
        if it.get("blank"):
            continue
        if sid in state["suppress_until"]:
            continue  # 桥接正在替 App 跑这个会话，等跑完再说
        if sid in _DSH_LIVE_FOLLOWED:
            continue  # 正在跑的轮次由 session/follow 旁观流实时转发
        updated = it.get("updatedAt") or 0
        proj = ((it.get("projections") or {}).get("values") or {})
        title = str(proj.get("title") or "未命名")
        prev_updated = state["seen_updated"].get(sid)
        running = bool(it.get("running"))
        was_running = sid in state["was_running"]
        mode = None
        if sid in state["skip_to_latest"]:
            mode = "cursor_only"
        elif prev_updated is None:
            # 第一次见到：只把游标定到最新，不灌历史 —— 历史等 App 点开时经 dsh_fetch_history 按需取
            mode = "cursor_only"
        elif updated > prev_updated:
            mode = "incremental"
        elif running or was_running:
            # DSH 的 session/list.updatedAt 只在新的用户输入时变；助手这一轮还在跑或刚跑完，
            # 要靠 session/events 的 cursor 是否前进判断有没有新内容。
            mode = "incremental"
        if running:
            state["was_running"].add(sid)
        else:
            state["was_running"].discard(sid)
        if mode is None:
            continue

        try:
            if mode == "cursor_only":
                page = await dsh_sync_fetch_events(harness_url, sid, 1)
                if page is None:
                    continue
                cur = page.get("cursor")
                if isinstance(cur, int):
                    state["last_seq"][sid] = max(int(state["last_seq"].get(sid, -1)), cur)
                state["seen_updated"][sid] = updated
                state["skip_to_latest"].discard(sid)
                state["was_running"].discard(sid)
                continue

            # incremental：从最新一页往回翻，直到盖住 last_seq（或翻页上限）
            last_seq = int(state["last_seq"].get(sid, -1))
            collected = []
            before = None
            cursor = None
            covered = False
            hit_cap = False
            for i in range(DSH_SYNC_MAX_PAGES_PER_TICK):
                page = await dsh_sync_fetch_events(harness_url, sid, DSH_SYNC_EVENT_PAGE_MESSAGES, before_seq=before)
                if page is None:
                    break
                if cursor is None and isinstance(page.get("cursor"), int):
                    cursor = page.get("cursor")
                recs = dsh_sync_collect_records(page)
                if not recs:
                    covered = True
                    break
                collected = recs + collected
                first_seq = recs[0].get("seq")
                if isinstance(first_seq, int) and first_seq <= last_seq + 1:
                    covered = True
                    break
                if not page.get("hasMore"):
                    covered = True
                    break
                if not isinstance(first_seq, int) or first_seq <= 0:
                    covered = True
                    break
                before = first_seq
                if i == DSH_SYNC_MAX_PAGES_PER_TICK - 1:
                    hit_cap = True
            if cursor is None:
                continue
            new_events = [ev for ev in collected if isinstance(ev.get("seq"), int) and ev["seq"] > last_seq]
            msgs = dsh_sync_messages_from_events(sid, new_events)
            if msgs:
                posted = await dsh_sync_post_live(server_base, token, sid, msgs)
                if not posted:
                    # 没转发成功：游标不动，下一轮重试（App 按消息 id 去重）。
                    # 若这轮是靠「刚跑完（was_running）」才进来的，要把标记放回去，
                    # 否则下一轮 updatedAt 没再变，就再也不会重试。
                    if was_running:
                        state["was_running"].add(sid)
                    continue
                print(f"\033[96m[DSH同步] 「{title[:20]}」新消息 {len(msgs)} 条（实时转发，不存中继）\033[0m")
            state["seen_updated"][sid] = updated
            if hit_cap and collected:
                first_kept = collected[0].get("seq")
                if isinstance(first_kept, int):
                    state["last_seq"][sid] = max(last_seq, first_kept - 1)
            else:
                state["last_seq"][sid] = cursor
        except Exception as e:
            print(f"\033[93m[DSH同步] 会话 {sid[:16]}… 处理异常: {e!r}\033[0m")

    if not state["initialized"]:
        state["initialized"] = True
        print("\033[96m[DSH同步] 首次扫描完成：之后电脑端的新消息会实时转发到在线 App（不落中继）\033[0m")


async def dsh_event_stream_loop(harness_url: str):
    """订阅 DSH 的 WebSocket 事件流（/api/remote.mux），给同步循环发唤醒信号。

    DSH 0.3 的 WebSocket 多路复用流要求 `{type:"open", streamId, endpoint, payload:{args:{}}}`，
    之后每个值以 `{type:"item", streamId, value}` 推送；`end` / `error` 表示该连接需要重连。
    这里只开两个全局流：
      · workspace/follow —— 工作区列表/成员、归档集合变化（电脑端或手机端归档都会立即触发）；
      · session/control —— 所有活动会话的投影变化（标题、tokenUsage、sessionStats 等，
        每追加一条持久事件基本都会有投影变化，用它当「有新事件了」的全局信号）。
    不在事件回调里做重活：只唤醒 dsh_sync_tick，由它统一读 session/list + 增量事件并推送，
    避免并发重入和重复转发。
    """
    if not HAS_WEBSOCKETS:
        return
    base = harness_url.rstrip("/")
    ws_url = base.replace("https://", "wss://").replace("http://", "ws://") + "/api/remote.mux"
    delay = 1.0
    fail_logged = False
    while True:
        try:
            headers = dsh_headers(base, {})
            # 握手只需要 Cookie；Content-Type/Accept 不是 WS 握手头，去掉更稳妥。
            headers.pop("Content-Type", None)
            headers.pop("Accept", None)
            kwargs = dict(open_timeout=5, ping_interval=20, ping_timeout=15, max_size=16 * 1024 * 1024)
            try:
                conn = websockets.connect(ws_url, additional_headers=headers, **kwargs)
            except TypeError:
                conn = websockets.connect(ws_url, extra_headers=headers, **kwargs)
            async with conn as ws:
                delay = 1.0
                fail_logged = False
                await ws.send(json.dumps({
                    "type": "open",
                    "streamId": "lxai-workspace",
                    "endpoint": "workspace/follow",
                    "payload": {"args": {}},
                }))
                await ws.send(json.dumps({
                    "type": "open",
                    "streamId": "lxai-control",
                    "endpoint": "session/control",
                    "payload": {"args": {}},
                }))
                print("\033[96m[DSH同步] 已连接 DSH 事件流（长连接模式），新消息/标题/归档变化将立即同步\033[0m")
                dsh_sync_request_wake()
                async for raw in ws:
                    if isinstance(raw, (bytes, bytearray)):
                        raw = raw.decode("utf-8", "replace")
                    try:
                        frame = json.loads(raw)
                    except Exception:
                        continue
                    if not isinstance(frame, dict):
                        continue
                    ftype = frame.get("type")
                    if ftype == "item":
                        # 任何一条投影/工作区变化都唤醒同步；tick 里按实际内容决定要不要推。
                        dsh_sync_request_wake()
                    elif ftype in ("end", "error"):
                        err = frame.get("error") or frame.get("message") or ftype
                        print(f"\033[93m[DSH同步] 事件流收到结束帧（将自动重连）: {str(err)[:160]}\033[0m")
                        break
        except asyncio.CancelledError:
            raise
        except Exception as e:
            if not fail_logged:
                print(f"\033[93m[DSH同步] DSH 事件流断开，{delay:.0f} 秒后重连（期间每 {DSH_SYNC_POLL_SECONDS:.0f} 秒 HTTP 兜底核对）: {e!r}\033[0m")
                fail_logged = True
        await asyncio.sleep(delay)
        delay = min(delay * 2, 5.0)


async def _dsh_stop_event_task():
    """停掉当前 DSH 事件流任务（同步循环重启/退出时调用，避免旧协程泄漏继续重连）。"""
    global _DSH_EVENT_TASK
    task = _DSH_EVENT_TASK
    _DSH_EVENT_TASK = None
    if task is not None and not task.done():
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass
        except Exception:
            pass


async def dsh_sync_loop(args, token: str, server_base: str):
    global _DSH_EVENT_TASK
    harness_url = str(getattr(args, "harness_url", "") or "http://127.0.0.1:3080").rstrip("/")
    if harness_url.endswith("/v1"):
        harness_url = harness_url[:-3]
    await asyncio.sleep(5)  # 等桥接先注册上线
    # 如果同步循环被重启，先收掉上一轮拉起的事件流协程，再建新的 wake。
    await _dsh_stop_event_task()
    _dsh_event_state["wake"] = asyncio.Event()
    if HAS_WEBSOCKETS:
        try:
            _DSH_EVENT_TASK = asyncio.create_task(dsh_event_stream_loop(harness_url))
        except Exception as _ev_err:
            print(f"\033[93m[DSH同步] 事件流启动失败（退回 HTTP 兜底轮询）: {_ev_err!r}\033[0m")
    print(f"\033[96m[DSH同步] 电脑端对话 → App 同步已启动（WebSocket 事件驱动 + 每 {DSH_SYNC_POLL_SECONDS:.0f} 秒兜底核对）\033[0m")
    try:
        while True:
            cycle_started = time.monotonic()
            try:
                await dsh_sync_tick(harness_url, server_base, token)
            except asyncio.CancelledError:
                raise
            except Exception as e:
                print(f"\033[93m[DSH同步] 本轮异常（下一轮继续）: {e!r}\033[0m")
            wake = _dsh_event_state.get("wake")
            if wake is None:
                await asyncio.sleep(DSH_SYNC_POLL_SECONDS)
                continue
            try:
                await asyncio.wait_for(wake.wait(), timeout=DSH_SYNC_POLL_SECONDS)
                # 短抖动合并：一轮里连续追加几个事件只跑一轮 tick，避免重复拉取。
                await asyncio.sleep(0.12)
                wake.clear()
                remain = DSH_SYNC_EVENT_MIN_INTERVAL - (time.monotonic() - cycle_started)
                if remain > 0:
                    await asyncio.sleep(remain)
            except asyncio.TimeoutError:
                # 兜底核对到点；期间若刚好有事件唤醒也一起在下一轮处理。
                pass
    finally:
        # 同步循环被取消/退出时一并收掉事件流任务；正常进程退出也走这里。
        await _dsh_stop_event_task()


async def run_bridge_client(args):
    token = (args.token or "").strip()
    server_base = normalize_server_url(args.server)
    concurrency_limit = max(1, args.concurrency)
    insecure_tls = bool(getattr(args, "insecure", False))
    init_global_http_client(force_no_proxy=args.no_proxy, custom_proxy=args.proxy,
                            primary_server=server_base, insecure_tls=insecure_tls)
    # E2E 端到端签名：加载/创建本机桥接密钥（~/.lxai_bridge/bridge_key.json）。
    # 私钥只留在本机；pairSecret 只在内存 + 本机终端二维码里出现，绝不发给中继。
    e2e = get_e2e()
    e2e.ensure_key()
    pairing_via_scan = False

    if insecure_tls:
        print("\033[93m" + "!" * 70 + "\033[0m")
        print("\033[93m[⚠️ 不安全模式] 已关闭 TLS 证书校验（--insecure / LXAI_INSECURE_TLS）。\033[0m")
        print("\033[93m    本机将无法识别冒充中继的中间人，配对 Token 有被窃取的风险。\033[0m")
        print("\033[93m    仅在你确知对端可信（自签名中继 / 企业代理）时使用。\033[0m")
        print("\033[93m" + "!" * 70 + "\033[0m")

    # 未处理的异步任务异常默认只在任务被回收时打印，且可能被吞掉 —— 明确打出来，
    # 这样"某个后台协程炸了导致桥上掉线"能立刻在日志里看到。
    try:
        asyncio.get_running_loop().set_exception_handler(
            lambda loop, ctx: print(
                f"\033[91m[未处理异步异常] {ctx.get('message')}: {ctx.get('exception')!r}\033[0m"
            )
        )
    except Exception:
        pass

    # Token 来源（按优先级）：
    #   ① 命令行 --token（App 托管无头桥接时会传入）
    #   ② 都没有 → 进入扫码配对流程（打印二维码，等手机扫描完成三方配对）
    # 本脚本不落盘任何 Token：不读也不写本机凭证文件，避免出现隐藏状态。
    # 重置 token 后重新运行本脚本即再次扫码，语义清晰、行为可预期。
    if not token or token in ("default_agent_token", "YOUR_AGENT_TOKEN_HERE", "<YOUR_AGENT_TOKEN>"):
        pass  # 直接进入下方扫码流程

    # 如果仍未传入 Token 或为占位符：进入高安全【扫码动态授权模式】(OAuth 2.0 Device Flow)
    if not token or token in ("default_agent_token", "YOUR_AGENT_TOKEN_HERE", "<YOUR_AGENT_TOKEN>"):
        print("=" * 70)
        print("\033[96m[动态扫码配对] 未指定 --token，已自动进入免记忆安全扫码授权模式...\033[0m")
        print("正在向服务器申请一次性临时授权配对码...")
        session_code, expires_in = await request_device_auth_session(server_base)
        
        if not session_code:
            print("\033[91m❌ [申请失败] 无法连接到调度服务器申请配对码，请检查网络或使用 --token 手动指定！\033[0m")
            sys.exit(1)

        # 构造手机 App 扫码识别专用的协议链接：authSession + E2E 配对字段（bkid/bk/ps）。
        # ps（pairSecret）只在本地终端/本机日志出现，不发给中继；中继只看到 authSession 与后续转发。
        e2e.rotate_pair_secret()
        pairing_via_scan = True
        scan_url = e2e.build_pair_qr(server_base, auth_session=session_code)
        print_terminal_qr(scan_url)
        print(f" • 临时配对码     : \033[93m{session_code}\033[0m (有效期约 {expires_in} 秒)")
        print(f" • 桥接公钥 bkid  : \033[96m{e2e.bkid}\033[0m")
        print(f" • 云端调度中心   : \033[94m{server_base}\033[0m")
        print("\033[92m[⏳ 等待手机扫码] 请打开手机 App ➔ 进入【设置 ➔ 🤖 本地 Agent (Harness)】点击「扫码配对」扫描上方二维码...\033[0m")
        print("-" * 70)

        auth_token, auth_info, pair_info = await poll_device_auth_token(server_base, session_code, expires_in)
        if not auth_token:
            if auth_info == "expired" or auth_info == "timeout":
                print("\033[91m❌ [扫码超时] 本次临时授权二维码已过期。请重新运行命令进行扫码。\033[0m")
            else:
                print("\033[91m❌ [授权失败] 未能成功完成扫码握手。\033[0m")
            sys.exit(1)

        token = auth_token
        account_tip = f" (用户: {auth_info})" if auth_info and auth_info != "expired" else ""
        print(f"\n\033[92m🎉 [授权成功!] 已成功获取手机端授权 Token{account_tip}！\033[0m")
        # E2E 配对校验：用本地 pairSecret 验 App 的 HMAC proof，通过才把设备公钥加入可信列表。
        if isinstance(pair_info, dict):
            pair_ok, pair_code, pair_msg, pair_dev = e2e.verify_pair(pair_info)
            pair_result = {
                "pairId": str(pair_info.get("pairId") or ""),
                "ok": bool(pair_ok),
                "code": pair_code,
                "message": pair_msg,
                "deviceId": str(pair_info.get("deviceId") or ""),
            }
            if pair_ok and isinstance(pair_dev, dict):
                pair_result["deviceName"] = pair_dev.get("deviceName") or ""
                pair_result["addedAt"] = pair_dev.get("addedAt") or ""
                print(f"\033[92m[E2E配对] 已登记可信设备: {pair_dev.get('deviceName')} ({pair_dev.get('deviceId')})\033[0m")
            else:
                print(f"\033[91m[E2E配对] 配对校验失败: {pair_code} {pair_msg}\033[0m")
            await e2e_post_pair_results(server_base, token, [pair_result])
        else:
            print("\033[91m[E2E配对] 中继未返回 e2ePair（App 版本过旧？本次未登记可信设备，指令会被拒绝）\033[0m")
        # 扫码配对窗口用完即关：之后中继即使重放旧的配对注册也会被 E2E_PAIR_CLOSED 拒绝
        e2e.close_pairing()
        print("\033[90m[安全声明] 本次会话为纯内存即时连接，关闭终端即刻失效，不落盘持久化任何文件。\033[0m")
        print("")

    proxy_mode_desc = "强制 Direct 直连" if args.no_proxy else (f"自定义代理 ({args.proxy})" if args.proxy else "自适应系统/VPN代理")
    print("=" * 70)
    print("\033[96m 正在启动 LxAI Bridge 本地反向桥接客户端 (v3.7 安全握手版)...\033[0m")
    print(f" • 配对 Token     : \033[96m{token[:7] + '******' if len(token) > 7 else '***'}\033[0m")
    print(f" • App 调度服务器 : \033[94m{server_base}\033[0m")
    print(f" • 网络连接模式   : \033[95m{proxy_mode_desc}\033[0m")
    print(f" • 本地 Harness   : \033[93m{args.harness_url}\033[0m (默认 3080/v1)")
    print(f" • 本地模型       : {args.harness_model}")
    print(f" • 最大并发任务   : {concurrency_limit}")
    print(f" • Python 运行环境: {sys.version.split()[0]} ({sys.platform})")
    print("=" * 70)

    # 配对二维码：--token 托管启动（App 拉起）时没有扫码授权流程，这里打印带 E2E 字段的配对二维码；
    # App 扫到后用 ps 算 proof，经中继 /api/bridge/e2e-pair 把注册信息送过来（pairSecret 不经过中继）。
    e2e_pair_task = None
    if not pairing_via_scan:
        e2e.rotate_pair_secret()
        pair_url = e2e.build_pair_qr(server_base, token=token)
        # 本机留一份明文配对链接（仅用户目录、含 ps），方便无法扫码时手动复制/调试；
        # 绝不发给中继，桥接下次启动会生成新 ps 覆盖它。
        try:
            _pair_file = os.path.join(os.path.expanduser("~"), ".lxai_bridge", "pair_url.txt")
            with open(_pair_file, "w", encoding="utf-8") as _pf:
                _pf.write(pair_url)
        except Exception:
            pass
        print_terminal_qr(pair_url)
        print(f" • 桥接公钥 bkid  : \033[96m{e2e.bkid}\033[0m（App 扫码完成 E2E 设备配对；也可在电脑端运行 --list-e2e-devices 查看）")
        try:
            e2e_pair_task = asyncio.create_task(e2e_pair_loop(server_base, token))
        except Exception as _e2e_pair_err:
            print(f"\033[93m[E2E配对] 配对轮询启动失败（不影响主流程）: {_e2e_pair_err}\033[0m")

    # #7：电脑端 DSH 对话同步到 App（后台协程；polling / ws 两条通道都跑）
    global _DSH_SYNC_TASK
    try:
        _DSH_SYNC_TASK = asyncio.create_task(dsh_sync_loop(args, token, server_base))
    except Exception as _dsh_sync_err:
        print(f"\033[93m[DSH同步] 启动失败（不影响主流程）: {_dsh_sync_err}\033[0m")

    if args.transport == "polling" or not HAS_WEBSOCKETS:
        await run_polling_bridge(args, token, server_base, concurrency_limit)
        return

    ws_url = normalize_ws_url(server_base, token)
    # WebSocket 路径以前**没传** ssl 上下文，走的是 websockets 库自己的默认值（会校验证书）——
    # 也就是说以前"HTTP 长轮询不验证书、WebSocket 又验证书"，两条链路行为不一致。
    # 现在统一：都用同一个上下文，--insecure 对两条链路同时生效。
    ws_ssl_ctx = create_ssl_context(insecure=bool(getattr(args, "insecure", False))) if ws_url.startswith("wss://") else None
    ws_fail_count = 0
    while True:
        try:
            async with websockets.connect(
                ws_url,
                ping_interval=20,
                ping_timeout=20,
                max_size=25 * 1024 * 1024,
                ssl=ws_ssl_ctx
            ) as ws_raw:
                # 所有 ws.send(json) 自动挂 e2e 签名（桥接私钥），并保证 seq 与发送顺序一致
                ws = SignedWS(ws_raw, e2e)
                print(f"\033[92m[✓ 成功上线] 已与 App 服务器建立安全 WebSocket 长连接！等待任务下发...\033[0m")
                ws_fail_count = 0
                # 已经连上就不再算"临时失败"，下次断线回到默认 60 秒冷却
                mark_ws_connected()

                await ws.send(json.dumps({
                    "type": "register",
                    "token": token,
                    "clientInfo": {
                        "name": "LxAI-Bridge-Local",
                        "version": "3.5.0",
                        "harnessUrl": args.harness_url,
                        "model": args.harness_model,
                        "platform": sys.platform,
                        "pid": os.getpid(),
                        "concurrency": concurrency_limit,
                        "mode": "ws",
                        "e2e": True,
                        "e2eVersion": E2E_PROTO_VERSION
                    }
                }))

                try:
                    init_ws, init_sess = await query_dsh_workspaces_and_sessions(args.harness_url)
                    init_mods = await query_dsh_models(args.harness_url)
                    await ws.send(json.dumps({
                        "type": "sync_sessions",
                        "token": token,
                        "workspaces": init_ws,
                        "sessions": init_sess,
                        "models": init_mods
                    }))
                    print(f"\033[92m[✓ 会话同步] 已向 App 同步本地 {len(init_sess)} 个宿主会话，{len(init_mods)} 个可用模型\033[0m")
                except Exception:
                    pass

                # 选择框转发：把宿主里 ask_user_question 挂起的提问经中继推给 App。
                # 这个轮询同时充当"App 侧在线"的心跳（插件据此决定是否接管问题）。
                async def ws_question_sender(payload: dict):
                    # 不带 token：WS 连接本身已由 token 鉴权，中继用连接归属即可；
                    # 这样签名消息里不含凭据，中继可安全地把它（bridgeMsg）落盘/转发给 App 验签。
                    await ws.send(json.dumps(dict(payload)))

                question_task = asyncio.create_task(poll_dsh_questions_loop(ws_question_sender, args.harness_url))

                # 审批转发：与选择框同构。宿主的授权请求（含文件沙箱升级）由插件
                # 排队，这里 1s 轮询取走推给 App —— 不再依赖"某一轮任务流还连着"。
                async def ws_approval_sender(payload: dict):
                    await ws.send(json.dumps(dict(payload)))

                approval_task = asyncio.create_task(poll_dsh_approvals_loop(ws_approval_sender, args.harness_url))

                async def _run_ws_task(msg):
                    task_id = msg.get("taskId")
                    assistant_mid = str(msg.get("assistantMessageId") or "")
                    if assistant_mid:
                        # 让 signed cancel_task（App 只知道 assistantMessageId，不知道中继 taskId）能找回这一轮
                        TASK_BY_ASSISTANT[assistant_mid] = task_id
                    prompt = msg.get("prompt", "")
                    messages = msg.get("messages", [])
                    harness_url = msg.get("harnessUrl", args.harness_url)
                    model_name = msg.get("model", args.harness_model)
                    session_id = msg.get("agentSessionId") or msg.get("sessionId", "default_session")
                    target_ws = msg.get("agentWorkspace") or msg.get("workspace") or ""
                    # 图片附件（App 侧 {data, mediaType, name?}）。WS 是中继下发任务的主通道，
                    # 这一行以前不存在 —— 中继发了、桥接没接，图片就此消失。
                    images = msg.get("images") or []
                    # #7：这一轮是 App 发起的 —— 同步循环先别导入这个会话，结果由 App 自己收
                    dsh_sync_note_dispatch(session_id, True)

                    print(f"\n\033[94m[收到任务] TaskID: {task_id} | 工作区: {target_ws} | 图片: {len(images)} 张 | 提示词: {prompt[:40]}...\033[0m")
                    steps_collected = []

                    async def ws_step_cb(step_text: str, detail: str = "", kind: str = "note", tool: str = "", status: str = "", call_id: str = ""):
                        steps_collected.append(step_text)
                        print(f"\033[90m  └─ {step_text}\033[0m")
                        try:
                            payload = {
                                "type": "agent_step",
                                "taskId": task_id,
                                "step": step_text,
                                # kind: thinking（思考）/ action（工具调用）/
                                #       result（工具输出，折进对应行动行）/ note（进度提示）
                                # tool: 工具名（action / result 才有）
                                "kind": kind,
                                "timestamp": int(time.time() * 1000)
                            }
                            # detail = 完整工具参数或工具输出原文（App 折叠展示用）
                            if detail:
                                payload["detail"] = detail
                            if tool:
                                payload["tool"] = tool
                            if status:
                                payload["status"] = status
                            # callId：工具调用与结果精确配对（DSH 的 tool/result 里没有工具名，
                            # 靠 id 才不会把输出折到错误的行上）
                            if call_id:
                                payload["callId"] = call_id
                            await ws.send(json.dumps(payload))
                        except Exception:
                            pass

                    async def ws_content_cb(content_text: str):
                        """宿主正在产出的正文（assistant 的 text 块）实时上报。

                        以前正文只在整轮结束时回传：用户在"等选择答案"期间看不到
                        Agent 说的任何一句话（实测反馈）。这里增量直发，中继转成
                        SSE chunk 交给 App 追加到气泡上。
                        """
                        if not content_text:
                            return
                        try:
                            await ws.send(json.dumps({
                                "type": "agent_content",
                                "taskId": task_id,
                                "content": content_text,
                                "timestamp": int(time.time() * 1000)
                            }))
                        except Exception:
                            pass

                    async def ws_approval_cb(approval_data: dict):
                        try:
                            await ws.send(json.dumps({
                                "type": "waiting_approval",
                                "taskId": task_id,
                                "approval": approval_data,
                                "timestamp": int(time.time() * 1000)
                            }))
                        except Exception:
                            pass

                    extra_config = {
                        "apiEndpoint": msg.get("apiEndpoint") or getattr(args, "chat_api_url", ""),
                        "apiKey": msg.get("apiKey") or getattr(args, "chat_api_key", ""),
                        "chatModel": msg.get("chatModel") or getattr(args, "chat_model", ""),
                        "reasoningEffort": msg.get("reasoningEffort") or msg.get("reasoning_effort") or "",
                        "permission": msg.get("permission") or "workspace-write",
                    }

                    # 任务存活心跳：DSH 可能在某一步长时间没有新事件（长命令/长思考），
                    # 中继的重试/看门狗只要看到这个心跳就按“仍在跑”处理，不按总耗时判死。
                    async def ws_task_heartbeat():
                        while True:
                            await asyncio.sleep(15)
                            try:
                                await ws.send(json.dumps({
                                    "type": "agent_heartbeat",
                                    "taskId": task_id,
                                    "timestamp": int(time.time() * 1000),
                                }))
                            except Exception:
                                return

                    heartbeat_task = asyncio.create_task(ws_task_heartbeat())
                    try:
                        # 先看是不是宿主斜杠命令：是就直接执行，不丢给模型
                        handled = await try_handle_dsh_command(prompt, session_id, harness_url)
                        if handled is not None:
                            success, output = handled
                            await ws_step_cb(output)
                        else:
                            success, output = await execute_local_harness(
                                task_id, prompt, messages, harness_url, model_name, session_id, ws_step_cb, extra_config, target_workspace=target_ws, on_approval_callback=ws_approval_cb, on_content_callback=ws_content_cb, images=images
                            )
                    except Exception as task_err:
                        success = False
                        output = f"本地执行异常: {task_err}"
                        await ws_step_cb(f"❌ 任务发生未捕获异常: {task_err}")
                    finally:
                        heartbeat_task.cancel()
                        await asyncio.gather(heartbeat_task, return_exceptions=True)
                        ACTIVE_SESSION_REGISTRY.pop(task_id, None)
                        if assistant_mid and TASK_BY_ASSISTANT.get(assistant_mid) == task_id:
                            TASK_BY_ASSISTANT.pop(assistant_mid, None)
                        dsh_sync_note_dispatch(session_id, False)

                    status_tag = "✓ 任务完成" if success else "✗ 任务异常"
                    color = "\033[92m" if success else "\033[91m"
                    print(f"{color}[{status_tag}] 回传结果 TaskID: {task_id}\033[0m")

                    await ws.send(json.dumps({
                        "type": "agent_result",
                        "taskId": task_id,
                        "success": success,
                        "steps": steps_collected,
                        "output": output,
                        "timestamp": int(time.time() * 1000)
                    }))

                    try:
                        cur_ws, cur_sess = await query_dsh_workspaces_and_sessions(harness_url)
                        await ws.send(json.dumps({
                            "type": "sync_sessions",
                            "token": token,
                            "workspaces": cur_ws,
                            "sessions": cur_sess
                        }))
                    except Exception:
                        pass

                async for raw_msg in ws:
                    try:
                        msg = json.loads(raw_msg)
                        mtype = msg.get("type")

                        if mtype == "bridge_too_old":
                            print(f"\033[91m[❌ 桥接版本过旧] 中继要求端到端签名（E2E），请更新电脑端 App / 桥接脚本后重试: {msg.get('message', '')}\033[0m")
                            return

                        # ── E2E 指令验签门（App→桥接）──────────────────────────────
                        # 只有中继控制消息（ping / 只读刷新 / auth_error / token_revoked）免签；
                        # 其余一切能驱动或修改 DSH 的指令都必须带 App 设备私钥的签名信封。
                        # 验签通过后以「签名里的 cmd」为准执行（外层字段除 taskId 外一律不信）。
                        if mtype not in E2E_CONTROL_TYPES:
                            _e2e_ok, _e2e_code, _e2e_msg, _e2e_cmd, _e2e_ref = e2e.verify_command(msg)
                            if not _e2e_ok:
                                print(f"\033[91m[E2E 拒绝] 指令 {mtype} 验签失败: {_e2e_code} {_e2e_msg}\033[0m")
                                _E2E_CMD_REF.set(None)
                                await send_e2e_reject(ws, msg, _e2e_code, _e2e_msg)
                                continue
                            _outer_task_id = msg.get("taskId")
                            _outer_session_id = msg.get("sessionId")
                            _E2E_CMD_REF.set(_e2e_ref)
                            msg = dict(_e2e_cmd)
                            if _outer_task_id and not msg.get("taskId"):
                                msg["taskId"] = _outer_task_id
                            # run_agent：App 的 agentSessionId 为空时，沿用中继外层的会话 id（传输提示，非安全字段）
                            if msg.get("type") == "run_agent" and not str(msg.get("sessionId") or "").strip() and _outer_session_id:
                                msg["sessionId"] = _outer_session_id
                            mtype = msg.get("type")
                        else:
                            _E2E_CMD_REF.set(None)

                        if mtype in ("ping", "app_ping"):
                            await ws.send(json.dumps({
                                "type": "app_pong",
                                "token": token,
                                "timestamp": int(time.time() * 1000)
                            }))
                            continue

                        if mtype == "auth_error":
                            print(f"\033[91m[❌ 授权失败] 调度中心拒绝配对: {msg.get('message', '未配置或无效的密钥')}\033[0m")
                            return

                        if mtype == "token_revoked":
                            print("\033[91m[权限注销] 当前配对 Token 已在 App 端被重置或注销。桥接程序已停止。\033[0m")
                            return

                        if mtype == "get_models":
                            target_h_url = msg.get("harnessUrl", args.harness_url)
                            cur_mods = await query_dsh_models(target_h_url)
                            await ws.send(json.dumps({
                                "type": "models_result",
                                "token": token,
                                "models": cur_mods
                            }))
                            continue

                        if mtype == "get_sessions":
                            target_h_url = msg.get("harnessUrl", args.harness_url)
                            cur_workspaces, cur_sessions = await query_dsh_workspaces_and_sessions(target_h_url)
                            cur_mods = await query_dsh_models(target_h_url)
                            await ws.send(json.dumps({
                                "type": "sessions_result",
                                "token": token,
                                "workspaces": cur_workspaces,
                                "sessions": cur_sessions,
                                "models": cur_mods
                            }))
                            continue

                        if mtype in ("cancel_task", "abort_task"):
                            c_task_id = msg.get("taskId") or TASK_BY_ASSISTANT.get(str(msg.get("assistantMessageId") or ""))
                            reg_info = ACTIVE_SESSION_REGISTRY.get(c_task_id)
                            if reg_info:
                                await abort_dsh_session(reg_info["harness_url"], reg_info["session_id"])
                                print(f"\033[93m[一键中止] 已向本地宿主发起中止轮次请求: {reg_info['session_id']}\033[0m")
                            continue

                        if mtype == "agent_approve":
                            a_task_id = msg.get("taskId")
                            a_appr_id = msg.get("approvalId")
                            a_act = msg.get("action", "allow")
                            reg_info = ACTIVE_SESSION_REGISTRY.get(a_task_id)
                            if reg_info:
                                await approve_dsh_session(reg_info["harness_url"], reg_info["session_id"], a_appr_id, a_act)
                                print(f"\033[92m[审批裁决] 已提交审批 {a_appr_id} -> {a_act}\033[0m")
                            elif a_appr_id:
                                # 不在任何已知任务里（宿主网页端自己跑的任务、文件沙箱升级审批…）：
                                # 直接按 approvalId 走插件接口，不依赖 taskId。旧逻辑在这里
                                # 静默丢弃，用户点了"允许"却什么都没发生。
                                ap_ok, ap_raw = await approve_dsh_approval(args.harness_url, a_appr_id, a_act)
                                if ap_ok:
                                    print(f"\033[92m[审批裁决] 已提交审批(独立通道) {a_appr_id} -> {a_act}\033[0m")
                                else:
                                    print(f"\033[91m[审批裁决] 提交失败: {ap_raw}\033[0m")
                            continue

                        if mtype in ("answer_question", "decline_question"):
                            # App 上点了选择框的某个选项 / 点了"在电脑上回答"
                            q_id = msg.get("questionId")
                            q_decline = mtype == "decline_question"
                            q_ok, q_raw = await answer_dsh_question(
                                args.harness_url, q_id, msg.get("answers") or [], decline=q_decline
                            )
                            tag = "已交回电脑端" if q_decline else "已提交答复"
                            color = "\033[92m" if q_ok else "\033[91m"
                            print(f"{color}[选择框] {tag} {q_id} → {'成功' if q_ok else q_raw}\033[0m")
                            continue

                        if mtype == "rename_session":
                            s_id = msg.get("sessionId")
                            s_title = msg.get("title")
                            target_h_url = msg.get("harnessUrl", args.harness_url)
                            ok_rename, ren_resp = await rename_dsh_session(target_h_url, s_id, s_title)
                            cur_ws, cur_sess = await query_dsh_workspaces_and_sessions(target_h_url)
                            await ws.send(json.dumps({
                                "type": "rename_session_result",
                                "sessionId": s_id,
                                "success": ok_rename,
                                "workspaces": cur_ws,
                                "sessions": cur_sess
                            }))
                            continue

                        if mtype == "archive_session":
                            s_id = msg.get("sessionId")
                            target_h_url = msg.get("harnessUrl", args.harness_url)
                            ok_arch, arch_resp = await archive_dsh_session(target_h_url, s_id)
                            cur_ws, cur_sess = await query_dsh_workspaces_and_sessions(target_h_url)
                            await ws.send(json.dumps({
                                "type": "archive_session_result",
                                "sessionId": s_id,
                                "success": ok_arch,
                                "workspaces": cur_ws,
                                "sessions": cur_sess
                            }))
                            continue

                        if isinstance(mtype, str) and mtype.startswith("dsh_") and mtype.endswith("_session") or mtype == "dsh_fetch_history":
                            print(f"\033[96m[DSH同步] 收到中继命令: {mtype}\033[0m", flush=True)

                        if mtype == "dsh_rename_session":
                            # 手机改标题 → 同步改电脑端 DSH 的会话标题（session/rename）。
                            ren_task_id = msg.get("taskId")
                            ren_sid = str(msg.get("sessionId") or "").strip()
                            ren_title = str(msg.get("title") or "").strip()[:200]
                            ren_url = msg.get("harnessUrl", args.harness_url)
                            ren_ok, ren_res = await rename_dsh_session(ren_url, ren_sid, ren_title)
                            ren_err = "" if ren_ok else (ren_res if isinstance(ren_res, str) else json.dumps(ren_res, ensure_ascii=False))
                            if ren_ok:
                                print(f"\033[92m[DSH同步] 已重命名会话 {ren_sid[:20]}…\033[0m", flush=True)
                            else:
                                print(f"\033[91m[DSH同步] 重命名失败 {ren_sid[:20]}…: {ren_err}\033[0m", flush=True)
                            await ws.send(json.dumps({
                                "type": "dsh_rename_session_result",
                                "taskId": ren_task_id,
                                "sessionId": ren_sid,
                                "title": ren_title,
                                "success": ren_ok,
                                "error": ren_err,
                            }))
                            continue

                        if mtype in ("dsh_archive_session", "dsh_unarchive_session"):
                            # App 会话管理 / 侧边栏的「归档 / 取消归档」按钮：转发给 DSH 执行。
                            # 结果回给中继（由中继更新会话目录并等这条响应），顺便刷新本地列表缓存。
                            arch_task_id = msg.get("taskId")
                            arch_sid = str(msg.get("sessionId") or "").strip()
                            arch_url = msg.get("harnessUrl", args.harness_url)
                            want_archive = mtype == "dsh_archive_session"
                            arch_ok, arch_res = await dsh_set_session_archived(arch_url, arch_sid, want_archive)
                            arch_err = "" if arch_ok else (arch_res if isinstance(arch_res, str) else json.dumps(arch_res, ensure_ascii=False))
                            if arch_ok:
                                print(f"\033[92m[DSH同步] 已{'归档' if want_archive else '取消归档'}会话 {arch_sid[:20]}…\033[0m")
                            else:
                                print(f"\033[91m[DSH同步] {'归档' if want_archive else '取消归档'}失败 {arch_sid[:20]}…: {arch_err}\033[0m")
                            await ws.send(json.dumps({
                                "type": f"{mtype}_result",
                                "taskId": arch_task_id,
                                "sessionId": arch_sid,
                                "success": arch_ok,
                                "error": arch_err,
                            }))
                            continue

                        if mtype == "dsh_fetch_history":
                            # App 点开某个 DSH 会话时的按需取历史：只回最近 limit 条，App 本地缓存；
                            # 中继只转发不落库。
                            # 2026-12-30：冷归档旧会话读取可能耗时十几秒，放到后台任务里跑，
                            # 不要阻塞整条 WS 指令循环（否则期间新建会话/发消息/停止全被堵住）。
                            async def _do_dsh_fetch_history(_ws=ws, _msg=dict(msg), _args=args):
                                hist_task_id = _msg.get("taskId")
                                hist_sid = str(_msg.get("sessionId") or "").strip()
                                hist_url = _msg.get("harnessUrl", _args.harness_url)
                                try:
                                    hist_limit = max(1, min(200, int(_msg.get("limit") or 60)))
                                except Exception:
                                    hist_limit = 60
                                # 多取一点事件：助手若干步骤会合成一条过程消息，窗口太窄
                                # 可能从一轮中间截断，看不出插话前后的完整气泡。
                                hist_fetch_limit = max(200, min(1000, hist_limit * 2))
                                try:
                                    hist_page = await dsh_sync_fetch_events(hist_url, hist_sid, hist_fetch_limit) if hist_sid else None
                                    if hist_page is None:
                                        await _ws.send(json.dumps({
                                            "type": "dsh_history_result",
                                            "taskId": hist_task_id,
                                            "sessionId": hist_sid,
                                            "success": False,
                                            "error": "电脑端读取这条 DSH 会话失败（可能超时或会话暂时不可读）",
                                            "messages": [],
                                        }))
                                    else:
                                        hist_msgs = dsh_sync_messages_from_events(hist_sid, dsh_sync_collect_records(hist_page))
                                        print(f"\033[96m[DSH同步] 按需取历史 {hist_sid[:20]}… → {len(hist_msgs)} 条（只回 App，不落中继）\033[0m")
                                        await _ws.send(json.dumps({
                                            "type": "dsh_history_result",
                                            "taskId": hist_task_id,
                                            "sessionId": hist_sid,
                                            "success": True,
                                            "messages": hist_msgs[-hist_limit:],
                                        }))
                                except Exception as _hist_err:
                                    logger.error(f"[DSH同步] 按需取历史异常: {_hist_err}")
                                    try:
                                        await _ws.send(json.dumps({
                                            "type": "dsh_history_result",
                                            "taskId": hist_task_id,
                                            "sessionId": hist_sid,
                                            "success": False,
                                            "error": f"电脑端读取这条 DSH 会话失败：{_hist_err}",
                                            "messages": [],
                                        }))
                                    except Exception:
                                        pass
                            _hist_task = asyncio.create_task(_do_dsh_fetch_history())
                            RUNNING_WS_TASKS.add(_hist_task)
                            _hist_task.add_done_callback(RUNNING_WS_TASKS.discard)
                            continue

                        if mtype == "dsh_queue_state":
                            st_task_id = msg.get("taskId")
                            st_sid = str(msg.get("sessionId") or "").strip()
                            st_url = msg.get("harnessUrl", args.harness_url)
                            st_ok, st_val = await dsh_session_state_snapshot(st_url, st_sid) if st_sid else (False, "缺少 sessionId")
                            await ws.send(json.dumps({
                                "type": "dsh_queue_state_result",
                                "taskId": st_task_id,
                                "sessionId": st_sid,
                                "success": bool(st_ok),
                                "state": st_val if st_ok else None,
                                "error": "" if st_ok else str(st_val),
                            }))
                            continue

                        if isinstance(mtype, str) and mtype.startswith("agent_"):
                            # 通用 Agent 后端协议：按 backend 字段分发给适配器。
                            # DSH 仍走下面的 dsh_* 快路径；其他框架走这里。
                            a_task_id = msg.get("taskId")
                            a_backend_name = str(msg.get("backend") or "dsh").strip().lower()
                            a_backend = get_agent_backend(a_backend_name)
                            a_sid = str(msg.get("sessionId") or "").strip()
                            a_url = msg.get("harnessUrl", args.harness_url)
                            if a_backend is None:
                                await ws.send(json.dumps({
                                    "type": f"{mtype}_result",
                                    "taskId": a_task_id,
                                    "sessionId": a_sid,
                                    "success": False,
                                    "error": f"未注册的 Agent 后端: {a_backend_name}",
                                }))
                                continue
                            if mtype == "agent_history":
                                try:
                                    a_limit = max(1, min(200, int(msg.get("limit") or 60)))
                                except Exception:
                                    a_limit = 60
                                a_ok, a_val = await a_backend.history(a_url, a_sid, a_limit)
                                await ws.send(json.dumps({
                                    "type": "agent_history_result",
                                    "taskId": a_task_id,
                                    "sessionId": a_sid,
                                    "success": bool(a_ok),
                                    "messages": a_val if a_ok else [],
                                    "error": "" if a_ok else str(a_val),
                                }))
                                continue
                            if mtype == "agent_queue_state":
                                a_ok, a_val = await a_backend.state(a_url, a_sid) if a_sid else (False, "缺少 sessionId")
                                await ws.send(json.dumps({
                                    "type": "agent_queue_state_result",
                                    "taskId": a_task_id,
                                    "sessionId": a_sid,
                                    "success": bool(a_ok),
                                    "state": a_val if a_ok else None,
                                    "error": "" if a_ok else str(a_val),
                                }))
                                continue
                            if mtype == "agent_prompt":
                                a_ok, a_val = await a_backend.prompt(
                                    a_url, a_sid,
                                    str(msg.get("prompt") or ""),
                                    msg.get("images") or [],
                                    msg.get("attachments") or [],
                                    str(msg.get("mode") or "queue"),
                                ) if a_sid else (False, "缺少 sessionId")
                                a_state = None
                                a_state_err = ""
                                if a_ok:
                                    dsh_sync_request_wake()
                                    a_s_ok, a_s_val = await a_backend.state(a_url, a_sid)
                                    if a_s_ok:
                                        a_state = a_s_val
                                    else:
                                        a_state_err = str(a_s_val)
                                await ws.send(json.dumps({
                                    "type": "agent_prompt_result",
                                    "taskId": a_task_id,
                                    "sessionId": a_sid,
                                    "success": bool(a_ok),
                                    "state": a_state,
                                    "error": "" if a_ok else str(a_val),
                                    "stateError": a_state_err,
                                }))
                                continue
                            if mtype == "agent_cancel":
                                a_ok, a_val = await a_backend.cancel(a_url, a_sid) if a_sid else (False, "缺少 sessionId")
                                a_state = None
                                if a_ok:
                                    a_s_ok, a_s_val = await a_backend.state(a_url, a_sid)
                                    if a_s_ok:
                                        a_state = a_s_val
                                await ws.send(json.dumps({
                                    "type": "agent_cancel_result",
                                    "taskId": a_task_id,
                                    "sessionId": a_sid,
                                    "success": bool(a_ok),
                                    "state": a_state,
                                    "error": "" if a_ok else str(a_val),
                                }))
                                continue
                            if mtype == "agent_queue_action":
                                a_item = str(msg.get("itemId") or "").strip()
                                a_action = msg.get("action")
                                if a_sid and a_item:
                                    a_ok, a_val, a_code = await a_backend.queue_action(a_url, a_sid, a_item, a_action)
                                else:
                                    a_ok, a_val, a_code = False, "缺少 sessionId 或 itemId", "gateway/bad-request"
                                a_state = None
                                if a_sid:
                                    a_s_ok, a_s_val = await a_backend.state(a_url, a_sid)
                                    if a_s_ok:
                                        a_state = a_s_val
                                await ws.send(json.dumps({
                                    "type": "agent_queue_action_result",
                                    "taskId": a_task_id,
                                    "sessionId": a_sid,
                                    "success": bool(a_ok),
                                    "state": a_state,
                                    "error": "" if a_ok else str(a_val),
                                    "code": a_code,
                                }))
                                continue
                            if mtype == "agent_rename_session":
                                a_title = str(msg.get("title") or "").strip()[:200]
                                a_ok, a_val = await a_backend.rename(a_url, a_sid, a_title)
                                a_err = "" if a_ok else (a_val if isinstance(a_val, str) else json.dumps(a_val, ensure_ascii=False))
                                await ws.send(json.dumps({
                                    "type": "agent_rename_session_result",
                                    "taskId": a_task_id,
                                    "sessionId": a_sid,
                                    "title": a_title,
                                    "success": bool(a_ok),
                                    "error": a_err,
                                }))
                                continue
                            if mtype in ("agent_archive_session", "agent_unarchive_session"):
                                a_want = mtype == "agent_archive_session"
                                a_ok, a_val = await a_backend.archive(a_url, a_sid, a_want)
                                a_err = "" if a_ok else (a_val if isinstance(a_val, str) else json.dumps(a_val, ensure_ascii=False))
                                await ws.send(json.dumps({
                                    "type": f"{mtype}_result",
                                    "taskId": a_task_id,
                                    "sessionId": a_sid,
                                    "success": bool(a_ok),
                                    "error": a_err,
                                }))
                                continue
                            await ws.send(json.dumps({
                                "type": f"{mtype}_result",
                                "taskId": a_task_id,
                                "sessionId": a_sid,
                                "success": False,
                                "error": f"不支持的 Agent 操作: {mtype}",
                            }))
                            continue

                        if mtype == "dsh_prompt":
                            p_task_id = msg.get("taskId")
                            p_sid = str(msg.get("sessionId") or "").strip()
                            p_url = msg.get("harnessUrl", args.harness_url)
                            p_mode = str(msg.get("mode") or "queue").strip().lower()
                            p_prompt = str(msg.get("prompt") or "")
                            p_images = msg.get("images") or []
                            p_attachments = msg.get("attachments") or []
                            if p_sid:
                                p_ok, p_val = await dsh_prompt_direct(p_url, p_sid, p_prompt, p_images, attachments=p_attachments, mode=p_mode)
                            else:
                                p_ok, p_val = False, "缺少 sessionId"
                            p_state = None
                            p_state_err = ""
                            if p_ok:
                                # App 发起的 prompt 也可能从空闲态开新 turn：立刻唤醒同步 tick，
                                # 让 session/follow 旁观流尽快接上（否则要等 10 秒兜底轮询）。
                                dsh_sync_request_wake()
                                s_ok, s_val = await dsh_session_state_snapshot(p_url, p_sid)
                                if s_ok:
                                    p_state = s_val
                                else:
                                    p_state_err = str(s_val)
                            await ws.send(json.dumps({
                                "type": "dsh_prompt_result",
                                "taskId": p_task_id,
                                "sessionId": p_sid,
                                "success": bool(p_ok),
                                "state": p_state,
                                "error": "" if p_ok else str(p_val),
                                "stateError": p_state_err,
                            }))
                            continue

                        if mtype == "dsh_queue_action":
                            q_task_id = msg.get("taskId")
                            q_sid = str(msg.get("sessionId") or "").strip()
                            q_item_id = str(msg.get("itemId") or "").strip()
                            q_action = msg.get("action")
                            q_url = msg.get("harnessUrl", args.harness_url)
                            if q_sid and q_item_id:
                                q_ok, q_val, q_code = await dsh_update_queue_direct(q_url, q_sid, q_item_id, q_action)
                            else:
                                q_ok, q_val, q_code = False, "缺少 sessionId 或 itemId", "gateway/bad-request"
                            q_state = None
                            q_state_err = ""
                            if q_sid:
                                s_ok, s_val = await dsh_session_state_snapshot(q_url, q_sid)
                                if s_ok:
                                    q_state = s_val
                                else:
                                    q_state_err = str(s_val)
                            await ws.send(json.dumps({
                                "type": "dsh_queue_action_result",
                                "taskId": q_task_id,
                                "sessionId": q_sid,
                                "itemId": q_item_id,
                                "success": bool(q_ok),
                                "state": q_state,
                                "error": "" if q_ok else str(q_val),
                                "code": q_code,
                                "stateError": q_state_err,
                            }))
                            continue

                        if mtype == "dsh_cancel":
                            c_task_id = msg.get("taskId")
                            c_sid = str(msg.get("sessionId") or "").strip()
                            c_url = msg.get("harnessUrl", args.harness_url)
                            if c_sid:
                                c_ok, c_val = await dsh_cancel_direct(c_url, c_sid)
                            else:
                                c_ok, c_val = False, "缺少 sessionId"
                            c_state = None
                            c_state_err = ""
                            if c_sid:
                                s_ok, s_val = await dsh_session_state_snapshot(c_url, c_sid)
                                if s_ok:
                                    c_state = s_val
                                else:
                                    c_state_err = str(s_val)
                            await ws.send(json.dumps({
                                "type": "dsh_cancel_result",
                                "taskId": c_task_id,
                                "sessionId": c_sid,
                                "success": bool(c_ok),
                                "state": c_state,
                                "error": "" if c_ok else str(c_val),
                                "stateError": c_state_err,
                            }))
                            continue

                        if mtype == "create_session":
                            # 2026-12-30：放到后台任务里执行，创建会话期间不堵 WS 指令循环。
                            async def _do_create_session(_ws=ws, _msg=dict(msg), _args=args, _token=token):
                                create_task_id = _msg.get("taskId")
                                target_h_url = _msg.get("harnessUrl", _args.harness_url)
                                target_workspace = (_msg.get("workspace") or "").strip()
                                title_text = _msg.get("title")
                                model_text = _msg.get("model", _args.harness_model)
                                try:
                                    ok_create, new_sid, session_obj = await create_dsh_session_explicit(
                                        target_h_url, workspace=target_workspace, title=title_text, model=model_text
                                    )
                                    # 2026-12-30：不再在新建回包前同步跑旧版目录探测。
                                    # DSH 0.3 的 session/list + 事件流会自动把新会话带进目录；
                                    # 旧探测在 0.3 上白耗约 7 秒，会把中继超时顶爆，
                                    # 还阻塞整条桥接 WS 指令循环。这里立刻回包，后台唤醒目录同步即可。
                                    dsh_sync_request_wake()
                                    await _ws.send(json.dumps({
                                        "type": "create_session_result",
                                        "taskId": create_task_id,
                                        "token": _token,
                                        "success": ok_create,
                                        "sessionId": new_sid,
                                        "session": session_obj,
                                        "error": str(session_obj.get("error") or "") if (not ok_create and isinstance(session_obj, dict)) else "",
                                    }))
                                except Exception as _create_err:
                                    logger.error(f"[create_session] 后台创建会话异常: {_create_err}")
                                    try:
                                        await _ws.send(json.dumps({
                                            "type": "create_session_result",
                                            "taskId": create_task_id,
                                            "token": _token,
                                            "success": False,
                                            "sessionId": "",
                                            "session": None,
                                            "error": f"电脑端创建会话失败：{_create_err}",
                                        }))
                                    except Exception:
                                        pass
                            _create_ws_task = asyncio.create_task(_do_create_session())
                            RUNNING_WS_TASKS.add(_create_ws_task)
                            _create_ws_task.add_done_callback(RUNNING_WS_TASKS.discard)
                            continue

                        if mtype == "apply_session_permission":
                            perm_task_id = msg.get("taskId")
                            perm_session = msg.get("sessionId") or msg.get("agentSessionId") or ""
                            perm_preset = msg.get("permission") or msg.get("preset") or ""
                            perm_h_url = msg.get("harnessUrl", args.harness_url)
                            p_ok, p_res = await apply_dsh_session_permission(perm_h_url, perm_session, perm_preset)
                            await ws.send(json.dumps({
                                "type": "apply_session_permission_result",
                                "taskId": perm_task_id,
                                "success": p_ok,
                                "preset": perm_preset,
                                "message": p_res if isinstance(p_res, str) else json.dumps(p_res, ensure_ascii=False)
                            }))
                            continue

                        if mtype == "apply_session_model":
                            mdl_task_id = msg.get("taskId")
                            mdl_session = msg.get("sessionId") or msg.get("agentSessionId") or ""
                            mdl_model = msg.get("model") or ""
                            mdl_effort = msg.get("reasoningEffort") or msg.get("reasoning_effort") or ""
                            mdl_h_url = msg.get("harnessUrl", args.harness_url)
                            m_ok, m_res = await apply_dsh_session_model(mdl_h_url, mdl_session, mdl_model, mdl_effort)
                            await ws.send(json.dumps({
                                "type": "apply_session_model_result",
                                "taskId": mdl_task_id,
                                "success": m_ok,
                                "reasoningEffort": mdl_effort,
                                "message": m_res if isinstance(m_res, str) else json.dumps(m_res, ensure_ascii=False)
                            }))
                            continue

                        if mtype == "get_permission_presets":
                            gp_task_id = msg.get("taskId")
                            gp_h_url = msg.get("harnessUrl", args.harness_url)
                            gp_ok, gp_presets = await query_dsh_permission_presets(gp_h_url)
                            await ws.send(json.dumps({
                                "type": "permission_presets_result",
                                "taskId": gp_task_id,
                                "success": gp_ok,
                                "presets": gp_presets
                            }))
                            continue

                        if mtype == "e2e_list_devices":
                            await ws.send(json.dumps({
                                "type": "e2e_list_devices_result",
                                "taskId": msg.get("taskId"),
                                "success": True,
                                "bkid": e2e.bkid,
                                "devices": e2e.list_devices(),
                            }, ensure_ascii=False))
                            continue

                        if mtype == "e2e_revoke_device":
                            rev_target = str(msg.get("deviceId") or "").strip()
                            rev_ok = bool(rev_target) and e2e.revoke_device(rev_target)
                            print(f"\033[93m[E2E] 已通过签名指令撤销设备 {rev_target}（found={rev_ok}）\033[0m")
                            await ws.send(json.dumps({
                                "type": "e2e_revoke_device_result",
                                "taskId": msg.get("taskId"),
                                "success": True,
                                "deviceId": rev_target,
                                "removed": rev_ok,
                            }, ensure_ascii=False))
                            continue

                        if mtype == "run_agent":
                            # 关键：任务丢到后台协程执行，绝不在这里 await —— 否则任务一跑起来，
                            # 这个接收循环就被堵住，期间到达的「答复选择框 / 审批 / 中止 / 切权限」
                            # 全都要排队等任务结束。实测症状：手机答了选择框、App 卡片也收起了，
                            # 但宿主侧一直卡着不解开（用户只能去网页端补一个空答案）。
                            _ws_task = asyncio.create_task(_run_ws_task(dict(msg)))
                            RUNNING_WS_TASKS.add(_ws_task)
                            _ws_task.add_done_callback(RUNNING_WS_TASKS.discard)

                    except Exception as handler_err:
                        logger.error(f"消息处理异常: {handler_err}")

                # async for 结束 = 这条 WS 断了：停掉选择框轮询和审批轮询，避免重连后叠加多个轮询协程
                # （之前漏了 approval_task：每重连一次就多一个每秒拉 approvals/pending 的旧协程）
                question_task.cancel()
                approval_task.cancel()
                await asyncio.gather(question_task, approval_task, return_exceptions=True)

        except Exception as ws_err:
            ws_fail_count += 1
            mark_ws_failure()
            print(f"\033[93m[WS 握手受阻 ({ws_err})]\033[0m 正在自动无缝切换至 HTTP 智能长轮询通道...")
            # 轮询通道返回 True = 中继重启过、可以切回长连接。
            # 旧实现在这里直接 return，于是中继一重启，桥接就永久停在轮询模式
            # （表现为会话列表不再同步、能力降级）—— 实测踩到过。
            switched_back = await run_polling_bridge(args, token, server_base, concurrency_limit)
            if switched_back is True and args.transport != "polling":
                continue
            return

def main():
    args = parse_args()
    # 先接日志再干别的：连"启动瞬间就崩"这种情况也要留下现场
    setup_bridge_log(args)
    # 本机 E2E 设备管理（不连接中继）：--list-e2e-devices / --revoke-e2e-device <deviceId>
    if getattr(args, "list_e2e_devices", False):
        e2e = get_e2e()
        e2e.ensure_key()
        print(f"桥接密钥 bkid: {e2e.bkid}")
        print(f"公钥 bk     : {e2e.public_key_b64}")
        rows = e2e.list_devices()
        if not rows:
            print("（还没有已配对的设备）")
        for d in rows:
            print(f" - {d.get('deviceName')}  deviceId={d.get('deviceId')}  addedAt={d.get('addedAt')}  lastSeq={d.get('lastSeq')}  lastSeenAt={d.get('lastSeenAt')}")
        return
    if getattr(args, "revoke_e2e_device", ""):
        e2e = get_e2e()
        e2e.ensure_key()
        target = str(args.revoke_e2e_device).strip()
        removed = e2e.revoke_device(target)
        if removed:
            print(f"[E2E] 已撤销设备 {target}（下次启动桥接生成新二维码前，该设备无法重新配对）")
        else:
            print(f"[E2E] 未找到设备 {target}（已记录撤销标记）")
        return
    try:
        asyncio.run(run_bridge_client(args))
    except KeyboardInterrupt:
        print("\n\033[93m[已退出] LxAI Bridge 安全退出。\033[0m")
    except BaseException:
        # 未捕获异常：把完整堆栈写进日志（含 SystemExit/KeyboardInterrupt 之外的一切）
        print("\033[91m[致命错误] 桥接异常退出，堆栈如下：\033[0m")
        traceback.print_exc()
        raise

if __name__ == "__main__":
    main()

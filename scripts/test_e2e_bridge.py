#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""E2E 端到端签名单测（不依赖真实中继/DSH；临时目录里跑，不碰 ~/.lxai_bridge）。

运行：python scripts/test_e2e_bridge.py
"""
import contextlib
import asyncio
import json
import os
import shutil
import sys
import tempfile
import time
import urllib.parse

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

import lxai_bridge as b  # noqa: E402

PASS = 0
FAIL = 0


def check(name, cond, detail=""):
    global PASS, FAIL
    if cond:
        PASS += 1
        print(f"PASS {name}")
    else:
        FAIL += 1
        print(f"FAIL {name} {detail}")


def eq(name, got, want):
    check(name, got == want, f"got={got!r} want={want!r}")


# ---------------------------------------------------------------- RFC 8032
RFC8032_VECTORS = [
    (
        "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
        "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
        "",
        "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b",
    ),
    (
        "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
        "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c",
        "72",
        "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00",
    ),
    (
        "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
        "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025",
        "af82",
        "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a",
    ),
]


def test_ed25519_vectors():
    for i, (sk, pk, msg, sig) in enumerate(RFC8032_VECTORS, 1):
        seed = bytes.fromhex(sk)
        pub = b.ed25519_public_key(seed)
        eq(f"rfc8032 #{i} public key", pub.hex(), pk)
        got = b.ed25519_sign(seed, bytes.fromhex(msg))
        eq(f"rfc8032 #{i} signature", got.hex(), sig)
        check(f"rfc8032 #{i} verify", b.ed25519_verify(pub, bytes.fromhex(msg), got))
        check(f"rfc8032 #{i} verify rejects modified msg", not b.ed25519_verify(pub, bytes.fromhex(msg) + b"\x00", got))
        bad_sig = bytearray(got)
        bad_sig[0] ^= 0x01
        check(f"rfc8032 #{i} verify rejects modified sig", not b.ed25519_verify(pub, bytes.fromhex(msg), bytes(bad_sig)))
    check("ed25519 rejects short pubkey", not b.ed25519_verify(b"\x00" * 31, b"x", b"\x00" * 64))
    check("ed25519 rejects bad sig length", not b.ed25519_verify(bytes.fromhex(RFC8032_VECTORS[0][1]), b"", b"\x00" * 63))


# ---------------------------------------------------------------- canonical json
def test_canonical_json():
    obj = {"b": 1, "a": [True, None, "x\n\"y\\", "中文/", {"z": -3, "A": 2}]}
    got = b.e2e_canonical_json(obj)
    eq(
        "cjson sorted/compact/utf8",
        got,
        '{"a":[true,null,"x\\n\\"y\\\\","中文/",{"A":2,"z":-3}],"b":1}',
    )
    eq("cjson control char escaping", b.e2e_canonical_json("\x01\t\b\f\r"), '"\\u0001\\t\\b\\f\\r"')
    for bad in (1.5, {"x": float("nan")}, {"x": 2 ** 60}, "\ud800"):
        raised = False
        try:
            b.e2e_canonical_json(bad)
        except ValueError:
            raised = True
        check(f"cjson rejects {type(bad).__name__}", raised)
    # 键顺序不影响结果
    eq("cjson order independent", b.e2e_canonical_json({"z": 1, "a": 2}), b.e2e_canonical_json({"a": 2, "z": 1}))


def test_b64url():
    raw = bytes(range(32))
    s = b.e2e_b64url_encode(raw)
    check("b64url no padding", "=" not in s and len(s) == 43)
    eq("b64url roundtrip", b.e2e_b64url_decode(s), raw)
    check("b64url rejects padding", b.e2e_b64url_decode(s + "=") is None)
    check("b64url rejects invalid chars", b.e2e_b64url_decode("!!!!") is None)
    check("b64url rejects non-canonical trailing bits", b.e2e_b64url_decode("AB") is None)


# ---------------------------------------------------------------- helpers
def make_cmd(seed, bkid, device_id, seq, ts, cmd, domain=None):
    h = {"v": 1, "bkid": bkid, "deviceId": device_id, "seq": seq, "ts": ts}
    inp = ((domain or b.E2E_CMD_DOMAIN) + "\n" + b.e2e_canonical_json({"h": h, "m": cmd})).encode("utf-8")
    sig = b.ed25519_sign(seed, inp)
    return {"v": 1, "bkid": bkid, "deviceId": device_id, "seq": seq, "ts": ts, "cmd": cmd, "sig": b.e2e_b64url_encode(sig)}


def verify_res(pub_b64, msg, domain=None):
    e = msg["e2e"]
    m = {k: v for k, v in msg.items() if k != "e2e"}
    h = {"v": e["v"], "bkid": e["bkid"], "seq": e["seq"], "ts": e["ts"]}
    inp = ((domain or b.E2E_RES_DOMAIN) + "\n" + b.e2e_canonical_json({"h": h, "m": m})).encode("utf-8")
    return b.ed25519_verify(b.e2e_b64url_decode(pub_b64), inp, b.e2e_b64url_decode(e["sig"]))


class Harness:
    """临时 home 下的 E2EManager + 一台已配对设备。"""

    def __init__(self):
        self.home = tempfile.mkdtemp(prefix="lxai-e2e-test-")
        self.now = 1_800_000_000.0
        self.mgr = b.E2EManager(home=self.home, now_fn=lambda: self.now)
        self.mgr.ensure_key()
        self.bkid = self.mgr.bkid
        self.bk = self.mgr.public_key_b64
        self.ps = self.mgr.rotate_pair_secret()
        self.dev_seed = bytes(range(1, 33))
        self.dev_pub = b.e2e_b64url_encode(b.ed25519_public_key(self.dev_seed))
        self.device_id = "dev_testdevice0001"
        proof = b.e2e_pair_proof(self.ps, self.bkid, self.device_id, self.dev_pub)
        ok, code, msg, dev = self.mgr.verify_pair({
            "v": 1, "pairId": "pair_test_0001", "bkid": self.bkid,
            "deviceId": self.device_id, "deviceName": "V60",
            "devicePubKey": self.dev_pub, "proof": proof, "ts": int(self.now * 1000),
        })
        assert ok, (code, msg)

    def env(self, seq, cmd, ts=None, device_id=None, seed=None):
        ts = int(self.now * 1000) if ts is None else ts
        return make_cmd(seed or self.dev_seed, self.bkid, device_id or self.device_id, seq, ts, cmd)

    def close(self):
        shutil.rmtree(self.home, ignore_errors=True)


def cmd_obj(cmd_id="cmd_0000000001"):
    return {"type": "dsh_prompt", "cmdId": cmd_id, "backend": "dsh", "sessionId": "sess-1", "prompt": "hi", "images": [], "attachments": [], "mode": "queue"}


def test_pairing_and_qr():
    h = Harness()
    try:
        eq("bkid = sha256(pub)[:16]", h.bkid, __import__("hashlib").sha256(b.e2e_b64url_decode(h.bk)).hexdigest()[:16])
        qr = h.mgr.build_pair_qr("http://104.168.30.71:16000", auth_session="AUTH_ABC234")
        u = urllib.parse.urlparse(qr)
        q = urllib.parse.parse_qs(u.query)
        eq("qr server base", f"{u.scheme}://{u.netloc}", "http://104.168.30.71:16000")
        eq("qr e2e marker", q.get("e2e"), ["1"])
        eq("qr bkid", q.get("bkid"), [h.bkid])
        eq("qr bk", q.get("bk"), [h.bk])
        eq("qr ps", q.get("ps"), [h.ps])
        eq("qr authSession", q.get("authSession"), ["AUTH_ABC234"])
        check("qr has no pairSecret leak beyond ps", "pairSecret" not in qr)
        qr2 = h.mgr.build_pair_qr("http://127.0.0.1:3000", token="lx-token")
        q2 = urllib.parse.parse_qs(urllib.parse.urlparse(qr2).query)
        eq("qr token mode agentToken", q2.get("agentToken"), ["lx-token"])
        check("qr token mode has no authSession", "authSession" not in q2)

        # proof 公式：HMAC-SHA256(ps_raw, "bkid|deviceId|devicePubKeyB64")
        import hashlib
        import hmac as _hmac
        expected = _hmac.new(b.e2e_b64url_decode(h.ps), f"{h.bkid}|{h.device_id}|{h.dev_pub}".encode(), hashlib.sha256).digest()
        eq("pair proof formula", b.e2e_pair_proof(h.ps, h.bkid, h.device_id, h.dev_pub), b.e2e_b64url_encode(expected))

        devs = h.mgr.list_devices()
        eq("device registered", len(devs), 1)
        eq("device name", devs[0]["deviceName"], "V60")
        eq("device lastSeq init", devs[0]["lastSeq"], 0)

        # 错误 proof / 错误 bkid / 缺字段
        bad = {"v": 1, "pairId": "pair_bad_0001", "bkid": h.bkid, "deviceId": "dev_other0000002",
               "deviceName": "X", "devicePubKey": b.e2e_b64url_encode(b.ed25519_public_key(bytes(range(2, 34)))),
               "proof": b.e2e_b64url_encode(b"\x00" * 32)}
        ok, code, _, _ = h.mgr.verify_pair(bad)
        check("pair wrong proof rejected", (not ok) and code == "E2E_PAIR_BAD_PROOF", code)
        bad2 = dict(bad)
        bad2["bkid"] = "0000000000000000"
        bad2["proof"] = b.e2e_pair_proof(h.ps, "0000000000000000", bad2["deviceId"], bad2["devicePubKey"])
        ok, code, _, _ = h.mgr.verify_pair(bad2)
        check("pair wrong bkid rejected", (not ok) and code == "E2E_UNKNOWN_BRIDGE_KEY", code)
        ok, code, _, _ = h.mgr.verify_pair(None)
        check("pair missing rejected", (not ok) and code == "E2E_PAIR_INVALID", code)

        # 撤销后同 pairGen 不允许重配
        check("revoke removes device", h.mgr.revoke_device(h.device_id))
        ok, code, _, _ = h.mgr.verify_pair({
            "v": 1, "pairId": "pair_test_0002", "bkid": h.bkid, "deviceId": h.device_id,
            "deviceName": "V60", "devicePubKey": h.dev_pub,
            "proof": b.e2e_pair_proof(h.ps, h.bkid, h.device_id, h.dev_pub),
        })
        check("revoked device blocked under same pairGen", (not ok) and code == "E2E_DEVICE_REVOKED", code)
        # 新 pairGen（桥接重启/重新生成二维码）后可重新配对
        h.mgr.rotate_pair_secret()
        ok, code, _, _ = h.mgr.verify_pair({
            "v": 1, "pairId": "pair_test_0003", "bkid": h.bkid, "deviceId": h.device_id,
            "deviceName": "V60", "devicePubKey": h.dev_pub,
            "proof": b.e2e_pair_proof(h.mgr.pair_secret_b64, h.bkid, h.device_id, h.dev_pub),
        })
        check("re-pair allowed after new pair secret", ok, code)
        # 关闭配对窗口后拒绝
        h.mgr.close_pairing()
        ok, code, _, _ = h.mgr.verify_pair({
            "v": 1, "pairId": "pair_test_0004", "bkid": h.bkid, "deviceId": h.device_id,
            "deviceName": "V60", "devicePubKey": h.dev_pub,
            "proof": b.e2e_pair_proof(h.ps, h.bkid, h.device_id, h.dev_pub),
        })
        check("closed pairing rejects", (not ok) and code == "E2E_PAIR_CLOSED", code)
    finally:
        h.close()


def test_command_verify_and_replay():
    h = Harness()
    try:
        now_ms = int(h.now * 1000)
        env = h.env(1, cmd_obj())
        ok, code, msg, cmd, ref = h.mgr.verify_command({"type": "dsh_prompt", "taskId": "t1", "e2e": env})
        check("valid command accepted", ok, f"{code} {msg}")
        eq("verified cmd equals signed cmd", cmd, cmd_obj())
        eq("ref", ref, {"deviceId": h.device_id, "seq": 1, "cmdId": "cmd_0000000001"})
        eq("lastSeq advanced", h.mgr.list_devices()[0]["lastSeq"], 1)

        # 重复 seq
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": env})
        check("duplicate seq rejected", (not ok) and code == "E2E_REPLAY", code)
        # 旧 seq
        old_env = h.env(0, cmd_obj())
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": old_env})
        check("seq 0 rejected", (not ok) and code == "E2E_BAD_SEQ", code)
        # 乱序窗口内可接受（seq 3 先到，seq 2 后到）
        ok, _, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": h.env(3, cmd_obj("cmd_0000000003"))})
        check("seq 3 accepted", ok)
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": h.env(2, cmd_obj("cmd_0000000002"))})
        check("out-of-order seq 2 accepted within window", ok, code)
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": h.env(2, cmd_obj("cmd_0000000002"))})
        check("out-of-order duplicate rejected", (not ok) and code == "E2E_REPLAY", code)
        # 过旧（窗口外）
        for s in range(4, 4 + 70):
            h.mgr.verify_command({"type": "dsh_prompt", "e2e": h.env(s, cmd_obj(f"cmd_skip_{s:04d}"))})
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": h.env(2, cmd_obj("cmd_0000000002"))})
        check("too-old seq rejected", (not ok) and code == "E2E_REPLAY", code)
        # 前跳过大
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": h.env(999999, cmd_obj("cmd_jump_000001"))})
        check("seq ahead too far rejected", (not ok) and code == "E2E_SEQ_AHEAD", code)

        # 时间窗
        last = h.mgr.list_devices()[0]["lastSeq"]
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": h.env(last + 1, cmd_obj("cmd_ts_0000001"), ts=now_ms + 301_000)})
        check("future ts rejected", (not ok) and code == "E2E_TS_FUTURE", code)
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": h.env(last + 1, cmd_obj("cmd_ts_0000002"), ts=now_ms - 301_000)})
        check("stale ts rejected", (not ok) and code == "E2E_TS_STALE", code)
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": h.env(last + 1, cmd_obj("cmd_ts_0000003"), ts=now_ms + 290_000)})
        check("ts within future window accepted", ok, code)

        # 无签名 / 篡改 / 伪造签名 / 未知设备 / 未支持类型
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "taskId": "t", "prompt": "evil"})
        check("unsigned command rejected", (not ok) and code == "E2E_REQUIRED", code)
        good = h.env(h.mgr.list_devices()[0]["lastSeq"] + 1, cmd_obj("cmd_tamper_0001"))
        tampered = json.loads(json.dumps(good))
        tampered["cmd"]["prompt"] = "evil"
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": tampered})
        check("tampered cmd rejected", (not ok) and code == "E2E_BAD_SIG", code)
        forged = h.env(h.mgr.list_devices()[0]["lastSeq"] + 1, cmd_obj("cmd_forge_0001"), seed=bytes(range(9, 41)))
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": forged})
        check("forged signature rejected", (not ok) and code == "E2E_BAD_SIG", code)
        stranger = h.env(1, cmd_obj("cmd_stranger_01"), device_id="dev_not_paired_9")
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": stranger})
        check("unpaired device rejected", (not ok) and code == "E2E_DEVICE_NOT_PAIRED", code)
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": h.env(1, cmd_obj(), device_id="dev_not_paired_9")})
        check("unpaired device rejected 2", (not ok) and code == "E2E_DEVICE_NOT_PAIRED", code)
        unsupported = h.env(h.mgr.list_devices()[0]["lastSeq"] + 1, {"type": "evil_command", "cmdId": "cmd_evil_00001"})
        ok, code, _, _, _ = h.mgr.verify_command({"type": "evil_command", "e2e": unsupported})
        check("unsupported command type rejected", (not ok) and code == "E2E_UNSUPPORTED_CMD", code)
        wrong_bk = make_cmd(h.dev_seed, "ffffffffffffffff", h.device_id, 1, now_ms, cmd_obj())
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": wrong_bk})
        check("wrong bkid rejected", (not ok) and code == "E2E_UNKNOWN_BRIDGE_KEY", code)

        # 伪造签名不会推进 lastSeq
        before = h.mgr.list_devices()[0]["lastSeq"]
        h.mgr.verify_command({"type": "dsh_prompt", "e2e": tampered})
        eq("rejected command does not advance lastSeq", h.mgr.list_devices()[0]["lastSeq"], before)

        # 重启后防重放状态仍在（同一 home 新建 manager）
        m2 = b.E2EManager(home=h.home, now_fn=lambda: h.now)
        ok, code, _, _, _ = m2.verify_command({"type": "dsh_prompt", "e2e": h.env(before, cmd_obj("cmd_replay_0001"))})
        check("replay rejected after restart", (not ok) and code == "E2E_REPLAY", code)
        ok, _, _, _, _ = m2.verify_command({"type": "dsh_prompt", "e2e": h.env(before + 1, cmd_obj("cmd_after_00001"))})
        check("fresh seq accepted after restart", ok)

        # 撤销设备后拒绝
        h.mgr.revoke_device(h.device_id)
        ok, code, _, _, _ = h.mgr.verify_command({"type": "dsh_prompt", "e2e": h.env(before + 2, cmd_obj("cmd_revoked_001"))})
        check("revoked device rejected", (not ok) and code == "E2E_DEVICE_REVOKED", code)
    finally:
        h.close()


def test_bridge_sign_outgoing():
    h = Harness()
    try:
        m = h.mgr
        msg = {"type": "agent_result", "taskId": "task_1", "success": True, "output": "你好", "steps": ["a"], "timestamp": 123}
        token = b._E2E_CMD_REF.set({"deviceId": h.device_id, "seq": 7, "cmdId": "cmd_0000000007"})
        try:
            signed = m.sign_outgoing(msg)
            signed2 = m.sign_outgoing({"type": "agent_step", "taskId": "task_1", "step": "x"})
        finally:
            b._E2E_CMD_REF.reset(token)
        check("outgoing signed verifies with bridge pubkey", verify_res(h.bk, signed))
        check("e2eRef attached to result", signed.get("e2eRef") == {"deviceId": h.device_id, "seq": 7, "cmdId": "cmd_0000000007"})
        check("original msg not mutated", "e2e" not in msg and "e2eRef" not in msg)
        check("seq increments", signed2["e2e"]["seq"] == signed["e2e"]["seq"] + 1)
        eq("e2e bkid", signed["e2e"]["bkid"], h.bkid)
        # 篡改结果 → 验签失败
        tampered = json.loads(json.dumps(signed))
        tampered["output"] = "evil"
        check("tampered result fails verify", not verify_res(h.bk, tampered))
        # 无 e2eRef 的控制消息
        sync_msg = m.sign_outgoing({"type": "sync_sessions", "token": "x", "workspaces": [], "sessions": []})
        check("sync_sessions signed but no e2eRef", verify_res(h.bk, sync_msg) and "e2eRef" not in sync_msg)
        # 换一把桥接密钥验签失败
        other_seed = bytes(range(5, 37))
        other_pub = b.e2e_b64url_encode(b.ed25519_public_key(other_seed))
        check("other bridge key fails verify", not verify_res(other_pub, signed))
        # 重启后结果 seq 仍严格递增
        old_seq = signed2["e2e"]["seq"]
        m2 = b.E2EManager(home=h.home, now_fn=lambda: h.now)
        m2.ensure_key()
        s3 = m2.sign_outgoing({"type": "pong"})
        check("res seq monotonic across restart", s3["e2e"]["seq"] > old_seq, f"{s3['e2e']['seq']} <= {old_seq}")
        check("restart message verifies", verify_res(h.bk, s3))
        # 桥接私钥文件存在且不包含中继可见的公开字段混淆
        with open(os.path.join(h.home, "bridge_key.json"), "r", encoding="utf-8") as fh:
            key_file = json.load(fh)
        eq("key file bkid", key_file["bkid"], h.bkid)
        eq("key file publicKey", key_file["publicKey"], h.bk)
    finally:
        h.close()


def test_rfc8032_more():
    # RFC 8032 TEST SHA(abc) (TEST 1024 简化为更长消息的已知向量)
    sk = bytes.fromhex("833fe62409237b9d62ec77587520911e9a759cec1d19755b7da901b96dca3d42")
    pk = "ec172b93ad5e563bf4932c70e1245034c35467ef2efd4d64ebf819683467e2bf"
    msg = bytes.fromhex(
        "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
        "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
    )
    sig = (
        "dc2a4459e7369633a52b1bf277839a00201009a3efbf3ecb69bea2186c26b589"
        "09351fc9ac90b3ecfdfbc7c66431e0303dca179c138ac17ad9bef1177331a704"
    )
    eq("rfc8032 sha(abc) pub", b.ed25519_public_key(sk).hex(), pk)
    got = b.ed25519_sign(sk, msg)
    eq("rfc8032 sha(abc) sig", got.hex(), sig)
    check("rfc8032 sha(abc) verify", b.ed25519_verify(bytes.fromhex(pk), msg, got))


def test_signed_ws_async():
    async def run():
        h = Harness()
        try:
            sent = []

            class FakeWS:
                async def send(self, data):
                    sent.append(json.loads(data))

                def __aiter__(self):
                    async def gen():
                        if False:
                            yield b""
                    return gen()

            sws = b.SignedWS(FakeWS(), h.mgr)

            async def one(i):
                await sws.send(json.dumps({"type": "agent_step", "taskId": f"t{i}", "step": str(i)}))

            await asyncio.gather(*[one(i) for i in range(10)])
            seqs = [m["e2e"]["seq"] for m in sent]
            check("SignedWS concurrent sends keep seq == wire order", seqs == sorted(seqs) and len(set(seqs)) == 10, str(seqs))
            check("all signed WS messages verify", all(verify_res(h.bk, m) for m in sent))

            await b.send_e2e_reject(sws, {"type": "dsh_prompt", "taskId": "t9"}, "E2E_REQUIRED", "缺少签名")
            rej = sent[-1]
            check(
                "reject is signed dsh_prompt_result",
                rej["type"] == "dsh_prompt_result" and rej["success"] is False and rej["code"] == "E2E_REQUIRED" and verify_res(h.bk, rej),
            )
            await b.send_e2e_reject(sws, {"type": "run_agent", "taskId": "t10"}, "E2E_BAD_SIG", "签名无效")
            rej2 = sent[-1]
            check(
                "run_agent reject is signed agent_result",
                rej2["type"] == "agent_result" and rej2["success"] is False and rej2["code"] == "E2E_BAD_SIG" and verify_res(h.bk, rej2),
            )

            tok = b._E2E_CMD_REF.set({"deviceId": h.device_id, "seq": 1, "cmdId": "cmd_task_ref_01"})

            async def child():
                await sws.send(json.dumps({"type": "agent_result", "taskId": "t11", "success": True, "output": "ok"}))

            t = asyncio.create_task(child())
            b._E2E_CMD_REF.reset(tok)
            await t
            last = sent[-1]
            check(
                "contextvar e2eRef propagated into child task",
                last.get("e2eRef", {}).get("cmdId") == "cmd_task_ref_01" and verify_res(h.bk, last),
            )
        finally:
            h.close()

    asyncio.run(run())


def main():
    test_ed25519_vectors()
    test_rfc8032_more()
    test_canonical_json()
    test_b64url()
    test_pairing_and_qr()
    test_command_verify_and_replay()
    test_bridge_sign_outgoing()
    test_signed_ws_async()
    print(f"\nResult: {PASS} passed, {FAIL} failed")
    if FAIL:
        sys.exit(1)


if __name__ == "__main__":
    main()

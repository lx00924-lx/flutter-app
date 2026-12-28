import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/services/e2e_crypto.dart';
import 'package:lxai_app/services/e2e_service.dart';
import 'package:lxai_app/services/e2e_store.dart';

Uint8List _hex(String s) {
  final clean = s.trim();
  if (clean.isEmpty) return Uint8List(0);
  final out = Uint8List(clean.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  group('Ed25519 RFC 8032 测试向量（§11.1）', () {
    final vectors = <({String seed, String pub, String msg, String sig})>[
      (
        seed: '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
        pub: 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a',
        msg: '',
        sig: 'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
            '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b',
      ),
      (
        seed: '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
        pub: '3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c',
        msg: '72',
        sig: '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da'
            '085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00',
      ),
      (
        seed: 'c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7',
        pub: 'fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025',
        msg: 'af82',
        sig: '6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac'
            '18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a',
      ),
    ];

    test('由 seed 派生公钥、签名、验签都与 RFC 8032 一致', () async {
      for (final v in vectors) {
        final seed = _hex(v.seed);
        final pub = _hex(v.pub);
        final msg = _hex(v.msg);
        final sig = _hex(v.sig);

        final derived = await E2eCrypto.publicKeyFromSeed(seed);
        expect(_toHex(derived), v.pub);

        final signed = await E2eCrypto.signRaw(seed, msg);
        expect(_toHex(signed), v.sig);

        expect(await E2eCrypto.verifyRaw(pub, msg, sig), isTrue);
        // 篡改任意一位都必须验签失败
        final badSig = Uint8List.fromList(sig)..[0] ^= 0x01;
        expect(await E2eCrypto.verifyRaw(pub, msg, badSig), isFalse);
      }
    });
  });

  group('规范化 JSON CJSON（§2.3、§11.2）', () {
    test('文档示例逐字节一致', () {
      final input = jsonDecode(
        r'{"b":1,"a":[true,null,"x\n\"y\\","中文/",{"z":-3,"A":2}]}',
      );
      expect(
        E2eCrypto.cjson(input),
        r'{"a":[true,null,"x\n\"y\\","中文/",{"A":2,"z":-3}],"b":1}',
      );
    });

    test('字符串转义规则：只转义引号/反斜杠/短转义/控制字符，不转义 / 与非 ASCII 与 DEL', () {
      expect(E2eCrypto.cjson('a/b'), '"a/b"');
      expect(E2eCrypto.cjson('中文😀'), '"中文😀"');
      expect(E2eCrypto.cjson('\x7f'), '"\x7f"');
      expect(E2eCrypto.cjson('\x00\x01\x1f'), r'"\u0000\u0001\u001f"');
      expect(E2eCrypto.cjson('\b\f\n\r\t'), r'"\b\f\n\r\t"');
      expect(E2eCrypto.cjson('"\\'), r'"\"\\"');
    });

    test('对象键按 Unicode 码点升序（不是 UTF-16 顺序）', () {
      // U+E000（BMP 私有区）码点 0xE000 < U+10000（补充平面）码点 0x10000；
      // UTF-16 码元顺序却相反（0xD800 < 0xE000）。
      final s = E2eCrypto.cjson({'\u{10000}': 1, '\uE000': 2});
      expect(s, '{"\uE000":2,"\u{10000}":1}');
    });

    test('只允许 ±(2^53-1) 整数；浮点/超界/非字符串键/孤立代理项一律拒绝', () {
      expect(E2eCrypto.cjson(9007199254740991), '9007199254740991');
      expect(E2eCrypto.cjson(-9007199254740991), '-9007199254740991');
      expect(() => E2eCrypto.cjson(9007199254740992), throwsFormatException);
      expect(() => E2eCrypto.cjson(1.0), throwsFormatException);
      expect(() => E2eCrypto.cjson(double.nan), throwsFormatException);
      expect(() => E2eCrypto.cjson(double.infinity), throwsFormatException);
      expect(() => E2eCrypto.cjson({1: 'a'}), throwsFormatException);
      expect(() => E2eCrypto.cjson('\uD800'), throwsFormatException);
      expect(() => E2eCrypto.cjson('a\uDC00b'), throwsFormatException);
      expect(E2eCrypto.cjson({'x': [1, true, null, 'y']}), '{"x":[1,true,null,"y"]}');
    });
  });

  group('base64url 严格解码（§2.2）', () {
    test('无 padding，编码/解码往返一致', () {
      final raw = Uint8List.fromList(List.generate(32, (i) => i * 7 & 0xff));
      final enc = E2eCrypto.b64uEncode(raw);
      expect(enc.contains('='), isFalse);
      expect(enc.contains('+'), isFalse);
      expect(enc.contains('/'), isFalse);
      expect(E2eCrypto.b64uDecode(enc), raw);
    });

    test('拒绝 padding、非法字符与非规范尾比特', () {
      expect(() => E2eCrypto.b64uDecode('AA=='), throwsFormatException);
      expect(() => E2eCrypto.b64uDecode('A+'), throwsFormatException);
      expect(() => E2eCrypto.b64uDecode('A/'), throwsFormatException);
      expect(() => E2eCrypto.b64uDecode('A'), throwsFormatException);
      // 0xff 的规范编码是 _w；_x 尾比特非 0，必须拒绝。
      expect(_toHex(E2eCrypto.b64uDecode('_w')), 'ff');
      expect(() => E2eCrypto.b64uDecode('_x'), throwsFormatException);
      expect(E2eCrypto.tryB64uDecode('_x'), isNull);
    });
  });

  group('bkid 与域分离签名向量（§2.4、§11.3、§11.4）', () {
    const deviceSeedHex = '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f';
    const devicePubB64u = 'A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg';
    const deviceBkid = '56475aa75463474c';

    const bridgeSeedHex = '202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f';
    const bridgePubB64u = 'Kay64UG8yvCyLhqU000LxzYeUm0L_hLIl5S8kyKWbdc';
    const bridgeBkid = '24f6ed6acbfe1009';

    test('bkid = hex(SHA-256(pub))[0:16]', () async {
      final devicePub = await E2eCrypto.publicKeyFromSeed(_hex(deviceSeedHex));
      expect(E2eCrypto.b64uEncode(devicePub), devicePubB64u);
      expect(E2eCrypto.bkidOf(devicePub), deviceBkid);

      final bridgePub = await E2eCrypto.publicKeyFromSeed(_hex(bridgeSeedHex));
      expect(E2eCrypto.b64uEncode(bridgePub), bridgePubB64u);
      expect(E2eCrypto.bkidOf(bridgePub), bridgeBkid);
    });

    test('App→桥接 指令签名向量（§11.3）逐字节一致', () async {
      final cmd = <String, dynamic>{
        'type': 'dsh_prompt',
        'cmdId': 'cmd_test_vector_0001',
        'backend': 'dsh',
        'sessionId': 'sess-1',
        'prompt': '你好 E2E',
        'images': <dynamic>[],
        'attachments': <dynamic>[],
        'mode': 'queue',
      };
      final header = <String, dynamic>{
        'v': 1,
        'bkid': deviceBkid,
        'deviceId': 'dev_testdevice0001',
        'seq': 7,
        'ts': 1800000000000,
      };
      const expectedCjson =
          '{"h":{"bkid":"56475aa75463474c","deviceId":"dev_testdevice0001","seq":7,"ts":1800000000000,"v":1},'
          '"m":{"attachments":[],"backend":"dsh","cmdId":"cmd_test_vector_0001","images":[],"mode":"queue","prompt":"你好 E2E","sessionId":"sess-1","type":"dsh_prompt"}}';
      expect(E2eCrypto.cjson({'h': header, 'm': cmd}), expectedCjson);

      final sig = await E2eCrypto.signCommand(
        seed: _hex(deviceSeedHex),
        header: header,
        cmd: cmd,
      );
      expect(
        sig,
        '9Atpp7RSh3x2JDK-qJz2ZM_zX0e86U6T0jGQTsJBcxCzksjEQndtsqfoTtet62XtnoH3b6r77Lmuyz9Pq2d9BQ',
      );
      final sigRaw = E2eCrypto.b64uDecode(sig);
      expect(sigRaw.length, 64);
      final pub = await E2eCrypto.publicKeyFromSeed(_hex(deviceSeedHex));
      expect(
        await E2eCrypto.verifyRaw(
          pub,
          utf8.encode('${E2eCrypto.cmdDomain}\n$expectedCjson'),
          sigRaw,
        ),
        isTrue,
      );
    });

    test('桥接→App 结果签名向量（§11.4）验签通过，篡改后失败', () async {
      final m = <String, dynamic>{
        'type': 'agent_result',
        'taskId': 'task_1',
        'success': true,
        'steps': <dynamic>['完成'],
        'output': '你好',
        'timestamp': 1800000000000,
        'e2eRef': <String, dynamic>{
          'deviceId': 'dev_testdevice0001',
          'seq': 7,
          'cmdId': 'cmd_test_vector_0001',
        },
      };
      final header = <String, dynamic>{
        'v': 1,
        'bkid': bridgeBkid,
        'seq': 1,
        'ts': 1800000000500,
      };
      const expectedCjson =
          '{"h":{"bkid":"24f6ed6acbfe1009","seq":1,"ts":1800000000500,"v":1},'
          '"m":{"e2eRef":{"cmdId":"cmd_test_vector_0001","deviceId":"dev_testdevice0001","seq":7},"output":"你好","steps":["完成"],"success":true,"taskId":"task_1","timestamp":1800000000000,"type":"agent_result"}}';
      expect(E2eCrypto.cjson({'h': header, 'm': m}), expectedCjson);

      final pub = E2eCrypto.b64uDecode(bridgePubB64u);
      const sig =
          'rbCSgcoFj_BmPPfOxKul2SgDlvhX4f2-08_5Ygx0nCfla_qUPKdEOtssbfi5A4q2Dg7yzQv4k8X92XWpzitoAQ';
      final msg = <String, dynamic>{
        ...m,
        'e2e': <String, dynamic>{...header, 'sig': sig},
      };
      expect(await E2eCrypto.verifyResult(pubRaw: pub, msg: msg), isTrue);

      final tampered = Map<String, dynamic>.from(msg)..['output'] = '被改了';
      expect(await E2eCrypto.verifyResult(pubRaw: pub, msg: tampered), isFalse);
    });
  });

  group('E2eService：signCommand / verifyBridgeMessage', () {
    const deviceSeedHex = '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f';
    const bridgeSeedHex = '202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f';
    const bridgePubB64u = 'Kay64UG8yvCyLhqU000LxzYeUm0L_hLIl5S8kyKWbdc';
    const bridgeBkid = '24f6ed6acbfe1009';

    late E2eStore store;

    setUp(() async {
      store = E2eStore.memory();
      final deviceSeed = _hex(deviceSeedHex);
      final devicePub = await E2eCrypto.publicKeyFromSeed(deviceSeed);
      await store.saveDevice(
        E2eDeviceRecord(
          deviceId: 'dev_testdevice0001',
          deviceName: 'TestDevice',
          seed: deviceSeed,
          publicKey: devicePub,
        ),
        seq: 6,
      );
      await store.savePaired(
        const E2ePairedBridge(
          bkid: bridgeBkid,
          bk: bridgePubB64u,
          pairedAt: '2026-12-29T00:00:00.000Z',
        ),
      );
      E2eService.instance.store = store;
      await E2eService.instance.ensureLoaded();
    });

    test('signCommand 自增并先落盘 seq，并发不重复；签名可用设备公钥验证', () async {
      final signed = await E2eService.instance.signCommand(<String, dynamic>{
        'type': 'dsh_prompt',
        'backend': 'dsh',
        'sessionId': 'sess-1',
        'prompt': 'hi',
      });
      expect(signed.type, 'dsh_prompt');
      expect(signed.cmdId.length, greaterThanOrEqualTo(8));
      final env = signed.envelope;
      expect(env['v'], 1);
      expect(env['bkid'], bridgeBkid);
      expect(env['deviceId'], 'dev_testdevice0001');
      expect(env['seq'], 7);
      expect((env['cmd'] as Map)['cmdId'], signed.cmdId);
      expect(await store.loadSeq(), 7);

      final devicePub = await E2eCrypto.publicKeyFromSeed(_hex(deviceSeedHex));
      final header = <String, dynamic>{
        'v': env['v'],
        'bkid': env['bkid'],
        'deviceId': env['deviceId'],
        'seq': env['seq'],
        'ts': env['ts'],
      };
      final input = utf8.encode(
        '${E2eCrypto.cmdDomain}\n${E2eCrypto.cjson({'h': header, 'm': env['cmd']})}',
      );
      expect(
        await E2eCrypto.verifyRaw(devicePub, input, E2eCrypto.b64uDecode(env['sig'] as String)),
        isTrue,
      );

      // 并发 12 条：seq 必须互不相同且全部落盘（7 + 12 = 19）
      final results = await Future.wait([
        for (var i = 0; i < 12; i++)
          E2eService.instance.signCommand(<String, dynamic>{
            'type': 'dsh_queue_state',
            'backend': 'dsh',
            'sessionId': 'sess-1',
          }),
      ]);
      final seqs = results.map((r) => r.envelope['seq'] as int).toList()..sort();
      expect(seqs, List<int>.generate(12, (i) => i + 8));
      expect(await store.loadSeq(), 19);
    });

    test('未配对时 signCommand 抛出 E2E_DEVICE_NOT_PAIRED', () async {
      final fresh = E2eStore.memory();
      E2eService.instance.store = fresh;
      await E2eService.instance.ensureLoaded();
      await expectLater(
        E2eService.instance.signCommand(<String, dynamic>{'type': 'dsh_prompt'}),
        throwsA(isA<E2eException>().having((e) => e.code, 'code', 'E2E_DEVICE_NOT_PAIRED')),
      );
    });

    Future<Map<String, dynamic>> signBridgeMsg({
      required String bridgeSeedHex,
      required int seq,
      required Map<String, dynamic> body,
      int ts = 1800000000500,
      String? bkid,
    }) async {
      final header = <String, dynamic>{
        'v': 1,
        'bkid': bkid ?? bridgeBkid,
        'seq': seq,
        'ts': ts,
      };
      final canonical = E2eCrypto.cjson({'h': header, 'm': body});
      final sig = await E2eCrypto.signRaw(
        _hex(bridgeSeedHex),
        utf8.encode('${E2eCrypto.resDomain}\n$canonical'),
      );
      return <String, dynamic>{
        ...body,
        'e2e': <String, dynamic>{...header, 'sig': E2eCrypto.b64uEncode(sig)},
      };
    }

    test('verifyBridgeMessage：验签 + e2eRef.cmdId + 结果 seq 防重放', () async {
      final body = <String, dynamic>{
        'type': 'agent_result',
        'taskId': 'task_1',
        'success': true,
        'steps': <dynamic>['完成'],
        'output': '你好',
        'timestamp': 1800000000000,
        'e2eRef': <String, dynamic>{
          'deviceId': 'dev_testdevice0001',
          'seq': 7,
          'cmdId': 'cmd_test_vector_0001',
        },
      };
      final msg = await signBridgeMsg(bridgeSeedHex: bridgeSeedHex, seq: 1, body: body);
      final ok = await E2eService.instance.verifyBridgeMessage(
        msg,
        expectedCmdId: 'cmd_test_vector_0001',
      );
      expect(ok.ok, isTrue);
      expect(ok.body?['output'], '你好');
      expect(ok.body?.containsKey('e2e'), isFalse);

      // 同一条签名消息经另一条通道重复送达（同一 seq + 同一签名）→ 幂等放行
      final dup = await E2eService.instance.verifyBridgeMessage(
        msg,
        expectedCmdId: 'cmd_test_vector_0001',
      );
      expect(dup.ok, isTrue);
      expect(dup.body?['output'], '你好');

      // 另一个内容却复用 seq=1（中继重放旧结果 / 掉包）→ 签名不同，按重放丢弃
      final replayBody = Map<String, dynamic>.from(body)..['output'] = '被掉包的结果';
      final replayMsg = await signBridgeMsg(
        bridgeSeedHex: bridgeSeedHex,
        seq: 1,
        body: replayBody,
      );
      final replay = await E2eService.instance.verifyBridgeMessage(
        replayMsg,
        expectedCmdId: 'cmd_test_vector_0001',
      );
      expect(replay.ok, isFalse);
      expect(replay.code, 'E2E_REPLAY');

      // 新 seq 但 cmdId 对不上 → 丢弃
      final other = await signBridgeMsg(bridgeSeedHex: bridgeSeedHex, seq: 2, body: body);
      final mismatch = await E2eService.instance.verifyBridgeMessage(
        other,
        expectedCmdId: 'cmd_other_0001',
      );
      expect(mismatch.ok, isFalse);
      expect(mismatch.code, 'E2E_REF_MISMATCH');

      // 伪造签名：丢弃且不得推进防重放状态（seq=3 仍可被合法消息使用）
      final forged = await signBridgeMsg(bridgeSeedHex: bridgeSeedHex, seq: 3, body: body);
      final forgedE2e = Map<String, dynamic>.from(forged['e2e'] as Map);
      final sigBytes = E2eCrypto.b64uDecode(forgedE2e['sig'] as String);
      sigBytes[0] ^= 0xff;
      forgedE2e['sig'] = E2eCrypto.b64uEncode(sigBytes);
      forged['e2e'] = forgedE2e;
      final bad = await E2eService.instance.verifyBridgeMessage(forged);
      expect(bad.ok, isFalse);
      expect(bad.code, 'E2E_BAD_SIG');

      final legit3 = await signBridgeMsg(bridgeSeedHex: bridgeSeedHex, seq: 3, body: body);
      final ok3 = await E2eService.instance.verifyBridgeMessage(legit3);
      expect(ok3.ok, isTrue);

      // 同一签名消息（seq=2）重复送达 → 幂等放行；另一条内容复用已见 seq=2 → 重放丢弃
      final late2Dup = await E2eService.instance.verifyBridgeMessage(other);
      expect(late2Dup.ok, isTrue);
      final late2Other = await signBridgeMsg(
        bridgeSeedHex: bridgeSeedHex,
        seq: 2,
        body: Map<String, dynamic>.from(body)..['taskId'] = 'task_2',
      );
      final late2 = await E2eService.instance.verifyBridgeMessage(late2Other);
      expect(late2.ok, isFalse);
      expect(late2.code, 'E2E_REPLAY');

      // 窗口内未见过的旧 seq（4 之后来 5，再来 4）→ 4 应被接受
      final msg5 = await signBridgeMsg(bridgeSeedHex: bridgeSeedHex, seq: 5, body: body);
      expect((await E2eService.instance.verifyBridgeMessage(msg5)).ok, isTrue);
      final msg4 = await signBridgeMsg(bridgeSeedHex: bridgeSeedHex, seq: 4, body: body);
      expect((await E2eService.instance.verifyBridgeMessage(msg4)).ok, isTrue);
    });

    test('verifyBridgeMessage：缺签名 / bkid 不匹配 / 未配对均拒绝', () async {
      final noE2e = <String, dynamic>{'type': 'agent_result', 'output': 'x'};
      final r1 = await E2eService.instance.verifyBridgeMessage(noE2e);
      expect(r1.ok, isFalse);
      expect(r1.code, 'E2E_REQUIRED');

      final wrongBkid = await signBridgeMsg(
        bridgeSeedHex: bridgeSeedHex,
        seq: 10,
        body: <String, dynamic>{'type': 'agent_result', 'output': 'x'},
        bkid: '0000000000000000',
      );
      final r2 = await E2eService.instance.verifyBridgeMessage(wrongBkid);
      expect(r2.ok, isFalse);
      expect(r2.code, 'E2E_UNKNOWN_BRIDGE_KEY');

      // 换一个没配对的 store → 拒绝
      E2eService.instance.store = E2eStore.memory();
      await E2eService.instance.ensureLoaded();
      final r3 = await E2eService.instance.verifyBridgeMessage(wrongBkid);
      expect(r3.ok, isFalse);
      expect(r3.code, 'E2E_DEVICE_NOT_PAIRED');
    });

    test('可补拉事件（waiting_question）滑出 256 窗口后仅补拉路径幂等放行', () async {
      final question = <String, dynamic>{
        'type': 'waiting_question',
        'questionId': 'q_1',
        'sessionId': 'sess-1',
        'questions': <dynamic>[
          <String, dynamic>{'id': 'q1', 'question': '继续吗？'},
        ],
        'state': 'pending',
        'deferred': false,
      };
      final qMsg = await signBridgeMsg(bridgeSeedHex: bridgeSeedHex, seq: 1, body: question);
      final first = await E2eService.instance.verifyBridgeMessage(qMsg);
      expect(first.ok, isTrue);

      // 让 lastResSeq 前进到 300（1 已滑出 300-256=44 的窗口）
      final later = await signBridgeMsg(
        bridgeSeedHex: bridgeSeedHex,
        seq: 300,
        body: <String, dynamic>{'type': 'dsh_stream', 'sessionId': 's', 'events': <dynamic>[]},
      );
      expect((await E2eService.instance.verifyBridgeMessage(later)).ok, isTrue);

      // 普通路径（推送/SSE）按过旧丢弃
      final stale = await E2eService.instance.verifyBridgeMessage(qMsg);
      expect(stale.ok, isFalse);
      expect(stale.code, 'E2E_REPLAY');
      // 补拉路径（pending-questions）对同一条签名消息幂等放行
      final refetched = await E2eService.instance.verifyBridgeMessage(
        qMsg,
        allowStickyDuplicate: true,
      );
      expect(refetched.ok, isTrue);
      expect(refetched.body?['questionId'], 'q_1');
      // 伪造内容复用同一 seq：签名不同 → 仍丢弃
      final forgedOld = await signBridgeMsg(
        bridgeSeedHex: bridgeSeedHex,
        seq: 1,
        body: <String, dynamic>{...question, 'questionId': 'q_fake'},
      );
      final forged = await E2eService.instance.verifyBridgeMessage(
        forgedOld,
        allowStickyDuplicate: true,
      );
      expect(forged.ok, isFalse);
      expect(forged.code, 'E2E_REPLAY');
    });
  });

  group('配对二维码与配对流程（§5、§10.2）', () {
    const bridgePubB64u = 'Kay64UG8yvCyLhqU000LxzYeUm0L_hLIl5S8kyKWbdc';
    const bridgeBkid = '24f6ed6acbfe1009';

    Future<String> makeQr({
      String extra = 'authSession=AUTH123',
      String? bkid,
      String? bk,
    }) async {
      final ps = E2eCrypto.b64uEncode(Uint8List.fromList(List.generate(32, (i) => i + 1)));
      return 'http://127.0.0.1:3000?e2e=1&bkid=${bkid ?? bridgeBkid}'
          '&bk=${bk ?? bridgePubB64u}&ps=$ps&$extra';
    }

    test('parsePairQr 校验 e2e=1 / bkid == bkidOf(bk) / 旧格式给出明确提示', () async {
      final qr = E2eService.instance.parsePairQr(await makeQr());
      expect(qr.serverBase, 'http://127.0.0.1:3000');
      expect(qr.bkid, bridgeBkid);
      expect(qr.isAuthSessionMode, isTrue);
      expect(qr.authSession, 'AUTH123');

      // 旧格式（只有 authSession）→ 明确提示更新电脑端
      await expectLater(
        () async => E2eService.instance.parsePairQr('https://example.com?authSession=AUTH123'),
        throwsA(isA<E2eException>()
            .having((e) => e.code, 'code', 'QR_TOO_OLD')
            .having((e) => e.message, 'message', contains('二维码过旧'))),
      );
      // 自定义协议前缀 / 纯 6 位配对码
      expect(
        () => E2eService.instance.parsePairQr('lx_auth:123456'),
        throwsA(isA<E2eException>().having((e) => e.code, 'code', 'QR_TOO_OLD')),
      );
      expect(
        () => E2eService.instance.parsePairQr('123456'),
        throwsA(isA<E2eException>().having((e) => e.code, 'code', 'QR_TOO_OLD')),
      );
      // bkid 与 bk 不匹配 → 二维码无效/被篡改
      await expectLater(
        () async => E2eService.instance.parsePairQr(await makeQr(bkid: '0123456789abcdef')),
        throwsA(isA<E2eException>().having((e) => e.message, 'message', contains('bkid 与桥接公钥不匹配'))),
      );
    });

    test('buildE2ePair 生成 HMAC proof；approved 后才写入可信桥接；换桥接密钥时轮换设备密钥并重置 seq', () async {
      final store = E2eStore.memory();
      E2eService.instance.store = store;
      await E2eService.instance.ensureLoaded();

      final qr = E2eService.instance.parsePairQr(await makeQr());
      final pair1 = await E2eService.instance.buildE2ePair(qr);
      expect(pair1['v'], 1);
      expect(pair1['bkid'], bridgeBkid);
      expect(pair1['deviceName'].toString().isNotEmpty, isTrue);
      final psRaw = E2eCrypto.b64uDecode(qr.ps);
      expect(
        pair1['proof'],
        E2eCrypto.pairProof(
          pairSecret: psRaw,
          bkid: bridgeBkid,
          deviceId: pair1['deviceId'] as String,
          devicePubKeyB64u: pair1['devicePubKey'] as String,
        ),
      );
      // 未 approved 前不得写入可信桥接
      expect(await store.loadPaired(), isNull);

      // 起一个本地 HTTP 服务模拟中继的 GET /api/bridge/e2e-pair
      var pollCount = 0;
      String? seenPairId;
      String? seenUserHeader;
      String? seenSessionHeader;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        pollCount++;
        seenPairId = req.uri.queryParameters['pairId'];
        seenUserHeader = req.headers.value('x-user-id');
        seenSessionHeader = req.headers.value('x-client-session-id');
        req.response.headers.contentType = ContentType.json;
        if (pollCount == 1) {
          req.response.write(jsonEncode({'success': true, 'status': 'pending', 'pairId': seenPairId}));
        } else {
          req.response.write(jsonEncode({
            'success': true,
            'status': 'approved',
            'pairId': seenPairId,
            'deviceId': pair1['deviceId'],
            'deviceName': pair1['deviceName'],
            'bkid': bridgeBkid,
          }));
        }
        await req.response.close();
      });
      try {
        final result = await E2eService.instance.pollPairStatus(
          serverBaseUrl: 'http://127.0.0.1:${server.port}',
          userId: '123',
          clientSessionId: 'sess-abc',
          pairId: pair1['pairId'] as String,
          interval: const Duration(milliseconds: 20),
          timeout: const Duration(seconds: 5),
        );
        expect(result.approved, isTrue);
        expect(pollCount, 2);
        expect(seenPairId, pair1['pairId']);
        expect(seenUserHeader, '123');
        expect(seenSessionHeader, 'sess-abc');
      } finally {
        await server.close(force: true);
      }
      final paired = await store.loadPaired();
      expect(paired?.bkid, bridgeBkid);
      expect(paired?.bk, bridgePubB64u);
      expect(E2eService.instance.isPaired, isTrue);

      // 同桥接（同 bkid）重新配对：复用设备密钥与 seq（不能重置 seq=1）
      await E2eService.instance.signCommand(<String, dynamic>{'type': 'dsh_cancel', 'backend': 'dsh', 'sessionId': 's'});
      final seqBefore = await store.loadSeq();
      expect(seqBefore, 1);
      final pair2 = await E2eService.instance.buildE2ePair(qr);
      expect(pair2['deviceId'], pair1['deviceId']);
      expect(pair2['devicePubKey'], pair1['devicePubKey']);

      // 换一把桥接密钥重新配对：生成新的设备密钥并重置 seq
      final otherBridgeSeed = _hex('11' * 32);
      final otherPub = await E2eCrypto.publicKeyFromSeed(otherBridgeSeed);
      final otherPubB64u = E2eCrypto.b64uEncode(otherPub);
      final otherBkid = E2eCrypto.bkidOf(otherPub);
      final otherQr = E2eService.instance.parsePairQr(
        await makeQr(extra: 'agentToken=TOKEN123', bkid: otherBkid, bk: otherPubB64u),
      );
      final pair3 = await E2eService.instance.buildE2ePair(otherQr);
      expect(pair3['deviceId'], pair1['deviceId']);
      expect(pair3['devicePubKey'], isNot(pair1['devicePubKey']));

      // 模拟 approved 另一把桥接
      final server2 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server2.listen((req) async {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'success': true, 'status': 'approved', 'pairId': pair3['pairId']}));
        await req.response.close();
      });
      try {
        final r = await E2eService.instance.pollPairStatus(
          serverBaseUrl: 'http://127.0.0.1:${server2.port}',
          userId: '123',
          clientSessionId: 'sess-abc',
          pairId: pair3['pairId'] as String,
          interval: const Duration(milliseconds: 20),
          timeout: const Duration(seconds: 5),
        );
        expect(r.approved, isTrue);
      } finally {
        await server2.close(force: true);
      }
      expect(await store.loadSeq(), 0);
      expect((await store.loadPaired())?.bkid, otherBkid);
    });
  });

  group('HTTP 响应验签与错误文案（§7.1、§10.4、§12）', () {
    const bridgeSeedHex = '202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f';
    const bridgePubB64u = 'Kay64UG8yvCyLhqU000LxzYeUm0L_hLIl5S8kyKWbdc';
    const bridgeBkid = '24f6ed6acbfe1009';

    setUp(() async {
      final store = E2eStore.memory();
      final deviceSeed = _hex('000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f');
      await store.saveDevice(
        E2eDeviceRecord(
          deviceId: 'dev_testdevice0001',
          deviceName: 'TestDevice',
          seed: deviceSeed,
          publicKey: await E2eCrypto.publicKeyFromSeed(deviceSeed),
        ),
        seq: 0,
      );
      await store.savePaired(
        const E2ePairedBridge(
          bkid: bridgeBkid,
          bk: bridgePubB64u,
          pairedAt: '2026-12-29T00:00:00.000Z',
        ),
      );
      E2eService.instance.store = store;
      await E2eService.instance.ensureLoaded();
    });

    Future<Map<String, dynamic>> signedBridgeMsg({
      required int seq,
      required Map<String, dynamic> body,
    }) async {
      final header = <String, dynamic>{'v': 1, 'bkid': bridgeBkid, 'seq': seq, 'ts': 1800000000500};
      final canonical = E2eCrypto.cjson({'h': header, 'm': body});
      final sig = await E2eCrypto.signRaw(
        _hex(bridgeSeedHex),
        utf8.encode('${E2eCrypto.resDomain}\n$canonical'),
      );
      return <String, dynamic>{
        ...body,
        'e2e': <String, dynamic>{...header, 'sig': E2eCrypto.b64uEncode(sig)},
      };
    }

    test('verifyHttpBridgeResult：bridgeMsg 验签通过才返回 body，并校验 e2eRef.cmdId', () async {
      final bridgeMsg = await signedBridgeMsg(seq: 1, body: <String, dynamic>{
        'type': 'dsh_prompt_result',
        'success': true,
        'state': <String, dynamic>{'sessionId': 's1', 'running': true},
        'e2eRef': <String, dynamic>{
          'deviceId': 'dev_testdevice0001',
          'seq': 1,
          'cmdId': 'cmd_abcdefgh',
        },
      });
      final ok = await E2eService.instance.verifyHttpBridgeResult(
        <String, dynamic>{'success': true, 'state': <String, dynamic>{'running': false}, 'bridgeMsg': bridgeMsg},
        'cmd_abcdefgh',
      );
      expect(ok.verified, isTrue);
      expect(ok.body?['success'], isTrue);
      expect((ok.body?['state'] as Map)['running'], isTrue);

      // e2eRef.cmdId 对不上（中继把指令 A 的结果掉包给指令 B）→ 不采信
      final mismatch = await E2eService.instance.verifyHttpBridgeResult(
        <String, dynamic>{'bridgeMsg': bridgeMsg},
        'cmd_other_0001',
      );
      expect(mismatch.verified, isFalse);
      expect(mismatch.code, 'E2E_REF_MISMATCH');

      // 缺 bridgeMsg → 不采信，错误码映射成中文
      final missing = await E2eService.instance.verifyHttpBridgeResult(
        <String, dynamic>{'success': false, 'code': 'CLIENT_TOO_OLD', 'error': ''},
        'cmd_abcdefgh',
      );
      expect(missing.verified, isFalse);
      expect(missing.hasBridgeMsg, isFalse);
      expect(missing.error, contains('升级 App'));

      final oldBridge = await E2eService.instance.verifyHttpBridgeResult(
        <String, dynamic>{'success': false, 'code': 'BRIDGE_TOO_OLD', 'error': ''},
        'cmd_abcdefgh',
      );
      expect(oldBridge.error, contains('更新电脑端'));
    });

    test('describeE2eCode / describePairFailure 文案覆盖主要错误码', () {
      expect(E2eService.describeE2eCode('E2E_DEVICE_NOT_PAIRED'), contains('重新扫码配对'));
      expect(E2eService.describeE2eCode('E2E_DEVICE_REVOKED'), contains('撤销'));
      expect(E2eService.describeE2eCode('E2E_REPLAY'), contains('重试'));
      expect(E2eService.describeE2eCode('E2E_TS_STALE'), contains('校准'));
      expect(E2eService.describeE2eCode('E2E_BAD_SIG'), contains('签名'));
      expect(E2eService.describeE2eCode('SOME_CODE', '原始错误'), '原始错误');
      expect(E2eService.describePairFailure('E2E_PAIR_BAD_PROOF'), contains('重新生成二维码'));
      expect(E2eService.describePairFailure('E2E_DEVICE_REVOKED'), contains('重启桥接'));
      expect(E2eService.describePairFailure('E2E_UNKNOWN_BRIDGE_KEY'), contains('不匹配'));
      expect(E2eService.describePairFailure('E2E_PAIR_CLOSED'), contains('配对窗口'));
      expect(E2eService.describePairFailure('E2E_TOO_MANY_DEVICES'), contains('32'));
    });
  });
}

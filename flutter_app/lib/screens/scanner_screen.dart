import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:provider/provider.dart';
import '../config/app_config.dart';
import '../providers/settings_provider.dart';
import '../services/e2e_service.dart';
import '../utils/app_colors.dart';

class ScannerScreen extends StatefulWidget {
  const ScannerScreen({super.key});

  @override
  State<ScannerScreen> createState() => _ScannerScreenState();
}

class _ScannerScreenState extends State<ScannerScreen> with SingleTickerProviderStateMixin {
  late final MobileScannerController _controller;
  late final AnimationController _animController;
  late final Animation<double> _animLine;

  bool _isProcessing = false;
  bool _torchEnabled = false;
  String _statusText = '正在验证并握手连接...';

  @override
  void initState() {
    super.initState();
    _controller = MobileScannerController(
      detectionSpeed: DetectionSpeed.normal,
      facing: CameraFacing.back,
      torchEnabled: false,
    );

    _animController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 2),
    )..repeat(reverse: true);

    _animLine = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _animController, curve: Curves.easeInOut),
    );
  }

  @override
  void dispose() {
    _animController.dispose();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _handleBarcode(BarcodeCapture capture) async {
    if (_isProcessing) return;
    final List<Barcode> barcodes = capture.barcodes;
    if (barcodes.isEmpty) return;

    final rawValue = barcodes.first.rawValue;
    if (rawValue == null || rawValue.trim().isEmpty) return;

    await _processAuthCode(rawValue.trim());
  }

  Future<void> _processAuthCode(String code) async {
    setState(() {
      _isProcessing = true;
      _statusText = '正在验证并握手连接...';
    });
    _controller.stop();

    // E2E（docs/security-e2e.md §5.1 / §10.2）：新版二维码统一为
    //   {server_base}?e2e=1&bkid=&bk=&ps=[&authSession=|&agentToken=]
    // 旧格式（只有 authSession / lx_auth: / JSON / 6 位配对码）没有桥接公钥与
    // pairSecret，无法完成端到端签名配对 —— parsePairQr 会给出明确的升级提示。
    E2ePairQr qr;
    try {
      qr = E2eService.instance.parsePairQr(code);
    } on E2eException catch (e) {
      if (mounted) _showErrorAndResume(e.message);
      return;
    } catch (e) {
      if (mounted) _showErrorAndResume('二维码无法识别：$e');
      return;
    }

    // 扫码者身份：服务端据此校验账号真实性并把 token 绑定到该账号
    // ⚠️ 2026-11-17（审计 #42 ③）：同时要带 clientSessionId。
    // 服务端 auth-confirm 现在要过 verifyUserIdentity，光有 userId 不够
    // （userId 公开可猜，session id 才是真凭证）。
    final settingsForScan = context.read<SettingsProvider>();
    final userId = settingsForScan.syncUserId;
    final scanSessionId = settingsForScan.clientSessionId;
    if (userId.isEmpty || userId == 'guest' || userId == 'default_user') {
      if (mounted) {
        setState(() => _isProcessing = false);
        _showErrorAndResume('请先登录账号后再进行扫码配对');
      }
      return;
    }

    try {
      // 配对请求必须走本 App 当前登录的中继：电脑端桥接常以 --server http://127.0.0.1:3000
      // 启动，它打印的二维码 server_base 对手机是回环地址、根本连不上；两端只要在同一个
      // 中继上即可（proof/公钥绑定由二维码里的 bkid/bk/ps 保证，不依赖这个地址）。
      final serverUrl = AppConfig.normalizedServerBaseUrl.isNotEmpty
          ? AppConfig.normalizedServerBaseUrl
          : qr.serverBase;
      // 生成/加载设备密钥并计算 e2ePair（含 HMAC proof，ps 不上传中继）。
      final e2ePair = await E2eService.instance.buildE2ePair(qr);

      late http.Response res;
      if (qr.isAuthSessionMode) {
        // 流程 A：扫码模式（桥接无 --token 启动）。在原 auth-confirm 字段上加 e2ePair。
        res = await _postJson(
          '$serverUrl/api/bridge/auth-confirm',
          {
            // 服务端字段名为 sessionCode（旧字段 authCode 服务端也兼容）
            'sessionCode': qr.authSession,
            // 扫码者身份：服务端校验通过后把 token 绑定到该账号
            'userId': userId,
            'device': 'mobile',
            'e2ePair': e2ePair,
          },
          userId,
          scanSessionId,
        );
      } else {
        // 流程 B：--token 托管模式（App 拉起桥接）：二维码里带 agentToken。
        res = await _postJson(
          '$serverUrl/api/bridge/e2e-pair',
          {
            'userId': userId,
            'token': qr.agentToken,
            'e2ePair': e2ePair,
          },
          userId,
          scanSessionId,
        );
      }

      if (!mounted) return;

      if (res.statusCode != 200) {
        final message = _pairHttpError(res);
        _showErrorAndResume(message);
        return;
      }

      Map<String, dynamic> data = const {};
      try {
        final decoded = jsonDecode(res.body);
        if (decoded is Map) data = Map<String, dynamic>.from(decoded);
      } catch (_) {}
      final pairId = (data['pairId'] ?? e2ePair['pairId'] ?? '').toString().trim();
      if (pairId.isEmpty) {
        _showErrorAndResume('配对请求已被中继接受，但没有返回 pairId，请重试');
        return;
      }

      // 中继只转发注册信息；**必须等桥接验完 proof 回传 approved 才算配对成功**，
      // 此时才保存可信桥接公钥（§5.5）。轮询 1.5 秒一次，最多 120 秒。
      if (mounted) {
        setState(() => _statusText = '已确认，正在等待电脑端校验配对...');
      }
      final poll = await E2eService.instance.pollPairStatus(
        serverBaseUrl: serverUrl,
        userId: userId,
        clientSessionId: scanSessionId,
        pairId: pairId,
      );
      if (!mounted) return;

      if (poll.approved) {
        ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
          const SnackBar(
            content: Text('🎉 电脑 Agent 配对成功！已建立端到端签名连接'),
            backgroundColor: Color(0xFF10B981),
            behavior: SnackBarBehavior.floating,
          ),
        );
        Navigator.of(context).pop(true);
      } else {
        final msg = poll.message.isNotEmpty
            ? poll.message
            : E2eService.describePairFailure(poll.code);
        _showErrorAndResume(msg);
      }
    } on E2eException catch (e) {
      if (!mounted) return;
      _showErrorAndResume(e.message);
    } on TimeoutException {
      // 服务端处理是**瞬时**的（校验账号 → 标记 confirmed → 立即返回，不等桥接上线），
      // 所以超时只说明"响应没传回来"，不说明配对失败。实测公网隧道下同类请求
      // 会卡到 30 秒以上（`/api/health` 都有 2.3s 和 30s 超时两种结果）。
      // 报成"失败"会让人以为要重扫，实际下一次扫会撞"配对码已失效"。
      if (!mounted) return;
      _showErrorAndResume(
        '配对请求超时（60 秒）。服务端可能已经完成配对，只是响应没传回来 —— '
        '请回首页看电脑端是否已上线，先别重复扫码。',
      );
    } catch (e) {
      if (!mounted) return;
      _showErrorAndResume('网络连接异常: $e');
    }
  }

  /// 带登录身份头发 POST JSON（`/api/bridge/auth-confirm`、`/api/bridge/e2e-pair` 都要过
  /// `verifyUserIdentity`：缺 `x-client-session-id` 会被当成旧版/未登录打回）。
  Future<http.Response> _postJson(
    String url,
    Map<String, dynamic> body,
    String userId,
    String clientSessionId,
  ) {
    return http.post(
      Uri.parse(url),
      headers: {
        'Content-Type': 'application/json',
        'x-user-id': userId,
        'x-client-session-id': clientSessionId,
      },
      body: jsonEncode(body),
    ).timeout(const Duration(seconds: 60));
  }

  /// 配对接口非 200 的中文错误文案（§5.6、§7.1）。
  String _pairHttpError(http.Response res) {
    dynamic data;
    try {
      data = jsonDecode(res.body);
    } catch (_) {}
    final code = data is Map ? (data['code'] ?? '').toString() : '';
    final error = data is Map ? (data['error'] ?? '').toString() : '';
    if (res.statusCode == 426 || code == 'CLIENT_TOO_OLD') {
      return E2eService.describeE2eCode('CLIENT_TOO_OLD', error);
    }
    if (code.startsWith('E2E_PAIR_')) {
      return E2eService.describePairFailure(code, error);
    }
    if (res.statusCode == 403) {
      return error.isNotEmpty
          ? error
          : '配对请求被拒绝（403）：请确认 App 登录的账号与电脑端桥接所属账号一致';
    }
    if (error.isNotEmpty) return error;
    if (res.statusCode == 404) return '配对码不存在或已失效，请在电脑端重新生成二维码';
    if (res.statusCode == 410) return '配对码已过期，请在电脑端重新生成二维码';
    return '配对失败（HTTP ${res.statusCode}）';
  }

  void _showErrorAndResume(String message) {
    ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: const Color(0xFFEF4444),
        behavior: SnackBarBehavior.floating,
      ),
    );
    Future.delayed(const Duration(seconds: 2), () {
      if (mounted) {
        setState(() => _isProcessing = false);
        _controller.start();
      }
    });
  }

  void _showManualInputDialog() {
    final textController = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.keyboard_alt_outlined, color: Color(0xFF0284C7)),
            SizedBox(width: 8),
            Text('手动输入配对链接', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '新版配对已启用端到端签名：请扫描电脑端生成的完整二维码，或直接粘贴二维码里的整条配对链接'
              '（形如 http://…?e2e=1&bkid=…&bk=…&ps=…&agentToken=…）；'
              '旧的 6 位配对码已停用（请更新电脑端桥接后重新生成二维码）。',
              style: TextStyle(fontSize: 13, color: AppColors.secondary(context)),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: textController,
              autofocus: true,
              maxLength: 512,
              decoration: InputDecoration(
                hintText: '粘贴完整配对链接',
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final val = textController.text.trim();
              Navigator.pop(ctx);
              if (val.isNotEmpty) {
                _processAuthCode(val);
              }
            },
            child: const Text('立即配对'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    const scanBoxSize = 250.0;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // 1. 真实相机取景
          MobileScanner(
            controller: _controller,
            onDetect: _handleBarcode,
          ),

          // 2. 半透明遮罩与中央扫描框
          LayoutBuilder(
            builder: (ctx, constraints) {
              final double left = (constraints.maxWidth - scanBoxSize) / 2;
              final double top = (constraints.maxHeight - scanBoxSize) / 2 - 40;

              return Stack(
                children: [
                  // 100% 透明全景取景，无任何遮罩黑块

                  // 扫描框边角修饰与对准线
                  Positioned(
                    left: left,
                    top: top,
                    width: scanBoxSize,
                    height: scanBoxSize,
                    child: Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xFF0284C7), width: 2.5),
                        boxShadow: [
                          BoxShadow(
                            color: const Color(0xFF0284C7).withOpacity(0.25),
                            blurRadius: 12,
                            spreadRadius: 2,
                          ),
                        ],
                      ),
                      child: AnimatedBuilder(
                        animation: _animLine,
                        builder: (ctx, child) {
                          return Align(
                            alignment: Alignment(0, _animLine.value * 2 - 1),
                            child: Container(
                              height: 3,
                              margin: const EdgeInsets.symmetric(horizontal: 16),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(2),
                                gradient: const LinearGradient(
                                  colors: [
                                    Colors.transparent,
                                    Color(0xFF38BDF8),
                                    Color(0xFF0284C7),
                                    Color(0xFF38BDF8),
                                    Colors.transparent,
                                  ],
                                ),
                                boxShadow: const [
                                  BoxShadow(
                                    color: Color(0xFF0284C7),
                                    blurRadius: 8,
                                    spreadRadius: 1,
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),

                  // 扫描提示词
                  Positioned(
                    left: 20,
                    right: 20,
                    top: top + scanBoxSize + 24,
                    child: const Text(
                      '将电脑终端运行生成的配对二维码置于框内\n即可自动识别并绑定',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        height: 1.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              );
            },
          ),

          // 3. 顶部导航与操作栏
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back_ios_new, color: Colors.white),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  const Text(
                    '扫码连接电脑 Agent',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  IconButton(
                    icon: Icon(
                      _torchEnabled ? Icons.flash_on : Icons.flash_off,
                      color: _torchEnabled ? const Color(0xFFFACC15) : Colors.white,
                    ),
                    onPressed: () {
                      _controller.toggleTorch();
                      setState(() => _torchEnabled = !_torchEnabled);
                    },
                  ),
                ],
              ),
            ),
          ),

          // 4. 底部备用手动输入按钮
          Positioned(
            bottom: 40,
            left: 0,
            right: 0,
            child: Center(
              child: OutlinedButton.icon(
                onPressed: _showManualInputDialog,
                icon: const Icon(Icons.edit, size: 16, color: Colors.white),
                label: const Text(
                  '无法扫码？手动输入配对码',
                  style: TextStyle(color: Colors.white, fontSize: 13),
                ),
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: Colors.white54),
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                ),
              ),
            ),
          ),

          // 5. 正在处理中的遮罩
          if (_isProcessing)
            Container(
              color: Colors.black54,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const CircularProgressIndicator(color: Color(0xFF0284C7)),
                    const SizedBox(height: 16),
                    Text(
                      _statusText,
                      style: const TextStyle(color: Colors.white, fontSize: 15),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/utils/http_client_helper.dart';

/// App 内更新「只给 GitHub 域名读系统 HTTP 代理」的纯逻辑约束（2026-12-20 选项 A）。
///
/// 为什么单测这个：`findProxy` 返回错一个字符串，要么整个业务请求都被带去代理
/// （中继/本机服务连不上），要么更新又回到裸连。这里把域名白名单和代理地址规整钉死。
void main() {
  group('GitHub 更新域名白名单', () {
    test('检查更新、发布页和下载 CDN 域名都命中', () {
      for (final host in <String>[
        'api.github.com',
        'github.com',
        'codeload.github.com',
        'objects.githubusercontent.com',
        'release-assets.githubusercontent.com',
        'github-releases.githubusercontent.com',
        'API.GitHub.COM',
      ]) {
        expect(HttpClientHelper.isGitHubUpdateHost(host), isTrue, reason: host);
      }
    });

    test('非 GitHub 域名不命中（含仿冒后缀）', () {
      for (final host in <String>[
        '104.168.30.71',
        '127.0.0.1',
        'localhost',
        'api.deepseek.com',
        'notgithub.com',
        'github.com.evil.example',
        'evilgithubusercontent.com',
      ]) {
        expect(HttpClientHelper.isGitHubUpdateHost(host), isFalse, reason: host);
      }
    });
  });

  group('findProxy 指令', () {
    test('有代理时只有 GitHub 域名返回 PROXY，其余仍 DIRECT', () {
      const proxy = '127.0.0.1:7890';
      expect(
        HttpClientHelper.proxyDirectiveFor(Uri.parse('https://api.github.com/repos/a/b/releases/latest'), proxy),
        'PROXY $proxy',
      );
      expect(
        HttpClientHelper.proxyDirectiveFor(Uri.parse('https://github.com/a/b/releases/download/1/x.apk'), proxy),
        'PROXY $proxy',
      );
      expect(
        HttpClientHelper.proxyDirectiveFor(Uri.parse('https://release-assets.githubusercontent.com/foo'), proxy),
        'PROXY $proxy',
      );
      expect(
        HttpClientHelper.proxyDirectiveFor(Uri.parse('http://104.168.30.71:16000/api/health'), proxy),
        'DIRECT',
      );
      expect(
        HttpClientHelper.proxyDirectiveFor(Uri.parse('http://127.0.0.1:3080/'), proxy),
        'DIRECT',
      );
    });

    test('没代理时 GitHub 也 DIRECT（回落路径）', () {
      expect(
        HttpClientHelper.proxyDirectiveFor(Uri.parse('https://api.github.com/'), null),
        'DIRECT',
      );
      expect(
        HttpClientHelper.proxyDirectiveFor(Uri.parse('https://github.com/'), ''),
        'DIRECT',
      );
    });
  });

  group('代理地址规整', () {
    test('接受 host:port 与带协议/路径的写法', () {
      expect(HttpClientHelper.normalizeProxyAddress(' 127.0.0.1:7890 '), '127.0.0.1:7890');
      expect(HttpClientHelper.normalizeProxyAddress('http://127.0.0.1:7890/'), '127.0.0.1:7890');
      expect(HttpClientHelper.normalizeProxyAddress('https://192.168.2.101:8443'), '192.168.2.101:8443');
    });

    test('空值、系统占位、缺端口、非法端口一律按直连', () {
      for (final raw in <String?>[
        null,
        '',
        '   ',
        'null',
        'DIRECT',
        'default',
        ':0',
        '127.0.0.1',
        '127.0.0.1:0',
        '127.0.0.1:70000',
        '127.0.0.1:abc',
        'bad host:7890',
      ]) {
        expect(HttpClientHelper.normalizeProxyAddress(raw), isNull, reason: '$raw');
      }
    });
  });
}

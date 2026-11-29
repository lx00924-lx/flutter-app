import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/modules/module_registry.dart';

/// 模块注册表的约束测试。
///
/// 为什么要测这个：注册表是主界面唯一的组合根，它出错的形状很隐蔽 ——
///
/// - **id 重复**：`moduleById` 返回第一个匹配项，第二个模块点了会进**第一个**的页面。
///   界面上没报错，只是「点音乐结果进了会话」，而且只有点的时候才发现。
/// - **id 为空**：`openModule` 会打一行 debugPrint 就返回，表现成「点一下没反应」。
/// - **title/subtitle 为空**：卡片上留一块空白，看着像没加载出来。
/// - **网格里一个模块都没有**：主界面变成全白，用户会以为 App 挂了。
/// - **`showInGrid == false` 的模块跑去网格里**：调试页会被暴露给普通使用。
///
/// 这些都是「加了新模块之后才暴露」的问题，靠人眼 review 那一个 const 列表
/// 很容易漏。测试里逐条钉住。
void main() {
  group('appModules 清单约束', () {
    test('id 不重复', () {
      final ids = appModules.map((m) => m.id).toList();
      final dup = <String>[];
      final seen = <String>{};
      for (final id in ids) {
        if (!seen.add(id)) dup.add(id);
      }
      expect(dup, isEmpty, reason: '重复的 id 会让 moduleById 跳错页：$dup');
    });

    test('id 非空且不含空白（id 会被当稳定标识长期保留）', () {
      for (final m in appModules) {
        expect(m.id.trim(), isNotEmpty);
        expect(m.id, equals(m.id.trim()), reason: 'id 前后有空格会永远匹配不上');
      }
    });

    test('title 和 subtitle 都不为空（否则卡片上留白）', () {
      for (final m in appModules) {
        expect(m.title.trim(), isNotEmpty, reason: '模块 ${m.id} 没有标题');
        expect(m.subtitle.trim(), isNotEmpty, reason: '模块 ${m.id} 没有副标题');
      }
    });

    test('网格里至少有一个模块（否则主界面全白）', () {
      final inGrid = appModules.where((m) => m.showInGrid).toList();
      expect(inGrid, isNotEmpty);
    });

    test('第一个进网格的模块是对话（用户每天用得最多，排第一）', () {
      final first = appModules.firstWhere((m) => m.showInGrid);
      expect(first.id, 'chat');
    });

    test('每个模块都有 builder（不能是空页面）', () {
      for (final m in appModules) {
        expect(m.builder, isNotNull, reason: '模块 ${m.id} 的 builder 为空');
      }
    });

    test('音乐模块在网格里（用户 2026-11-29 要求从抽屉挪到主界面）', () {
      final music = moduleById('music');
      expect(music, isNotNull, reason: '音乐模块丢了');
      expect(music!.showInGrid, isTrue, reason: '音乐必须在主界面网格里');
    });

    test('日志模块不在网格里（调试入口不暴露）', () {
      final logs = moduleById('logs');
      expect(logs, isNotNull);
      expect(logs!.showInGrid, isFalse);
    });
  });

  group('moduleById', () {
    test('取得到已注册的 id', () {
      expect(moduleById('chat')?.title, '对话');
      expect(moduleById('music')?.title, '音乐');
      expect(moduleById('sessions')?.title, '会话');
      expect(moduleById('settings')?.title, '设置');
      expect(moduleById('logs')?.title, '日志');
    });

    test('未注册的 id 返回 null，不抛异常', () {
      // 界面层不该因为一个 id 拼错就崩。
      expect(moduleById('nope'), isNull);
      expect(moduleById(''), isNull);
      expect(moduleById('MUSIC'), isNull, reason: '大小写敏感，别悄悄变成另一个模块');
    });

    test('大小写与前后空格都不会被"宽容"匹配', () {
      // 宽容匹配看起来友好，实际会让「id 拼错」这件事更晚才被发现。
      expect(moduleById(' music '), isNull);
    });
  });
}

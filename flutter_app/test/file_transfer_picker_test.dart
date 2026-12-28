import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/screens/file_transfer_screen.dart';

/// 内置文件选择器（Android 兜底）的纯路径/排序工具测试。
void main() {
  group('内置文件选择器路径工具', () {
    test('pickerBaseName 兼容 / 与 \\ 及末尾分隔符', () {
      expect(pickerBaseName('/storage/emulated/0/Download/a.txt'), 'a.txt');
      expect(pickerBaseName(r'C:\Users\x\b.jpg'), 'b.jpg');
      expect(pickerBaseName('/storage/emulated/0/Download/'), 'Download');
      expect(pickerBaseName('a.txt'), 'a.txt');
    });

    test('pickerJoinPath 按分隔符拼接', () {
      expect(
        pickerJoinPath('/storage/emulated/0', 'Download', separator: '/'),
        '/storage/emulated/0/Download',
      );
      expect(
        pickerJoinPath('/storage/emulated/0/', 'Download', separator: '/'),
        '/storage/emulated/0/Download',
      );
      expect(pickerJoinPath('/', 'Download', separator: '/'), '/Download');
      expect(pickerJoinPath('', 'a.txt', separator: '/'), 'a.txt');
      expect(pickerJoinPath(r'C:\tmp', 'a.txt', separator: r'\'), r'C:\tmp\a.txt');
    });

    test('pickerParentPath 返回上级 / 根目录不变', () {
      expect(
        pickerParentPath('/storage/emulated/0', separator: '/'),
        '/storage/emulated',
      );
      expect(
        pickerParentPath('/storage/emulated/0/', separator: '/'),
        '/storage/emulated',
      );
      expect(pickerParentPath('/storage', separator: '/'), '/');
      expect(pickerParentPath('/', separator: '/'), '/');
      expect(pickerParentPath('', separator: '/'), '/');
    });

    test('sortPickerEntries 目录在前、同类按名称忽略大小写', () {
      final entries = [
        PickerEntry(path: '/b.txt', name: 'b.txt', isDirectory: false, size: 10),
        PickerEntry(path: '/zdir', name: 'Zdir', isDirectory: true, size: 0),
        PickerEntry(path: '/A.txt', name: 'A.txt', isDirectory: false, size: 20),
        PickerEntry(path: '/adir', name: 'adir', isDirectory: true, size: 0),
      ];
      final sorted = sortPickerEntries(entries);
      expect(
        sorted.map((e) => e.name).toList(),
        ['adir', 'Zdir', 'A.txt', 'b.txt'],
      );
    });

    test('快捷入口覆盖 Download/Documents/Pictures/DCIM', () {
      expect(
        kAndroidPickerShortcuts.map((s) => s.label).toList(),
        ['Download', 'Documents', 'Pictures', 'DCIM'],
      );
      expect(
        kAndroidPickerShortcuts.map((s) => s.path).toList(),
        [
          '/storage/emulated/0/Download',
          '/storage/emulated/0/Documents',
          '/storage/emulated/0/Pictures',
          '/storage/emulated/0/DCIM',
        ],
      );
    });

    test('pickerFileIcon 按扩展名给图标', () {
      expect(pickerFileIcon('a.JPG'), Icons.image_outlined);
      expect(pickerFileIcon('a.apk'), Icons.android);
      expect(pickerFileIcon('a.bin'), Icons.insert_drive_file_outlined);
    });
  });
}

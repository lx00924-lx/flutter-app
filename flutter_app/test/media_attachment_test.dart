import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:lxai_app/utils/image_picker_helper.dart';

void main() {
  final mediaId = 'a' * 64;
  final thumb = 'data:image/jpeg;base64,${base64Encode([1, 2, 3, 4])}';

  group('#17 附件串 mediaId 片段', () {
    test('带 #localPath 和 #mediaId 时路径不会把 mediaId 吞进去', () {
      final att = '$thumb#localPath=${Uri.encodeComponent(r'C:\data\images\raw_1.jpg')}#mediaId=$mediaId';
      expect(
        ImagePickerHelper.extractLocalPathFromAttachment(att),
        r'C:\data\images\raw_1.jpg',
      );
      expect(ImagePickerHelper.extractMediaIdFromAttachment(att), mediaId);
    });

    test('decodeBase64Image 能剥掉任意 # 片段', () {
      final att = '$thumb#localPath=${Uri.encodeComponent('/tmp/a b.jpg')}#mediaId=$mediaId';
      expect(ImagePickerHelper.decodeBase64Image(att), [1, 2, 3, 4]);
    });

    test('旧格式（只有 localPath）不受影响', () {
      final att = '$thumb#localPath=${Uri.encodeComponent('/tmp/old.jpg')}';
      expect(ImagePickerHelper.extractLocalPathFromAttachment(att), '/tmp/old.jpg');
      expect(ImagePickerHelper.extractMediaIdFromAttachment(att), isNull);
      expect(ImagePickerHelper.decodeBase64Image(att), [1, 2, 3, 4]);
    });

    test('没有 localPath 只有 mediaId 也能取出 id', () {
      final att = '$thumb#mediaId=$mediaId';
      expect(ImagePickerHelper.extractLocalPathFromAttachment(att), isNull);
      expect(ImagePickerHelper.extractMediaIdFromAttachment(att), mediaId);
      expect(ImagePickerHelper.decodeBase64Image(att), [1, 2, 3, 4]);
    });

    test('appendMediaIdToAttachment 追加一次且幂等', () {
      final base = '$thumb#localPath=${Uri.encodeComponent('/tmp/x.jpg')}';
      final once = ImagePickerHelper.appendMediaIdToAttachment(base, mediaId);
      expect(once.endsWith('#mediaId=$mediaId'), isTrue);
      expect(ImagePickerHelper.appendMediaIdToAttachment(once, mediaId), once);
    });

    test('非 64 位 hex 的 mediaId 不认', () {
      expect(ImagePickerHelper.extractMediaIdFromAttachment('$thumb#mediaId=abc123'), isNull);
    });
  });
}

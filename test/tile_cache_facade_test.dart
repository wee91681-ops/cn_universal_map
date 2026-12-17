import 'dart:io';

import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('CnUniversalMap tile cache size & cleanup', () {
    late Directory tempRoot;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp(
        'cn_universal_map_cache_test_',
      );
    });

    tearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
      CnUniversalMap.resetForTesting();
    });

    test('getTileCacheSizeBytes 统计默认与额外遗留缓存目录总字节数', () async {
      final defaultDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${CnUniversalMap.defaultTileCacheKey}',
      );
      final legacyDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}legacy_tiles_cache',
      );
      final nestedDir = Directory(
        '${defaultDir.path}${Platform.pathSeparator}sub',
      );
      await nestedDir.create(recursive: true);
      await legacyDir.create(recursive: true);

      await File('${defaultDir.path}${Platform.pathSeparator}a.bin')
          .writeAsBytes(List<int>.filled(100, 1));
      await File('${nestedDir.path}${Platform.pathSeparator}b.bin')
          .writeAsBytes(List<int>.filled(250, 2));
      await File('${legacyDir.path}${Platform.pathSeparator}c.bin')
          .writeAsBytes(List<int>.filled(50, 3));

      final defaultOnlyBytes = await CnUniversalMap.getTileCacheSizeBytes(
        tempDirOverride: tempRoot,
      );
      expect(defaultOnlyBytes, 350);

      final combinedBytes = await CnUniversalMap.getTileCacheSizeBytes(
        extraCacheKeys: const ['legacy_tiles_cache', 'non_existent_dir', ''],
        tempDirOverride: tempRoot,
      );
      expect(combinedBytes, 400);
    });

    test('clearExtraTileCacheDirs 清理指定遗留目录', () async {
      final legacyDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}legacy_tiles_cache',
      );
      await legacyDir.create(recursive: true);
      await File('${legacyDir.path}${Platform.pathSeparator}old.bin')
          .writeAsBytes(List<int>.filled(64, 9));

      await CnUniversalMap.clearExtraTileCacheDirs(
        const ['legacy_tiles_cache'],
        tempDirOverride: tempRoot,
      );

      expect(await legacyDir.exists(), isFalse);
      final bytes = await CnUniversalMap.getTileCacheSizeBytes(
        extraCacheKeys: const ['legacy_tiles_cache'],
        tempDirOverride: tempRoot,
      );
      expect(bytes, 0);
    });
  });
}

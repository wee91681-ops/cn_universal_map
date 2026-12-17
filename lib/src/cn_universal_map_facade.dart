import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'adapters/cached_tile_provider.dart';
import 'config/map_plugin_config.dart';

/// `cn_universal_map` 插件全局配置与隐私合规门面。
///
/// 用于在 App 启动阶段集中注入全局配置，以及向未来接入的国内商业原生 SDK
/// （高德/腾讯地图）统一同步《隐私政策》展示与用户同意状态。
class CnUniversalMap {
  CnUniversalMap._();

  static bool _privacyShown = false;
  static bool _privacyAgreed = false;
  static MapPluginConfig _config = const MapPluginConfig();

  /// 当前全局配置。
  static MapPluginConfig get config => _config;

  /// 是否已向用户展示隐私政策。
  static bool get isPrivacyShown => _privacyShown;

  /// 用户是否已同意隐私政策。
  static bool get isPrivacyAgreed => _privacyShown && _privacyAgreed;

  /// 配置插件全局默认参数（日志回调、默认瓦片源、降级策略、API Key 等）。
  static void configure(MapPluginConfig config) {
    _config = config;
  }

  /// 插件内置默认瓦片磁盘缓存目录标识（位于系统临时目录下）。
  static String get defaultTileCacheKey => CachedTileProvider.defaultCacheKey;

  /// 统计当前瓦片缓存目录（及可选 [extraCacheKeys] 遗留目录）的总磁盘占用字节数。
  ///
  /// [tempDirOverride] 仅供单元测试注入临时目录，生产环境默认使用系统临时目录。
  static Future<int> getTileCacheSizeBytes({
    Iterable<String> extraCacheKeys = const <String>[],
    Directory? tempDirOverride,
  }) async {
    final baseDir = tempDirOverride ?? await getTemporaryDirectory();
    final keys = <String>{
      defaultTileCacheKey,
      ...extraCacheKeys.where((k) => k.isNotEmpty),
    };
    int totalBytes = 0;
    for (final key in keys) {
      final cacheDir = Directory(
        '${baseDir.path}${Platform.pathSeparator}$key',
      );
      if (!await cacheDir.exists()) continue;
      await for (final entity in cacheDir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is File) {
          try {
            totalBytes += await entity.length();
          } catch (e) {
            log(
              MapLogLevel.debug,
              '[CnUniversalMap] 读取缓存文件大小失败，已跳过: ${entity.path}',
              e,
            );
          }
        }
      }
    }
    return totalBytes;
  }

  /// 清理指定的额外/遗留瓦片缓存目录（位于系统临时目录下）。
  static Future<void> clearExtraTileCacheDirs(
    Iterable<String> extraCacheKeys, {
    Directory? tempDirOverride,
  }) async {
    final validKeys = extraCacheKeys.where((k) => k.isNotEmpty).toSet();
    if (validKeys.isEmpty) return;
    final baseDir = tempDirOverride ?? await getTemporaryDirectory();
    for (final key in validKeys) {
      final dir = Directory('${baseDir.path}${Platform.pathSeparator}$key');
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    }
  }

  /// 清空当前生效的地图瓦片磁盘缓存（优先清理自定义 `cacheManager`，否则清理插件默认缓存）。
  ///
  /// 如宿主存在历史遗留缓存目录，可通过 [extraCacheKeys] 一并清理。
  static Future<void> clearTileCache({
    Iterable<String> extraCacheKeys = const <String>[],
    Directory? tempDirOverride,
  }) async {
    final manager = _config.defaultTileSource?.cacheManager ??
        CachedTileProvider.sharedDefaultCacheManager;
    await manager.emptyCache();
    await clearExtraTileCacheDirs(
      extraCacheKeys,
      tempDirOverride: tempDirOverride,
    );
  }

  /// 同步国内个保法隐私合规状态。
  ///
  /// 一期（Apple MapKit / flutter_map 瓦片）仅记录合规状态；
  /// 后续 Android 接入高德/腾讯原生 SDK 时将由此入口前置驱动原生合规接口。
  static Future<void> setPrivacyAgreed({
    required bool isShow,
    required bool isAgreed,
  }) async {
    _privacyShown = isShow;
    _privacyAgreed = isAgreed;
    log(
      MapLogLevel.info,
      '[CnUniversalMap] 隐私合规状态已同步: isShow=$isShow, isAgreed=$isAgreed',
    );
  }

  /// 内部统一日志入口（优先走宿主注入回调，Debug 模式回退 `debugPrint`）。
  static void log(
    MapLogLevel level,
    String message, [
    Object? error,
    StackTrace? stackTrace,
  ]) {
    final callback = _config.logger;
    if (callback != null) {
      callback(level, message, error, stackTrace);
      return;
    }
    if (kDebugMode && level != MapLogLevel.debug) {
      debugPrint(
        error != null ? '$message | error=$error' : message,
      );
    }
  }

  /// 仅供单元测试重置静态状态。
  @visibleForTesting
  static void resetForTesting() {
    _privacyShown = false;
    _privacyAgreed = false;
    _config = const MapPluginConfig();
  }
}

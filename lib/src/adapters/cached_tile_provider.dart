import 'dart:async';
import 'dart:io' show File;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_map/flutter_map.dart';

import '../cn_universal_map_facade.dart';
import '../config/map_plugin_config.dart';

/// 基于 `flutter_cache_manager` 的纯轻量离线瓦片提供器（零 `cached_network_image` 依赖）。
///
/// 注意：`dispose()` 不会关闭外部传入或全局共享的 [BaseCacheManager]，因此安全支持
/// `TileLayer` 图层热切换与多图层（底图 + 注记层）独立挂载。
class CachedTileProvider extends TileProvider {
  /// 插件内置瓦片离线缓存目录/数据库标识。
  static const String defaultCacheKey = 'cn_universal_map_tiles_v1';
  static BaseCacheManager? _sharedDefaultCacheManager;

  /// 插件内置懒加载共享瓦片磁盘缓存单例（保留 30 天，上限 6000 张瓦片）。
  static BaseCacheManager get sharedDefaultCacheManager {
    return _sharedDefaultCacheManager ??= CacheManager(
      Config(
        defaultCacheKey,
        stalePeriod: const Duration(days: 30),
        maxNrOfCacheObjects: 6000,
      ),
    );
  }

  final BaseCacheManager cacheManager;
  final Map<String, String> customHeaders;

  CachedTileProvider({
    BaseCacheManager? cacheManager,
    Map<String, String> headers = const {},
  })  : cacheManager = cacheManager ?? sharedDefaultCacheManager,
        customHeaders = Map<String, String>.unmodifiable(headers),
        super(headers: Map<String, String>.of(headers));

  @override
  bool get supportsCancelLoading => true;

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    final url = getTileUrl(coordinates, options);
    return _CachedTileImageProvider(
      url: url,
      cacheManager: cacheManager,
      headers: customHeaders,
    );
  }

  @override
  ImageProvider getImageWithCancelLoadingSupport(
    TileCoordinates coordinates,
    TileLayer options,
    Future<void> cancelLoading,
  ) {
    final url = getTileUrl(coordinates, options);
    return _CachedTileImageProvider(
      url: url,
      cacheManager: cacheManager,
      headers: customHeaders,
      cancelLoading: cancelLoading,
    );
  }
}

/// 保护外部注入的 [TileProvider]（如 `tileProviderOverride`）在 `TileLayer` 重建或
/// 双图层挂载时不被 `TileLayerState.dispose()` 提前关闭内部 `HttpClient`。
class NonDisposingTileProviderProxy extends TileProvider {
  final TileProvider delegate;

  NonDisposingTileProviderProxy(this.delegate)
      : super(headers: Map<String, String>.of(delegate.headers));

  @override
  bool get supportsCancelLoading => delegate.supportsCancelLoading;

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) =>
      delegate.getImage(coordinates, options);

  @override
  ImageProvider getImageWithCancelLoadingSupport(
    TileCoordinates coordinates,
    TileLayer options,
    Future<void> cancelLoading,
  ) =>
      delegate.getImageWithCancelLoadingSupport(
        coordinates,
        options,
        cancelLoading,
      );

  @override
  void dispose() {
    // 宿主通过 tileProviderOverride 显式注入的实例由宿主自身管理生命周期。
  }
}

@immutable
class _CachedTileImageProvider
    extends ImageProvider<_CachedTileImageProvider> {
  final String url;
  final BaseCacheManager cacheManager;
  final Map<String, String> headers;
  final Future<void>? cancelLoading;

  const _CachedTileImageProvider({
    required this.url,
    required this.cacheManager,
    required this.headers,
    this.cancelLoading,
  });

  @override
  Future<_CachedTileImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<_CachedTileImageProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    _CachedTileImageProvider key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: 1.0,
      debugLabel: key.url,
      informationCollector: () => <DiagnosticsNode>[
        DiagnosticsProperty<ImageProvider>('Image provider', this),
        DiagnosticsProperty<String>('URL', key.url),
      ],
    );
  }

  Future<ui.Codec> _decodeTransparentAndEvict(
    _CachedTileImageProvider key,
    ImageDecoderCallback decode,
  ) async {
    scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(key));
    final buffer = await ui.ImmutableBuffer.fromUint8List(
      TileProvider.transparentImage,
    );
    return decode(buffer);
  }

  Future<ui.Codec> _loadAsync(
    _CachedTileImageProvider key,
    ImageDecoderCallback decode,
  ) async {
    var cancelled = false;
    var hasCachedFile = false;
    try {
      final fileFuture = key.cacheManager.getSingleFile(
        key.url,
        headers: key.headers,
      );
      final File? file;
      if (key.cancelLoading == null) {
        file = await fileFuture;
      } else {
        final completer = Completer<File?>();
        fileFuture.then(
          (f) {
            if (!completer.isCompleted) completer.complete(f);
          },
          onError: (Object err, StackTrace st) {
            if (!completer.isCompleted) completer.completeError(err, st);
          },
        );
        key.cancelLoading!.then((_) {
          cancelled = true;
          if (!completer.isCompleted) completer.complete(null);
        });
        file = await completer.future;
      }
      if (cancelled || file == null) {
        return await _decodeTransparentAndEvict(key, decode);
      }
      hasCachedFile = true;
      final bytes = await file.readAsBytes();
      if (cancelled) {
        return await _decodeTransparentAndEvict(key, decode);
      }
      if (bytes.isEmpty) {
        throw StateError('Empty tile image bytes for ${key.url}');
      }
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      return await decode(buffer);
    } catch (error, stackTrace) {
      if (cancelled) {
        return _decodeTransparentAndEvict(key, decode);
      }
      if (hasCachedFile) {
        // 清理 0 字节或损坏的磁盘缓存文件，避免 30 天内持续解码失败
        unawaited(
          key.cacheManager.removeFile(key.url).catchError((Object e) {
            CnUniversalMap.log(
              MapLogLevel.debug,
              '[CachedTileProvider] 清理损坏瓦片缓存失败: ${key.url}',
              e,
            );
          }),
        );
      }
      CnUniversalMap.log(
        MapLogLevel.debug,
        '[CachedTileProvider] 瓦片加载失败: ${key.url}',
        error,
        stackTrace,
      );
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is _CachedTileImageProvider &&
        other.url == url &&
        identical(other.cacheManager, cacheManager) &&
        mapEquals(other.headers, headers);
  }

  @override
  int get hashCode => Object.hash(
        url,
        identityHashCode(cacheManager),
        Object.hashAll(
          headers.entries.map((e) => Object.hash(e.key, e.value)),
        ),
      );
}

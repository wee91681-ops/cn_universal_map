import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_map/flutter_map.dart' show TileProvider;

/// 地图引擎偏好设置。
enum MapEnginePreference {
  /// 自动选择最优引擎：iOS -> AppleMapKit，Android / 其他 / 测试 -> TileMap。
  auto,

  /// 强制降级使用纯 Dart 瓦片引擎（排障、灰度回退或单元测试）。
  tileOnly,
}

/// 瓦片底图所属坐标系。
enum TileCoordSystem {
  wgs84,
  gcj02,
  bd09,
}

/// 预留给未来 Android 商业原生矢量 SDK（高德/腾讯/MapLibre）的渲染载体模式。
enum AndroidMapSurfaceMode {
  /// TextureView 模式：与半屏抽屉、折叠屏兼容更好，无穿透黑块。
  textureView,

  /// SurfaceView 模式：性能极限更高，但需宿主注意叠层避让。
  surfaceView,
}

/// 插件日志级别。
enum MapLogLevel { debug, info, warning, error }

/// 可选外部日志回调（彻底解耦宿主日志单例）。
typedef MapLogCallback = void Function(
  MapLogLevel level,
  String message, [
  Object? error,
  StackTrace? stackTrace,
]);

/// 预留给未来多端商业 SDK 的密钥配置。
@immutable
class MapApiKeys {
  final String? amapAndroidKey;
  final String? amapIosKey;
  final String? tencentAndroidKey;
  final String? tencentIosKey;

  const MapApiKeys({
    this.amapAndroidKey,
    this.amapIosKey,
    this.tencentAndroidKey,
    this.tencentIosKey,
  });
}

/// 瓦片底图源配置（支持响应式热更新）。
@immutable
class TileSourceConfig {
  /// 标准底图瓦片 URL 模板。
  final String baseUrlTemplate;

  /// 可选注记层瓦片 URL 模板（例如天地图 `cva_w`）。
  final String? annotationUrlTemplate;

  /// 可选卫星影像底图瓦片 URL 模板（配置后 `MapCapabilities.supportsSatellite` 为 `true`）。
  final String? satelliteUrlTemplate;

  /// 子域名列表（如天地图 `['0'..'7']`）。
  final List<String> subdomains;

  /// 底图瓦片所使用的坐标系。
  final TileCoordSystem coordSystem;

  /// User-Agent 包名标识。
  final String userAgentPackageName;

  /// 自定义 HTTP 请求头（如 Referer / User-Agent）。
  final Map<String, String> headers;

  /// 可选外部离线缓存管理器（不传时按需使用默认内存/磁盘缓存）。
  final BaseCacheManager? cacheManager;

  /// 可选自定义 `TileProvider`（便于宿主或测试完全接管瓦片加载）。
  final TileProvider? tileProviderOverride;

  /// 底图瓦片源支持的最高原生缩放级别（默认 `18`）。
  ///
  /// 当相机缩放超过此级别（如导航跟车 `18.0~18.5`）时，引擎自动拉伸该级瓦片渲染，杜绝 404 灰块破图。
  final int maxNativeZoom;

  /// 瓦片源是否采用 TMS 反向 Y 轴编码（如腾讯栅格瓦片 `2^z - 1 - y`）。
  final bool isTms;

  const TileSourceConfig({
    required this.baseUrlTemplate,
    this.annotationUrlTemplate,
    this.satelliteUrlTemplate,
    this.subdomains = const [],
    this.coordSystem = TileCoordSystem.gcj02,
    this.userAgentPackageName = 'cn.universal.map',
    this.headers = const {},
    this.cacheManager,
    this.tileProviderOverride,
    this.maxNativeZoom = 18,
    this.isTms = false,
  });

  /// 默认高德标准栅格瓦片配置（GCJ-02，四子节点并发 + 高清 2x + 可选卫星层）。
  factory TileSourceConfig.amapDefault({
    String userAgentPackageName = 'cn.universal.map',
    Map<String, String> headers = const {},
    BaseCacheManager? cacheManager,
    TileProvider? tileProviderOverride,
    int maxNativeZoom = 18,
    bool enableSatellite = true,
  }) {
    return TileSourceConfig(
      baseUrlTemplate:
          'https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=2&style=7&x={x}&y={y}&z={z}',
      satelliteUrlTemplate: enableSatellite
          ? 'https://webst0{s}.is.autonavi.com/appmaptile?style=6&x={x}&y={y}&z={z}'
          : null,
      subdomains: const ['1', '2', '3', '4'],
      coordSystem: TileCoordSystem.gcj02,
      userAgentPackageName: userAgentPackageName,
      headers: headers,
      cacheManager: cacheManager,
      tileProviderOverride: tileProviderOverride,
      maxNativeZoom: maxNativeZoom,
    );
  }

  /// 天地图标准 WMTS 瓦片配置（WGS-84，含矢量注记层与卫星影像层）。
  ///
  /// 若 [apiKey] 为空，自动回退至 [TileSourceConfig.amapDefault] 以防持续 403。
  factory TileSourceConfig.tianditu({
    required String apiKey,
    String userAgentPackageName = 'cn.universal.map',
    Map<String, String> headers = const {},
    BaseCacheManager? cacheManager,
    TileProvider? tileProviderOverride,
    int maxNativeZoom = 18,
  }) {
    final trimmedKey = apiKey.trim();
    if (trimmedKey.isEmpty) {
      return TileSourceConfig.amapDefault(
        userAgentPackageName: userAgentPackageName,
        cacheManager: cacheManager,
        tileProviderOverride: tileProviderOverride,
        maxNativeZoom: maxNativeZoom,
      );
    }
    return TileSourceConfig(
      baseUrlTemplate:
          'https://t{s}.tianditu.gov.cn/vec_w/wmts?SERVICE=WMTS&REQUEST=GetTile&VERSION=1.0.0&LAYER=vec&STYLE=default&TILEMATRIXSET=w&FORMAT=tiles&TILEMATRIX={z}&TILEROW={y}&TILECOL={x}&tk=$trimmedKey',
      satelliteUrlTemplate:
          'https://t{s}.tianditu.gov.cn/img_w/wmts?SERVICE=WMTS&REQUEST=GetTile&VERSION=1.0.0&LAYER=img&STYLE=default&TILEMATRIXSET=w&FORMAT=tiles&TILEMATRIX={z}&TILEROW={y}&TILECOL={x}&tk=$trimmedKey',
      annotationUrlTemplate:
          'https://t{s}.tianditu.gov.cn/cva_w/wmts?SERVICE=WMTS&REQUEST=GetTile&VERSION=1.0.0&LAYER=cva&STYLE=default&TILEMATRIXSET=w&FORMAT=tiles&TILEMATRIX={z}&TILEROW={y}&TILECOL={x}&tk=$trimmedKey',
      subdomains: const ['0', '1', '2', '3', '4', '5', '6', '7'],
      coordSystem: TileCoordSystem.wgs84,
      userAgentPackageName: userAgentPackageName,
      headers: headers,
      cacheManager: cacheManager,
      tileProviderOverride: tileProviderOverride,
      maxNativeZoom: maxNativeZoom,
    );
  }

  /// 腾讯标准栅格瓦片配置（GCJ-02，TMS 反向 Y 轴编码）。
  factory TileSourceConfig.tencent({
    String userAgentPackageName = 'cn.universal.map',
    Map<String, String> headers = const {},
    BaseCacheManager? cacheManager,
    TileProvider? tileProviderOverride,
    int maxNativeZoom = 18,
  }) {
    return TileSourceConfig(
      baseUrlTemplate:
          'https://rt{s}.map.gtimg.com/tile?z={z}&x={x}&y={y}&type=vector&styleid=0',
      subdomains: const ['0', '1', '2', '3'],
      coordSystem: TileCoordSystem.gcj02,
      userAgentPackageName: userAgentPackageName,
      headers: headers,
      cacheManager: cacheManager,
      tileProviderOverride: tileProviderOverride,
      maxNativeZoom: maxNativeZoom,
      isTms: true,
    );
  }

  bool get supportsSatellite =>
      satelliteUrlTemplate != null && satelliteUrlTemplate!.isNotEmpty;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TileSourceConfig &&
        other.baseUrlTemplate == baseUrlTemplate &&
        other.annotationUrlTemplate == annotationUrlTemplate &&
        other.satelliteUrlTemplate == satelliteUrlTemplate &&
        listEquals(other.subdomains, subdomains) &&
        other.coordSystem == coordSystem &&
        other.userAgentPackageName == userAgentPackageName &&
        mapEquals(other.headers, headers) &&
        identical(other.cacheManager, cacheManager) &&
        identical(other.tileProviderOverride, tileProviderOverride) &&
        other.maxNativeZoom == maxNativeZoom &&
        other.isTms == isTms;
  }

  @override
  int get hashCode => Object.hash(
        baseUrlTemplate,
        annotationUrlTemplate,
        satelliteUrlTemplate,
        Object.hashAll(subdomains),
        coordSystem,
        userAgentPackageName,
        Object.hashAll(headers.entries.map((e) => Object.hash(e.key, e.value))),
        identityHashCode(cacheManager),
        identityHashCode(tileProviderOverride),
        maxNativeZoom,
        isTms,
      );
}

/// 插件全局配置。
@immutable
class MapPluginConfig {
  final MapEnginePreference enginePreference;
  final TileSourceConfig? defaultTileSource;
  final AndroidMapSurfaceMode androidSurfaceMode;
  final MapApiKeys apiKeys;
  final MapLogCallback? logger;

  /// 是否在 Debug 模式检测异常坐标（如 `(0, 0)` 或越界）并输出告警。
  final bool enableDebugCoordGuard;

  const MapPluginConfig({
    this.enginePreference = MapEnginePreference.auto,
    this.defaultTileSource,
    this.androidSurfaceMode = AndroidMapSurfaceMode.textureView,
    this.apiKeys = const MapApiKeys(),
    this.logger,
    this.enableDebugCoordGuard = true,
  });
}

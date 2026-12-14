import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../coord/coord_transform.dart';
import '../types/map_types.dart';

/// 支持跳转的外部地图服务商枚举。
enum ExternalMapProvider {
  appleMaps('apple', '苹果地图'),
  amap('amap', '高德地图'),
  baidu('baidu', '百度地图'),
  tencent('tencent', '腾讯地图'),
  systemGeo('geo', '系统地图');

  final String id;
  final String displayName;

  const ExternalMapProvider(this.id, this.displayName);

  static ExternalMapProvider? fromId(String id) {
    for (final item in ExternalMapProvider.values) {
      if (item.id == id) return item;
    }
    return null;
  }
}

/// 外部地图导航出行方式。
enum ExternalNavTravelMode {
  driving,
  walking,
  cycling,
  transit,
}

/// 外部地图逃生舱跳转器。
///
/// 核心坐标安全保证：
/// - 对外统一接收 **WGS-84** 经纬度；
/// - 内部统一经 [CoordTransform.wgs84ToGcj02] 转换一次（中国内地及海南岛输出 GCJ-02，港澳台及海外保持 WGS-84）；
/// - 高德强制 `dev=0`、百度强制 `coord_type=gcj02`、腾讯强制携带非空 `referer`，彻底消灭 500m 二次偏移与参数报错。
class ExternalMapLauncher {
  static const String defaultChannelName = 'cn_universal_map/external_nav';

  final MethodChannel _channel;

  ExternalMapLauncher({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(defaultChannelName);

  /// 查询当前设备已安装且可拉起的外部地图列表。
  ///
  /// - Android 11+ (API 30–35)：插件内置 `<queries>` 自动合并，宿主无需额外改 `AndroidManifest.xml`。
  /// - iOS：宿主需在 `Info.plist` 的 `LSApplicationQueriesSchemes` 中声明 `iosamap`、`baidumap`、`qqmap`（苹果地图始终可用）。
  Future<List<ExternalMapProvider>> getInstalledMaps() async {
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'externalNav#getInstalledMaps',
      );
      if (raw is! List) return const <ExternalMapProvider>[];
      final result = <ExternalMapProvider>[];
      for (final item in raw) {
        if (item is String) {
          final parsed = ExternalMapProvider.fromId(item);
          if (parsed != null && !result.contains(parsed)) {
            result.add(parsed);
          }
        }
      }
      return List<ExternalMapProvider>.unmodifiable(result);
    } on MissingPluginException {
      return const <ExternalMapProvider>[];
    } on PlatformException {
      return const <ExternalMapProvider>[];
    }
  }

  /// 一键拉起指定外部地图 App 发起路线导航（所有出入参严格为 **WGS-84**）。
  Future<bool> launchNavigation({
    required ExternalMapProvider provider,
    required LatLng destination,
    String? destinationName,
    LatLng? origin,
    String? originName,
    ExternalNavTravelMode mode = ExternalNavTravelMode.driving,
    String appReferer = 'cn_universal_map',
  }) async {
    final safeDest = CoordTransform.wgs84ToGcj02(destination);
    final safeOrigin =
        origin != null ? CoordTransform.wgs84ToGcj02(origin) : null;
    final cleanReferer =
        appReferer.trim().isEmpty ? 'cn_universal_map' : appReferer.trim();
    final cleanDestName =
        (destinationName == null || destinationName.trim().isEmpty)
            ? '目的地'
            : destinationName.trim();
    final cleanOriginName =
        (originName != null && originName.trim().isNotEmpty)
            ? originName.trim()
            : null;

    final schemeUri = buildProviderSchemeUri(
      provider: provider,
      gcjDestination: safeDest,
      destinationName: cleanDestName,
      gcjOrigin: safeOrigin,
      originName: cleanOriginName,
      mode: mode,
      appReferer: cleanReferer,
      isIOS: defaultTargetPlatform == TargetPlatform.iOS,
    );

    try {
      final ok = await _channel.invokeMethod<dynamic>(
        'externalNav#launch',
        <String, dynamic>{
          'provider': provider.id,
          'destLat': safeDest.latitude,
          'destLng': safeDest.longitude,
          'destName': cleanDestName,
          if (safeOrigin != null) 'originLat': safeOrigin.latitude,
          if (safeOrigin != null) 'originLng': safeOrigin.longitude,
          'originName': ?cleanOriginName,
          'mode': mode.name,
          'referer': cleanReferer,
          if (schemeUri != null) 'uri': schemeUri.toString(),
        },
      );
      return (ok as bool?) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 纯函数构造经过纠偏参数加固的各厂商标准 URI（供原生直接打开及单元测试精确断言）。
  static Uri? buildProviderSchemeUri({
    required ExternalMapProvider provider,
    required LatLng gcjDestination,
    required String destinationName,
    LatLng? gcjOrigin,
    String? originName,
    ExternalNavTravelMode mode = ExternalNavTravelMode.driving,
    String appReferer = 'cn_universal_map',
    required bool isIOS,
  }) {
    final dLat = gcjDestination.latitude.toStringAsFixed(6);
    final dLng = gcjDestination.longitude.toStringAsFixed(6);
    final encDestName = Uri.encodeComponent(destinationName);
    final encReferer = Uri.encodeComponent(
      appReferer.trim().isEmpty ? 'cn_universal_map' : appReferer.trim(),
    );

    switch (provider) {
      case ExternalMapProvider.appleMaps:
        return null; // iOS 原生使用 MKMapItem.openInMaps 零浏览器中转直接唤起

      case ExternalMapProvider.amap:
        final t = switch (mode) {
          ExternalNavTravelMode.driving => 0,
          ExternalNavTravelMode.transit => 1,
          ExternalNavTravelMode.walking => 2,
          ExternalNavTravelMode.cycling => 3,
        };
        final prefix =
            isIOS ? 'iosamap://path?' : 'androidamap://route/plan/?';
        final originParams = gcjOrigin != null
            ? '&slat=${gcjOrigin.latitude.toStringAsFixed(6)}'
                '&slon=${gcjOrigin.longitude.toStringAsFixed(6)}'
                '${originName != null ? '&sname=${Uri.encodeComponent(originName)}' : ''}'
            : '';
        return Uri.parse(
          '${prefix}sourceApplication=$encReferer'
          '$originParams'
          '&dlat=$dLat&dlon=$dLng&dname=$encDestName'
          '&dev=0&t=$t',
        );

      case ExternalMapProvider.baidu:
        final bdMode = switch (mode) {
          ExternalNavTravelMode.driving => 'driving',
          ExternalNavTravelMode.walking => 'walking',
          ExternalNavTravelMode.cycling => 'riding',
          ExternalNavTravelMode.transit => 'transit',
        };
        final destVal = Uri.encodeComponent(
          'latlng:$dLat,$dLng|name:$destinationName',
        );
        final originClause = gcjOrigin != null
            ? 'origin=${Uri.encodeComponent('latlng:${gcjOrigin.latitude.toStringAsFixed(6)},${gcjOrigin.longitude.toStringAsFixed(6)}|name:${originName ?? '起点'}')}&'
            : '';
        return Uri.parse(
          'baidumap://map/direction?'
          '${originClause}destination=$destVal'
          '&coord_type=gcj02&mode=$bdMode&src=$encReferer',
        );

      case ExternalMapProvider.tencent:
        final qqType = switch (mode) {
          ExternalNavTravelMode.driving => 'drive',
          ExternalNavTravelMode.walking => 'walk',
          ExternalNavTravelMode.cycling => 'bike',
          ExternalNavTravelMode.transit => 'bus',
        };
        final fromClause = gcjOrigin != null
            ? '&from=${Uri.encodeComponent(originName ?? '我的位置')}'
                '&fromcoord=${gcjOrigin.latitude.toStringAsFixed(6)},${gcjOrigin.longitude.toStringAsFixed(6)}'
            : '';
        return Uri.parse(
          'qqmap://map/routeplan?type=$qqType'
          '$fromClause'
          '&to=$encDestName&tocoord=$dLat,$dLng'
          '&referer=$encReferer',
        );

      case ExternalMapProvider.systemGeo:
        final label = Uri.encodeComponent('$dLat,$dLng($destinationName)');
        return Uri.parse('geo:$dLat,$dLng?q=$label');
    }
  }
}

import 'dart:math' as math;

import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:flutter_test/flutter_test.dart';

/// 球面距离（米），用于校验往返逆算误差。
double _haversineMeters(LatLng a, LatLng b) {
  const earthRadius = 6371000.0;
  final dLat = (b.latitude - a.latitude) * math.pi / 180.0;
  final dLng = (b.longitude - a.longitude) * math.pi / 180.0;
  final lat1 = a.latitude * math.pi / 180.0;
  final lat2 = b.latitude * math.pi / 180.0;
  final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(lat1) *
          math.cos(lat2) *
          math.sin(dLng / 2) *
          math.sin(dLng / 2);
  return 2 * earthRadius * math.atan2(math.sqrt(h), math.sqrt(1 - h));
}

void main() {
  group('CoordTransform GCJ-02 偏移区多城市往返精度与边界判定', () {
    const mainlandCities = <String, LatLng>{
      '北京天安门': LatLng(39.908722, 116.397499),
      '上海陆家嘴': LatLng(31.239666, 121.499809),
      '成都春熙路': LatLng(30.658600, 104.064800),
      '广汉市': LatLng(30.976800, 104.282400),
      '深圳福田': LatLng(22.543099, 114.057868),
      '广州珠江新城': LatLng(23.120049, 113.321206),
      '三亚海棠湾': LatLng(18.362000, 109.740000),
      '海口美兰': LatLng(20.017377, 110.349228),
      '乌鲁木齐': LatLng(43.825592, 87.616848),
      '哈尔滨': LatLng(45.803775, 126.534967),
      '拉萨': LatLng(29.652491, 91.172112),
    };

    test('GCJ-02 偏移区多城市 WGS-84 <-> GCJ-02 往返误差严格 < 0.01m', () {
      for (final entry in mainlandCities.entries) {
        final wgs = entry.value;
        expect(
          CoordTransform.isInChinaMainland(wgs.latitude, wgs.longitude),
          isTrue,
          reason: '${entry.key} 应判定位于 GCJ-02 偏移区内',
        );

        final gcj = CoordTransform.wgs84ToGcj02(wgs);
        // 确认确实施加了数百米级火星偏移
        final shiftMeters = _haversineMeters(wgs, gcj);
        expect(
          shiftMeters,
          greaterThan(50.0),
          reason: '${entry.key} GCJ-02 偏移量过小: $shiftMeters m',
        );

        final restored = CoordTransform.gcj02ToWgs84(gcj);
        final roundTripError = _haversineMeters(wgs, restored);
        expect(
          roundTripError,
          lessThan(0.01),
          reason: '${entry.key} 往返逆算误差超标: $roundTripError m',
        );
      }
    });

    test('GCJ-02 偏移区多城市 WGS-84 <-> BD-09 往返误差 < 1m', () {
      for (final entry in mainlandCities.entries) {
        final wgs = entry.value;
        final bd = CoordTransform.wgs84ToBd09(wgs);
        final restored = CoordTransform.bd09ToWgs84(bd);
        expect(
          _haversineMeters(wgs, restored),
          lessThan(1.0),
          reason: '${entry.key} BD-09 往返误差超标',
        );
      }
    });

    test('港澳台非偏移区及日韩东南亚海外城市零偏移（不被粗糙矩形误伤）', () {
      const nonMainlandCities = <String, LatLng>{
        '台北101': LatLng(25.033964, 121.564468),
        '高雄': LatLng(22.627278, 120.301435),
        '香港中环': LatLng(22.281944, 114.158056),
        '首尔': LatLng(37.566535, 126.977969),
        '东京': LatLng(35.676192, 139.650311),
        '冲绳那霸': LatLng(26.212401, 127.680932),
        '河内': LatLng(21.028511, 105.854164),
        '曼谷': LatLng(13.756331, 100.501765),
        '新加坡': LatLng(1.352083, 103.819836),
        '马尼拉': LatLng(14.599512, 120.984222),
        '纽约': LatLng(40.712776, -74.005974),
      };

      for (final entry in nonMainlandCities.entries) {
        final pt = entry.value;
        expect(
          CoordTransform.isInChinaMainland(pt.latitude, pt.longitude),
          isFalse,
          reason: '${entry.key} 不应误判为 GCJ-02 偏移区',
        );
        expect(CoordTransform.wgs84ToGcj02(pt), equals(pt));
        expect(CoordTransform.gcj02ToWgs84(pt), equals(pt));
        expect(CoordTransform.wgs84ToBd09(pt), equals(pt));
      }
    });

    test('wgs84ToTile 与 tileToWgs84 严格按瓦片源坐标系往返一致', () {
      const chengdu = LatLng(30.6586, 104.0648);
      for (final sys in TileCoordSystem.values) {
        final display = CoordTransform.wgs84ToTile(chengdu, sys);
        final back = CoordTransform.tileToWgs84(display, sys);
        expect(_haversineMeters(chengdu, back), lessThan(1.0));
      }
    });

    test('Debug 异常坐标守卫对 (0, 0) 与越界坐标触发日志告警，合法坐标零告警', () {
      final logs = <String>[];
      CnUniversalMap.configure(
        MapPluginConfig(
          logger: (level, message, [error, stackTrace]) {
            if (level == MapLogLevel.warning) {
              logs.add(message);
            }
          },
        ),
      );
      addTearDown(CnUniversalMap.resetForTesting);

      CoordTransform.wgs84ToGcj02(const LatLng(30.6586, 104.0648));
      expect(logs, isEmpty);

      CoordTransform.wgs84ToGcj02(const LatLng(0.0, 0.0));
      CoordTransform.gcj02ToWgs84(const LatLng(95.0, 200.0));
      expect(logs.length, equals(2));
    });
  });
}

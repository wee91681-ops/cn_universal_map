import 'dart:math';

import 'package:flutter/foundation.dart';

import '../cn_universal_map_facade.dart';
import '../config/map_plugin_config.dart';
import '../types/map_types.dart';

/// 国内坐标系高精度转换工具（WGS-84 ↔ GCJ-02 ↔ BD-09）。
///
/// 核心特性：
/// 1. `gcj02ToWgs84` 采用 3 次迭代逆算，往返误差 `< 0.01m`。
/// 2. 采用 **GCJ-02 偏移区（中国内地及海南岛）精细多边形射线法**判定是否启用偏移，
///    精准排除港澳台非偏移区以及日、韩、东南亚等海外地区，
///    彻底避免单矩形外框导致的非偏移区 300~500m 误偏移。
class CoordTransform {
  CoordTransform._();

  /// 安全解析经纬度数值（兼容 `num` 与 `String`）。
  static double? parseCoordValue(dynamic raw) {
    if (raw is num) return raw.toDouble();
    if (raw is String) return double.tryParse(raw.trim());
    return null;
  }

  /// 校验 WGS-84 坐标是否合法（有限值、合法经纬度范围、且非 `(0, 0)` 占位脏值）。
  static bool isValidWgs84(double? lat, double? lng) {
    if (lat == null || lng == null || !lat.isFinite || !lng.isFinite) {
      return false;
    }
    if (lat.abs() > 90.0 || lng.abs() > 180.0) return false;
    return lat.abs() >= 1e-6 || lng.abs() >= 1e-6;
  }

  static const double _pi = 3.1415926535897932384626;
  static const double _a = 6378245.0;
  static const double _ee = 0.00669342162296594323;
  static const double _xPi = 3.14159265358979324 * 3000.0 / 180.0;

  /// 中国内地主体精细边界多边形顶点（格式：[lat, lng] 顺时针闭合）。
  ///
  /// 边界紧贴国界与内地海岸线，精准排除港澳台非偏移区及朝鲜半岛（首尔）、
  /// 日本列岛（东京/冲绳）、越南（河内）、泰国、菲律宾、新加坡等海外地区。
  static const List<(double, double)> _mainlandPolygon = <(double, double)>[
    // 东北（黑龙江 -> 吉林 -> 辽宁）
    (53.56, 123.27), // 漠河
    (51.70, 126.90), // 黑河以北
    (49.50, 128.00), // 逊克
    (48.40, 134.80), // 抚远（最东端）
    (45.30, 133.20), // 虎林/兴凯湖
    (42.65, 131.15), // 珲春
    (41.80, 128.05), // 长白山
    (39.85, 124.20), // 丹东鸭绿江口
    // 环渤海与东南沿海（紧贴内地海岸线，台湾海峡西岸）
    (38.80, 121.60), // 大连
    (40.10, 120.20), // 葫芦岛
    (39.00, 117.80), // 天津滨海
    (37.45, 122.75), // 威海成山头
    (35.95, 120.60), // 青岛
    (34.70, 119.80), // 连云港
    (33.30, 120.90), // 盐城
    (31.20, 122.15), // 上海/崇明东滩
    (29.80, 122.45), // 舟山/宁波
    (27.90, 121.20), // 温州
    (25.50, 119.90), // 福州/平潭（台北在东经 121.56 之外）
    (24.20, 118.20), // 厦门/漳州
    (23.30, 116.80), // 汕头
    (22.52, 114.60), // 深圳大鹏（香港岛在 22.28 之外）
    (22.48, 113.85), // 深圳湾/前海
    (22.22, 113.55), // 珠海
    (21.55, 111.95), // 阳江
    (20.20, 110.55), // 湛江雷州半岛
    (21.48, 108.02), // 防城港东兴
    // 西南国界（越南 -> 老挝 -> 缅甸 -> 印度 -> 不丹 -> 尼泊尔）
    (21.95, 106.70), // 凭祥（河内在 21.03, 105.85 之外）
    (22.90, 105.90), // 靖西
    (22.50, 103.95), // 河口
    (21.15, 101.20), // 西双版纳勐腊
    (23.40, 98.80), // 临沧
    (24.00, 97.70), // 瑞丽
    (28.20, 98.20), // 怒江独龙江
    (28.50, 96.50), // 察隅
    (27.80, 92.00), // 山南
    (27.35, 88.90), // 亚东
    (28.20, 85.20), // 吉隆/定日
    (30.20, 81.10), // 普兰
    (33.50, 78.80), // 阿里日土
    (35.50, 77.50), // 和田/喀喇昆仑
    (37.00, 74.90), // 塔什库尔干
    (39.50, 73.50), // 乌恰（最西端）
    // 西北与北部国界（吉尔吉斯 -> 哈萨克 -> 俄 -> 蒙）
    (41.80, 78.20), // 阿克苏温宿
    (44.20, 80.20), // 伊犁霍尔果斯
    (46.80, 82.80), // 塔城
    (49.15, 87.30), // 阿勒泰喀纳斯
    (46.50, 91.00), // 青河
    (42.50, 96.50), // 哈密/额济纳西
    (42.75, 101.00), // 额济纳北
    (41.90, 106.50), // 巴彦淖尔
    (43.70, 111.90), // 二连浩特
    (45.30, 116.50), // 锡林郭勒东乌珠穆沁
    (49.60, 117.40), // 满洲里
    (52.50, 120.20), // 额尔古纳
  ];

  /// 海南岛精细边界多边形顶点（[lat, lng]）。
  static const List<(double, double)> _hainanPolygon = <(double, double)>[
    (20.12, 110.35), // 海口
    (19.65, 111.08), // 文昌铜鼓岭
    (18.75, 110.52), // 万宁
    (18.12, 109.52), // 三亚
    (18.85, 108.58), // 东方
    (19.95, 109.55), // 儋州/临高
  ];

  /// 判定坐标是否位于需要启用 GCJ-02 偏移的中国内地（含海南岛）。
  ///
  /// 港澳台非偏移区及海外地区（日/韩/东南亚/欧美等）均返回 `false`。
  static bool isInChinaMainland(double lat, double lng) {
    // O(1) 外包矩形快速剪枝
    if (lng < 73.4 || lng > 135.1 || lat < 18.0 || lat > 53.65) {
      return false;
    }
    if (lat <= 20.15 && lng >= 108.5 && lng <= 111.15) {
      if (_pointInPolygon(lat, lng, _hainanPolygon)) {
        return true;
      }
    }
    return _pointInPolygon(lat, lng, _mainlandPolygon);
  }

  /// 是否位于 GCJ-02 偏移区之外（等价于 `!isInChinaMainland`）。
  static bool isOutOfChinaMainland(double lat, double lng) =>
      !isInChinaMainland(lat, lng);

  /// 射线法判定点是否在多边形内。
  static bool _pointInPolygon(
    double lat,
    double lng,
    List<(double, double)> polygon,
  ) {
    var inside = false;
    final count = polygon.length;
    for (int i = 0, j = count - 1; i < count; j = i++) {
      final (latI, lngI) = polygon[i];
      final (latJ, lngJ) = polygon[j];

      final intersects = ((latI > lat) != (latJ > lat)) &&
          (lng < (lngJ - lngI) * (lat - latI) / (latJ - latI) + lngI);
      if (intersects) {
        inside = !inside;
      }
    }
    return inside;
  }

  /// Debug 模式异常坐标告警（零点、NaN 或越界）。
  static void debugValidateCoordinate(double lat, double lng, {String? label}) {
    if (!kDebugMode || !CnUniversalMap.config.enableDebugCoordGuard) return;
    final isInvalid = !lat.isFinite ||
        !lng.isFinite ||
        lat < -90.0 ||
        lat > 90.0 ||
        lng < -180.0 ||
        lng > 180.0 ||
        (lat == 0.0 && lng == 0.0);
    if (isInvalid) {
      CnUniversalMap.log(
        MapLogLevel.warning,
        '[CoordTransform] 检测到异常坐标${label != null ? "($label)" : ""}: lat=$lat, lng=$lng',
      );
    }
  }

  /// WGS-84 → GCJ-02（GCJ-02 偏移区精准偏移，港澳台及海外非偏移区直通返回）。
  static LatLng wgs84ToGcj02(LatLng wgs84) {
    debugValidateCoordinate(wgs84.latitude, wgs84.longitude, label: 'wgs84ToGcj02');
    final lat = wgs84.latitude;
    final lng = wgs84.longitude;
    if (!isInChinaMainland(lat, lng)) {
      return wgs84;
    }
    var dLat = _transformLat(lng - 105.0, lat - 35.0);
    var dLng = _transformLng(lng - 105.0, lat - 35.0);
    final radLat = lat / 180.0 * _pi;
    var magic = sin(radLat);
    magic = 1 - _ee * magic * magic;
    final sqrtMagic = sqrt(magic);
    dLat = (dLat * 180.0) / ((_a * (1 - _ee)) / (magic * sqrtMagic) * _pi);
    dLng = (dLng * 180.0) / (_a / sqrtMagic * cos(radLat) * _pi);
    return LatLng(lat + dLat, lng + dLng);
  }

  /// GCJ-02 → WGS-84（3 次牛顿/不动点迭代精确逆算，误差 `< 0.01m`）。
  static LatLng gcj02ToWgs84(LatLng gcj02) {
    debugValidateCoordinate(gcj02.latitude, gcj02.longitude, label: 'gcj02ToWgs84');
    final lat = gcj02.latitude;
    final lng = gcj02.longitude;
    if (!isInChinaMainland(lat, lng)) {
      return gcj02;
    }
    var wgsLat = lat;
    var wgsLng = lng;
    for (var i = 0; i < 3; i++) {
      final projected = wgs84ToGcj02(LatLng(wgsLat, wgsLng));
      wgsLat -= projected.latitude - lat;
      wgsLng -= projected.longitude - lng;
    }
    return LatLng(wgsLat, wgsLng);
  }

  /// GCJ-02 → BD-09（百度坐标系）。
  static LatLng gcj02ToBd09(LatLng gcj02) {
    final lat = gcj02.latitude;
    final lng = gcj02.longitude;
    final z = sqrt(lng * lng + lat * lat) + 0.00002 * sin(lat * _xPi);
    final theta = atan2(lat, lng) + 0.000003 * cos(lng * _xPi);
    final bdLng = z * cos(theta) + 0.0065;
    final bdLat = z * sin(theta) + 0.006;
    return LatLng(bdLat, bdLng);
  }

  /// BD-09 → GCJ-02。
  static LatLng bd09ToGcj02(LatLng bd09) {
    final x = bd09.longitude - 0.0065;
    final y = bd09.latitude - 0.006;
    final z = sqrt(x * x + y * y) - 0.00002 * sin(y * _xPi);
    final theta = atan2(y, x) - 0.000003 * cos(x * _xPi);
    return LatLng(z * sin(theta), z * cos(theta));
  }

  /// WGS-84 → BD-09。
  static LatLng wgs84ToBd09(LatLng wgs84) {
    if (!isInChinaMainland(wgs84.latitude, wgs84.longitude)) {
      return wgs84;
    }
    return gcj02ToBd09(wgs84ToGcj02(wgs84));
  }

  /// BD-09 → WGS-84。
  static LatLng bd09ToWgs84(LatLng bd09) {
    if (!isInChinaMainland(bd09.latitude, bd09.longitude)) {
      return bd09;
    }
    return gcj02ToWgs84(bd09ToGcj02(bd09));
  }

  /// 按目标瓦片坐标系将 WGS-84 转为底图显示坐标。
  static LatLng wgs84ToTile(LatLng wgs84, TileCoordSystem target) {
    switch (target) {
      case TileCoordSystem.wgs84:
        return wgs84;
      case TileCoordSystem.gcj02:
        return wgs84ToGcj02(wgs84);
      case TileCoordSystem.bd09:
        return wgs84ToBd09(wgs84);
    }
  }

  /// 按源瓦片坐标系将底图显示坐标还原为 WGS-84。
  static LatLng tileToWgs84(LatLng display, TileCoordSystem source) {
    switch (source) {
      case TileCoordSystem.wgs84:
        return display;
      case TileCoordSystem.gcj02:
        return gcj02ToWgs84(display);
      case TileCoordSystem.bd09:
        return bd09ToWgs84(display);
    }
  }

  static double _transformLat(double x, double y) {
    var ret = -100.0 +
        2.0 * x +
        3.0 * y +
        0.2 * y * y +
        0.1 * x * y +
        0.2 * sqrt(x.abs());
    ret += (20.0 * sin(6.0 * x * _pi) + 20.0 * sin(2.0 * x * _pi)) * 2.0 / 3.0;
    ret += (20.0 * sin(y * _pi) + 40.0 * sin(y / 3.0 * _pi)) * 2.0 / 3.0;
    ret += (160.0 * sin(y / 12.0 * _pi) + 320.0 * sin(y * _pi / 30.0)) *
        2.0 /
        3.0;
    return ret;
  }

  static double _transformLng(double x, double y) {
    var ret =
        300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(x.abs());
    ret += (20.0 * sin(6.0 * x * _pi) + 20.0 * sin(2.0 * x * _pi)) * 2.0 / 3.0;
    ret += (20.0 * sin(x * _pi) + 40.0 * sin(x / 3.0 * _pi)) * 2.0 / 3.0;
    ret += (150.0 * sin(x / 12.0 * _pi) + 300.0 * sin(x / 30.0 * _pi)) *
        2.0 /
        3.0;
    return ret;
  }
}

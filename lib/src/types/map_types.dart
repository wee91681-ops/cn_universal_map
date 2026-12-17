import 'dart:typed_data';

import 'package:flutter/widgets.dart';

/// 通用地理经纬度（插件对外契约严格为 WGS-84）。
@immutable
class LatLng {
  final double latitude;
  final double longitude;

  const LatLng(this.latitude, this.longitude);

  /// 坐标合法性校验（非 NaN、非 `(0, 0)` 占位脏值、位于有效经纬度范围内）。
  bool get isValid =>
      latitude.isFinite &&
      longitude.isFinite &&
      latitude >= -90.0 &&
      latitude <= 90.0 &&
      longitude >= -180.0 &&
      longitude <= 180.0 &&
      (latitude.abs() >= 1e-6 || longitude.abs() >= 1e-6);

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LatLng &&
        other.latitude == latitude &&
        other.longitude == longitude;
  }

  @override
  int get hashCode => Object.hash(latitude, longitude);

  @override
  String toString() => 'LatLng($latitude, $longitude)';
}

/// 地图图层风格。
enum MapStyle {
  /// 标准矢量/街道底图。
  standard,

  /// 卫星影像底图。
  satellite,
}

/// 相机位置与视角状态。
@immutable
class CameraPosition {
  /// 相机中心点（严格 WGS-84）。
  final LatLng target;

  /// Web Mercator 缩放级别（对齐 256pt 基准瓦片）。
  final double zoom;

  /// 俯仰倾角（度，0 为垂直俯视）。
  final double tilt;

  /// 顺时针偏航角（度，0 为正北）。
  final double bearing;

  /// 是否由用户手势触发；`false` 表示编程式 `moveCamera` / `fitBounds` 触发。
  final bool hasGesture;

  const CameraPosition({
    required this.target,
    this.zoom = 15.0,
    this.tilt = 0.0,
    this.bearing = 0.0,
    this.hasGesture = false,
  });

  CameraPosition copyWith({
    LatLng? target,
    double? zoom,
    double? tilt,
    double? bearing,
    bool? hasGesture,
  }) {
    return CameraPosition(
      target: target ?? this.target,
      zoom: zoom ?? this.zoom,
      tilt: tilt ?? this.tilt,
      bearing: bearing ?? this.bearing,
      hasGesture: hasGesture ?? this.hasGesture,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is CameraPosition &&
        other.target == target &&
        other.zoom == zoom &&
        other.tilt == tilt &&
        other.bearing == bearing &&
        other.hasGesture == hasGesture;
  }

  @override
  int get hashCode => Object.hash(target, zoom, tilt, bearing, hasGesture);

  @override
  String toString() =>
      'CameraPosition(target: $target, zoom: $zoom, bearing: $bearing, hasGesture: $hasGesture)';
}

/// 不可变标点图标描述符。
///
/// 通过确定性 [cacheKey] 实现 O(1) 增量 Diff 与跨通道字节去重，
/// 避免每帧逐字节比对 `Uint8List` 或重复序列化图标流。
@immutable
class MapIcon {
  /// Flutter Asset 路径（如 `assets/icons/map_marker_start.png`）。
  final String? assetPath;

  /// 内存 PNG 字节（如动态价格气泡、自定义头像标点）。
  final Uint8List? bytes;

  /// 图标唯一缓存键（原生侧与 Dart Diff 均仅比对此字段）。
  final String cacheKey;

  const MapIcon.asset(String path)
      : assetPath = path,
        bytes = null,
        cacheKey = 'asset:$path';

  const MapIcon.bytes(Uint8List data, {required this.cacheKey})
      : assetPath = null,
        bytes = data;

  bool get isAsset => assetPath != null;
  bool get isBytes => bytes != null;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is MapIcon &&
        other.cacheKey == cacheKey &&
        other.assetPath == assetPath &&
        other.isBytes == isBytes;
  }

  @override
  int get hashCode => Object.hash(cacheKey, assetPath, isBytes);
}

/// 兜底默认标点图标类型（未提供 [MapIcon] 与 [MapMarker.child] 时生效）。
enum MarkerType {
  pin,
  person,
  flag,
}

/// 地图标注点数据模型。
@immutable
class MapMarker {
  final String id;

  /// 标点经纬度（严格 WGS-84）。
  final LatLng position;
  final String? title;
  final String? snippet;
  final Color color;
  final MarkerType type;

  /// 点击回调（仅存于 Dart 侧回调表，严禁参与原生同步 Diff）。
  final VoidCallback? onTap;

  /// 一等公民图标描述符（双端通用，原生引擎与瓦片引擎均优先使用）。
  final MapIcon? icon;

  /// 仅 [TileMapAdapter] 降级使用；原生引擎会忽略此属性。
  final Widget? child;

  final double width;
  final double height;

  /// 归一化锚点：`(0.5, 1.0)` 表示底部居中（水滴针尖对准坐标），`(0.5, 0.5)` 表示中心对齐。
  final Offset anchor;

  /// 顺时针旋转角度（度，0~360）。
  final double rotation;

  /// 显示层级优先级（越大越靠上）。
  final int zIndex;

  /// 点聚合分组标识（L2：iOS 映射为 `MKAnnotationView.clusteringIdentifier`）。
  final String? clusterGroupId;

  const MapMarker({
    required this.id,
    required this.position,
    this.title,
    this.snippet,
    this.color = const Color(0xFFFF3B30),
    this.type = MarkerType.pin,
    this.onTap,
    this.icon,
    this.child,
    this.width = 36.0,
    this.height = 45.0,
    this.anchor = const Offset(0.5, 1.0),
    this.rotation = 0.0,
    this.zIndex = 0,
    this.clusterGroupId,
  });

  /// 便捷读取：若使用 [MapIcon.asset] 则返回其路径。
  String? get iconPath => icon?.assetPath;

  /// 便捷读取：若使用 [MapIcon.bytes] 则返回其 PNG 字节。
  Uint8List? get iconBytes => icon?.bytes;

  /// 将行业标准归一化锚点 `(0..1, 0..1)` 转换为 `flutter_map` 的 `Alignment`。
  ///
  /// 验算：
  /// - `anchor = (0.5, 1.0)`（底部针尖对准坐标）-> `Alignment(0, -1)` (`Alignment.topCenter`)
  /// - `anchor = (0.5, 0.5)`（中心对准坐标）-> `Alignment(0, 0)` (`Alignment.center`)
  static Alignment anchorToFlutterMapAlignment(Offset anchor) {
    return Alignment(1.0 - 2.0 * anchor.dx, 1.0 - 2.0 * anchor.dy);
  }
}

/// 地图路线折线数据模型。
@immutable
class MapPolyline {
  final String id;

  /// 折线顶点列表（严格 WGS-84）。
  final List<LatLng> points;
  final Color color;
  final double width;

  /// 可选外描边颜色（用于双层套边 Casing，提升浅/深底图下的路线辨识度）。
  final Color? borderColor;

  /// 可选外描边单侧宽度（逻辑 dp/pt，> 0 且 [borderColor] 非空时生效）。
  final double borderWidth;

  /// 是否绘制导航风格方向箭头（双端均按固定屏幕像素步长 48dp/pt 绘制，尺寸随线宽自适应）。
  final bool showDirectionArrows;

  /// 可选虚线样式（例如 `[8, 6]` 表示 8pt 实线 + 6pt 间隔）。
  final List<double>? dashPattern;

  const MapPolyline({
    required this.id,
    required this.points,
    this.color = const Color(0xFF1677FF),
    this.width = 5.0,
    this.borderColor,
    this.borderWidth = 0.0,
    this.showDirectionArrows = false,
    this.dashPattern,
  });
}

/// 电子围栏圆形覆盖物（L2）。
@immutable
class MapCircle {
  final String id;

  /// 圆心（严格 WGS-84）。
  final LatLng center;

  /// 半径（米）。
  final double radiusMeters;
  final Color fillColor;
  final Color strokeColor;
  final double strokeWidth;

  const MapCircle({
    required this.id,
    required this.center,
    required this.radiusMeters,
    this.fillColor = const Color(0x331677FF),
    this.strokeColor = const Color(0xFF1677FF),
    this.strokeWidth = 2.0,
  });
}

/// 电子围栏多边形覆盖物（L2）。
@immutable
class MapPolygon {
  final String id;

  /// 多边形顶点列表（严格 WGS-84）。
  final List<LatLng> points;
  final Color fillColor;
  final Color strokeColor;
  final double strokeWidth;

  const MapPolygon({
    required this.id,
    required this.points,
    this.fillColor = const Color(0x331677FF),
    this.strokeColor = const Color(0xFF1677FF),
    this.strokeWidth = 2.0,
  });
}

/// 相机变化回调。
typedef CameraCallback = void Function(CameraPosition position);

/// 地图点击回调（严格 WGS-84）。
typedef TapCallback = void Function(LatLng position);

/// 聚合标点点击回调（当同坐标或已达最大缩放无法继续散开时，返回聚合内成员标点 ID 列表）。
typedef ClusterTapCallback = void Function(List<String> markerIds);

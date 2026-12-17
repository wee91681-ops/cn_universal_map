import 'dart:math' as math;

import 'package:flutter/widgets.dart' show EdgeInsets, Size, immutable;

import '../types/map_types.dart';

/// 屏幕可视经纬度矩形边界（严格 WGS-84）。
@immutable
class MapViewportBounds {
  final double minLat;
  final double maxLat;
  final double minLng;
  final double maxLng;

  const MapViewportBounds({
    required this.minLat,
    required this.maxLat,
    required this.minLng,
    required this.maxLng,
  });

  /// 按比例向外扩充缓冲区（默认 10%），避免边缘微移导致屏内覆盖物频繁增删抖动。
  MapViewportBounds expandedBy(double ratio) {
    final latSpan = (maxLat - minLat).abs();
    final lngSpan = (maxLng - minLng).abs();
    final padLat = math.max(latSpan * ratio, 0.0015);
    final padLng = math.max(lngSpan * ratio, 0.0015);
    return MapViewportBounds(
      minLat: (minLat - padLat).clamp(-90.0, 90.0),
      maxLat: (maxLat + padLat).clamp(-90.0, 90.0),
      minLng: (minLng - padLng).clamp(-180.0, 180.0),
      maxLng: (maxLng + padLng).clamp(-180.0, 180.0),
    );
  }

  /// 按屏幕像素安全内边距收缩经纬度可视矩形，避免气泡在屏幕四边被裁切或被顶/底浮层遮挡。
  MapViewportBounds insetByPadding({
    required Size viewportSize,
    required EdgeInsets padding,
  }) {
    if (viewportSize.width <= 0 ||
        viewportSize.height <= 0 ||
        padding == EdgeInsets.zero) {
      return this;
    }

    final latSpan = (maxLat - minLat).abs();
    final lngSpan = (maxLng - minLng).abs();
    if (latSpan <= 0 || lngSpan <= 0) return this;

    final leftRatio = (padding.left / viewportSize.width).clamp(0.0, 0.45);
    final rightRatio = (padding.right / viewportSize.width).clamp(0.0, 0.45);
    final topRatio = (padding.top / viewportSize.height).clamp(0.0, 0.45);
    final bottomRatio = (padding.bottom / viewportSize.height).clamp(0.0, 0.45);

    final nextMinLat = minLat + latSpan * bottomRatio;
    final nextMaxLat = maxLat - latSpan * topRatio;
    final nextMinLng = minLng + lngSpan * leftRatio;
    final nextMaxLng = maxLng - lngSpan * rightRatio;

    if (nextMinLat >= nextMaxLat || nextMinLng >= nextMaxLng) {
      return this;
    }
    return MapViewportBounds(
      minLat: nextMinLat,
      maxLat: nextMaxLat,
      minLng: nextMinLng,
      maxLng: nextMaxLng,
    );
  }

  bool contains(double lat, double lng) {
    return lat >= minLat && lat <= maxLat && lng >= minLng && lng <= maxLng;
  }

  bool containsLatLng(LatLng point) =>
      contains(point.latitude, point.longitude);

  /// 基于 Web Mercator 相机中心与缩放级别估算可视经纬度边界（用于首帧或控制器未挂载时兜底）。
  factory MapViewportBounds.estimateFromCamera({
    required LatLng center,
    required double zoom,
    required Size viewportSize,
  }) {
    final safeW = viewportSize.width > 0 ? viewportSize.width : 390.0;
    final safeH = viewportSize.height > 0 ? viewportSize.height : 844.0;
    final safeZoom = zoom.clamp(2.0, 20.0);
    final worldWidthPt = 256.0 * math.pow(2.0, safeZoom);
    final lngSpan = (safeW / worldWidthPt) * 360.0;
    final cosLat = math
        .cos(center.latitude * math.pi / 180.0)
        .abs()
        .clamp(0.1, 1.0);
    final latSpan = (safeH / worldWidthPt) * 360.0 * cosLat;
    return MapViewportBounds(
      minLat: (center.latitude - latSpan * 0.5).clamp(-90.0, 90.0),
      maxLat: (center.latitude + latSpan * 0.5).clamp(-90.0, 90.0),
      minLng: (center.longitude - lngSpan * 0.5).clamp(-180.0, 180.0),
      maxLng: (center.longitude + lngSpan * 0.5).clamp(-180.0, 180.0),
    );
  }
}

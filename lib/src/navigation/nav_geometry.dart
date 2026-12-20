import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../types/map_types.dart';
import 'nav_models.dart';

/// 导航球面几何与局部切平面投影工具（100% 免疫重合点 `0/0 -> NaN`）。
abstract final class NavGeoMath {
  static const double _earthRadiusMeters = 6371008.8;
  static const double _metersPerLatDegree = 111195.0802335329;

  /// Haversine 球面距离（米）。
  static double distanceMeters(LatLng a, LatLng b) {
    if (!a.isValid || !b.isValid) return 0.0;
    return distanceMetersCoords(
      a.latitude,
      a.longitude,
      b.latitude,
      b.longitude,
    );
  }

  /// Haversine 球面距离（米，原始经纬度重载，避免热路径额外构造 LatLng）。
  static double distanceMetersCoords(
    double lat1Deg,
    double lng1Deg,
    double lat2Deg,
    double lng2Deg,
  ) {
    if (!lat1Deg.isFinite ||
        !lng1Deg.isFinite ||
        !lat2Deg.isFinite ||
        !lng2Deg.isFinite) {
      return 0.0;
    }
    final dLat = (lat2Deg - lat1Deg) * math.pi / 180.0;
    final dLng = (lng2Deg - lng1Deg) * math.pi / 180.0;
    if (dLat.abs() < 1e-12 && dLng.abs() < 1e-12) return 0.0;

    final lat1 = lat1Deg * math.pi / 180.0;
    final lat2 = lat2Deg * math.pi / 180.0;
    final sinLat = math.sin(dLat * 0.5);
    final sinLng = math.sin(dLng * 0.5);
    final h = (sinLat * sinLat +
            math.cos(lat1) * math.cos(lat2) * sinLng * sinLng)
        .clamp(0.0, 1.0);
    return 2.0 * _earthRadiusMeters * math.asin(math.sqrt(h));
  }

  /// 计算从 [from] 指向 [to] 的正北顺时针方位角（`[0.0, 360.0)`；两点重合时安全返回 `0.0`）。
  static double bearingDegrees(LatLng from, LatLng to) {
    if (!from.isValid || !to.isValid) return 0.0;
    final dLng = (to.longitude - from.longitude) * math.pi / 180.0;
    final dLat = (to.latitude - from.latitude) * math.pi / 180.0;
    if (dLat.abs() < 1e-12 && dLng.abs() < 1e-12) return 0.0;

    final lat1 = from.latitude * math.pi / 180.0;
    final lat2 = to.latitude * math.pi / 180.0;
    final y = math.sin(dLng) * math.cos(lat2);
    final x = math.cos(lat1) * math.sin(lat2) -
        math.sin(lat1) * math.cos(lat2) * math.cos(dLng);
    if (x.abs() < 1e-15 && y.abs() < 1e-15) return 0.0;
    final deg = math.atan2(y, x) * 180.0 / math.pi;
    return normalizeHeading(deg);
  }

  /// 归一化角度至 `[0.0, 360.0)`。
  static double normalizeHeading(double deg) {
    if (!deg.isFinite) return 0.0;
    final r = deg % 360.0;
    return r < 0 ? r + 360.0 : r;
  }

  /// 最短有符号角差 `(-180.0, 180.0]`。
  static double shortestAngleDelta(double fromDeg, double toDeg) {
    if (!fromDeg.isFinite || !toDeg.isFinite) return 0.0;
    var delta = (toDeg - fromDeg) % 360.0;
    if (delta > 180.0) delta -= 360.0;
    if (delta <= -180.0) delta += 360.0;
    return delta;
  }

  /// 无符号最小夹角 `[0.0, 180.0]`。
  static double absAngleDiff(double aDeg, double bDeg) =>
      shortestAngleDelta(aDeg, bDeg).abs();

  /// 点 [point] 在线段 `[segStart, segEnd]` 上的局部等距切平面正交投影。
  static ({LatLng projectedPoint, double distanceMeters, double t})
      projectOntoSegment(
    LatLng point,
    LatLng segStart,
    LatLng segEnd,
  ) {
    final midLatRad =
        ((segStart.latitude + segEnd.latitude) * 0.5) * math.pi / 180.0;
    final kx = _metersPerLatDegree * math.cos(midLatRad);
    const ky = _metersPerLatDegree;

    final dx = (segEnd.longitude - segStart.longitude) * kx;
    final dy = (segEnd.latitude - segStart.latitude) * ky;
    final apx = (point.longitude - segStart.longitude) * kx;
    final apy = (point.latitude - segStart.latitude) * ky;

    final lenSq = dx * dx + dy * dy;
    if (lenSq <= 1e-12) {
      return (
        projectedPoint: segStart,
        distanceMeters: math.sqrt(apx * apx + apy * apy),
        t: 0.0,
      );
    }

    final t = ((apx * dx + apy * dy) / lenSq).clamp(0.0, 1.0);
    final proj = LatLng(
      segStart.latitude + (segEnd.latitude - segStart.latitude) * t,
      segStart.longitude + (segEnd.longitude - segStart.longitude) * t,
    );
    final rx = apx - dx * t;
    final ry = apy - dy * t;
    return (
      projectedPoint: proj,
      distanceMeters: math.sqrt(rx * rx + ry * ry),
      t: t,
    );
  }
}

/// 预计算单条有效折线段（过滤 `<= 1e-6m` 退化重合段，同时保留原始点下标 `rawPointStartIndex`）。
@immutable
class PrecomputedRouteSegment {
  final int index;
  final int rawPointStartIndex;
  final LatLng start;
  final LatLng end;
  final double lengthMeters;
  final double bearingDeg;
  final double cumulativeStartMeters;
  final double cumulativeEndMeters;

  const PrecomputedRouteSegment({
    required this.index,
    required this.rawPointStartIndex,
    required this.start,
    required this.end,
    required this.lengthMeters,
    required this.bearingDeg,
    required this.cumulativeStartMeters,
    required this.cumulativeEndMeters,
  });
}

/// 绑路投影匹配结果。
@immutable
class RouteSnapMatch {
  final PrecomputedRouteSegment segment;
  final LatLng snappedPoint;
  final double perpendicularDistanceMeters;
  final double cumulativeArcMeters;
  final double score;

  const RouteSnapMatch({
    required this.segment,
    required this.snappedPoint,
    required this.perpendicularDistanceMeters,
    required this.cumulativeArcMeters,
    required this.score,
  });
}

/// 预计算路线弧长几何索引（支持 `O(log N)` 累计弧长二分窗口查找与多途经点区间限定）。
class PrecomputedRouteGeometry {
  final List<PrecomputedRouteSegment> segments;
  final List<double> pointCumulativeMeters;
  final double totalArcLengthMeters;

  PrecomputedRouteGeometry._({
    required this.segments,
    required this.pointCumulativeMeters,
    required this.totalArcLengthMeters,
  });

  factory PrecomputedRouteGeometry.fromRoute(NavRoute route) {
    final pts = route.points;
    final segs = <PrecomputedRouteSegment>[];
    final ptCum = List<double>.filled(pts.length, 0.0);
    var cumulative = 0.0;

    for (var i = 0; i < pts.length - 1; i++) {
      final p0 = pts[i];
      final p1 = pts[i + 1];
      final len = NavGeoMath.distanceMeters(p0, p1);
      if (len > 1e-6) {
        segs.add(
          PrecomputedRouteSegment(
            index: segs.length,
            rawPointStartIndex: i,
            start: p0,
            end: p1,
            lengthMeters: len,
            bearingDeg: NavGeoMath.bearingDegrees(p0, p1),
            cumulativeStartMeters: cumulative,
            cumulativeEndMeters: cumulative + len,
          ),
        );
        cumulative += len;
      }
      ptCum[i + 1] = cumulative;
    }

    return PrecomputedRouteGeometry._(
      segments: List<PrecomputedRouteSegment>.unmodifiable(segs),
      pointCumulativeMeters: List<double>.unmodifiable(ptCum),
      totalArcLengthMeters: cumulative,
    );
  }

  /// 读取原始顶点下标（自动钳制到 `[0, points.length - 1]`）对应的累计弧长。
  double arcLengthAtPointIndex(int rawPointIndex) {
    if (pointCumulativeMeters.isEmpty) return 0.0;
    final clamped = rawPointIndex.clamp(0, pointCumulativeMeters.length - 1);
    return pointCumulativeMeters[clamped];
  }

  /// 二分查找第一个 `cumulativeEndMeters >= minArcMeters` 的有效线段下标。
  int lowerSegmentIndexForArc(double minArcMeters) {
    if (segments.isEmpty) return 0;
    var low = 0;
    var high = segments.length - 1;
    var ans = segments.length - 1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      if (segments[mid].cumulativeEndMeters >= minArcMeters) {
        ans = mid;
        high = mid - 1;
      } else {
        low = mid + 1;
      }
    }
    return ans;
  }

  /// 二分查找最后一个 `cumulativeStartMeters <= maxArcMeters` 的有效线段下标。
  int upperSegmentIndexForArc(double maxArcMeters) {
    if (segments.isEmpty) return 0;
    var low = 0;
    var high = segments.length - 1;
    var ans = 0;
    while (low <= high) {
      final mid = (low + high) >> 1;
      if (segments[mid].cumulativeStartMeters <= maxArcMeters) {
        ans = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return ans;
  }

  /// 在指定累计弧长区间 `[minArcMeters, maxArcMeters]`（且严格限定在 `[minRawPointIdx, maxRawPointIdx)` 所属 Leg 内）
  /// 执行航向惩罚加权绑路匹配。
  RouteSnapMatch? matchInArcWindow({
    required LatLng position,
    required double minArcMeters,
    required double maxArcMeters,
    required int minRawPointIndex,
    required int maxRawPointIndex,
    double? expectedArcMeters,
    double? headingDeg,
    double speedMps = 0.0,
    double headingWeight = 18.0,
  }) {
    if (segments.isEmpty) return null;

    final startIdx = lowerSegmentIndexForArc(minArcMeters);
    final endIdx = upperSegmentIndexForArc(maxArcMeters);
    if (startIdx > endIdx) return null;

    final applyHeadingPenalty =
        speedMps >= 2.0 && headingDeg != null && headingDeg.isFinite;

    RouteSnapMatch? best;
    for (var idx = startIdx; idx <= endIdx; idx++) {
      final seg = segments[idx];
      if (seg.rawPointStartIndex < minRawPointIndex ||
          seg.rawPointStartIndex >= maxRawPointIndex) {
        continue;
      }

      final proj = NavGeoMath.projectOntoSegment(position, seg.start, seg.end);
      final candidateS = seg.cumulativeStartMeters + seg.lengthMeters * proj.t;

      var headingPenalty = 0.0;
      if (applyHeadingPenalty) {
        final diffRad =
            NavGeoMath.absAngleDiff(headingDeg, seg.bearingDeg) * math.pi / 180.0;
        headingPenalty = headingWeight * (1.0 - math.cos(diffRad));
      }

      var continuityPenalty = 0.0;
      if (expectedArcMeters != null) {
        continuityPenalty =
            math.min(3.5, (candidateS - expectedArcMeters).abs() * 0.015);
      }

      final score = proj.distanceMeters + headingPenalty + continuityPenalty;
      if (best == null || score < best.score) {
        best = RouteSnapMatch(
          segment: seg,
          snappedPoint: proj.projectedPoint,
          perpendicularDistanceMeters: proj.distanceMeters,
          cumulativeArcMeters: candidateS,
          score: score,
        );
      }
    }
    return best;
  }
}

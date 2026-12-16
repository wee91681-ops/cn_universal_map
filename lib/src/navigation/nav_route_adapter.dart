import 'dart:math' as math;

import '../types/map_types.dart';
import 'nav_geometry.dart';
import 'nav_models.dart';

/// Google / OSRM (`precision = 5`) 与 Valhalla (`precision = 6`) 编码折线解码器。
abstract final class EncodedPolylineDecoder {
  static List<LatLng> decode(String encoded, {int precision = 6}) {
    if (encoded.isEmpty) return const <LatLng>[];
    final factor = math.pow(10.0, precision).toDouble();
    final points = <LatLng>[];
    var index = 0;
    var lat = 0;
    var lng = 0;
    final length = encoded.length;

    while (index < length) {
      var shift = 0;
      var result = 0;
      int byte;
      do {
        if (index >= length) return points;
        byte = encoded.codeUnitAt(index++) - 63;
        result |= (byte & 0x1F) << shift;
        shift += 5;
      } while (byte >= 0x20);
      final dLat = (result & 1) != 0 ? ~(result >> 1) : (result >> 1);
      lat += dLat;

      shift = 0;
      result = 0;
      do {
        if (index >= length) return points;
        byte = encoded.codeUnitAt(index++) - 63;
        result |= (byte & 0x1F) << shift;
        shift += 5;
      } while (byte >= 0x20);
      final dLng = (result & 1) != 0 ? ~(result >> 1) : (result >> 1);
      lng += dLng;

      points.add(LatLng(lat / factor, lng / factor));
    }
    return points;
  }

  /// 将点序列编码为指定精度的 Polyline 字符串（便于测试与离线序列化）。
  static String encode(List<LatLng> points, {int precision = 6}) {
    final factor = math.pow(10.0, precision).toDouble();
    final sb = StringBuffer();
    var prevLat = 0;
    var prevLng = 0;
    for (final pt in points) {
      final lat = (pt.latitude * factor).round();
      final lng = (pt.longitude * factor).round();
      _writeSignedValue(lat - prevLat, sb);
      _writeSignedValue(lng - prevLng, sb);
      prevLat = lat;
      prevLng = lng;
    }
    return sb.toString();
  }

  static void _writeSignedValue(int value, StringBuffer sb) {
    var v = value < 0 ? ~(value << 1) : (value << 1);
    while (v >= 0x20) {
      sb.writeCharCode((0x20 | (v & 0x1F)) + 63);
      v >>= 5;
    }
    sb.writeCharCode(v + 63);
  }
}

/// Valhalla `trip` JSON 路线协议适配器（原生支持单终点与多途经点 `trip.legs` 拼接）。
class ValhallaRouteParser implements NavRouteParser<Map<String, dynamic>> {
  final String routeId;
  final int polylinePrecision;

  const ValhallaRouteParser({
    this.routeId = 'valhalla_route',
    this.polylinePrecision = 6,
  });

  @override
  NavRoute parse(Map<String, dynamic> rawPayload) {
    final trip = rawPayload['trip'];
    if (trip is! Map) {
      throw const FormatException('Valhalla payload missing "trip" object');
    }

    final rawLegs = trip['legs'];
    if (rawLegs is! List || rawLegs.isEmpty) {
      throw const FormatException('Valhalla trip missing non-empty "legs" list');
    }

    final units = (trip['units'] as String?)?.toLowerCase() ?? 'kilometers';
    final metersPerUnit =
        (units == 'miles' || units == 'mi') ? 1609.344 : 1000.0;

    final rawLocations = trip['locations'];
    final locationNames = <int, String>{};
    if (rawLocations is List) {
      for (var i = 0; i < rawLocations.length; i++) {
        final loc = rawLocations[i];
        if (loc is Map) {
          final name = (loc['name'] as String?)?.trim();
          if (name != null && name.isNotEmpty) {
            locationNames[i] = name;
          }
        }
      }
    }

    final allPoints = <LatLng>[];
    final allSteps = <NavStep>[];
    final builtLegs = <NavLeg>[];

    var totalDistanceM = 0.0;
    var totalDurationS = 0.0;

    for (var legIdx = 0; legIdx < rawLegs.length; legIdx++) {
      final legMap = rawLegs[legIdx];
      if (legMap is! Map) continue;

      final shape = legMap['shape'] as String? ?? '';
      final legPoints = EncodedPolylineDecoder.decode(
        shape,
        precision: polylinePrecision,
      );
      if (legPoints.length < 2) {
        throw FormatException('Valhalla leg[$legIdx] decoded fewer than 2 points');
      }

      // 若与上一段末尾点重合，复用边界顶点避免零长度重复点，同时精确平移 shape_index
      final int pointIndexOffset;
      final int legStartPointIndex;
      if (allPoints.isEmpty) {
        pointIndexOffset = 0;
        legStartPointIndex = 0;
        allPoints.addAll(legPoints);
      } else {
        final duplicateBoundary =
            NavGeoMath.distanceMeters(allPoints.last, legPoints.first) <= 0.5;
        if (duplicateBoundary) {
          pointIndexOffset = allPoints.length - 1;
          legStartPointIndex = pointIndexOffset;
          allPoints.addAll(legPoints.skip(1));
        } else {
          pointIndexOffset = allPoints.length;
          legStartPointIndex = pointIndexOffset;
          allPoints.addAll(legPoints);
        }
      }
      final legEndPointIndex = allPoints.length - 1;

      final legSummary = legMap['summary'];
      final legDistM = legSummary is Map
          ? ((legSummary['length'] as num?)?.toDouble() ?? 0.0) * metersPerUnit
          : _computePointsLength(legPoints);
      final legDurS = legSummary is Map
          ? ((legSummary['time'] as num?)?.toDouble() ?? 0.0)
          : (legDistM / 11.11);

      totalDistanceM += legDistM;
      totalDurationS += legDurS;

      final legStartStepIndex = allSteps.length;
      final rawManeuvers = legMap['maneuvers'];
      final isFinalLeg = legIdx == rawLegs.length - 1;

      if (rawManeuvers is List && rawManeuvers.isNotEmpty) {
        for (var mIdx = 0; mIdx < rawManeuvers.length; mIdx++) {
          final m = rawManeuvers[mIdx];
          if (m is! Map) continue;
          final rawBegin = (m['begin_shape_index'] as num?)?.toInt() ?? 0;
          final rawEnd = (m['end_shape_index'] as num?)?.toInt() ?? rawBegin;
          final clampedStart = (pointIndexOffset + rawBegin)
              .clamp(legStartPointIndex, legEndPointIndex);
          final clampedEnd = (pointIndexOffset + rawEnd)
              .clamp(clampedStart, legEndPointIndex);

          final valhallaType = (m['type'] as num?)?.toInt() ?? 0;
          final maneuverType = _mapValhallaManeuverType(
            valhallaType,
            isFinalLeg: isFinalLeg,
          );
          final streets = m['street_names'];
          final roadName = (streets is List && streets.isNotEmpty)
              ? streets.whereType<String>().join('/')
              : '';
          final stepDistM =
              ((m['length'] as num?)?.toDouble() ?? 0.0) * metersPerUnit;
          final stepDurS = (m['time'] as num?)?.toDouble() ?? 0.0;
          final instruction =
              (m['verbal_pre_transition_instruction'] as String?) ??
                  (m['instruction'] as String?);

          allSteps.add(
            NavStep(
              startPointIndex: clampedStart,
              endPointIndex: clampedEnd,
              legIndex: legIdx,
              maneuverType: maneuverType,
              roadName: roadName,
              distanceMeters: stepDistM,
              durationSeconds: stepDurS,
              voiceInstruction: instruction,
            ),
          );
        }
      } else {
        allSteps
          ..add(
            NavStep(
              startPointIndex: legStartPointIndex,
              endPointIndex: legEndPointIndex,
              legIndex: legIdx,
              maneuverType: NavManeuverType.depart,
              distanceMeters: legDistM,
              durationSeconds: legDurS,
            ),
          )
          ..add(
            NavStep(
              startPointIndex: legEndPointIndex,
              endPointIndex: legEndPointIndex,
              legIndex: legIdx,
              maneuverType: isFinalLeg
                  ? NavManeuverType.arrive
                  : NavManeuverType.arriveWaypoint,
              distanceMeters: 0.0,
              durationSeconds: 0.0,
            ),
          );
      }

      final legEndStepIndex = math.max(legStartStepIndex, allSteps.length - 1);
      builtLegs.add(
        NavLeg(
          index: legIdx,
          startPointIndex: legStartPointIndex,
          endPointIndex: legEndPointIndex,
          startStepIndex: legStartStepIndex,
          endStepIndex: legEndStepIndex,
          targetWaypoint: allPoints[legEndPointIndex],
          targetName: locationNames[legIdx + 1],
          distanceMeters: legDistM,
          durationSeconds: legDurS,
        ),
      );
    }

    final tripSummary = trip['summary'];
    if (tripSummary is Map) {
      final sumLen = (tripSummary['length'] as num?)?.toDouble();
      final sumTime = (tripSummary['time'] as num?)?.toDouble();
      if (sumLen != null && sumLen > 0) {
        totalDistanceM = sumLen * metersPerUnit;
      }
      if (sumTime != null && sumTime > 0) {
        totalDurationS = sumTime;
      }
    }

    if (allPoints.length < 2 || builtLegs.isEmpty) {
      throw const FormatException(
        'Valhalla trip contains no valid legs or fewer than 2 route points',
      );
    }

    return NavRoute(
      id: routeId,
      points: allPoints,
      totalDistanceMeters: totalDistanceM,
      totalDurationSeconds: totalDurationS,
      steps: allSteps,
      legs: builtLegs,
    );
  }

  static double _computePointsLength(List<LatLng> pts) {
    var sum = 0.0;
    for (var i = 0; i < pts.length - 1; i++) {
      sum += NavGeoMath.distanceMeters(pts[i], pts[i + 1]);
    }
    return sum;
  }

  static NavManeuverType _mapValhallaManeuverType(
    int type, {
    required bool isFinalLeg,
  }) {
    switch (type) {
      case 1:
      case 2:
      case 3:
        return NavManeuverType.depart;
      case 4:
      case 5:
      case 6:
        return isFinalLeg
            ? NavManeuverType.arrive
            : NavManeuverType.arriveWaypoint;
      case 7:
      case 8:
        return NavManeuverType.straight;
      case 9:
        return NavManeuverType.slightRight;
      case 10:
        return NavManeuverType.right;
      case 11:
        return NavManeuverType.sharpRight;
      case 12:
        return NavManeuverType.uTurnRight;
      case 13:
        return NavManeuverType.uTurnLeft;
      case 14:
        return NavManeuverType.sharpLeft;
      case 15:
        return NavManeuverType.left;
      case 16:
        return NavManeuverType.slightLeft;
      case 17:
        return NavManeuverType.straight;
      case 18:
      case 19:
        return NavManeuverType.onRamp;
      case 20:
      case 21:
        return NavManeuverType.offRamp;
      case 22:
      case 23:
        return NavManeuverType.forkRight;
      case 24:
        return NavManeuverType.forkLeft;
      case 25:
        return NavManeuverType.merge;
      case 26:
        return NavManeuverType.roundaboutEnter;
      case 27:
        return NavManeuverType.roundaboutExit;
      default:
        return NavManeuverType.straight;
    }
  }
}

/// 纯几何折线自动诱导解析器（无需后端转向指令，自动按拐角生成转向 `NavStep` 与多途经点 `NavLeg`）。
class SimplePolylineRouteParser implements NavRouteParser<List<LatLng>> {
  final String routeId;
  final double averageSpeedMps;
  final double turnAngleThresholdDeg;
  final List<int>? waypointPointIndices;

  const SimplePolylineRouteParser({
    this.routeId = 'simple_polyline_route',
    this.averageSpeedMps = 11.11,
    this.turnAngleThresholdDeg = 28.0,
    this.waypointPointIndices,
  });

  @override
  NavRoute parse(List<LatLng> points) {
    if (points.length < 2) {
      throw ArgumentError.value(
        points.length,
        'points',
        'SimplePolylineRouteParser requires at least 2 points',
      );
    }

    final safeSpeed = averageSpeedMps > 0.5 ? averageSpeedMps : 11.11;
    final legBoundaries = <int>[0];
    if (waypointPointIndices != null) {
      final sorted = waypointPointIndices!
          .where((idx) => idx > 0 && idx < points.length - 1)
          .toSet()
          .toList()
        ..sort();
      legBoundaries.addAll(sorted);
    }
    legBoundaries.add(points.length - 1);

    final steps = <NavStep>[];
    final legs = <NavLeg>[];
    var totalDist = 0.0;
    var totalDur = 0.0;

    for (var legIdx = 0; legIdx < legBoundaries.length - 1; legIdx++) {
      final legStart = legBoundaries[legIdx];
      final legEnd = legBoundaries[legIdx + 1];
      final isFinalLeg = legIdx == legBoundaries.length - 2;
      final legStartStepIdx = steps.length;

      final turnVertices = <({int pointIdx, NavManeuverType maneuver})>[];
      for (var i = legStart + 1; i < legEnd; i++) {
        final dPrev = NavGeoMath.distanceMeters(points[i - 1], points[i]);
        final dNext = NavGeoMath.distanceMeters(points[i], points[i + 1]);
        if (dPrev <= 1.0 || dNext <= 1.0) continue;
        final b1 = NavGeoMath.bearingDegrees(points[i - 1], points[i]);
        final b2 = NavGeoMath.bearingDegrees(points[i], points[i + 1]);
        final delta = NavGeoMath.shortestAngleDelta(b1, b2);
        if (delta.abs() >= turnAngleThresholdDeg) {
          turnVertices.add((pointIdx: i, maneuver: _classifyTurn(delta)));
        }
      }

      final anchors = <({int pointIdx, NavManeuverType maneuver})>[
        (pointIdx: legStart, maneuver: NavManeuverType.depart),
        ...turnVertices,
        (
          pointIdx: legEnd,
          maneuver: isFinalLeg
              ? NavManeuverType.arrive
              : NavManeuverType.arriveWaypoint,
        ),
      ];

      var legDist = 0.0;
      for (var k = 0; k < anchors.length; k++) {
        final startPt = anchors[k].pointIdx;
        final endPt =
            (k + 1 < anchors.length) ? anchors[k + 1].pointIdx : startPt;
        var segDist = 0.0;
        for (var p = startPt; p < endPt; p++) {
          segDist += NavGeoMath.distanceMeters(points[p], points[p + 1]);
        }
        legDist += segDist;
        final segDur = segDist / safeSpeed;
        steps.add(
          NavStep(
            startPointIndex: startPt,
            endPointIndex: endPt,
            legIndex: legIdx,
            maneuverType: anchors[k].maneuver,
            distanceMeters: segDist,
            durationSeconds: segDur,
          ),
        );
      }

      final legDur = legDist / safeSpeed;
      totalDist += legDist;
      totalDur += legDur;

      legs.add(
        NavLeg(
          index: legIdx,
          startPointIndex: legStart,
          endPointIndex: legEnd,
          startStepIndex: legStartStepIdx,
          endStepIndex: steps.length - 1,
          targetWaypoint: points[legEnd],
          distanceMeters: legDist,
          durationSeconds: legDur,
        ),
      );
    }

    return NavRoute(
      id: routeId,
      points: points,
      totalDistanceMeters: totalDist,
      totalDurationSeconds: totalDur,
      steps: steps,
      legs: legs,
    );
  }

  static NavManeuverType _classifyTurn(double signedDeltaDeg) {
    final absD = signedDeltaDeg.abs();
    if (absD >= 150.0) {
      return signedDeltaDeg > 0
          ? NavManeuverType.uTurnRight
          : NavManeuverType.uTurnLeft;
    }
    if (absD >= 115.0) {
      return signedDeltaDeg > 0
          ? NavManeuverType.sharpRight
          : NavManeuverType.sharpLeft;
    }
    if (absD >= 45.0) {
      return signedDeltaDeg > 0 ? NavManeuverType.right : NavManeuverType.left;
    }
    return signedDeltaDeg > 0
        ? NavManeuverType.slightRight
        : NavManeuverType.slightLeft;
  }
}

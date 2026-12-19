import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../types/map_types.dart';
import 'nav_deviation_detector.dart';
import 'nav_geometry.dart';
import 'nav_models.dart';

/// 零副作用、零后端耦合的纯函数多途经点导航核心状态机。
///
/// 严格满足：
/// - 禁用 `DateTime.now()`、`Timer`、网络请求及平台通道调用；
/// - 相同输入轨迹序列在任意倍速离线回放下 100% 产出确定性一致的 [NavStepResult]。
class NavEngine {
  NavRoute? _cachedRouteRef;
  String? _cachedRouteId;
  int? _cachedRoutePointCount;
  PrecomputedRouteGeometry? _cachedGeometry;

  PrecomputedRouteGeometry geometryFor(NavRoute route) {
    if (identical(route, _cachedRouteRef) && _cachedGeometry != null) {
      return _cachedGeometry!;
    }
    final cachedRoute = _cachedRouteRef;
    if (_cachedGeometry != null &&
        cachedRoute != null &&
        _cachedRouteId == route.id &&
        _cachedRoutePointCount == route.points.length &&
        (identical(cachedRoute.points, route.points) ||
            (cachedRoute.totalDistanceMeters == route.totalDistanceMeters &&
                _samePoints(cachedRoute.points, route.points)))) {
      _cachedRouteRef = route;
      return _cachedGeometry!;
    }
    final built = PrecomputedRouteGeometry.fromRoute(route);
    _cachedRouteRef = route;
    _cachedRouteId = route.id;
    _cachedRoutePointCount = route.points.length;
    _cachedGeometry = built;
    return built;
  }

  static bool _samePoints(List<LatLng> a, List<LatLng> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 纯函数单步演化：根据上一帧 [previous] 与最新定位 [location] 计算下一帧状态与语音事件。
  NavStepResult reduce(NavState previous, NavLocation location) {
    if (previous.status == NavStatus.arrived) {
      return NavStepResult(state: previous);
    }

    // 1. 严格拦截乱序或重复时间戳定位包（不倒退进度、不推进偏航计时）
    final lastTs = previous.lastLocationTimestamp;
    if (lastTs != null && !location.timestamp.isAfter(lastTs)) {
      return NavStepResult(state: previous);
    }

    final dtSeconds = lastTs == null
        ? 0.0
        : location.timestamp.difference(lastTs).inMicroseconds / 1e6;

    final route = previous.route;
    final geometry = geometryFor(route);
    if (geometry.segments.isEmpty) {
      return NavStepResult(
        state: previous.copyWith(lastLocationTimestamp: location.timestamp),
      );
    }

    final legIdx = previous.currentLegIndex.clamp(0, route.legs.length - 1);
    final activeLeg = route.legs[legIdx];

    // 2. 在当前活跃 NavLeg 内执行基于累计弧长二分窗口的绑路 + 全段重吸附兜底
    final match = _matchOnLeg(
      geometry: geometry,
      leg: activeLeg,
      routePointCount: route.points.length,
      previous: previous,
      location: location,
      dtSeconds: dtSeconds,
    );

    if (match == null) {
      return NavStepResult(
        state: previous.copyWith(lastLocationTimestamp: location.timestamp),
      );
    }

    final legMinPt = activeLeg.startPointIndex.clamp(0, route.points.length - 1);
    final legMaxPt = math.max(
      legMinPt + 1,
      activeLeg.endPointIndex.clamp(0, route.points.length - 1),
    );
    final legStartS = geometry.arcLengthAtPointIndex(legMinPt);
    final legEndS = geometry.arcLengthAtPointIndex(legMaxPt);

    // 3. 途经点 / 终段目的地到达判定（<= 35m 且临近本段弧长终点，兼顾路边停车并杜绝折返/环路误判）
    final distToLegTarget =
        NavGeoMath.distanceMeters(location.position, activeLeg.targetWaypoint);
    final legRemainingArc = math.max(0.0, legEndS - match.cumulativeArcMeters);
    final hasReachedLegTarget =
        (distToLegTarget <= 35.0 && legRemainingArc <= 80.0) ||
            (legRemainingArc <= 15.0 &&
                match.perpendicularDistanceMeters <= 30.0);

    if (hasReachedLegTarget) {
      return _handleLegTargetReached(
        previous: previous,
        location: location,
        geometry: geometry,
        reachedLegIndex: legIdx,
        match: match,
      );
    }

    // 4. 偏航滞回与自行回归原路线判定
    final devEval = NavDeviationDetector.evaluate(
      previousStatus: previous.status,
      previousWindow: previous.deviationWindow,
      location: location,
      dtSeconds: dtSeconds,
      crossTrackDistanceMeters: match.perpendicularDistanceMeters,
      matchedSegmentBearingDeg: match.segment.bearingDeg,
    );

    final voiceEvents = <NavVoiceEvent>[];
    final nextSpoken = Set<String>.of(previous.spokenMilestoneKeys);

    if (devEval.triggeredOffRouteReason != null) {
      final heading = NavDeviationDetector.resolveEffectiveHeading(
        location: location,
        matchedSegmentBearingDeg: match.segment.bearingDeg,
        previousEffectiveHeadingDeg: previous.effectiveHeading,
        isOnRoute: false,
      );
      voiceEvents.add(
        NavVoiceEvent(
          text: '您已偏航，正在为您重新规划路线',
          legIndex: legIdx,
          stepIndex: previous.currentStepIndex,
          milestone: NavVoiceMilestone.offRoute,
          isUrgent: true,
        ),
      );
      final offState = previous.copyWith(
        status: NavStatus.offRoute,
        offRouteReason: devEval.triggeredOffRouteReason,
        snappedPosition: location.position,
        effectiveHeading: heading,
        crossTrackDistanceMeters: match.perpendicularDistanceMeters,
        lastLocationTimestamp: location.timestamp,
        deviationWindow: devEval.window,
      );
      return NavStepResult(
        state: offState,
        voiceEvents: voiceEvents,
        shouldTriggerReroute: true,
      );
    }

    final wasOffRoute = previous.status == NavStatus.offRoute ||
        previous.status == NavStatus.rerouting ||
        previous.status == NavStatus.degradedDirectGuide;

    if (wasOffRoute && !devEval.recoveredToRoute) {
      final heading = NavDeviationDetector.resolveEffectiveHeading(
        location: location,
        matchedSegmentBearingDeg: match.segment.bearingDeg,
        previousEffectiveHeadingDeg: previous.effectiveHeading,
        isOnRoute: false,
      );
      return NavStepResult(
        state: previous.copyWith(
          snappedPosition: location.position,
          effectiveHeading: heading,
          crossTrackDistanceMeters: match.perpendicularDistanceMeters,
          lastLocationTimestamp: location.timestamp,
          deviationWindow: devEval.window,
        ),
      );
    }

    // 5. 正常在途态（或从偏航自行驶回原路恢复 onRoute）
    var currentS = match.cumulativeArcMeters;
    // 静止防微抖：车速 < 1.0 m/s 时不因 GPS 微小抖动回退已走里程
    if (!devEval.recoveredToRoute &&
        location.speedMps < 1.0 &&
        currentS < previous.traveledDistanceMeters &&
        (previous.traveledDistanceMeters - currentS) < 8.0) {
      currentS = previous.traveledDistanceMeters;
    }
    currentS = currentS.clamp(legStartS, legEndS);

    final effectiveHeading = NavDeviationDetector.resolveEffectiveHeading(
      location: location,
      matchedSegmentBearingDeg: match.segment.bearingDeg,
      previousEffectiveHeadingDeg: previous.effectiveHeading,
      isOnRoute: true,
    );

    final totalArc = math.max(geometry.totalArcLengthMeters, 1.0);
    final remRouteDist = math.max(0.0, geometry.totalArcLengthMeters - currentS);
    final remRouteDur =
        route.totalDurationSeconds * (remRouteDist / totalArc).clamp(0.0, 1.0);

    final legSpanArc = math.max(legEndS - legStartS, 1.0);
    final remLegDist = math.max(0.0, legEndS - currentS);
    final remLegDur =
        activeLeg.durationSeconds * (remLegDist / legSpanArc).clamp(0.0, 1.0);

    final stepEval = _evaluateStepAndMilestones(
      route: route,
      leg: activeLeg,
      legIndex: legIdx,
      geometry: geometry,
      currentS: currentS,
      speedMps: location.speedMps,
      spokenKeys: nextSpoken,
      outVoices: voiceEvents,
    );

    final nextState = previous.copyWith(
      status: NavStatus.onRoute,
      clearOffRouteReason: true,
      currentLegIndex: legIdx,
      currentStepIndex: stepEval.stepIndex,
      rawPassedSegmentIndex: match.segment.rawPointStartIndex,
      snappedPosition: match.snappedPoint,
      effectiveHeading: effectiveHeading,
      traveledDistanceMeters: currentS,
      remainingRouteDistanceMeters: remRouteDist,
      remainingRouteDurationSeconds: remRouteDur,
      remainingLegDistanceMeters: remLegDist,
      remainingLegDurationSeconds: remLegDur,
      remainingStepDistanceMeters: stepEval.remainingStepMeters,
      crossTrackDistanceMeters: match.perpendicularDistanceMeters,
      lastLocationTimestamp: location.timestamp,
      spokenMilestoneKeys: nextSpoken,
      deviationWindow: devEval.window,
    );

    return NavStepResult(
      state: nextState,
      voiceEvents: voiceEvents,
      didRecoverToRoute: devEval.recoveredToRoute,
    );
  }

  RouteSnapMatch? _matchOnLeg({
    required PrecomputedRouteGeometry geometry,
    required NavLeg leg,
    required int routePointCount,
    required NavState previous,
    required NavLocation location,
    required double dtSeconds,
  }) {
    final minPt = leg.startPointIndex.clamp(0, routePointCount - 1);
    final maxPt =
        math.max(minPt + 1, leg.endPointIndex.clamp(0, routePointCount - 1));
    final legStartS = geometry.arcLengthAtPointIndex(minPt);
    final legEndS = geometry.arcLengthAtPointIndex(maxPt);

    final isFirstFix = previous.lastLocationTimestamp == null;
    final wasOffRoute = previous.status != NavStatus.onRoute;

    if (isFirstFix || wasOffRoute) {
      return geometry.matchInArcWindow(
        position: location.position,
        minArcMeters: legStartS,
        maxArcMeters: legEndS,
        minRawPointIndex: minPt,
        maxRawPointIndex: maxPt,
        expectedArcMeters:
            isFirstFix ? legStartS : previous.traveledDistanceMeters,
        headingDeg: location.heading,
        speedMps: location.speedMps,
      );
    }

    final sPrev = previous.traveledDistanceMeters.clamp(legStartS, legEndS);
    final forwardWindow =
        math.max(250.0, math.max(0.0, location.speedMps) * dtSeconds * 2.5);
    final minS = math.max(legStartS, sPrev - 50.0);
    final maxS = math.min(legEndS, sPrev + forwardWindow);
    final expectedS = math.min(
      legEndS,
      sPrev + math.max(0.0, location.speedMps) * math.max(0.0, dtSeconds),
    );

    final localMatch = geometry.matchInArcWindow(
      position: location.position,
      minArcMeters: minS,
      maxArcMeters: maxS,
      minRawPointIndex: minPt,
      maxRawPointIndex: maxPt,
      expectedArcMeters: expectedS,
      headingDeg: location.heading,
      speedMps: location.speedMps,
    );

    // 局部窗口低置信度（垂距 > 45m，例如长隧道出洞首包车速为 0 跃迁 600m）触发全段重吸附兜底
    if (localMatch == null || localMatch.perpendicularDistanceMeters > 45.0) {
      final fullLegMatch = geometry.matchInArcWindow(
        position: location.position,
        minArcMeters: legStartS,
        maxArcMeters: legEndS,
        minRawPointIndex: minPt,
        maxRawPointIndex: maxPt,
        expectedArcMeters: null,
        headingDeg: location.heading,
        speedMps: location.speedMps,
      );
      if (fullLegMatch != null &&
          fullLegMatch.perpendicularDistanceMeters <= 25.0) {
        final headingAligned = location.heading == null ||
            !location.heading!.isFinite ||
            NavGeoMath.absAngleDiff(
                  location.heading!,
                  fullLegMatch.segment.bearingDeg,
                ) <
                45.0;
        if (headingAligned) {
          return fullLegMatch;
        }
      }
    }

    return localMatch;
  }

  NavStepResult _handleLegTargetReached({
    required NavState previous,
    required NavLocation location,
    required PrecomputedRouteGeometry geometry,
    required int reachedLegIndex,
    required RouteSnapMatch match,
  }) {
    final route = previous.route;
    final nextSpoken = Set<String>.of(previous.spokenMilestoneKeys);
    final voices = <NavVoiceEvent>[];

    // 尚有后续途经分段：推进至下一 NavLeg
    if (reachedLegIndex < route.legs.length - 1) {
      final reachedLeg = route.legs[reachedLegIndex];
      final wpKey = 'leg:$reachedLegIndex:waypointArrived';
      if (nextSpoken.add(wpKey)) {
        final label =
            (reachedLeg.targetName != null && reachedLeg.targetName!.isNotEmpty)
                ? '已到达途经点${reachedLeg.targetName}，继续前往下一目的地'
                : '已到达途经点，继续前往下一目的地';
        voices.add(
          NavVoiceEvent(
            text: label,
            legIndex: reachedLegIndex,
            stepIndex: reachedLeg.endStepIndex,
            milestone: NavVoiceMilestone.waypointArrived,
            isUrgent: true,
          ),
        );
      }

      final nextLegIdx = reachedLegIndex + 1;
      final nextLeg = route.legs[nextLegIdx];
      final nextMinPt =
          nextLeg.startPointIndex.clamp(0, route.points.length - 1);
      final nextMaxPt = math.max(
        nextMinPt + 1,
        nextLeg.endPointIndex.clamp(0, route.points.length - 1),
      );
      final nextLegStartS = geometry.arcLengthAtPointIndex(nextMinPt);
      final nextLegEndS = geometry.arcLengthAtPointIndex(nextMaxPt);

      final nextMatch = geometry.matchInArcWindow(
            position: location.position,
            minArcMeters: nextLegStartS,
            maxArcMeters: nextLegEndS,
            minRawPointIndex: nextMinPt,
            maxRawPointIndex: nextMaxPt,
            expectedArcMeters: nextLegStartS,
            headingDeg: location.heading,
            speedMps: location.speedMps,
          ) ??
          match;

      final currentS =
          nextMatch.cumulativeArcMeters.clamp(nextLegStartS, nextLegEndS);
      final totalArc = math.max(geometry.totalArcLengthMeters, 1.0);
      final remRouteDist =
          math.max(0.0, geometry.totalArcLengthMeters - currentS);
      final remRouteDur = route.totalDurationSeconds *
          (remRouteDist / totalArc).clamp(0.0, 1.0);
      final nextSpanArc = math.max(nextLegEndS - nextLegStartS, 1.0);
      final remLegDist = math.max(0.0, nextLegEndS - currentS);
      final remLegDur = nextLeg.durationSeconds *
          (remLegDist / nextSpanArc).clamp(0.0, 1.0);

      final heading = NavDeviationDetector.resolveEffectiveHeading(
        location: location,
        matchedSegmentBearingDeg: nextMatch.segment.bearingDeg,
        previousEffectiveHeadingDeg: previous.effectiveHeading,
        isOnRoute: true,
      );

      final nextStepIdx = route.steps.isEmpty
          ? 0
          : nextLeg.startStepIndex.clamp(0, route.steps.length - 1);
      final firstNextStepDist = route.steps.isEmpty
          ? remLegDist
          : route.steps[nextStepIdx].distanceMeters;

      return NavStepResult(
        state: previous.copyWith(
          status: NavStatus.onRoute,
          clearOffRouteReason: true,
          currentLegIndex: nextLegIdx,
          currentStepIndex: nextStepIdx,
          rawPassedSegmentIndex: nextMatch.segment.rawPointStartIndex,
          snappedPosition: nextMatch.snappedPoint,
          effectiveHeading: heading,
          traveledDistanceMeters: currentS,
          remainingRouteDistanceMeters: remRouteDist,
          remainingRouteDurationSeconds: remRouteDur,
          remainingLegDistanceMeters: remLegDist,
          remainingLegDurationSeconds: remLegDur,
          remainingStepDistanceMeters: firstNextStepDist,
          crossTrackDistanceMeters: nextMatch.perpendicularDistanceMeters,
          lastLocationTimestamp: location.timestamp,
          spokenMilestoneKeys: nextSpoken,
          deviationWindow: NavDeviationWindow.empty,
        ),
        voiceEvents: voices,
        didAdvanceWaypoint: true,
        arrivedLegIndex: reachedLegIndex,
      );
    }

    // 最终 NavLeg 到达终点
    const destKey = 'route:destinationArrived';
    if (nextSpoken.add(destKey)) {
      voices.add(
        NavVoiceEvent(
          text: '已到达目的地，本次导航结束',
          legIndex: reachedLegIndex,
          stepIndex: route.steps.isEmpty ? 0 : route.steps.length - 1,
          milestone: NavVoiceMilestone.destinationArrived,
          isUrgent: true,
        ),
      );
    }

    final finalHeading = NavDeviationDetector.resolveEffectiveHeading(
      location: location,
      matchedSegmentBearingDeg: match.segment.bearingDeg,
      previousEffectiveHeadingDeg: previous.effectiveHeading,
      isOnRoute: true,
    );

    return NavStepResult(
      state: previous.copyWith(
        status: NavStatus.arrived,
        clearOffRouteReason: true,
        currentLegIndex: reachedLegIndex,
        currentStepIndex: route.steps.isEmpty ? 0 : route.steps.length - 1,
        rawPassedSegmentIndex: math.max(0, route.points.length - 2),
        snappedPosition: route.legs[reachedLegIndex].targetWaypoint,
        effectiveHeading: finalHeading,
        traveledDistanceMeters: geometry.totalArcLengthMeters,
        remainingRouteDistanceMeters: 0.0,
        remainingRouteDurationSeconds: 0.0,
        remainingLegDistanceMeters: 0.0,
        remainingLegDurationSeconds: 0.0,
        remainingStepDistanceMeters: 0.0,
        crossTrackDistanceMeters: 0.0,
        lastLocationTimestamp: location.timestamp,
        spokenMilestoneKeys: nextSpoken,
        deviationWindow: NavDeviationWindow.empty,
      ),
      voiceEvents: voices,
    );
  }

  ({int stepIndex, double remainingStepMeters}) _evaluateStepAndMilestones({
    required NavRoute route,
    required NavLeg leg,
    required int legIndex,
    required PrecomputedRouteGeometry geometry,
    required double currentS,
    required double speedMps,
    required Set<String> spokenKeys,
    required List<NavVoiceEvent> outVoices,
  }) {
    final steps = route.steps;
    if (steps.isEmpty) {
      final legEndS = geometry.arcLengthAtPointIndex(leg.endPointIndex);
      return (
        stepIndex: 0,
        remainingStepMeters: math.max(0.0, legEndS - currentS),
      );
    }

    final legStartStep = leg.startStepIndex.clamp(0, steps.length - 1);
    final legEndStep =
        math.max(legStartStep, leg.endStepIndex.clamp(0, steps.length - 1));

    var traversalIdx = legStartStep;
    for (var i = legStartStep; i <= legEndStep; i++) {
      final sStart = geometry.arcLengthAtPointIndex(steps[i].startPointIndex);
      final sEnd = geometry.arcLengthAtPointIndex(steps[i].endPointIndex);
      if (sEnd > sStart + 0.5) {
        traversalIdx = i;
        if (currentS <= sEnd + 0.5) {
          break;
        }
      }
    }

    final legStartsWithDepart =
        steps[legStartStep].maneuverType == NavManeuverType.depart;

    final int maneuverIdx;
    final double maneuverS;
    final double approachLengthM;
    NavStep? shortFollowUpStep;
    int? shortFollowUpIdx;

    if (legStartsWithDepart) {
      if (traversalIdx + 1 <= legEndStep) {
        maneuverIdx = traversalIdx + 1;
        final currentSegStep = steps[traversalIdx];
        final turnStep = steps[maneuverIdx];
        final segStartS =
            geometry.arcLengthAtPointIndex(currentSegStep.startPointIndex);
        maneuverS =
            geometry.arcLengthAtPointIndex(currentSegStep.endPointIndex);
        approachLengthM =
            math.max(currentSegStep.distanceMeters, maneuverS - segStartS);

        // 检查转弯后紧邻下一动作是否 < 80m
        final afterTurnArc =
            geometry.arcLengthAtPointIndex(turnStep.endPointIndex) -
                geometry.arcLengthAtPointIndex(turnStep.startPointIndex);
        final afterTurnDist = math.max(turnStep.distanceMeters, afterTurnArc);
        if (maneuverIdx + 1 <= legEndStep &&
            afterTurnDist > 0.5 &&
            afterTurnDist < 80.0) {
          final candidate = steps[maneuverIdx + 1];
          if (candidate.maneuverType != NavManeuverType.arrive &&
              candidate.maneuverType != NavManeuverType.arriveWaypoint &&
              candidate.maneuverType != NavManeuverType.depart) {
            shortFollowUpStep = candidate;
            shortFollowUpIdx = maneuverIdx + 1;
          }
        }
      } else {
        maneuverIdx = traversalIdx;
        maneuverS =
            geometry.arcLengthAtPointIndex(steps[traversalIdx].endPointIndex);
        approachLengthM = steps[traversalIdx].distanceMeters;
      }
    } else {
      maneuverIdx = traversalIdx;
      final turnStep = steps[maneuverIdx];
      final segStartS =
          geometry.arcLengthAtPointIndex(turnStep.startPointIndex);
      maneuverS = geometry.arcLengthAtPointIndex(turnStep.endPointIndex);
      approachLengthM =
          math.max(turnStep.distanceMeters, maneuverS - segStartS);

      if (maneuverIdx + 1 <= legEndStep) {
        final candidate = steps[maneuverIdx + 1];
        final nextArc =
            geometry.arcLengthAtPointIndex(candidate.endPointIndex) -
                geometry.arcLengthAtPointIndex(candidate.startPointIndex);
        final nextDist = math.max(candidate.distanceMeters, nextArc);
        if (nextDist > 0.5 &&
            nextDist < 80.0 &&
            candidate.maneuverType != NavManeuverType.arrive &&
            candidate.maneuverType != NavManeuverType.arriveWaypoint &&
            candidate.maneuverType != NavManeuverType.depart) {
          shortFollowUpStep = candidate;
          shortFollowUpIdx = maneuverIdx + 1;
        }
      }
    }

    final remStepM = math.max(0.0, maneuverS - currentS);
    final targetStep = steps[maneuverIdx];
    if (targetStep.maneuverType == NavManeuverType.depart) {
      return (stepIndex: maneuverIdx, remainingStepMeters: remStepM);
    }

    final safeSpeed = math.max(0.0, speedMps);
    final preWarnThreshold = math.max(200.0, safeSpeed * 15.0);
    final actionThreshold = math.max(40.0, safeSpeed * 5.0);

    final preKey = '$legIndex:$maneuverIdx:preWarning';
    final actKey = '$legIndex:$maneuverIdx:action';

    final isTerminalArrivalStep =
        targetStep.maneuverType == NavManeuverType.arrive ||
            targetStep.maneuverType == NavManeuverType.arriveWaypoint;

    // 1. 动令档（Action）：remaining <= max(40m, speed * 5s)
    if (!isTerminalArrivalStep && remStepM <= actionThreshold) {
      // 若进入动令档，自动标记预告档已消费防止后续倒挂补播
      spokenKeys.add(preKey);
      if (spokenKeys.add(actKey)) {
        String text;
        if (shortFollowUpStep != null && shortFollowUpIdx != null) {
          text =
              '${_buildActionClause(targetStep)}，随后立即${_buildFollowUpClause(shortFollowUpStep)}';
          spokenKeys.add('$legIndex:$shortFollowUpIdx:preWarning');
          spokenKeys.add('$legIndex:$shortFollowUpIdx:action');
        } else if (targetStep.voiceInstruction != null &&
            targetStep.voiceInstruction!.trim().isNotEmpty) {
          text = sanitizeActionVoiceInstruction(
            targetStep.voiceInstruction!,
            targetStep,
          );
        } else {
          text = _buildActionClause(targetStep);
        }
        outVoices.add(
          NavVoiceEvent(
            text: text,
            legIndex: legIndex,
            stepIndex: maneuverIdx,
            milestone: NavVoiceMilestone.action,
            isUrgent: true,
          ),
        );
      }
    } else if (approachLengthM >= 260.0 && remStepM <= preWarnThreshold) {
      // 2. 预告档（Pre-warning）：approach >= 260m 且 remaining <= max(200m, speed * 15s)
      if (spokenKeys.add(preKey)) {
        final distLabel = _formatVoiceDistance(remStepM);
        final roadSuffix = _roadSuffix(targetStep);
        final text =
            '前方$distLabel${targetStep.maneuverType.chineseActionLabel}$roadSuffix';
        outVoices.add(
          NavVoiceEvent(
            text: text,
            legIndex: legIndex,
            stepIndex: maneuverIdx,
            milestone: NavVoiceMilestone.preWarning,
          ),
        );
      }
    }

    return (stepIndex: maneuverIdx, remainingStepMeters: remStepM);
  }

  static final RegExp _leadingStaticDistanceRegex = RegExp(
    r'^(?:(?:沿[^\s，,。]{1,20}?)?(?:向[东南西北前]?(?:偏[东南西北])?)?(?:直行|行驶|步行|骑行)?|前方)(?:约)?\d+(?:\.\d+)?\s*(?:公里|千米|米|km|m)(?:后|处)?[，,\s]*',
    caseSensitive: false,
  );

  static final RegExp _alreadyPrefixedActionRegex = RegExp(
    r'^(?:前方|请|立即|马上|到达|进入|沿)',
  );

  /// 清洗 `action` 动令档（临近路口 ~40m）中后端文案自带的整段静态距离前缀，
  /// 避免在距弯道 40 米时误播“沿XX路行驶150米后右转”等过时距离。
  @visibleForTesting
  static String sanitizeActionVoiceInstruction(String raw, NavStep step) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return _buildActionClause(step);
    }
    final match = _leadingStaticDistanceRegex.firstMatch(trimmed);
    if (match == null) {
      return trimmed;
    }
    final stripped = trimmed.substring(match.end).trim();
    if (stripped.length < 2) {
      return _buildActionClause(step);
    }
    if (_alreadyPrefixedActionRegex.hasMatch(stripped)) {
      return stripped;
    }
    return '前方$stripped';
  }

  static String _buildActionClause(NavStep step) {
    return '前方${step.maneuverType.chineseActionLabel}${_roadSuffix(step)}';
  }

  static String _buildFollowUpClause(NavStep step) {
    return '${step.maneuverType.chineseActionLabel}${_roadSuffix(step)}';
  }

  static String _roadSuffix(NavStep step) {
    final name = step.roadName.trim();
    if (name.isEmpty) return '';
    if (step.maneuverType == NavManeuverType.arrive ||
        step.maneuverType == NavManeuverType.arriveWaypoint) {
      return name;
    }
    return '进入$name';
  }

  static String _formatVoiceDistance(double meters) {
    if (meters >= 1000.0) {
      final km = (meters / 100.0).round() / 10.0;
      final formatted =
          km == km.roundToDouble() ? km.toInt().toString() : km.toStringAsFixed(1);
      return '$formatted公里';
    }
    final rounded = ((meters / 50.0).round() * 50).clamp(50, 950);
    return '$rounded米';
  }
}

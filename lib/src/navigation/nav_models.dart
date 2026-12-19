import 'package:flutter/foundation.dart';

import '../types/map_types.dart';

/// 标准转向动作枚举（与算路后端彻底解耦）。
enum NavManeuverType {
  depart,
  straight,
  slightLeft,
  left,
  sharpLeft,
  uTurnLeft,
  slightRight,
  right,
  sharpRight,
  uTurnRight,
  merge,
  onRamp,
  offRamp,
  forkLeft,
  forkRight,
  roundaboutEnter,
  roundaboutExit,
  arriveWaypoint,
  arrive;

  /// 内置中文诱导动作短语。
  String get chineseActionLabel {
    switch (this) {
      case NavManeuverType.depart:
        return '出发';
      case NavManeuverType.straight:
        return '直行';
      case NavManeuverType.slightLeft:
        return '靠左行驶';
      case NavManeuverType.left:
        return '左转';
      case NavManeuverType.sharpLeft:
        return '向左急转';
      case NavManeuverType.uTurnLeft:
      case NavManeuverType.uTurnRight:
        return '掉头';
      case NavManeuverType.slightRight:
        return '靠右行驶';
      case NavManeuverType.right:
        return '右转';
      case NavManeuverType.sharpRight:
        return '向右急转';
      case NavManeuverType.merge:
        return '汇入主路';
      case NavManeuverType.onRamp:
        return '驶入匝道';
      case NavManeuverType.offRamp:
        return '驶出匝道';
      case NavManeuverType.forkLeft:
        return '靠左进入岔路';
      case NavManeuverType.forkRight:
        return '靠右进入岔路';
      case NavManeuverType.roundaboutEnter:
        return '进入环岛';
      case NavManeuverType.roundaboutExit:
        return '驶出环岛';
      case NavManeuverType.arriveWaypoint:
        return '到达途经点';
      case NavManeuverType.arrive:
        return '到达目的地';
    }
  }
}

/// 导航会话核心状态。
enum NavStatus {
  idle,
  onRoute,
  offRoute,
  rerouting,
  degradedDirectGuide,
  arrived,
}

/// 偏航触发原因。
enum OffRouteReason {
  distanceExceeded,
  wrongDirection,
}

/// 语音播报优先级（工业级 4 级仲裁模型：数值越大优先级越高）。
enum NavVoicePriority {
  /// P3：开场安全提醒、常规系统确认（最低优先，绝不打断导航引导）
  intro(0),

  /// P2：远距预告（preWarning，200m+），排队不打断，超时自动淘汰
  guidance(1),

  /// P1：临近实操动令（action，<= max(40m, speed*5s)），可打断 P3/P2
  action(2),

  /// P0：偏航重算、途经点/终点到达（最高优先，立即打断一切并清空过期队列）
  critical(3);

  final int rank;
  const NavVoicePriority(this.rank);
}

/// 语音播报里程碑档位。
enum NavVoiceMilestone {
  preWarning,
  action,
  waypointArrived,
  destinationArrived,
  offRoute,
}

/// 纯函数状态机产出的语音播报事件（不包含任何平台 TTS 副作用）。
@immutable
class NavVoiceEvent {
  final String text;
  final int legIndex;
  final int stepIndex;
  final NavVoiceMilestone milestone;
  final bool isUrgent;
  final NavVoicePriority? priority;

  const NavVoiceEvent({
    required this.text,
    required this.legIndex,
    required this.stepIndex,
    required this.milestone,
    this.isUrgent = false,
    this.priority,
  });

  /// 有效播报优先级：优先使用显式 [priority]，否则按 [milestone] 确定性映射。
  NavVoicePriority get effectivePriority {
    if (priority != null) return priority!;
    switch (milestone) {
      case NavVoiceMilestone.offRoute:
      case NavVoiceMilestone.waypointArrived:
      case NavVoiceMilestone.destinationArrived:
        return NavVoicePriority.critical;
      case NavVoiceMilestone.action:
        return NavVoicePriority.action;
      case NavVoiceMilestone.preWarning:
        return NavVoicePriority.guidance;
    }
  }
}

/// 相邻必经点（起点→途经点1、途经点1→终点）之间的独立履约分段。
@immutable
class NavLeg {
  final int index;
  final int startPointIndex;
  final int endPointIndex;
  final int startStepIndex;
  final int endStepIndex;
  final LatLng targetWaypoint;
  final String? targetName;
  final double distanceMeters;
  final double durationSeconds;

  const NavLeg({
    required this.index,
    required this.startPointIndex,
    required this.endPointIndex,
    required this.startStepIndex,
    required this.endStepIndex,
    required this.targetWaypoint,
    this.targetName,
    required this.distanceMeters,
    required this.durationSeconds,
  });
}

/// 单步转向诱导节点。
@immutable
class NavStep {
  final int startPointIndex;
  final int endPointIndex;
  final int legIndex;
  final NavManeuverType maneuverType;
  final String roadName;
  final double distanceMeters;
  final double durationSeconds;
  final String? voiceInstruction;

  const NavStep({
    required this.startPointIndex,
    required this.endPointIndex,
    this.legIndex = 0,
    required this.maneuverType,
    this.roadName = '',
    required this.distanceMeters,
    required this.durationSeconds,
    this.voiceInstruction,
  });
}

/// 标准跨端导航路线模型（所有点位严格为 WGS-84）。
@immutable
class NavRoute {
  final String id;
  final List<LatLng> points;
  final double totalDistanceMeters;
  final double totalDurationSeconds;
  final List<NavStep> steps;
  final List<NavLeg> legs;

  NavRoute({
    required this.id,
    required List<LatLng> points,
    required this.totalDistanceMeters,
    required this.totalDurationSeconds,
    required List<NavStep> steps,
    List<NavLeg>? legs,
  })  : assert(points.length >= 2, 'NavRoute.points must contain at least 2 points'),
        points = List<LatLng>.unmodifiable(points),
        steps = List<NavStep>.unmodifiable(steps),
        legs = List<NavLeg>.unmodifiable(
          (legs != null && legs.isNotEmpty)
              ? legs
              : <NavLeg>[
                  NavLeg(
                    index: 0,
                    startPointIndex: 0,
                    endPointIndex: points.length - 1,
                    startStepIndex: 0,
                    endStepIndex: steps.isEmpty ? 0 : steps.length - 1,
                    targetWaypoint: points.last,
                    distanceMeters: totalDistanceMeters,
                    durationSeconds: totalDurationSeconds,
                  ),
                ],
        );
}

/// 宿主注入的标准化单帧定位样本（严格 WGS-84，携带权威时间戳）。
@immutable
class NavLocation {
  final LatLng position;
  final double? heading;
  final double speedMps;
  final double horizontalAccuracyM;
  final DateTime timestamp;

  const NavLocation({
    required this.position,
    this.heading,
    this.speedMps = 0.0,
    this.horizontalAccuracyM = 10.0,
    required this.timestamp,
  });
}

/// 偏航滞回检测器的不可变累计窗口状态。
@immutable
class NavDeviationWindow {
  final double offRouteDurationSec;
  final int offRouteSampleCount;
  final double? firstOffRouteDistanceM;
  final double? lastOffRouteDistanceM;
  final double wrongDirectionDurationSec;
  final int wrongDirectionSampleCount;

  const NavDeviationWindow({
    this.offRouteDurationSec = 0.0,
    this.offRouteSampleCount = 0,
    this.firstOffRouteDistanceM,
    this.lastOffRouteDistanceM,
    this.wrongDirectionDurationSec = 0.0,
    this.wrongDirectionSampleCount = 0,
  });

  static const NavDeviationWindow empty = NavDeviationWindow();
}

/// 纯函数导航引擎的完整不可变状态快照。
@immutable
class NavState {
  final NavRoute route;
  final NavStatus status;
  final OffRouteReason? offRouteReason;
  final int currentLegIndex;
  final int currentStepIndex;

  /// 锚定原始 `route.points` 的线段起始下标 `i`（与 `PolylineProgressUpdate.passedSegmentIndex` 1:1 对齐）。
  final int rawPassedSegmentIndex;

  /// 绑路垂足（在途态）或真实定位点（偏航态）。
  final LatLng snappedPosition;

  /// 防抖后的有效车头朝向（`0~360°`）。
  final double effectiveHeading;

  /// 当前累计行驶弧长（米）。
  final double traveledDistanceMeters;

  final double remainingRouteDistanceMeters;
  final double remainingRouteDurationSeconds;
  final double remainingLegDistanceMeters;
  final double remainingLegDurationSeconds;
  final double remainingStepDistanceMeters;
  final double crossTrackDistanceMeters;
  final DateTime? lastLocationTimestamp;
  final Set<String> spokenMilestoneKeys;
  final NavDeviationWindow deviationWindow;

  const NavState({
    required this.route,
    required this.status,
    this.offRouteReason,
    required this.currentLegIndex,
    required this.currentStepIndex,
    required this.rawPassedSegmentIndex,
    required this.snappedPosition,
    required this.effectiveHeading,
    required this.traveledDistanceMeters,
    required this.remainingRouteDistanceMeters,
    required this.remainingRouteDurationSeconds,
    required this.remainingLegDistanceMeters,
    required this.remainingLegDurationSeconds,
    required this.remainingStepDistanceMeters,
    required this.crossTrackDistanceMeters,
    this.lastLocationTimestamp,
    this.spokenMilestoneKeys = const <String>{},
    this.deviationWindow = NavDeviationWindow.empty,
  });

  factory NavState.initial(NavRoute route, {double initialHeading = 0.0}) {
    final firstLeg = route.legs.first;
    final firstStepDist = route.steps.isNotEmpty
        ? route.steps.first.distanceMeters
        : firstLeg.distanceMeters;
    return NavState(
      route: route,
      status: NavStatus.onRoute,
      currentLegIndex: 0,
      currentStepIndex: 0,
      rawPassedSegmentIndex: 0,
      snappedPosition: route.points.first,
      effectiveHeading: initialHeading,
      traveledDistanceMeters: 0.0,
      remainingRouteDistanceMeters: route.totalDistanceMeters,
      remainingRouteDurationSeconds: route.totalDurationSeconds,
      remainingLegDistanceMeters: firstLeg.distanceMeters,
      remainingLegDurationSeconds: firstLeg.durationSeconds,
      remainingStepDistanceMeters: firstStepDist,
      crossTrackDistanceMeters: 0.0,
    );
  }

  NavLeg get currentLeg =>
      route.legs[currentLegIndex.clamp(0, route.legs.length - 1)];

  NavStep? get currentStep {
    if (route.steps.isEmpty) return null;
    return route.steps[currentStepIndex.clamp(0, route.steps.length - 1)];
  }

  NavState copyWith({
    NavRoute? route,
    NavStatus? status,
    OffRouteReason? offRouteReason,
    bool clearOffRouteReason = false,
    int? currentLegIndex,
    int? currentStepIndex,
    int? rawPassedSegmentIndex,
    LatLng? snappedPosition,
    double? effectiveHeading,
    double? traveledDistanceMeters,
    double? remainingRouteDistanceMeters,
    double? remainingRouteDurationSeconds,
    double? remainingLegDistanceMeters,
    double? remainingLegDurationSeconds,
    double? remainingStepDistanceMeters,
    double? crossTrackDistanceMeters,
    DateTime? lastLocationTimestamp,
    Set<String>? spokenMilestoneKeys,
    NavDeviationWindow? deviationWindow,
  }) {
    return NavState(
      route: route ?? this.route,
      status: status ?? this.status,
      offRouteReason:
          clearOffRouteReason ? null : (offRouteReason ?? this.offRouteReason),
      currentLegIndex: currentLegIndex ?? this.currentLegIndex,
      currentStepIndex: currentStepIndex ?? this.currentStepIndex,
      rawPassedSegmentIndex:
          rawPassedSegmentIndex ?? this.rawPassedSegmentIndex,
      snappedPosition: snappedPosition ?? this.snappedPosition,
      effectiveHeading: effectiveHeading ?? this.effectiveHeading,
      traveledDistanceMeters:
          traveledDistanceMeters ?? this.traveledDistanceMeters,
      remainingRouteDistanceMeters:
          remainingRouteDistanceMeters ?? this.remainingRouteDistanceMeters,
      remainingRouteDurationSeconds:
          remainingRouteDurationSeconds ?? this.remainingRouteDurationSeconds,
      remainingLegDistanceMeters:
          remainingLegDistanceMeters ?? this.remainingLegDistanceMeters,
      remainingLegDurationSeconds:
          remainingLegDurationSeconds ?? this.remainingLegDurationSeconds,
      remainingStepDistanceMeters:
          remainingStepDistanceMeters ?? this.remainingStepDistanceMeters,
      crossTrackDistanceMeters:
          crossTrackDistanceMeters ?? this.crossTrackDistanceMeters,
      lastLocationTimestamp:
          lastLocationTimestamp ?? this.lastLocationTimestamp,
      spokenMilestoneKeys: spokenMilestoneKeys ?? this.spokenMilestoneKeys,
      deviationWindow: deviationWindow ?? this.deviationWindow,
    );
  }
}

/// 单步纯函数状态演化结果。
@immutable
class NavStepResult {
  final NavState state;
  final List<NavVoiceEvent> voiceEvents;
  final bool didAdvanceWaypoint;
  final int? arrivedLegIndex;
  final bool shouldTriggerReroute;
  final bool didRecoverToRoute;

  const NavStepResult({
    required this.state,
    this.voiceEvents = const <NavVoiceEvent>[],
    this.didAdvanceWaypoint = false,
    this.arrivedLegIndex,
    this.shouldTriggerReroute = false,
    this.didRecoverToRoute = false,
  });
}

/// 偏航重算请求载荷（自动剔除已到达的历史途经点）。
@immutable
class NavRerouteRequest {
  final NavLocation origin;
  final List<LatLng> remainingWaypoints;
  final LatLng destination;
  final int completedLegCount;

  const NavRerouteRequest({
    required this.origin,
    required this.remainingWaypoints,
    required this.destination,
    required this.completedLegCount,
  });
}

/// 宿主注入的异步算路回调（插件零网络客户端与零服务商绑定）。
typedef NavRerouteProvider = Future<NavRoute?> Function(
  NavRerouteRequest request,
);

/// 路线协议解析器统一契约。
abstract class NavRouteParser<TRaw> {
  NavRoute parse(TRaw rawPayload);
}

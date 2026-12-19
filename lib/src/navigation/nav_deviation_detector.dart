import 'dart:math' as math;

import 'nav_geometry.dart';
import 'nav_models.dart';

/// 偏航滞回判定结果。
class NavDeviationEvaluation {
  final NavDeviationWindow window;
  final OffRouteReason? triggeredOffRouteReason;
  final bool recoveredToRoute;

  const NavDeviationEvaluation({
    required this.window,
    this.triggeredOffRouteReason,
    this.recoveredToRoute = false,
  });
}

/// 航向防抖与多条件滞回偏航检测器（无状态纯函数）。
///
/// 核心防护：
/// 1. `dt > 5.0s`（如隧道出洞长采样间隔）强制重置连续偏航计时窗口，防止单步 `elapsed >= 3.0s` 误判。
/// 2. `speedMps < 1.5`（等红灯静止漂移）或 `horizontalAccuracyM > 50.0` 冻结偏航累计。
/// 3. 动态阈值 `max(30.0, 15.0 + horizontalAccuracyM)` + `>= 3.0s` 且 `>= 3` 个非收敛样本滞回。
/// 4. `speedMps > 3.0` 且航向夹角 `> 135°` 持续 `>= 2.0s` 逆行快通道。
abstract final class NavDeviationDetector {
  static const double maxSampleGapSeconds = 5.0;
  static const double stationarySpeedThresholdMps = 1.5;
  static const double fullGpsHeadingSpeedMps = 4.0;
  static const double headingDeadbandDeg = 1.5;
  static const double headingSharpTurnDeg = 35.0;
  static const double headingRoadBlendMaxDiffDeg = 45.0;
  static const double poorHeadingAccuracyMeters = 25.0;
  static const double unreliableGpsAccuracyMeters = 50.0;
  static const double distanceOffRouteMinDurationSec = 3.0;
  static const int distanceOffRouteMinSamples = 3;
  static const double wrongDirectionMinSpeedMps = 3.0;
  static const double wrongDirectionAngleDeg = 135.0;
  static const double wrongDirectionMinDurationSec = 2.0;

  /// 计算当前动态偏航距离阈值（米）。
  static double dynamicDistanceThreshold(double horizontalAccuracyM) {
    final acc = horizontalAccuracyM.isFinite && horizontalAccuracyM > 0
        ? horizontalAccuracyM
        : 0.0;
    return math.max(30.0, 15.0 + acc);
  }

  /// 航向防抖与圆周角平滑：
  /// 1. 低速（`< 1.5 m/s`）或精度较差（`> 25m`）时锁定绑路切线朝向（在途）或上一帧有效航向（偏航）；
  /// 2. 城市低速区间（`1.5 ~ 4.0 m/s`）且在途小偏角时，按速度连续融合道路切线角与 GPS 航向，消除临界点跳变；
  /// 3. 对最终目标航向执行最短圆周角（SLERP/EMA）低通滤波与 `1.5°` 微抖死区抑制，兼顾直线稳像与路口转向灵敏度。
  static double resolveEffectiveHeading({
    required NavLocation location,
    required double matchedSegmentBearingDeg,
    required double previousEffectiveHeadingDeg,
    required bool isOnRoute,
  }) {
    final rawHeading = location.heading;
    final hasReliableGpsHeading = rawHeading != null &&
        rawHeading.isFinite &&
        location.speedMps >= stationarySpeedThresholdMps &&
        location.horizontalAccuracyM <= poorHeadingAccuracyMeters;

    final roadBearing = NavGeoMath.normalizeHeading(matchedSegmentBearingDeg);
    final prevHeading = previousEffectiveHeadingDeg.isFinite
        ? NavGeoMath.normalizeHeading(previousEffectiveHeadingDeg)
        : null;

    final double targetHeading;
    if (hasReliableGpsHeading) {
      final gpsBearing = NavGeoMath.normalizeHeading(rawHeading);
      if (isOnRoute && location.speedMps < fullGpsHeadingSpeedMps) {
        final diffFromRoad = NavGeoMath.absAngleDiff(roadBearing, gpsBearing);
        if (diffFromRoad <= headingRoadBlendMaxDiffDeg) {
          final gpsWeight = ((location.speedMps - stationarySpeedThresholdMps) /
                  (fullGpsHeadingSpeedMps - stationarySpeedThresholdMps))
              .clamp(0.0, 1.0);
          final roadToGps = NavGeoMath.shortestAngleDelta(
            roadBearing,
            gpsBearing,
          );
          targetHeading =
              NavGeoMath.normalizeHeading(roadBearing + roadToGps * gpsWeight);
        } else {
          // 明显转向（>45°）时立刻信任 GPS 航向，不拖慢入弯视角
          targetHeading = gpsBearing;
        }
      } else {
        targetHeading = gpsBearing;
      }
    } else {
      targetHeading = isOnRoute
          ? roadBearing
          : (prevHeading ?? roadBearing);
    }

    if (prevHeading == null) {
      return targetHeading;
    }

    final delta = NavGeoMath.shortestAngleDelta(prevHeading, targetHeading);
    if (delta.abs() < headingDeadbandDeg) {
      return prevHeading;
    }

    final double alpha;
    if (delta.abs() >= headingSharpTurnDeg) {
      alpha = 0.65;
    } else if (location.speedMps >= 8.0) {
      alpha = 0.50;
    } else if (location.speedMps >= fullGpsHeadingSpeedMps) {
      alpha = 0.35;
    } else {
      alpha = 0.25;
    }

    return NavGeoMath.normalizeHeading(prevHeading + delta * alpha);
  }

  /// 演化偏航累计窗口并判定是否触发偏航或回归原路线。
  static NavDeviationEvaluation evaluate({
    required NavStatus previousStatus,
    required NavDeviationWindow previousWindow,
    required NavLocation location,
    required double dtSeconds,
    required double crossTrackDistanceMeters,
    required double matchedSegmentBearingDeg,
  }) {
    final threshold = dynamicDistanceThreshold(location.horizontalAccuracyM);
    final wasOffRoute = previousStatus == NavStatus.offRoute ||
        previousStatus == NavStatus.rerouting ||
        previousStatus == NavStatus.degradedDirectGuide;

    // 偏航态下检测用户是否已自行驶回原路线
    if (wasOffRoute) {
      final headingOk = location.heading == null ||
          !location.heading!.isFinite ||
          location.speedMps < 2.0 ||
          NavGeoMath.absAngleDiff(location.heading!, matchedSegmentBearingDeg) <=
              60.0;
      if (crossTrackDistanceMeters <= 25.0 && headingOk) {
        return const NavDeviationEvaluation(
          window: NavDeviationWindow.empty,
          recoveredToRoute: true,
        );
      }
      return const NavDeviationEvaluation(window: NavDeviationWindow.empty);
    }

    // 超过 5.0s 长间隔（如隧道盲区恢复首包）强制重置累计器，绝不累加盲区时长
    final baseWindow = dtSeconds > maxSampleGapSeconds
        ? NavDeviationWindow.empty
        : previousWindow;
    final stepDt = dtSeconds > maxSampleGapSeconds
        ? 0.0
        : math.max(0.0, dtSeconds);

    // 免检保护：红灯静止漂移或极差 GPS 精度冻结偏航计时
    if (location.speedMps < stationarySpeedThresholdMps ||
        location.horizontalAccuracyM > unreliableGpsAccuracyMeters) {
      if (crossTrackDistanceMeters <= threshold * 0.75) {
        return const NavDeviationEvaluation(window: NavDeviationWindow.empty);
      }
      return NavDeviationEvaluation(window: baseWindow);
    }

    // 1. 逆行快通道检测
    var nextWrongDur = 0.0;
    var nextWrongCount = 0;
    final rawHeading = location.heading;
    if (location.speedMps > wrongDirectionMinSpeedMps &&
        rawHeading != null &&
        rawHeading.isFinite) {
      final angleDiff =
          NavGeoMath.absAngleDiff(rawHeading, matchedSegmentBearingDeg);
      if (angleDiff > wrongDirectionAngleDeg) {
        nextWrongDur = baseWindow.wrongDirectionDurationSec + stepDt;
        nextWrongCount = baseWindow.wrongDirectionSampleCount + 1;
        if (nextWrongDur >= wrongDirectionMinDurationSec &&
            nextWrongCount >= 2) {
          return const NavDeviationEvaluation(
            window: NavDeviationWindow.empty,
            triggeredOffRouteReason: OffRouteReason.wrongDirection,
          );
        }
      } else if (angleDiff > 110.0) {
        nextWrongDur = baseWindow.wrongDirectionDurationSec;
        nextWrongCount = baseWindow.wrongDirectionSampleCount;
      }
    }

    // 2. 垂距超阈值滞回检测（需连续 >= 3.0s、>= 3 样本且未呈明显收敛趋势）
    if (crossTrackDistanceMeters > threshold) {
      final nextOffDur = baseWindow.offRouteDurationSec + stepDt;
      final nextOffCount = baseWindow.offRouteSampleCount + 1;
      final firstDist =
          baseWindow.firstOffRouteDistanceM ?? crossTrackDistanceMeters;
      final prevDist =
          baseWindow.lastOffRouteDistanceM ?? crossTrackDistanceMeters;

      final isConverging = crossTrackDistanceMeters < firstDist - 5.0 &&
          crossTrackDistanceMeters < prevDist - 1.0;

      final updatedWindow = NavDeviationWindow(
        offRouteDurationSec: nextOffDur,
        offRouteSampleCount: nextOffCount,
        firstOffRouteDistanceM: firstDist,
        lastOffRouteDistanceM: crossTrackDistanceMeters,
        wrongDirectionDurationSec: nextWrongDur,
        wrongDirectionSampleCount: nextWrongCount,
      );

      if (nextOffDur >= distanceOffRouteMinDurationSec &&
          nextOffCount >= distanceOffRouteMinSamples &&
          !isConverging) {
        return const NavDeviationEvaluation(
          window: NavDeviationWindow.empty,
          triggeredOffRouteReason: OffRouteReason.distanceExceeded,
        );
      }
      return NavDeviationEvaluation(window: updatedWindow);
    }

    return NavDeviationEvaluation(
      window: NavDeviationWindow(
        wrongDirectionDurationSec: nextWrongDur,
        wrongDirectionSampleCount: nextWrongCount,
      ),
    );
  }
}

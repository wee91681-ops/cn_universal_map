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

  /// 航向防抖：低速（`< 1.5 m/s`）或精度较差（`> 25m`）时锁定绑路切线朝向（在途）或上一帧有效航向（偏航）。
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

    if (hasReliableGpsHeading) {
      return NavGeoMath.normalizeHeading(rawHeading);
    }
    return isOnRoute
        ? NavGeoMath.normalizeHeading(matchedSegmentBearingDeg)
        : NavGeoMath.normalizeHeading(previousEffectiveHeadingDeg);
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

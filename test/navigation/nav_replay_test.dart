import 'dart:async';
import 'dart:math' as math;

import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:cn_universal_map/navigation.dart';
import 'package:flutter_test/flutter_test.dart';

const double _kMetersPerLatDeg = 111195.0802335329;

/// 按北向/东向精确米数平移生成确定性测试坐标。
LatLng _offsetMeters(
  LatLng origin, {
  double northM = 0.0,
  double eastM = 0.0,
}) {
  final dLat = northM / _kMetersPerLatDeg;
  final cosLat = math.cos(origin.latitude * math.pi / 180.0);
  final dLng = eastM / (_kMetersPerLatDeg * cosLat);
  return LatLng(origin.latitude + dLat, origin.longitude + dLng);
}

class _SpyNavRenderer implements NavMapRenderer {
  int _seq = 100;
  int _token = 10;
  final List<NavigationFrameUpdate> frames = <NavigationFrameUpdate>[];
  final StreamController<int> takeoverCtrl = StreamController<int>.broadcast();
  int clearCount = 0;

  @override
  int nextNavigationFrameSeq() => ++_seq;

  @override
  int nextNavigationFollowToken() => ++_token;

  @override
  Future<void> syncNavigationFrame(NavigationFrameUpdate frame) async {
    frames.add(frame);
  }

  @override
  Future<void> clearNavigationSession({
    String? polylineId,
    bool resetPitchToZero = true,
  }) async {
    clearCount++;
  }

  @override
  Stream<int> get onUserCameraTakeover => takeoverCtrl.stream;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const baseOrigin = LatLng(30.6570, 104.0650);
  final baseTime = DateTime.utc(2026, 5, 1, 9, 0, 0);

  void expectNoNaNInState(NavState s) {
    expect(s.snappedPosition.isValid, isTrue);
    expect(s.effectiveHeading.isFinite, isTrue);
    expect(s.traveledDistanceMeters.isFinite, isTrue);
    expect(s.remainingRouteDistanceMeters.isFinite, isTrue);
    expect(s.remainingRouteDurationSeconds.isFinite, isTrue);
    expect(s.remainingLegDistanceMeters.isFinite, isTrue);
    expect(s.remainingStepDistanceMeters.isFinite, isTrue);
    expect(s.crossTrackDistanceMeters.isFinite, isTrue);
  }

  group('P1 纯函数导航内核九轨离线确定性回放测试矩阵', () {
    test('轨迹 1：正常直行 500m -> 右转 350m -> 终点到达（零误偏航、零复读、零 NaN）', () {
      final p0 = baseOrigin;
      final p1 = _offsetMeters(p0, northM: 250.0);
      final p2 = _offsetMeters(p0, northM: 500.0);
      final p3 = _offsetMeters(p2, eastM: 175.0);
      final p4 = _offsetMeters(p2, eastM: 350.0);

      final route = NavRoute(
        id: 'traj_1',
        points: <LatLng>[p0, p1, p2, p3, p4],
        totalDistanceMeters: 850.0,
        totalDurationSeconds: 85.0,
        steps: const <NavStep>[
          NavStep(
            startPointIndex: 0,
            endPointIndex: 2,
            maneuverType: NavManeuverType.depart,
            roadName: '天府大道',
            distanceMeters: 500.0,
            durationSeconds: 50.0,
          ),
          NavStep(
            startPointIndex: 2,
            endPointIndex: 4,
            maneuverType: NavManeuverType.right,
            roadName: '锦城大道',
            distanceMeters: 350.0,
            durationSeconds: 35.0,
          ),
          NavStep(
            startPointIndex: 4,
            endPointIndex: 4,
            maneuverType: NavManeuverType.arrive,
            distanceMeters: 0.0,
            durationSeconds: 0.0,
          ),
        ],
      );

      final engine = NavEngine();
      var state = NavState.initial(route);
      final voices = <NavVoiceEvent>[];

      var sec = 0;
      // 北向以 10 m/s 行驶 50s (0..500m)
      for (var d = 0.0; d <= 500.0; d += 10.0, sec++) {
        final res = engine.reduce(
          state,
          NavLocation(
            position: _offsetMeters(p0, northM: d, eastM: 2.0),
            heading: 0.0,
            speedMps: 10.0,
            horizontalAccuracyM: 8.0,
            timestamp: baseTime.add(Duration(seconds: sec)),
          ),
        );
        state = res.state;
        expectNoNaNInState(state);
        expect(state.status, NavStatus.onRoute);
        voices.addAll(res.voiceEvents);
      }

      // 东向以 10 m/s 行驶 35s (0..350m) 直至到达终点
      for (var e = 10.0; e <= 350.0; e += 10.0, sec++) {
        final res = engine.reduce(
          state,
          NavLocation(
            position: _offsetMeters(p2, eastM: e),
            heading: 90.0,
            speedMps: 10.0,
            horizontalAccuracyM: 8.0,
            timestamp: baseTime.add(Duration(seconds: sec)),
          ),
        );
        state = res.state;
        expectNoNaNInState(state);
        voices.addAll(res.voiceEvents);
      }

      expect(state.status, NavStatus.arrived);
      expect(state.remainingRouteDistanceMeters, 0.0);

      // 每个 (legIndex, stepIndex, milestone) 严格只播报 1 次，零复读
      final uniqueMilestoneKeys = voices
          .map((v) => '${v.legIndex}:${v.stepIndex}:${v.milestone.name}')
          .toSet();
      expect(uniqueMilestoneKeys.length, equals(voices.length));

      final turnPreWarnings = voices
          .where(
            (v) =>
                v.milestone == NavVoiceMilestone.preWarning && v.stepIndex == 1,
          )
          .toList();
      final arrivePreWarnings = voices
          .where(
            (v) =>
                v.milestone == NavVoiceMilestone.preWarning && v.stepIndex == 2,
          )
          .toList();
      final actions =
          voices.where((v) => v.milestone == NavVoiceMilestone.action).toList();
      final arrivals = voices
          .where((v) => v.milestone == NavVoiceMilestone.destinationArrived)
          .toList();

      expect(turnPreWarnings.length, 1);
      expect(turnPreWarnings.single.text, contains('右转进入锦城大道'));
      expect(arrivePreWarnings.length, 1);
      expect(arrivePreWarnings.single.text, contains('到达目的地'));
      expect(actions.length, 1);
      expect(actions.single.text, equals('前方右转进入锦城大道'));
      expect(arrivals.length, 1);
    });

    test('轨迹 2：等红灯静止期间 GPS 横向随机漂移 45m 持续 20s（冻结偏航计时、锁定切线朝向零乱转）', () {
      final route = const SimplePolylineRouteParser(routeId: 'traj_2').parse(
        <LatLng>[
          baseOrigin,
          _offsetMeters(baseOrigin, northM: 600.0),
        ],
      );

      final engine = NavEngine();
      var state = NavState.initial(route);

      // 先正常行驶至 200m 路口
      for (var t = 0; t < 20; t++) {
        state = engine
            .reduce(
              state,
              NavLocation(
                position: _offsetMeters(baseOrigin, northM: t * 10.0),
                heading: 0.0,
                speedMps: 10.0,
                timestamp: baseTime.add(Duration(seconds: t)),
              ),
            )
            .state;
      }
      expect(state.status, NavStatus.onRoute);

      // 红灯停车 20s：车速 0.4 m/s (< 1.5)，GPS 横向漂移 45m 且罗盘乱跳 215°
      for (var t = 20; t < 40; t++) {
        final res = engine.reduce(
          state,
          NavLocation(
            position: _offsetMeters(
              baseOrigin,
              northM: 195.0,
              eastM: 45.0,
            ),
            heading: 215.0,
            speedMps: 0.4,
            horizontalAccuracyM: 18.0,
            timestamp: baseTime.add(Duration(seconds: t)),
          ),
        );
        state = res.state;
        expect(state.status, NavStatus.onRoute);
        expect(res.shouldTriggerReroute, isFalse);
        // 航向防抖必须锁定在北向切线 0° 附近，不被 215° 低速噪声污染
        expect(state.effectiveHeading, closeTo(0.0, 1.0));
      }
    });

    test('轨迹 3：8 字形自相交重叠路线交叉口两次正交穿越（航向惩罚防跳段误吸）', () {
      // 路线在 north=200, east=0 处自相交：
      // 第 1 次：0 -> (N400, E0) 北向穿越交叉点 (s ≈ 200m, bearing = 0°)
      // 随后环绕：(N400, E200) -> (N200, E200)
      // 第 2 次：(N200, E200) -> (N200, E-200) 西向再次穿越同一交叉点 (N200, E0, bearing = 270°)
      final pts = <LatLng>[
        baseOrigin, // 0: (0, 0)
        _offsetMeters(baseOrigin, northM: 200.0), // 1: (200, 0) 交叉点第1次
        _offsetMeters(baseOrigin, northM: 400.0), // 2: (400, 0)
        _offsetMeters(baseOrigin, northM: 400.0, eastM: 200.0), // 3: (400, 200)
        _offsetMeters(baseOrigin, northM: 200.0, eastM: 200.0), // 4: (200, 200)
        _offsetMeters(baseOrigin, northM: 200.0, eastM: 0.0), // 5: (200, 0) 交叉点第2次
        _offsetMeters(baseOrigin, northM: 200.0, eastM: -200.0), // 6: 终点
      ];
      final route = const SimplePolylineRouteParser(routeId: 'traj_3').parse(pts);
      final engine = NavEngine();
      var state = NavState.initial(route);
      var sec = 0;

      // 第 1 次北向驶过交叉点 (0 -> 400m)
      for (var n = 0.0; n <= 400.0; n += 20.0, sec++) {
        state = engine
            .reduce(
              state,
              NavLocation(
                position: _offsetMeters(baseOrigin, northM: n),
                heading: 0.0,
                speedMps: 12.0,
                timestamp: baseTime.add(Duration(seconds: sec)),
              ),
            )
            .state;
        expect(state.status, NavStatus.onRoute);
        if ((n - 200.0).abs() < 1.0) {
          // 在交叉点 (200, 0) 处必须保持在第 1 段 (s ≈ 200m)，绝不误跳到第 2 次西向段 (s ≈ 1000m)
          expect(state.traveledDistanceMeters, closeTo(200.0, 15.0));
        }
      }

      // 东向段 (N400, E0 -> E200)
      for (var e = 20.0; e <= 200.0; e += 20.0, sec++) {
        state = engine
            .reduce(
              state,
              NavLocation(
                position: _offsetMeters(baseOrigin, northM: 400.0, eastM: e),
                heading: 90.0,
                speedMps: 12.0,
                timestamp: baseTime.add(Duration(seconds: sec)),
              ),
            )
            .state;
      }

      // 南向段 (N400 -> N200, E200)
      for (var n = 380.0; n >= 200.0; n -= 20.0, sec++) {
        state = engine
            .reduce(
              state,
              NavLocation(
                position: _offsetMeters(baseOrigin, northM: n, eastM: 200.0),
                heading: 180.0,
                speedMps: 12.0,
                timestamp: baseTime.add(Duration(seconds: sec)),
              ),
            )
            .state;
      }

      // 第 2 次西向穿越交叉点直达终点 (N200, E200 -> E-200)
      for (var e = 180.0; e >= -200.0; e -= 20.0, sec++) {
        state = engine
            .reduce(
              state,
              NavLocation(
                position: _offsetMeters(baseOrigin, northM: 200.0, eastM: e),
                heading: 270.0,
                speedMps: 12.0,
                timestamp: baseTime.add(Duration(seconds: sec)),
              ),
            )
            .state;
        if (e.abs() < 1.0) {
          // 第 2 次经过交叉点时正确吸附在西向段 (s ≈ 1000m)
          expect(state.traveledDistanceMeters, closeTo(1000.0, 20.0));
        }
      }

      expect(state.status, NavStatus.arrived);
    });

    test('轨迹 4：1.5m 超高密弯道匝道点位（含重合退化点）+ 80km/h (22.22m/s) 高速行驶不锁死窗口、零 NaN', () {
      // 半径 R = 250m 的 90° 弯道 + 直道，总长约 650m，每步弧长仅 1.5m（约 430+ 个高密顶点）
      // 若使用旧式 [-5, +30] 顶点数开窗（仅 45m），1Hz 22.22m/s 或 2s 抖动将瞬间飞出窗口假偏航
      const radius = 250.0;
      final rampPoints = <LatLng>[];
      const totalArcSteps = 420;
      for (var i = 0; i <= totalArcSteps; i++) {
        final s = i * 1.5;
        final theta = (s / radius).clamp(0.0, math.pi * 0.5);
        double north;
        double east;
        if (s <= radius * math.pi * 0.5) {
          north = radius * math.sin(theta);
          east = radius * (1.0 - math.cos(theta));
        } else {
          final extra = s - radius * math.pi * 0.5;
          north = radius;
          east = radius + extra;
        }
        final pt = _offsetMeters(baseOrigin, northM: north, eastM: east);
        rampPoints.add(pt);
        // 故意每 50 点插入一个完全重合的退化点（检验 0/0 -> NaN 防御与 rawPointStartIndex 对齐）
        if (i == 50 || i == 150) {
          rampPoints.add(pt);
        }
      }

      final route =
          const SimplePolylineRouteParser(routeId: 'traj_4').parse(rampPoints);
      final engine = NavEngine();
      var state = NavState.initial(route);

      const speedMps = 22.22; // 80 km/h
      final totalArc = engine.geometryFor(route).totalArcLengthMeters;
      var sec = 0;
      var prevRawIdx = 0;

      for (var s = 0.0; s <= totalArc; s += speedMps, sec++) {
        final theta = (s / radius).clamp(0.0, math.pi * 0.5);
        final double north;
        final double east;
        final double headingDeg;
        if (s <= radius * math.pi * 0.5) {
          north = radius * math.sin(theta);
          east = radius * (1.0 - math.cos(theta));
          headingDeg = theta * 180.0 / math.pi;
        } else {
          north = radius;
          east = radius + (s - radius * math.pi * 0.5);
          headingDeg = 90.0;
        }

        final res = engine.reduce(
          state,
          NavLocation(
            position: _offsetMeters(baseOrigin, northM: north, eastM: east),
            heading: headingDeg,
            speedMps: speedMps,
            horizontalAccuracyM: 6.0,
            timestamp: baseTime.add(Duration(seconds: sec)),
          ),
        );
        state = res.state;
        expectNoNaNInState(state);
        expect(res.shouldTriggerReroute, isFalse);
        expect(state.rawPassedSegmentIndex, greaterThanOrEqualTo(prevRawIdx));
        prevRawIdx = state.rawPassedSegmentIndex;
      }

      // 补一帧精确终点确保完整到达
      state = engine
          .reduce(
            state,
            NavLocation(
              position: rampPoints.last,
              heading: 90.0,
              speedMps: 10.0,
              timestamp: baseTime.add(Duration(seconds: sec + 1)),
            ),
          )
          .state;
      expect(state.status, NavStatus.arrived);
    });

    test('轨迹 5：出长隧道 12s 定位盲区且首包车速为 0 跃迁 550m（重置偏航计时 + 全段重吸附兜底零误偏航）', () {
      final pts = <LatLng>[
        for (var i = 0; i <= 10; i++)
          _offsetMeters(baseOrigin, northM: i * 100.0),
      ];
      final route =
          const SimplePolylineRouteParser(routeId: 'traj_5').parse(pts);
      final engine = NavEngine();
      var state = NavState.initial(route);

      // 进隧道前行驶至 150m
      for (var t = 0; t <= 10; t++) {
        state = engine
            .reduce(
              state,
              NavLocation(
                position: _offsetMeters(baseOrigin, northM: t * 15.0),
                heading: 0.0,
                speedMps: 15.0,
                timestamp: baseTime.add(Duration(seconds: t)),
              ),
            )
            .state;
      }
      expect(state.traveledDistanceMeters, closeTo(150.0, 5.0));

      // 模拟隧道口前最后 1 帧出现 35m 弱信号漂移（已启动 1s 偏航计时），随后失联 12s！
      state = engine
          .reduce(
            state,
            NavLocation(
              position: _offsetMeters(baseOrigin, northM: 160.0, eastM: 38.0),
              heading: 0.0,
              speedMps: 15.0,
              horizontalAccuracyM: 10.0,
              timestamp: baseTime.add(const Duration(seconds: 11)),
            ),
          )
          .state;
      expect(state.status, NavStatus.onRoute);

      // 12s 后（t = 23s, dt = 12s > 5s）在 710m 隧道出口恢复定位，且首包 speedMps = 0.0（超出局部 250m 窗口）
      final tunnelExitRes = engine.reduce(
        state,
        NavLocation(
          position: _offsetMeters(baseOrigin, northM: 710.0, eastM: 5.0),
          heading: 2.0,
          speedMps: 0.0,
          horizontalAccuracyM: 12.0,
          timestamp: baseTime.add(const Duration(seconds: 23)),
        ),
      );
      state = tunnelExitRes.state;

      // 必须被全段重吸附直接推进到 710m，且 dt > 5s 强制清空旧偏航累计，零误偏航！
      expect(state.status, NavStatus.onRoute);
      expect(tunnelExitRes.shouldTriggerReroute, isFalse);
      expect(state.traveledDistanceMeters, closeTo(710.0, 10.0));
      expect(state.deviationWindow.offRouteDurationSec, 0.0);
    });

    test('轨迹 6：乱序与重复时间戳定位包 100% 丢弃（零里程倒退、零偏航计时膨胀）', () {
      final route = const SimplePolylineRouteParser(routeId: 'traj_6').parse(
        <LatLng>[
          baseOrigin,
          _offsetMeters(baseOrigin, northM: 500.0),
        ],
      );
      final engine = NavEngine();
      var state = NavState.initial(route);

      state = engine
          .reduce(
            state,
            NavLocation(
              position: _offsetMeters(baseOrigin, northM: 120.0),
              heading: 0.0,
              speedMps: 12.0,
              timestamp: baseTime.add(const Duration(seconds: 10)),
            ),
          )
          .state;
      expect(state.traveledDistanceMeters, closeTo(120.0, 3.0));

      // 喂入迟到的旧包 (t = 7s, 距离偏离 80m) 与重复时间戳包 (t = 10s)
      final staleRes = engine.reduce(
        state,
        NavLocation(
          position: _offsetMeters(baseOrigin, northM: 30.0, eastM: 80.0),
          heading: 180.0,
          speedMps: 15.0,
          timestamp: baseTime.add(const Duration(seconds: 7)),
        ),
      );
      final dupRes = engine.reduce(
        staleRes.state,
        NavLocation(
          position: _offsetMeters(baseOrigin, northM: 50.0, eastM: 90.0),
          heading: 180.0,
          speedMps: 15.0,
          timestamp: baseTime.add(const Duration(seconds: 10)),
        ),
      );

      expect(dupRes.state.status, NavStatus.onRoute);
      expect(dupRes.state.traveledDistanceMeters, closeTo(120.0, 3.0));
      expect(dupRes.state.deviationWindow.offRouteSampleCount, 0);
    });

    test('轨迹 7：多途经点 Leg 1 到达推进后在 Leg 2 偏航重算，严格剔除已完成 Leg 1 且 frameSeq 单调不回退', () async {
      // Leg 0: 起点 (0,0) -> 途经点1 (N300, E0, "取货点A")
      // Leg 1: 途经点1 (N300, E0) -> 途经点2 (N300, E400, "中转点B")
      // Leg 2: 途经点2 (N300, E400) -> 最终终点 (N600, E400)
      final wp1 = _offsetMeters(baseOrigin, northM: 300.0);
      final wp2 = _offsetMeters(baseOrigin, northM: 300.0, eastM: 400.0);
      final dest = _offsetMeters(baseOrigin, northM: 600.0, eastM: 400.0);
      final pts = <LatLng>[baseOrigin, wp1, wp2, dest];

      final baseParsed = const SimplePolylineRouteParser(
        routeId: 'traj_7_multi',
        waypointPointIndices: <int>[1, 2],
      ).parse(pts);
      final route = NavRoute(
        id: baseParsed.id,
        points: baseParsed.points,
        totalDistanceMeters: baseParsed.totalDistanceMeters,
        totalDurationSeconds: baseParsed.totalDurationSeconds,
        steps: baseParsed.steps,
        legs: <NavLeg>[
          NavLeg(
            index: 0,
            startPointIndex: 0,
            endPointIndex: 1,
            startStepIndex: baseParsed.legs[0].startStepIndex,
            endStepIndex: baseParsed.legs[0].endStepIndex,
            targetWaypoint: wp1,
            targetName: '取货点A',
            distanceMeters: baseParsed.legs[0].distanceMeters,
            durationSeconds: baseParsed.legs[0].durationSeconds,
          ),
          NavLeg(
            index: 1,
            startPointIndex: 1,
            endPointIndex: 2,
            startStepIndex: baseParsed.legs[1].startStepIndex,
            endStepIndex: baseParsed.legs[1].endStepIndex,
            targetWaypoint: wp2,
            targetName: '中转点B',
            distanceMeters: baseParsed.legs[1].distanceMeters,
            durationSeconds: baseParsed.legs[1].durationSeconds,
          ),
          baseParsed.legs[2],
        ],
      );

      final spyRenderer = _SpyNavRenderer();
      final capturedRequests = <NavRerouteRequest>[];
      final voices = <NavVoiceEvent>[];

      final session = NavSessionController(
        initialRoute: route,
        renderer: spyRenderer,
        observeAppLifecycle: false,
        onVoiceEvent: voices.add,
        rerouteProvider: (request) async {
          capturedRequests.add(request);
          // 返回从偏航点直达剩余途经点 wp2 -> dest 的新路线
          return const SimplePolylineRouteParser(
            routeId: 'traj_7_rerouted',
            waypointPointIndices: <int>[1],
          ).parse(<LatLng>[request.origin.position, wp2, dest]);
        },
      )..start();

      var sec = 0;
      // 1. 行驶完成 Leg 0，到达途经点 1 (N290, E0 -> 距 wp1 仅 10m <= 25m)
      for (var n = 0.0; n <= 290.0; n += 29.0, sec++) {
        session.ingestLocation(
          NavLocation(
            position: _offsetMeters(baseOrigin, northM: n),
            heading: 0.0,
            speedMps: 10.0,
            timestamp: baseTime.add(Duration(seconds: sec)),
          ),
        );
      }

      expect(session.value.navState.currentLegIndex, 1);
      expect(
        voices.any(
          (v) =>
              v.milestone == NavVoiceMilestone.waypointArrived &&
              v.text.contains('取货点A'),
        ),
        isTrue,
      );

      final maxSeqBeforeReroute = spyRenderer.frames.last.frameSeq;

      // 2. 在 Leg 1 行驶途中向北偏航 65m 持续 4s (>= 3s 且 >= 3 个点)
      for (var k = 0; k < 4; k++, sec++) {
        session.ingestLocation(
          NavLocation(
            position: _offsetMeters(
              baseOrigin,
              northM: 365.0,
              eastM: 80.0 + k * 12.0,
            ),
            heading: 30.0,
            speedMps: 12.0,
            horizontalAccuracyM: 8.0,
            timestamp: baseTime.add(Duration(seconds: sec)),
          ),
        );
      }

      // 等待异步单飞 rerouteProvider 完成
      await Future<void>.delayed(Duration.zero);

      expect(capturedRequests.length, 1);
      final req = capturedRequests.single;
      // 核心断言：已完成分段数 == 1，已到达的 wp1 被彻底剔除，仅保留未到达的 wp2 与最终终点 dest
      expect(req.completedLegCount, 1);
      expect(req.remainingWaypoints, equals(<LatLng>[wp2]));
      expect(req.destination, equals(dest));

      // 重算切换新路线后 frameSeq 严格单调递增，绝不归零
      expect(session.value.navState.route.id, 'traj_7_rerouted');
      expect(spyRenderer.frames.last.frameSeq, greaterThan(maxSeqBeforeReroute));

      session.dispose();
    });

    test('轨迹 8：弱网重算失败自动降级虚线方位引导（含 7s 防雪崩冷却），中途自行驶回原路自动恢复并完赛', () async {
      final dest = _offsetMeters(baseOrigin, northM: 400.0);
      final route = const SimplePolylineRouteParser(routeId: 'traj_8')
          .parse(<LatLng>[baseOrigin, dest]);
      final spyRenderer = _SpyNavRenderer();
      var rerouteCallCount = 0;

      final session = NavSessionController(
        initialRoute: route,
        renderer: spyRenderer,
        observeAppLifecycle: false,
        rerouteCooldown: const Duration(seconds: 7),
        rerouteProvider: (_) async {
          rerouteCallCount++;
          return null; // 模拟离线/弱网无返回
        },
      )..start();

      var sec = 0;
      session.ingestLocation(
        NavLocation(
          position: _offsetMeters(baseOrigin, northM: 50.0),
          heading: 0.0,
          speedMps: 10.0,
          timestamp: baseTime.add(Duration(seconds: sec++)),
        ),
      );

      // 连续 4s 偏航 60m -> 触发重算 -> 返回 null -> 进入 degradedDirectGuide 虚线引导
      for (var k = 0; k < 4; k++, sec++) {
        session.ingestLocation(
          NavLocation(
            position: _offsetMeters(
              baseOrigin,
              northM: 80.0 + k * 10.0,
              eastM: 60.0,
            ),
            heading: 0.0,
            speedMps: 10.0,
            horizontalAccuracyM: 8.0,
            timestamp: baseTime.add(Duration(seconds: sec)),
          ),
        );
      }
      await Future<void>.delayed(Duration.zero);

      expect(rerouteCallCount, 1);
      expect(session.value.navState.status, NavStatus.degradedDirectGuide);
      expect(session.value.degradedGuidePolyline, isNotNull);
      expect(session.value.degradedGuidePolyline!.dashPattern, isNotNull);
      expect(session.value.degradedDirectDistanceMeters, greaterThan(200.0));

      // 冷却窗口内（仅过 2s < 7s）继续偏航不重复轰炸重算接口
      session.ingestLocation(
        NavLocation(
          position: _offsetMeters(baseOrigin, northM: 130.0, eastM: 60.0),
          heading: 0.0,
          speedMps: 10.0,
          timestamp: baseTime.add(Duration(seconds: sec + 2)),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(rerouteCallCount, 1);

      // 司机自行驶回原路线 (east = 5m <= 25m, heading = 0°) -> 自动恢复 onRoute 并清除虚线
      session.ingestLocation(
        NavLocation(
          position: _offsetMeters(baseOrigin, northM: 200.0, eastM: 5.0),
          heading: 0.0,
          speedMps: 10.0,
          timestamp: baseTime.add(Duration(seconds: sec + 5)),
        ),
      );
      expect(session.value.navState.status, NavStatus.onRoute);
      expect(session.value.degradedGuidePolyline, isNull);

      // 继续行驶到达终点
      session.ingestLocation(
        NavLocation(
          position: _offsetMeters(baseOrigin, northM: 395.0),
          heading: 0.0,
          speedMps: 8.0,
          timestamp: baseTime.add(Duration(seconds: sec + 25)),
        ),
      );
      expect(session.value.navState.status, NavStatus.arrived);

      session.dispose();
    });

    test('轨迹 9：< 80m 连续短弯（右转后 55m 立即左转）自动拼接合并播报且零撞车复读', () {
      final p0 = baseOrigin;
      final p1 = _offsetMeters(p0, northM: 400.0); // 第 1 弯：右转
      final p2 = _offsetMeters(p1, eastM: 55.0); // 仅 55m (< 80m) 第 2 弯：左转
      final p3 = _offsetMeters(p2, northM: 300.0); // 终点

      final route = NavRoute(
        id: 'traj_9_short_turns',
        points: <LatLng>[p0, p1, p2, p3],
        totalDistanceMeters: 755.0,
        totalDurationSeconds: 75.5,
        steps: const <NavStep>[
          NavStep(
            startPointIndex: 0,
            endPointIndex: 1,
            maneuverType: NavManeuverType.depart,
            roadName: '人民南路',
            distanceMeters: 400.0,
            durationSeconds: 40.0,
          ),
          NavStep(
            startPointIndex: 1,
            endPointIndex: 2,
            maneuverType: NavManeuverType.right,
            roadName: '红照壁街',
            distanceMeters: 55.0,
            durationSeconds: 5.5,
          ),
          NavStep(
            startPointIndex: 2,
            endPointIndex: 3,
            maneuverType: NavManeuverType.left,
            roadName: '金盾路',
            distanceMeters: 300.0,
            durationSeconds: 30.0,
          ),
          NavStep(
            startPointIndex: 3,
            endPointIndex: 3,
            maneuverType: NavManeuverType.arrive,
            distanceMeters: 0.0,
            durationSeconds: 0.0,
          ),
        ],
      );

      final engine = NavEngine();
      var state = NavState.initial(route);
      final voices = <NavVoiceEvent>[];
      var sec = 0;

      // 1. 沿人民南路北向驶向第 1 个右转弯 (0..400m, speed = 8 m/s -> action 阈值 max(40, 40) = 40m)
      for (var n = 0.0; n <= 400.0; n += 8.0, sec++) {
        final res = engine.reduce(
          state,
          NavLocation(
            position: _offsetMeters(p0, northM: n),
            heading: 0.0,
            speedMps: 8.0,
            timestamp: baseTime.add(Duration(seconds: sec)),
          ),
        );
        state = res.state;
        voices.addAll(res.voiceEvents);
      }

      // 2. 驶过 55m 短路段进入第 2 个左转弯
      for (var e = 11.0; e <= 55.0; e += 11.0, sec++) {
        final res = engine.reduce(
          state,
          NavLocation(
            position: _offsetMeters(p1, eastM: e),
            heading: 90.0,
            speedMps: 8.0,
            timestamp: baseTime.add(Duration(seconds: sec)),
          ),
        );
        state = res.state;
        voices.addAll(res.voiceEvents);
      }

      // 3. 北向行驶 300m 到达终点
      for (var n = 15.0; n <= 300.0; n += 15.0, sec++) {
        final res = engine.reduce(
          state,
          NavLocation(
            position: _offsetMeters(p2, northM: n),
            heading: 0.0,
            speedMps: 10.0,
            timestamp: baseTime.add(Duration(seconds: sec)),
          ),
        );
        state = res.state;
        voices.addAll(res.voiceEvents);
      }

      expect(state.status, NavStatus.arrived);

      final actionVoices =
          voices.where((v) => v.milestone == NavVoiceMilestone.action).toList();
      // 两个相距 55m 的连续转弯在动令档被合并为唯一一条连贯语音，零二次撞车播报！
      expect(actionVoices.length, 1);
      expect(
        actionVoices.single.text,
        equals('前方右转进入红照壁街，随后立即左转进入金盾路'),
      );
    });
  });
}

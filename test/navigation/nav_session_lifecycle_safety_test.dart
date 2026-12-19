import 'dart:async';

import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:cn_universal_map/navigation.dart';
import 'package:flutter_test/flutter_test.dart';

class _StubNavRenderer implements NavMapRenderer {
  int _seq = 0;
  int _token = 0;
  final _takeover = StreamController<int>.broadcast();

  @override
  Stream<int> get onUserCameraTakeover => _takeover.stream;

  @override
  int nextNavigationFrameSeq() => ++_seq;

  @override
  int nextNavigationFollowToken() => ++_token;

  @override
  Future<void> syncNavigationFrame(NavigationFrameUpdate frame) async {}

  @override
  Future<void> clearNavigationSession({
    String? polylineId,
    bool resetPitchToZero = true,
  }) async {}

  void dispose() {
    _takeover.close();
  }
}

NavRoute _buildSimpleRoute() {
  const start = LatLng(30.9768, 104.2824);
  const mid = LatLng(30.9790, 104.2824);
  const end = LatLng(30.9810, 104.2824);
  return NavRoute(
    id: 'lifecycle_route_1',
    points: const <LatLng>[start, mid, end],
    steps: const <NavStep>[
      NavStep(
        startPointIndex: 0,
        endPointIndex: 1,
        maneuverType: NavManeuverType.depart,
        roadName: '测试大道',
        distanceMeters: 240,
        durationSeconds: 25,
      ),
      NavStep(
        startPointIndex: 1,
        endPointIndex: 2,
        maneuverType: NavManeuverType.arrive,
        roadName: '测试终点',
        distanceMeters: 220,
        durationSeconds: 20,
      ),
    ],
    totalDistanceMeters: 460,
    totalDurationSeconds: 45,
  );
}

void main() {
  group('NavSessionController lifecycle & error isolation', () {
    tearDown(() {
      CnUniversalMap.resetForTesting();
    });

    test('stop() 在 await locationSub.cancel() 期间并发 dispose() 不抛 ValueNotifier 异常',
        () async {
      final renderer = _StubNavRenderer();
      addTearDown(renderer.dispose);

      final cancelCompleter = Completer<void>();
      final locationController = StreamController<NavLocation>(
        onCancel: () => cancelCompleter.future,
      );

      final controller = NavSessionController(
        initialRoute: _buildSimpleRoute(),
        renderer: renderer,
        observeAppLifecycle: false,
      );
      controller.start(locationStream: locationController.stream);

      final stopFuture = controller.stop();
      // 模拟 stop() 挂起在 _locationSub.cancel() 期间并发销毁控制器
      controller.dispose();
      cancelCompleter.complete();

      await expectLater(stopFuture, completes);
    });

    test('onVoiceEvent 抛出异常时被安全拦截并记日志，不逃逸为未捕获异步异常', () async {
      final renderer = _StubNavRenderer();
      addTearDown(renderer.dispose);

      final loggedWarnings = <String>[];
      CnUniversalMap.configure(
        MapPluginConfig(
          logger: (level, message, [error, stackTrace]) {
            if (level == MapLogLevel.warning) {
              loggedWarnings.add(message);
            }
          },
        ),
      );

      final uncaughtErrors = <Object>[];
      await runZonedGuarded(
        () async {
          final controller = NavSessionController(
            initialRoute: _buildSimpleRoute(),
            renderer: renderer,
            observeAppLifecycle: false,
            onVoiceEvent: (_) async {
              throw StateError('simulated tts channel failure');
            },
          );
          addTearDown(controller.dispose);
          controller.start();

          // 喂入起点与终点定位以触发到达语音播报事件
          controller.ingestLocation(
            NavLocation(
              position: const LatLng(30.9769, 104.2824),
              heading: 0,
              speedMps: 10,
              horizontalAccuracyM: 5,
              timestamp: DateTime(2026, 12, 17, 12, 0, 0),
            ),
          );
          controller.ingestLocation(
            NavLocation(
              position: const LatLng(30.9810, 104.2824),
              heading: 0,
              speedMps: 5,
              horizontalAccuracyM: 5,
              timestamp: DateTime(2026, 12, 17, 12, 0, 30),
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
        },
        (error, stack) {
          uncaughtErrors.add(error);
        },
      );

      expect(uncaughtErrors, isEmpty);
      expect(
        loggedWarnings.any((m) => m.contains('语音事件回调异常')),
        isTrue,
      );
    });

    test(
      'updateRoute 在重算落点紧邻新首转弯 (<40m) 时先回调 onRouteChanged 再派发新路线首转语音（绝不吞音）',
      () async {
        final renderer = _StubNavRenderer();
        addTearDown(renderer.dispose);

        final callOrder = <String>[];
        final emittedVoices = <NavVoiceEvent>[];

        final controller = NavSessionController(
          initialRoute: _buildSimpleRoute(),
          renderer: renderer,
          observeAppLifecycle: false,
          onRouteChanged: (route) {
            callOrder.add('routeChanged:${route.id}');
          },
          onVoiceEvent: (voice) {
            callOrder.add('voice:${voice.milestone.name}:${voice.text}');
            emittedVoices.add(voice);
          },
        );
        addTearDown(controller.dispose);
        controller.start();

        // 喂入一帧当前位置
        const curPos = LatLng(30.9768, 104.2824);
        controller.ingestLocation(
          NavLocation(
            position: curPos,
            heading: 0,
            speedMps: 4,
            horizontalAccuracyM: 5,
            timestamp: DateTime(2026, 12, 17, 12, 1, 0),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        callOrder.clear();
        emittedVoices.clear();

        // 构造一条新路线：首段仅 30m 即右转进入新干道，使当前位置直接落入 action 阈值内
        const turnPoint = LatLng(30.9768 + 30.0 / 111195.0, 104.2824);
        final endPoint = LatLng(turnPoint.latitude, 104.2870);
        final newRoute = NavRoute(
          id: 'reroute_short_turn',
          points: <LatLng>[curPos, turnPoint, endPoint],
          steps: const <NavStep>[
            NavStep(
              startPointIndex: 0,
              endPointIndex: 1,
              maneuverType: NavManeuverType.depart,
              roadName: '起步小路',
              distanceMeters: 30,
              durationSeconds: 8,
            ),
            NavStep(
              startPointIndex: 1,
              endPointIndex: 2,
              maneuverType: NavManeuverType.right,
              roadName: '新干道',
              distanceMeters: 420,
              durationSeconds: 45,
            ),
          ],
          totalDistanceMeters: 450,
          totalDurationSeconds: 53,
        );

        controller.updateRoute(newRoute);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(emittedVoices, hasLength(1));
        expect(emittedVoices.single.milestone, NavVoiceMilestone.action);
        expect(emittedVoices.single.text, contains('新干道'));
        expect(callOrder.first, 'routeChanged:reroute_short_turn');
        expect(callOrder.last, startsWith('voice:action:'));
      },
    );
  });

  group('NavDeviationDetector.resolveEffectiveHeading 圆周角平滑与低速抑抖', () {
    NavLocation loc({
      required double? heading,
      required double speedMps,
      double accuracy = 5.0,
    }) {
      return NavLocation(
        position: const LatLng(30.9768, 104.2824),
        heading: heading,
        speedMps: speedMps,
        horizontalAccuracyM: accuracy,
        timestamp: DateTime(2026, 12, 17, 12, 0, 0),
      );
    }

    test('低速在途 (2.5 m/s) GPS 航向突跳 24° 时经道路融合与低通平滑后单帧摆幅显著收敛 (<6°)', () {
      final smoothed = NavDeviationDetector.resolveEffectiveHeading(
        location: loc(heading: 24.0, speedMps: 2.5),
        matchedSegmentBearingDeg: 0.0,
        previousEffectiveHeadingDeg: 0.0,
        isOnRoute: true,
      );
      expect(smoothed, greaterThan(0.0));
      expect(smoothed, lessThan(6.0));
    });

    test('跨 0°/360° 圆周角 (355° -> 5°) 沿最短弧顺时针平滑穿越 0°，绝不反向大旋转', () {
      final smoothed = NavDeviationDetector.resolveEffectiveHeading(
        location: loc(heading: 5.0, speedMps: 10.0),
        matchedSegmentBearingDeg: 0.0,
        previousEffectiveHeadingDeg: 355.0,
        isOnRoute: true,
      );
      // 355° + 10° * 0.50 = 360° -> 0.0°
      expect(NavGeoMath.absAngleDiff(smoothed, 0.0), lessThan(0.01));
    });

    test('小于 1.5° 微抖死区保持上一帧航向纹丝不动', () {
      final smoothed = NavDeviationDetector.resolveEffectiveHeading(
        location: loc(heading: 91.2, speedMps: 10.0),
        matchedSegmentBearingDeg: 90.0,
        previousEffectiveHeadingDeg: 90.0,
        isOnRoute: true,
      );
      expect(smoothed, 90.0);
    });

    test('大角度主动入弯 (>= 45°) 立刻信任 GPS 航向并采用高响应系数 (0.65)', () {
      final smoothed = NavDeviationDetector.resolveEffectiveHeading(
        location: loc(heading: 90.0, speedMps: 3.0),
        matchedSegmentBearingDeg: 0.0,
        previousEffectiveHeadingDeg: 0.0,
        isOnRoute: true,
      );
      // 0° + 90° * 0.65 = 58.5°
      expect(smoothed, closeTo(58.5, 0.01));
    });
  });

  group('P2 速度/路口动态缩放与 action 静态距离清洗', () {
    test('computeTargetFollowZoom 城区稳态、高速拉远视野、临近转弯适度放大', () {
      expect(
        NavSessionController.computeTargetFollowZoom(
          baseZoom: 17.0,
          speedMps: 5.0,
          remainingStepMeters: 200.0,
          isTurningManeuver: false,
        ),
        closeTo(17.0, 0.001),
      );

      // 80km/h (22 m/s) 拉远 1.2 级 -> 15.8
      expect(
        NavSessionController.computeTargetFollowZoom(
          baseZoom: 17.0,
          speedMps: 22.0,
          remainingStepMeters: 500.0,
          isTurningManeuver: true,
        ),
        closeTo(15.8, 0.001),
      );

      // >80km/h (28 m/s) 封顶拉远 1.4 级 -> 15.6
      expect(
        NavSessionController.computeTargetFollowZoom(
          baseZoom: 17.0,
          speedMps: 28.0,
          remainingStepMeters: 500.0,
          isTurningManeuver: false,
        ),
        closeTo(15.6, 0.001),
      );

      // 临近真实转弯 30m 且车速 5 m/s：拉近 +0.4 级 -> 17.4
      expect(
        NavSessionController.computeTargetFollowZoom(
          baseZoom: 17.0,
          speedMps: 5.0,
          remainingStepMeters: 30.0,
          isTurningManeuver: true,
        ),
        closeTo(17.4, 0.001),
      );
    });

    test('sanitizeActionVoiceInstruction 清洗过时静态距离前缀且保留无距离自定义提示', () {
      const rightStep = NavStep(
        startPointIndex: 1,
        endPointIndex: 2,
        maneuverType: NavManeuverType.right,
        roadName: '金雁路',
        distanceMeters: 300,
        durationSeconds: 30,
      );

      expect(
        NavEngine.sanitizeActionVoiceInstruction(
          '沿汉州大道行驶150米后右转进入金雁路',
          rightStep,
        ),
        '前方右转进入金雁路',
      );
      expect(
        NavEngine.sanitizeActionVoiceInstruction(
          '前方200米左转进入德阳大道',
          rightStep,
        ),
        '前方左转进入德阳大道',
      );
      expect(
        NavEngine.sanitizeActionVoiceInstruction(
          '行驶1.2公里后靠右行驶',
          rightStep,
        ),
        '前方靠右行驶',
      );
      expect(
        NavEngine.sanitizeActionVoiceInstruction(
          '前方右转进入金雁路，注意右侧非机动车',
          rightStep,
        ),
        '前方右转进入金雁路，注意右侧非机动车',
      );
      expect(
        NavEngine.sanitizeActionVoiceInstruction(
          '直行300米',
          rightStep,
        ),
        '前方右转进入金雁路',
      );
    });
  });
}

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
  });
}

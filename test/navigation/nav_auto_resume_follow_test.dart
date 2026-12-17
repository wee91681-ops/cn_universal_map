import 'dart:async';

import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:cn_universal_map/navigation.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeNavRenderer implements NavMapRenderer {
  final StreamController<int> _takeoverController =
      StreamController<int>.broadcast();
  int _frameSeq = 0;
  int _followToken = 0;
  int dispatchedFrames = 0;

  @override
  Stream<int> get onUserCameraTakeover => _takeoverController.stream;

  @override
  int nextNavigationFrameSeq() => ++_frameSeq;

  @override
  int nextNavigationFollowToken() => ++_followToken;

  @override
  Future<void> syncNavigationFrame(NavigationFrameUpdate frame) async {
    dispatchedFrames++;
  }

  @override
  Future<void> clearNavigationSession({
    String? polylineId,
    bool resetPitchToZero = true,
  }) async {}

  void simulateUserTakeover() {
    _takeoverController.add(_followToken);
  }

  void dispose() {
    _takeoverController.close();
  }
}

NavRoute _sampleRoute() {
  const pts = <LatLng>[
    LatLng(30.9700, 104.2800),
    LatLng(30.9750, 104.2800),
    LatLng(30.9800, 104.2800),
  ];
  return NavRoute(
    id: 'test_route',
    points: pts,
    totalDistanceMeters: 1110.0,
    totalDurationSeconds: 120.0,
    steps: const <NavStep>[
      NavStep(
        startPointIndex: 0,
        endPointIndex: 2,
        maneuverType: NavManeuverType.depart,
        roadName: '测试路',
        distanceMeters: 1110.0,
        durationSeconds: 120.0,
      ),
    ],
  );
}

void main() {
  group('NavSessionController autoResumeFollowDuration', () {
    test('automatically resumes follow after user takeover timeout', () async {
      final renderer = _FakeNavRenderer();
      final session = NavSessionController(
        initialRoute: _sampleRoute(),
        renderer: renderer,
        autoResumeFollowDuration: const Duration(milliseconds: 60),
        observeAppLifecycle: false,
      );
      addTearDown(() {
        session.dispose();
        renderer.dispose();
      });

      session.start();
      expect(session.value.isFollowingCamera, isTrue);

      renderer.simulateUserTakeover();
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(session.value.isFollowingCamera, isFalse);

      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(session.value.isFollowingCamera, isTrue);
    });

    test('pauses auto-resume in background and reschedules upon foreground', () async {
      final renderer = _FakeNavRenderer();
      final session = NavSessionController(
        initialRoute: _sampleRoute(),
        renderer: renderer,
        autoResumeFollowDuration: const Duration(milliseconds: 60),
        observeAppLifecycle: false,
      );
      addTearDown(() {
        session.dispose();
        renderer.dispose();
      });

      session.start();
      renderer.simulateUserTakeover();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(session.value.isFollowingCamera, isFalse);

      session.setAppForeground(false);
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(session.value.isFollowingCamera, isFalse);

      session.setAppForeground(true);
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(session.value.isFollowingCamera, isTrue);
    });

    test('disables auto-resume when autoResumeFollowDuration is null', () async {
      final renderer = _FakeNavRenderer();
      final session = NavSessionController(
        initialRoute: _sampleRoute(),
        renderer: renderer,
        autoResumeFollowDuration: null,
        observeAppLifecycle: false,
      );
      addTearDown(() {
        session.dispose();
        renderer.dispose();
      });

      session.start();
      renderer.simulateUserTakeover();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(session.value.isFollowingCamera, isFalse);
    });

    test('intercepts locationStream errors via onLocationError without crashing session',
        () async {
      final renderer = _FakeNavRenderer();
      final locationController = StreamController<NavLocation>();
      final errors = <Object>[];

      final session = NavSessionController(
        initialRoute: _sampleRoute(),
        renderer: renderer,
        autoResumeFollowDuration: null,
        observeAppLifecycle: false,
        onLocationError: (Object err, StackTrace _) => errors.add(err),
      );
      addTearDown(() async {
        session.dispose();
        renderer.dispose();
        await locationController.close();
      });

      session.start(locationStream: locationController.stream);
      final framesBefore = renderer.dispatchedFrames;

      locationController.addError(StateError('transient gps error'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(errors, hasLength(1));
      expect(errors.first, isA<StateError>());

      locationController.add(
        NavLocation(
          position: const LatLng(30.9710, 104.2800),
          speedMps: 6.0,
          heading: 0.0,
          horizontalAccuracyM: 5.0,
          timestamp: DateTime(2026, 12, 16, 12, 0, 0),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(renderer.dispatchedFrames, greaterThan(framesBefore));
    });

    test('enterOverview disables auto-resume and persists across lifecycle until resumeFollow',
        () async {
      final renderer = _FakeNavRenderer();
      final session = NavSessionController(
        initialRoute: _sampleRoute(),
        renderer: renderer,
        autoResumeFollowDuration: const Duration(milliseconds: 50),
        observeAppLifecycle: false,
      );
      addTearDown(() {
        session.dispose();
        renderer.dispose();
      });

      session.start();
      expect(session.value.isFollowingCamera, isTrue);
      expect(session.value.isOverview, isFalse);

      session.enterOverview();
      expect(session.value.isFollowingCamera, isFalse);
      expect(session.value.isOverview, isTrue);

      // 超时窗口后仍保持全览态，不会意外弹回跟车
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(session.value.isFollowingCamera, isFalse);
      expect(session.value.isOverview, isTrue);

      // 切后台再切前台仍保持全览态
      session.setAppForeground(false);
      session.setAppForeground(true);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(session.value.isFollowingCamera, isFalse);
      expect(session.value.isOverview, isTrue);

      // 显式点击回车头后恢复跟车并退出全览态
      session.resumeFollow(immediate: true);
      expect(session.value.isFollowingCamera, isTrue);
      expect(session.value.isOverview, isFalse);
    });
  });
}

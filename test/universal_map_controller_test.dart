import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeBackend implements MapControllerBackend {
  final List<String> calls = <String>[];
  LatLng? lastMoveTarget;
  double? lastMoveZoom;
  double? lastTopOverlay;
  double? lastBottomOverlay;
  List<LatLng>? lastFitPoints;
  EdgeInsets? lastFitPadding;
  double? lastFitMaxZoom;
  bool disposed = false;

  @override
  MapCapabilities get capabilities => MapCapabilities.appleMapKit;

  @override
  Future<void> moveCamera({
    required LatLng target,
    double? zoom,
    bool resetRotation = true,
    bool animated = true,
    double bottomOverlayHeight = 0,
    double topOverlayHeight = 0,
  }) async {
    calls.add('moveCamera');
    lastMoveTarget = target;
    lastMoveZoom = zoom;
    lastTopOverlay = topOverlayHeight;
    lastBottomOverlay = bottomOverlayHeight;
  }

  @override
  Future<void> fitBounds({
    required List<LatLng> points,
    EdgeInsets padding = const EdgeInsets.all(48),
    double maxZoom = 16.0,
    bool resetRotation = true,
    bool animated = true,
  }) async {
    calls.add('fitBounds');
    lastFitPoints = points;
    lastFitPadding = padding;
    lastFitMaxZoom = maxZoom;
  }

  @override
  Future<void> resetNorth({bool animated = true}) async {
    calls.add('resetNorth');
  }

  final List<Offset> projectedOffsets = <Offset>[];
  LatLng? Function(Offset localPoint)? customProjector;

  @override
  Future<LatLng?> pointToLatLng(Offset localPoint) async {
    calls.add('pointToLatLng');
    projectedOffsets.add(localPoint);
    if (customProjector != null) {
      return customProjector!(localPoint);
    }
    return LatLng(30.0 + localPoint.dy * 0.001, 104.0 + localPoint.dx * 0.001);
  }

  @override
  void dispose() {
    disposed = true;
  }
}

void main() {
  group('UniversalMapController 行为与未就绪指令队列测试', () {
    test('未 attachBackend 前调用的相机指令在就绪后自动重放（保留最新一条）', () async {
      final controller = UniversalMapController();
      expect(controller.isAttached, isFalse);

      // 首帧连续下发两条，仅重放最后一条
      final first = controller.moveCamera(
        target: const LatLng(30.1, 104.1),
        zoom: 12.0,
      );
      final second = controller.moveCamera(
        target: const LatLng(30.9768, 104.2824),
        zoom: 15.5,
        topOverlayHeight: 80,
        bottomOverlayHeight: 320,
      );

      final backend = _FakeBackend();
      controller.attachBackend(backend);
      await Future.wait([first, second]);

      expect(controller.isAttached, isTrue);
      expect(controller.capabilities, equals(MapCapabilities.appleMapKit));
      expect(backend.calls, equals(['moveCamera']));
      expect(backend.lastMoveTarget, equals(const LatLng(30.9768, 104.2824)));
      expect(backend.lastMoveZoom, equals(15.5));
      expect(backend.lastTopOverlay, equals(80));
      expect(backend.lastBottomOverlay, equals(320));

      controller.dispose();
      expect(backend.disposed, isTrue);
    });

    test('fitBounds 空点保护、单点降级 moveCamera 与多点透传', () async {
      final controller = UniversalMapController();
      final backend = _FakeBackend();
      controller.attachBackend(backend);

      // 1. 空点安全忽略
      await controller.fitBounds(points: const []);
      expect(backend.calls, isEmpty);

      // 2. 单点降级为 moveCamera(zoom: min(15, maxZoom)) 并继承上下内边距
      await controller.fitBounds(
        points: const [LatLng(30.6586, 104.0648)],
        padding: const EdgeInsets.fromLTRB(40, 96, 40, 300),
        maxZoom: 16.0,
      );
      expect(backend.calls, equals(['moveCamera']));
      expect(backend.lastMoveTarget, equals(const LatLng(30.6586, 104.0648)));
      expect(backend.lastMoveZoom, equals(15.0));
      expect(backend.lastTopOverlay, equals(96));
      expect(backend.lastBottomOverlay, equals(300));

      // 3. 多点正常走 fitBounds
      const multi = [LatLng(30.65, 104.05), LatLng(30.67, 104.08)];
      await controller.fitBounds(
        points: multi,
        padding: const EdgeInsets.all(50),
        maxZoom: 15.8,
      );
      expect(backend.calls, equals(['moveCamera', 'fitBounds']));
      expect(backend.lastFitPoints, equals(multi));
      expect(backend.lastFitMaxZoom, equals(15.8));

      // 4. pointToLatLng 透传
      final coord = await controller.pointToLatLng(const Offset(10, 20));
      expect(coord, equals(const LatLng(30.02, 104.01)));

      controller.dispose();
    });

    test('dispose 后静默忽略新调用且安全释放挂起 Completer', () async {
      final controller = UniversalMapController();
      final pendingFuture = controller.resetNorth();
      controller.dispose();
      await pendingFuture; // 不应永久挂起

      final lateBackend = _FakeBackend();
      controller.attachBackend(lateBackend);
      expect(lateBackend.disposed, isTrue);
      expect(await controller.pointToLatLng(Offset.zero), isNull);
    });

    test('computeBottomSafeMetrics 按引擎版权带统一计算安全区并防越界', () {
      final iosMetrics = MapCapabilities.appleMapKit.computeBottomSafeMetrics(
        bottomPanelHeight: 150.0,
        stageHeight: 844.0,
      );
      expect(iosMetrics.attributionBandHeight, 34.0);
      expect(iosMetrics.attributionBottomInset, 154.0);
      expect(iosMetrics.floatingControlsBottom, 198.0);
      expect(iosMetrics.cameraBottomObstruction, 188.0);

      // 抽屉极高时动态封顶，绝不撑爆 MapKit layoutMargins
      final clampedIos = MapCapabilities.appleMapKit.computeBottomSafeMetrics(
        bottomPanelHeight: 800.0,
        stageHeight: 844.0,
        topSafeClearance: 100.0,
      );
      expect(clampedIos.attributionBottomInset, 710.0);

      // 瓦片引擎无原生版权带，不额外浪费底边距
      final tileMetrics = MapCapabilities.tileEngine().computeBottomSafeMetrics(
        bottomPanelHeight: 150.0,
        stageHeight: 844.0,
      );
      expect(tileMetrics.attributionBandHeight, 0.0);
      expect(tileMetrics.attributionBottomInset, 150.0);
      expect(tileMetrics.floatingControlsBottom, 160.0);
      expect(tileMetrics.cameraBottomObstruction, 150.0);
    });

    test('capabilitiesListenable 在 attachBackend 与 detachBackend 时同步通知', () {
      final controller = UniversalMapController();
      final history = <MapCapabilities>[];
      controller.capabilitiesListenable.addListener(() {
        history.add(controller.capabilitiesListenable.value);
      });

      // 测试环境未挂载默认回退瓦片引擎能力
      expect(controller.capabilities.attributionBandHeight, 0.0);
      expect(controller.capabilitiesListenable.value, controller.capabilities);

      final backend = _FakeBackend();
      controller.attachBackend(backend);
      expect(controller.capabilities, MapCapabilities.appleMapKit);
      expect(controller.capabilitiesListenable.value, MapCapabilities.appleMapKit);
      expect(history, [MapCapabilities.appleMapKit]);

      controller.detachBackend(backend);
      expect(controller.capabilities.attributionBandHeight, 0.0);
      expect(controller.capabilitiesListenable.value, controller.capabilities);
      expect(history.length, 2);

      controller.dispose();
    });

    test('resolveViewportBounds 并行反投 4 个角点，地图旋转 45° 时不坍缩边界', () async {
      final controller = UniversalMapController();
      final backend = _FakeBackend()
        ..customProjector = (Offset pt) {
          // 模拟 45° 旋转：对角线 (0,0)-(100,100) 共经度 104.0，极值落在 (100,0) 与 (0,100)
          if (pt == Offset.zero) return const LatLng(30.10, 104.00);
          if (pt == const Offset(100, 100)) return const LatLng(30.00, 104.00);
          if (pt == const Offset(100, 0)) return const LatLng(30.05, 104.10);
          if (pt == const Offset(0, 100)) return const LatLng(30.05, 103.90);
          return null;
        };
      controller.attachBackend(backend);

      final bounds = await controller.resolveViewportBounds(
        viewportSize: const Size(100, 100),
        fallbackCenter: const LatLng(30.05, 104.00),
        fallbackZoom: 14.0,
        bufferRatio: 0.0,
      );

      expect(backend.projectedOffsets.length, 4);
      expect(bounds.minLat, lessThanOrEqualTo(30.00));
      expect(bounds.maxLat, greaterThanOrEqualTo(30.10));
      expect(bounds.minLng, lessThanOrEqualTo(103.90));
      expect(bounds.maxLng, greaterThanOrEqualTo(104.10));
      expect(bounds.contains(30.05, 103.91), isTrue);
      expect(bounds.contains(30.05, 104.09), isTrue);
      controller.dispose();
    });

    test('resetNorth 标记编程移动，不触发用户拖拽锁定', () async {
      final controller = UniversalMapController();
      final backend = _FakeBackend();
      controller.attachBackend(backend);

      await controller.resetNorth(animated: false);
      controller.handleCameraMove(
        const CameraPosition(target: LatLng(30.65, 104.06), zoom: 15.0),
        programmaticGuard: const Duration(milliseconds: 800),
      );
      expect(controller.hasUserMovedCamera, isFalse);
      controller.dispose();
    });
  });
}

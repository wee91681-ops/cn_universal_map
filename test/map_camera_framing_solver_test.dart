import 'dart:typed_data';

import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _FramingTestBackend implements MapControllerBackend {
  final List<String> calls = <String>[];
  LatLng? lastTarget;
  double? lastZoom;
  bool? lastResetRotation;
  double? lastTopOverlay;
  double? lastBottomOverlay;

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
    lastTarget = target;
    lastZoom = zoom;
    lastResetRotation = resetRotation;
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
  }

  @override
  Future<void> resetNorth({bool animated = true}) async {
    calls.add('resetNorth');
  }

  @override
  Future<LatLng?> pointToLatLng(Offset localPoint) async {
    calls.add('pointToLatLng');
    // 左上角 (0,0) -> (31.02, 104.26)，右下角 (393,852) -> (30.94, 104.31)
    return LatLng(
      31.02 - (localPoint.dy / 852.0) * 0.08,
      104.26 + (localPoint.dx / 393.0) * 0.05,
    );
  }

  @override
  void dispose() {}
}

void main() {
  group('MapCameraFramingSolver 几何构图与障碍避让单测', () {
    test('Web Mercator 正反投影往返精度误差 < 1e-8', () {
      const sample = LatLng(30.976812, 104.282435);
      final z0 = MapCameraFramingSolver.projectToWorldZ0(sample);
      final roundTrip = MapCameraFramingSolver.unprojectFromWorldZ0(z0);
      expect((roundTrip.latitude - sample.latitude).abs(), lessThan(1e-8));
      expect((roundTrip.longitude - sample.longitude).abs(), lessThan(1e-8));
    });

    test('0.35 收起态抽屉：45pt 水滴针头严格不越过顶栏且视觉位于净舞台内', () {
      const viewport = Size(393, 852);
      const topObs = 102.0;
      const bottomObs = 298.2; // 852 * 0.35
      const routePoints = <LatLng>[
        LatLng(30.9710, 104.2770),
        LatLng(30.9765, 104.2815),
        LatLng(30.9830, 104.2865),
        LatLng(30.9885, 104.2795),
      ];

      final markers = <MapFramingMarker>[
        const MapFramingMarker(
          position: LatLng(30.9710, 104.2770),
          width: 24,
          height: 24,
          anchor: Offset(0.5, 0.5),
          salienceWeight: 0.5,
        ),
        const MapFramingMarker(
          position: LatLng(30.9885, 104.2795),
          width: 36,
          height: 45,
          anchor: Offset(0.5, 1.0),
          salienceWeight: 1.0,
        ),
      ];

      final sol = MapCameraFramingSolver.solve(
        viewportSize: viewport,
        topObstruction: topObs,
        bottomObstruction: bottomObs,
        polylines: const [
          MapFramingPolyline(points: routePoints, strokeWidth: 5.5),
        ],
        markers: markers,
      );

      expect(sol, isNotNull);
      final endPinScreen = MapCameraFramingSolver.projectToScreen(
        point: const LatLng(30.9885, 104.2795),
        cameraCenter: sol!.targetCenter,
        zoom: sol.targetZoom,
        viewportSize: viewport,
      );
      // anchor=(0.5, 1.0) 表示图标顶端在 endPinScreen.dy - 45
      final pinTopY = endPinScreen.dy - 45.0;
      expect(pinTopY, greaterThanOrEqualTo(topObs + 12.0));

      final riderScreen = MapCameraFramingSolver.projectToScreen(
        point: const LatLng(30.9710, 104.2770),
        cameraCenter: sol.targetCenter,
        zoom: sol.targetZoom,
        viewportSize: viewport,
      );
      expect(riderScreen.dy + 12.0, lessThanOrEqualTo(viewport.height - bottomObs - 12.0));
    });

    test('紧贴双轴对角路线撞右下角悬浮按钮列：安全避让且左/上起点绝不溢出屏幕', () {
      const viewport = Size(393, 852);
      const topObs = 96.0;
      const bottomObs = 298.0;
      // 右下角悬浮工具条障碍框
      final fabRect = Rect.fromLTWH(
        viewport.width - 66.0,
        viewport.height - bottomObs - 178.0,
        58.0,
        170.0,
      );

      const nwStart = LatLng(30.6860, 104.0450);
      const seEnd = LatLng(30.6500, 104.0850);

      final sol = MapCameraFramingSolver.solve(
        viewportSize: viewport,
        topObstruction: topObs,
        bottomObstruction: bottomObs,
        polylines: const [
          MapFramingPolyline(points: [nwStart, seEnd], strokeWidth: 6.0),
        ],
        markers: const [
          MapFramingMarker(
            position: nwStart,
            width: 36,
            height: 45,
            anchor: Offset(0.5, 1.0),
          ),
          MapFramingMarker(
            position: seEnd,
            width: 36,
            height: 45,
            anchor: Offset(0.5, 1.0),
          ),
        ],
        obstacles: [fabRect],
      );

      expect(sol, isNotNull);
      expect(sol!.avoidedObstacle, isTrue);

      final startScreen = MapCameraFramingSolver.projectToScreen(
        point: nwStart,
        cameraCenter: sol.targetCenter,
        zoom: sol.targetZoom,
        viewportSize: viewport,
      );
      final endScreen = MapCameraFramingSolver.projectToScreen(
        point: seEnd,
        cameraCenter: sol.targetCenter,
        zoom: sol.targetZoom,
        viewportSize: viewport,
      );

      final startRect = Rect.fromLTRB(
        startScreen.dx - 18,
        startScreen.dy - 45,
        startScreen.dx + 18,
        startScreen.dy,
      );
      final endRect = Rect.fromLTRB(
        endScreen.dx - 18,
        endScreen.dy - 45,
        endScreen.dx + 18,
        endScreen.dy,
      );

      // 1. 终点不与右下角悬浮栏碰撞
      expect(endRect.overlaps(fabRect), isFalse);
      // 2. 起点左边界与顶部绝不越界
      expect(startRect.left, greaterThanOrEqualTo(12.0));
      expect(startRect.top, greaterThanOrEqualTo(topObs + 10.0));
    });

    test('全屏抽屉 (0.90) 净舞台高度不足 minStageHeight 时安全跳过返回 null', () {
      final sol = MapCameraFramingSolver.solve(
        viewportSize: const Size(393, 852),
        topObstruction: 100.0,
        bottomObstruction: 852.0 * 0.90,
        markers: const [
          MapFramingMarker(position: LatLng(30.9768, 104.2824)),
        ],
      );
      expect(sol, isNull);
    });

    test('百米微距单受 250m 街区跨度自然封顶，长跨度单平滑自适应缩放', () {
      const viewport = Size(393, 852);
      final micro = MapCameraFramingSolver.solve(
        viewportSize: viewport,
        topObstruction: 96,
        bottomObstruction: 298,
        polylines: const [
          MapFramingPolyline(
            points: [LatLng(30.9768, 104.2824), LatLng(30.9772, 104.2828)],
          ),
        ],
      );
      final crossCity = MapCameraFramingSolver.solve(
        viewportSize: viewport,
        topObstruction: 96,
        bottomObstruction: 298,
        polylines: const [
          MapFramingPolyline(
            points: [LatLng(30.9400, 104.2400), LatLng(31.0200, 104.3300)],
          ),
        ],
      );

      expect(micro, isNotNull);
      expect(crossCity, isNotNull);
      expect(micro!.targetZoom, lessThanOrEqualTo(17.6));
      expect(micro.targetZoom, greaterThan(15.2));
      expect(crossCity!.targetZoom, lessThan(micro.targetZoom - 2.0));
    });

    test('evaluateFocus 焦点切换规则判定准确', () {
      final near = MapCameraFramingSolver.evaluateFocus(
        approachOrigin: const LatLng(30.9750, 104.2800),
        primaryNodes: const [
          LatLng(30.9768, 104.2824),
          LatLng(30.9850, 104.2910),
        ],
      );
      expect(near.showFocusToggle, isFalse);
      expect(near.preferPrimaryRouteByDefault, isFalse);

      final far = MapCameraFramingSolver.evaluateFocus(
        approachOrigin: const LatLng(30.9000, 104.2000),
        primaryNodes: const [
          LatLng(30.9768, 104.2824),
          LatLng(30.9820, 104.2880),
        ],
      );
      expect(far.showFocusToggle, isTrue);
      expect(far.preferPrimaryRouteByDefault, isTrue);
    });
  });

  group('UniversalMapController.frameScene 与 resolveViewportBounds 集成单测', () {
    test('frameScene 自动转换 MapMarker/MapPolyline 并以零二次偏移驱动 moveCamera', () async {
      final controller = UniversalMapController();
      final backend = _FramingTestBackend();
      controller.attachBackend(backend);

      final dummyIcon = MapIcon.bytes(
        Uint8List.fromList([0, 1, 2, 3]),
        cacheKey: 'test_pin',
      );
      final sol = await controller.frameScene(
        viewportSize: const Size(393, 852),
        topObstruction: 96,
        bottomObstruction: 300,
        polylines: const [
          MapPolyline(
            id: 'r1',
            points: [LatLng(30.9720, 104.2780), LatLng(30.9820, 104.2880)],
            color: Color(0xFFFF6B00),
            width: 5.0,
          ),
        ],
        markers: [
          MapMarker(
            id: 'm1',
            position: const LatLng(30.9820, 104.2880),
            icon: dummyIcon,
            width: 36,
            height: 45,
            anchor: const Offset(0.5, 1.0),
          ),
        ],
      );

      expect(sol, isNotNull);
      expect(backend.calls, equals(['moveCamera']));
      expect(backend.lastTarget, equals(sol!.targetCenter));
      expect(backend.lastZoom, equals(sol.targetZoom));
      expect(backend.lastResetRotation, isTrue);
      // 严禁叠加二次 top/bottom overlay 偏移
      expect(backend.lastTopOverlay, equals(0.0));
      expect(backend.lastBottomOverlay, equals(0.0));

      controller.dispose();
    });

    test('resolveViewportBounds 支持未挂载估算与已挂载真实角点反投', () async {
      final controller = UniversalMapController();
      const center = LatLng(30.9768, 104.2824);

      final estimated = await controller.resolveViewportBounds(
        viewportSize: const Size(393, 852),
        fallbackCenter: center,
        fallbackZoom: 14.5,
      );
      expect(estimated.containsLatLng(center), isTrue);

      final backend = _FramingTestBackend();
      controller.attachBackend(backend);
      final live = await controller.resolveViewportBounds(
        viewportSize: const Size(393, 852),
        fallbackCenter: center,
        fallbackZoom: 14.5,
      );
      expect(backend.calls, contains('pointToLatLng'));
      expect(live.containsLatLng(center), isTrue);

      controller.dispose();
    });
  });
}

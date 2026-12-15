import 'dart:ui' show Size;

import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MapCapabilities.computeFloatingControlLayout', () {
    test('normal height stays fully visible above attribution band', () {
      final layout = MapCapabilities.appleMapKit.computeFloatingControlLayout(
        bottomPanelHeight: 280.0,
        stageHeight: 852.0,
        topSafeClearance: 100.0,
        controlHeight: 152.0,
      );
      expect(layout.opacity, 1.0);
      expect(layout.isVisible, isTrue);
      // 280 + 4 + 34 + 10 = 328
      expect(layout.bottomOffset, closeTo(328.0, 0.01));
    });

    test('high panel clamps bottomOffset and fades out smoothly', () {
      final layout = MapCapabilities.appleMapKit.computeFloatingControlLayout(
        bottomPanelHeight: 620.0,
        stageHeight: 852.0,
        topSafeClearance: 100.0,
        controlHeight: 152.0,
      );
      // maxBottom = 852 - 100 - 152 = 600; rawBottom = 668 -> overlap = 68 > 36
      expect(layout.bottomOffset, closeTo(600.0, 0.01));
      expect(layout.opacity, 0.0);
      expect(layout.isVisible, isFalse);
    });
  });

  group('MapCameraFramingSolver dual-layer framing', () {
    const viewport = Size(393, 852);
    final origin = const LatLng(30.9500, 104.2600);
    final nodeA = const LatLng(30.9850, 104.2900);
    final nodeB = const LatLng(30.9920, 104.2980);

    test('respects configurable singleTargetToggleDistanceMeters', () {
      final stateDefault = MapCameraFramingSolver.resolveDualLayerFocus(
        primaryNodes: [const LatLng(30.9680, 104.2600)],
        approachOrigin: origin,
      );
      expect(stateDefault.showFocusToggle, isFalse);

      final state1500 = MapCameraFramingSolver.resolveDualLayerFocus(
        primaryNodes: [const LatLng(30.9680, 104.2600)],
        approachOrigin: origin,
        singleTargetToggleDistanceMeters: 1500.0,
      );
      expect(state1500.showFocusToggle, isTrue);
    });

    test('composeDualLayer solves valid camera for primary + approach', () {
      final scene = MapDualLayerScene(
        primaryNodes: [nodeA, nodeB],
        primaryPolylines: [
          MapFramingPolyline(points: [nodeA, nodeB], salienceWeight: 1.0),
        ],
        primaryMarkers: [
          MapFramingMarker(position: nodeA),
          MapFramingMarker(position: nodeB),
        ],
        approachOrigin: origin,
        approachMarker: MapFramingMarker(position: origin, salienceWeight: 0.45),
        approachPolylines: [
          MapFramingPolyline(points: [origin, nodeA], salienceWeight: 0.45),
        ],
        multiNodeMinToggleDistanceMeters: 0.0,
      );

      final res = MapCameraFramingSolver.composeDualLayer(
        scene: scene,
        viewportSize: viewport,
        topObstruction: 60.0,
        bottomObstruction: 340.0,
        rightToolbarBottomOffset: 350.0,
        rightToolbarButtonCount: 3,
      );
      expect(res.showFocusToggle, isTrue);
      expect(res.solution, isNotNull);
      expect(res.solution!.targetZoom, inInclusiveRange(3.0, 17.6));
    });
  });

  group('UniversalMapController gesture lock & focus override', () {
    test('trusts authoritative hasGesture immediately without swallowing real drags', () {
      final controller = UniversalMapController();
      controller.markProgrammaticCameraMove();

      // Programmatic camera move (hasGesture: false) must never lock user movement.
      controller.handleCameraMove(
        const CameraPosition(
          target: LatLng(30.97, 104.28),
          zoom: 14.0,
          hasGesture: false,
        ),
      );
      expect(controller.hasUserMovedCamera, isFalse);

      // Explicit opt-in programmaticGuard still suppresses within the guard window.
      controller.handleCameraMove(
        const CameraPosition(
          target: LatLng(30.97, 104.28),
          zoom: 14.0,
          hasGesture: true,
        ),
        programmaticGuard: const Duration(milliseconds: 380),
      );
      expect(controller.hasUserMovedCamera, isFalse);

      // Default call trusts real user gesture immediately even right after programmatic move.
      controller.handleCameraMove(
        const CameraPosition(
          target: LatLng(30.97, 104.28),
          zoom: 14.0,
          hasGesture: true,
        ),
      );
      expect(controller.hasUserMovedCamera, isTrue);

      controller.setFocusPrimaryOnlyOverride(true);
      expect(controller.focusPrimaryOnlyOverride, isTrue);
      expect(controller.hasUserMovedCamera, isFalse);

      controller.clearFocusOverride();
      expect(controller.focusPrimaryOnlyOverride, isNull);
      controller.dispose();
    });
  });

  group('MapViewportCuller.selectVisible', () {
    test('pins alwaysKeepKeys first and enforces maxCount', () {
      const bounds = MapViewportBounds(
        minLat: 30.90,
        maxLat: 31.00,
        minLng: 104.20,
        maxLng: 104.35,
      );
      final items = [
        (id: 1, pos: const LatLng(30.95, 104.25), score: 10),
        (id: 2, pos: const LatLng(30.96, 104.26), score: 50),
        (id: 3, pos: const LatLng(30.97, 104.27), score: 30),
        // out of bounds, but pinned
        (id: 4, pos: const LatLng(31.50, 104.90), score: 1),
      ];

      final visible = MapViewportCuller.selectVisible(
        items: items,
        positionOf: (e) => e.pos,
        viewportBounds: bounds,
        maxCount: 3,
        alwaysKeepKeys: const {4},
        keyOf: (e) => e.id,
        comparator: (a, b) => b.score.compareTo(a.score),
      );

      expect(visible.map((e) => e.id).toList(), [4, 2, 3]);
    });
  });
}

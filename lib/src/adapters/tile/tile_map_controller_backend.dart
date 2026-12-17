part of '../tile_map_adapter.dart';

typedef _SmoothMoveStarter = void Function({
  required ll.LatLng targetCenter,
  required double targetZoom,
  required double? targetRotation,
  required bool animated,
  Duration customDuration,
  Curve curve,
  bool isNavigationFollow,
});

typedef _NavClearHandler = void Function({
  required int clearSeq,
  String? polylineId,
});

class _TileMapControllerBackend implements NavigationControllerBackend {
  final fmap.MapController mapController;
  final TileCoordSystem Function() coordSystemGetter;
  final bool Function() supportsSatelliteGetter;
  final VoidCallback? onProgrammaticMoveEnd;
  final _SmoothMoveStarter? onStartSmoothMove;
  final VoidCallback? onCancelSmoothMove;
  final VoidCallback? onExitNavigationFollow;
  final void Function(NavigationFrameUpdate frame)? onSyncNavigationFrame;
  final _NavClearHandler? onClearNavigationSession;
  void Function(int releasedFollowToken)? _takeoverCallback;
  bool _disposed = false;

  _TileMapControllerBackend({
    required this.mapController,
    required this.coordSystemGetter,
    required this.supportsSatelliteGetter,
    this.onProgrammaticMoveEnd,
    this.onStartSmoothMove,
    this.onCancelSmoothMove,
    this.onExitNavigationFollow,
    this.onSyncNavigationFrame,
    this.onClearNavigationSession,
  });

  @override
  MapCapabilities get capabilities => MapCapabilities.tileEngine(
        supportsSatellite: supportsSatelliteGetter(),
      );

  void notifyUserCameraTakeover(int releasedFollowToken) {
    if (!_disposed) {
      _takeoverCallback?.call(releasedFollowToken);
    }
  }

  @override
  void bindUserCameraTakeoverCallback(
    void Function(int releasedFollowToken)? callback,
  ) {
    _takeoverCallback = callback;
  }

  @override
  Future<void> syncNavigationFrame(NavigationFrameUpdate frame) async {
    if (_disposed) return;
    onSyncNavigationFrame?.call(frame);
  }

  @override
  Future<void> clearNavigationSession({
    required int clearSeq,
    String? polylineId,
    bool resetPitchToZero = true,
  }) async {
    if (_disposed) return;
    onClearNavigationSession?.call(
      clearSeq: clearSeq,
      polylineId: polylineId,
    );
  }

  @override
  Future<Map<String, dynamic>?> calculateNativeDirections({
    required LatLng origin,
    required LatLng destination,
    String mode = 'driving',
  }) async => null;

  ll.LatLng _toDisplay(LatLng wgs84) {
    final c = CoordTransform.wgs84ToTile(wgs84, coordSystemGetter());
    return ll.LatLng(c.latitude, c.longitude);
  }

  LatLng _fromDisplay(ll.LatLng display) {
    return CoordTransform.tileToWgs84(
      LatLng(display.latitude, display.longitude),
      coordSystemGetter(),
    );
  }

  @override
  Future<void> moveCamera({
    required LatLng target,
    double? zoom,
    bool resetRotation = true,
    bool animated = true,
    double bottomOverlayHeight = 0,
    double topOverlayHeight = 0,
  }) async {
    if (_disposed) return;
    final displayPoint = _toDisplay(target);
    final targetZoom = zoom ?? mapController.camera.zoom;

    var cameraCenter = displayPoint;
    final verticalShiftPx = (bottomOverlayHeight - topOverlayHeight) * 0.5;
    if (verticalShiftPx.abs() > 0.5) {
      try {
        final crs = mapController.camera.crs;
        final projected = crs.latLngToOffset(displayPoint, targetZoom);
        // 旋转感知投影偏移：与 iOS AppleMapCameraHelper 公式 1:1 对齐
        final headingDeg =
            resetRotation ? 0.0 : (-mapController.camera.rotation);
        final rad = headingDeg * math.pi / 180.0;
        final shifted = Offset(
          projected.dx - verticalShiftPx * math.sin(rad),
          projected.dy + verticalShiftPx * math.cos(rad),
        );
        cameraCenter = crs.offsetToLatLng(shifted, targetZoom);
      } catch (_) {
        cameraCenter = displayPoint;
      }
    }

    final smoothStarter = onStartSmoothMove;
    if (smoothStarter != null) {
      smoothStarter(
        targetCenter: cameraCenter,
        targetZoom: targetZoom,
        targetRotation: resetRotation ? 0.0 : null,
        animated: animated,
      );
      return;
    }

    if (resetRotation) {
      mapController.moveAndRotate(cameraCenter, targetZoom, 0.0);
    } else {
      mapController.move(cameraCenter, targetZoom);
    }
    onProgrammaticMoveEnd?.call();
  }

  @override
  Future<void> fitBounds({
    required List<LatLng> points,
    EdgeInsets padding = const EdgeInsets.all(48),
    double maxZoom = 16.0,
    bool resetRotation = true,
    bool animated = true,
  }) async {
    if (_disposed || points.isEmpty) return;
    onExitNavigationFollow?.call();
    onCancelSmoothMove?.call();
    try {
      if (resetRotation) {
        mapController.rotate(0.0);
      }
      final displayPoints = points.map(_toDisplay).toList(growable: false);
      final bounds = fmap.LatLngBounds.fromPoints(displayPoints);
      final safePadding = _clampPaddingForViewport(padding);
      mapController.fitCamera(
        fmap.CameraFit.bounds(
          bounds: bounds,
          padding: safePadding,
          maxZoom: maxZoom,
        ),
      );
      onProgrammaticMoveEnd?.call();
    } catch (_) {
      await moveCamera(
        target: points.first,
        zoom: math.min(14.5, maxZoom),
        resetRotation: resetRotation,
        animated: animated,
      );
    }
  }

  /// 按当前视口尺寸等比钳制 `fitBounds` 边距，确保留出至少 32dp 可用宽高，
  /// 防止矮窗口或窄分屏下 `flutter_map` 因 `padding >= viewport` 抛异常而退化丢失终点。
  EdgeInsets _clampPaddingForViewport(EdgeInsets padding) {
    final size = mapController.camera.nonRotatedSize;
    if (size.width <= 0 || size.height <= 0) return padding;
    const minUsableExtent = 32.0;
    final maxH = math.max(0.0, size.width - minUsableExtent);
    final maxV = math.max(0.0, size.height - minUsableExtent);

    var left = math.max(0.0, padding.left);
    var right = math.max(0.0, padding.right);
    var top = math.max(0.0, padding.top);
    var bottom = math.max(0.0, padding.bottom);

    final totalH = left + right;
    if (totalH > maxH && totalH > 0) {
      final scale = maxH / totalH;
      left *= scale;
      right *= scale;
    }

    final totalV = top + bottom;
    if (totalV > maxV && totalV > 0) {
      final scale = maxV / totalV;
      top *= scale;
      bottom *= scale;
    }

    return EdgeInsets.fromLTRB(left, top, right, bottom);
  }

  @override
  Future<void> resetNorth({bool animated = true}) async {
    if (_disposed) return;
    final smoothStarter = onStartSmoothMove;
    if (smoothStarter != null) {
      try {
        final cam = mapController.camera;
        smoothStarter(
          targetCenter: cam.center,
          targetZoom: cam.zoom,
          targetRotation: 0.0,
          animated: animated,
        );
        return;
      } catch (_) {
        // 降级直调
      }
    }
    onExitNavigationFollow?.call();
    onCancelSmoothMove?.call();
    mapController.rotate(0.0);
    onProgrammaticMoveEnd?.call();
  }

  @override
  Future<LatLng?> pointToLatLng(Offset localPoint) async {
    if (_disposed) return null;
    try {
      final display = mapController.camera.screenOffsetToLatLng(localPoint);
      return _fromDisplay(display);
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _takeoverCallback = null;
    onCancelSmoothMove?.call();
    mapController.dispose();
  }
}


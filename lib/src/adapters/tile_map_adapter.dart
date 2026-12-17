import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart' as fmap;
import 'package:latlong2/latlong.dart' as ll;

import '../cn_universal_map_facade.dart';
import '../config/map_plugin_config.dart';
import '../controller/map_controller_backend.dart';
import '../controller/universal_map_controller.dart';
import '../coord/coord_transform.dart';
import '../types/map_capabilities.dart';
import '../types/map_types.dart';
import '../types/navigation_render_types.dart';
import 'cached_tile_provider.dart';
import 'map_sdk_adapter.dart';

/// 基于 `flutter_map` v8+ 的跨端栅格/离线瓦片地图适配器。
///
/// 核心特性：
/// 1. 使用 `mapEventStream` 监听真实停稳事件（`MapEventFlingAnimationEnd` / `MapEventFlingAnimationNotStarted`
///    / `MapEventRotateEnd` / `MapEventDoubleTapZoomEnd` / `MapEventScrollWheelZoom`），
///    并在同帧合并去重 + 编程式移图后补发 `onCameraMoveEnd(hasGesture: false)`，双端语义 100% 一致。
/// 2. 支持带旋转角修正的 WebMercator 视觉居中偏移。
/// 3. 内置按固定屏幕像素步长（48dp）裁剪绘制的方向箭头层与统一脉冲定位蓝点层。
/// 4. 整层冷石板深色滤镜矩阵 + `TileSourceConfig` 响应式热更新。
class TileMapAdapter extends MapSDKAdapter {
  final bool Function() _supportsSatelliteGetter;

  TileMapAdapter({
    bool supportsSatellite = false,
    bool Function()? supportsSatelliteGetter,
  }) : _supportsSatelliteGetter =
            supportsSatelliteGetter ?? (() => supportsSatellite);

  @override
  MapCapabilities get capabilities => MapCapabilities.tileEngine(
        supportsSatellite: _supportsSatelliteGetter(),
      );

  @override
  Widget buildMapView({
    required CameraPosition initialCameraPosition,
    required TileSourceConfig tileSourceConfig,
    Set<MapMarker> markers = const {},
    Set<MapPolyline> polylines = const {},
    Set<MapCircle> circles = const {},
    Set<MapPolygon> polygons = const {},
    CameraCallback? onCameraMove,
    CameraCallback? onCameraMoveEnd,
    TapCallback? onTap,
    ClusterTapCallback? onClusterTap,
    VoidCallback? onMapReady,
    bool myLocationEnabled = true,
    LatLng? myLocationOverride,
    bool showTraffic = false,
    MapStyle mapStyle = MapStyle.standard,
    double attributionBottomInset = 0.0,
    double? attributionTopSafeClearance,
    UniversalMapController? controller,
    bool isDark = false,
  }) {
    return _TileMapWidget(
      initialCameraPosition: initialCameraPosition,
      tileSourceConfig: tileSourceConfig,
      markers: markers,
      polylines: polylines,
      circles: circles,
      polygons: polygons,
      onCameraMove: onCameraMove,
      onCameraMoveEnd: onCameraMoveEnd,
      onTap: onTap,
      onClusterTap: onClusterTap,
      onMapReady: onMapReady,
      myLocationEnabled: myLocationEnabled,
      myLocationOverride: myLocationOverride,
      mapStyle: mapStyle,
      attributionBottomInset: attributionBottomInset,
      controller: controller,
      isDark: isDark,
    );
  }
}

class _TileMapWidget extends StatefulWidget {
  final CameraPosition initialCameraPosition;
  final TileSourceConfig tileSourceConfig;
  final Set<MapMarker> markers;
  final Set<MapPolyline> polylines;
  final Set<MapCircle> circles;
  final Set<MapPolygon> polygons;
  final CameraCallback? onCameraMove;
  final CameraCallback? onCameraMoveEnd;
  final TapCallback? onTap;
  final ClusterTapCallback? onClusterTap;
  final VoidCallback? onMapReady;
  final bool myLocationEnabled;
  final LatLng? myLocationOverride;
  final MapStyle mapStyle;
  final double attributionBottomInset;
  final UniversalMapController? controller;
  final bool isDark;

  const _TileMapWidget({
    required this.initialCameraPosition,
    required this.tileSourceConfig,
    required this.markers,
    required this.polylines,
    required this.circles,
    required this.polygons,
    required this.onCameraMove,
    required this.onCameraMoveEnd,
    required this.onTap,
    required this.onClusterTap,
    required this.onMapReady,
    required this.myLocationEnabled,
    required this.myLocationOverride,
    required this.mapStyle,
    required this.attributionBottomInset,
    required this.controller,
    required this.isDark,
  });

  @override
  State<_TileMapWidget> createState() => _TileMapWidgetState();
}

class _TileMapWidgetState extends State<_TileMapWidget>
    with TickerProviderStateMixin {
  /// 深色底图冷石板色相保持矩阵：保留水系蓝与绿地绿，降低高亮刺眼感。
  static const ColorFilter _darkBaseTileFilter = ColorFilter.matrix(<double>[
    0.24, -0.92, -0.10, 0, 224.0,
    -0.27, -0.42, -0.09, 0, 231.0,
    -0.30, -1.02, 0.54, 0, 242.0,
    0, 0, 0, 1, 0,
  ]);

  /// 天地图等透明注记层深色滤镜。
  static const ColorFilter _darkAnnotationTileFilter =
      ColorFilter.matrix(<double>[
    0.12, -1.04, -0.10, 0, 255.0,
    -0.28, -0.56, -0.10, 0, 255.0,
    -0.28, -1.04, 0.34, 0, 255.0,
    0, 0, 0, 1, 0,
  ]);

  late final fmap.MapController _mapController;
  late _TileMapControllerBackend _backend;
  StreamSubscription<fmap.MapEvent>? _eventSub;
  late fmap.TileProvider _baseLayerTileProvider;
  String? _baseLayerProviderSignature;
  fmap.TileProvider? _annotationLayerTileProvider;
  String? _annotationLayerProviderSignature;
  CameraPosition? _queuedMoveEndPosition;
  bool _moveEndFlushScheduled = false;
  late final AnimationController _cameraAnimController;
  _TileCameraTween? _activeCameraTween;

  // 高频导航原子渲染水位（单调递增，永不归零防 ABA 在途残帧复活）
  int _lastAppliedNavFrameSeq = 0;
  int _releasedFollowToken = 0;
  int? _activeNavFollowToken;

  late final AnimationController _puckAnimController;
  _NavPuckTween? _activePuckTween;
  final ValueNotifier<_RenderedNavPuck?> _navPuckNotifier =
      ValueNotifier<_RenderedNavPuck?>(null);
  final ValueNotifier<_RenderedPolylineProgress?> _navProgressNotifier =
      ValueNotifier<_RenderedPolylineProgress?>(null);
  final ValueNotifier<String?> _activeNavPolylineIdNotifier =
      ValueNotifier<String?>(null);

  // 折线投影坐标与排序标点缓存，避免父组件高频 rebuild 时在 UI 线程重复做 GCJ-02 三角变换与排序
  List<_DisplayPolyline> _cachedDisplayPolylines = const <_DisplayPolyline>[];
  List<MapMarker> _cachedSortedMarkers = const <MapMarker>[];
  TileCoordSystem? _cachedGeometryCoordSystem;

  @override
  void initState() {
    super.initState();
    _cameraAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
    )
      ..addListener(_onCameraAnimationTick)
      ..addStatusListener(_onCameraAnimationStatus);
    _puckAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 850),
    )
      ..addListener(_onPuckAnimationTick)
      ..addStatusListener(_onPuckAnimationStatus);
    _mapController = fmap.MapController();
    _backend = _TileMapControllerBackend(
      mapController: _mapController,
      coordSystemGetter: () => widget.tileSourceConfig.coordSystem,
      supportsSatelliteGetter: () => widget.tileSourceConfig.supportsSatellite,
      onProgrammaticMoveEnd: _emitProgrammaticCameraMoveEnd,
      onStartSmoothMove: _startSmoothCameraTransition,
      onCancelSmoothMove: _cancelActiveCameraAnimation,
      onExitNavigationFollow: _exitNavigationFollowFor2DCommand,
      onSyncNavigationFrame: _handleSyncNavigationFrame,
      onClearNavigationSession: _handleClearNavigationSession,
    );
    _baseLayerProviderSignature = _computeBaseSignature(
      widget.tileSourceConfig,
      widget.mapStyle,
    );
    _baseLayerTileProvider = _createIndependentTileProvider(
      widget.tileSourceConfig,
    );
    _syncAnnotationTileProvider(widget.tileSourceConfig);
    _rebuildCachedPolylines();
    _rebuildCachedMarkers();
    _cachedGeometryCoordSystem = widget.tileSourceConfig.coordSystem;
    _eventSub = _mapController.mapEventStream.listen(_handleMapEvent);
  }

  void _rebuildCachedPolylines() {
    final result = <_DisplayPolyline>[];
    for (final p in widget.polylines) {
      if (p.points.length < 2) continue;
      final pts = p.points.map(_toDisplay).toList(growable: false);
      result.add(_DisplayPolyline(source: p, displayPoints: pts));
    }
    _cachedDisplayPolylines = result;
  }

  void _rebuildCachedMarkers() {
    if (widget.markers.isEmpty) {
      _cachedSortedMarkers = const <MapMarker>[];
      return;
    }
    final sorted = widget.markers.toList()
      ..sort((a, b) => a.zIndex.compareTo(b.zIndex));
    _cachedSortedMarkers = sorted;
  }

  static bool _polylinesEqual(Set<MapPolyline> a, Set<MapPolyline> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    final aById = <String, MapPolyline>{for (final p in a) p.id: p};
    for (final bp in b) {
      final ap = aById[bp.id];
      if (ap == null ||
          ap.color != bp.color ||
          ap.width != bp.width ||
          ap.borderColor != bp.borderColor ||
          ap.borderWidth != bp.borderWidth ||
          ap.showDirectionArrows != bp.showDirectionArrows ||
          !listEquals(ap.dashPattern, bp.dashPattern) ||
          !_hasSamePolylinePoints(ap, bp)) {
        return false;
      }
    }
    return true;
  }

  @override
  void didUpdateWidget(covariant _TileMapWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextBaseSig = _computeBaseSignature(
      widget.tileSourceConfig,
      widget.mapStyle,
    );
    if (nextBaseSig != _baseLayerProviderSignature ||
        oldWidget.tileSourceConfig != widget.tileSourceConfig) {
      // 当 TileLayer 的 ValueKey 或配置变化时，旧 TileLayerState.dispose() 会自动 dispose 旧 Provider，
      // 此处必须为新 TileLayer 分配全新独立实例，严禁复用已关闭 HttpClient 的旧实例。
      _baseLayerProviderSignature = nextBaseSig;
      _baseLayerTileProvider = _createIndependentTileProvider(
        widget.tileSourceConfig,
      );
    }
    if (oldWidget.tileSourceConfig != widget.tileSourceConfig) {
      _syncAnnotationTileProvider(widget.tileSourceConfig);
    }
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller?.detachBackend(_backend);
      widget.controller?.attachBackend(_backend);
    }
    final coordChanged =
        _cachedGeometryCoordSystem != widget.tileSourceConfig.coordSystem;
    if (coordChanged || !_polylinesEqual(oldWidget.polylines, widget.polylines)) {
      _rebuildCachedPolylines();
    }
    if (coordChanged || !setEquals(oldWidget.markers, widget.markers)) {
      _rebuildCachedMarkers();
    }
    _cachedGeometryCoordSystem = widget.tileSourceConfig.coordSystem;
    _resetNavProgressIfActivePolylineReplaced(oldWidget.polylines);
  }

  /// 当偏航重算替换同 ID 折线或移除折线时，自动清空旧进度快照，杜绝跨路线误用旧 `passedSegmentIndex`。
  void _resetNavProgressIfActivePolylineReplaced(
    Set<MapPolyline> oldPolylines,
  ) {
    final activeId = _activeNavPolylineIdNotifier.value;
    if (activeId == null) return;

    MapPolyline? nextPoly;
    for (final p in widget.polylines) {
      if (p.id == activeId) {
        nextPoly = p;
        break;
      }
    }
    if (nextPoly == null || nextPoly.points.length < 2) {
      _navProgressNotifier.value = null;
      _activeNavPolylineIdNotifier.value = null;
      return;
    }

    MapPolyline? prevPoly;
    for (final p in oldPolylines) {
      if (p.id == activeId) {
        prevPoly = p;
        break;
      }
    }
    if (prevPoly != null && !_hasSamePolylinePoints(prevPoly, nextPoly)) {
      _navProgressNotifier.value = null;
      _activeNavPolylineIdNotifier.value = null;
    }
  }

  static bool _hasSamePolylinePoints(MapPolyline a, MapPolyline b) {
    if (identical(a.points, b.points)) return true;
    if (a.points.length != b.points.length) return false;
    if (a.points.isEmpty) return true;
    if (a.points.first != b.points.first ||
        a.points.last != b.points.last ||
        a.points[a.points.length >> 1] != b.points[b.points.length >> 1]) {
      return false;
    }
    return listEquals(a.points, b.points);
  }

  @override
  void dispose() {
    // 必须先停止活跃动画并清空上下文，再销毁 Ticker，杜绝 active Ticker 断言异常与销毁后假停稳回调
    _cancelActiveCameraAnimation();
    _cancelActivePuckAnimation();
    _cameraAnimController.dispose();
    _puckAnimController.dispose();
    _eventSub?.cancel();
    widget.controller?.detachBackend(_backend);
    _backend.dispose();
    _navPuckNotifier.dispose();
    _navProgressNotifier.dispose();
    _activeNavPolylineIdNotifier.dispose();
    super.dispose();
  }

  /// 立即中止当前平滑移图动画，且绝不为被中断的旧动画派发 `onProgrammaticMoveEnd`。
  void _cancelActiveCameraAnimation() {
    _activeCameraTween = null;
    if (_cameraAnimController.isAnimating) {
      _cameraAnimController.stop();
    }
  }

  void _cancelActivePuckAnimation() {
    _activePuckTween = null;
    if (_puckAnimController.isAnimating) {
      _puckAnimController.stop();
    }
  }

  void _exitNavigationFollowFor2DCommand() {
    final activeToken = _activeNavFollowToken;
    if (activeToken != null) {
      _releasedFollowToken = math.max(_releasedFollowToken, activeToken);
      _activeNavFollowToken = null;
    }
  }

  void _handleSyncNavigationFrame(NavigationFrameUpdate frame) {
    if (!mounted) return;
    if (frame.frameSeq <= _lastAppliedNavFrameSeq) {
      return;
    }
    _lastAppliedNavFrameSeq = frame.frameSeq;

    final prog = frame.polylineProgress;
    if (prog != null) {
      _navProgressNotifier.value = _RenderedPolylineProgress(
        polylineId: prog.polylineId,
        passedSegmentIndex: prog.passedSegmentIndex,
        displaySplitPoint: _toDisplay(prog.splitPoint),
        passedColor: prog.passedColor,
      );
      if (_activeNavPolylineIdNotifier.value != prog.polylineId) {
        _activeNavPolylineIdNotifier.value = prog.polylineId;
      }
    }

    final puck = frame.puck;
    if (puck != null) {
      _updateNavigationPuck(puck);
    }

    final cam = frame.camera;
    if (cam != null && frame.followToken > _releasedFollowToken) {
      _activeNavFollowToken = frame.followToken;
      _applyNavigationFollowCamera(cam);
    }
  }

  void _handleClearNavigationSession({
    required int clearSeq,
    String? polylineId,
  }) {
    _lastAppliedNavFrameSeq = math.max(_lastAppliedNavFrameSeq, clearSeq);
    final activeToken = _activeNavFollowToken;
    if (activeToken != null) {
      _releasedFollowToken = math.max(_releasedFollowToken, activeToken);
      _activeNavFollowToken = null;
    }
    _cancelActiveCameraAnimation();
    _cancelActivePuckAnimation();
    _navPuckNotifier.value = null;

    if (polylineId == null ||
        _navProgressNotifier.value?.polylineId == polylineId) {
      _navProgressNotifier.value = null;
      _activeNavPolylineIdNotifier.value = null;
    }
  }

  void _updateNavigationPuck(NavigationPuckState puck) {
    if (!puck.visible) {
      _cancelActivePuckAnimation();
      _navPuckNotifier.value = null;
      return;
    }
    final targetDisplay = _toDisplay(puck.position);
    final current = _navPuckNotifier.value;
    if (current == null || puck.duration <= Duration.zero) {
      _cancelActivePuckAnimation();
      _navPuckNotifier.value = _RenderedNavPuck(
        displayPosition: targetDisplay,
        heading: puck.heading,
      );
      return;
    }

    _cancelActivePuckAnimation();
    final deltaHeading = _shortestAngleDelta(current.heading, puck.heading);
    _activePuckTween = _NavPuckTween(
      startLat: current.displayPosition.latitude,
      startLng: current.displayPosition.longitude,
      endLat: targetDisplay.latitude,
      endLng: targetDisplay.longitude,
      startHeading: current.heading,
      headingDelta: deltaHeading,
      endHeading: puck.heading,
    );
    _puckAnimController.duration = puck.duration;
    _puckAnimController.forward(from: 0.0);
  }

  void _onPuckAnimationTick() {
    final tween = _activePuckTween;
    if (tween == null || !mounted) return;
    final t = _puckAnimController.value;
    _navPuckNotifier.value = _RenderedNavPuck(
      displayPosition: ll.LatLng(
        tween.startLat + (tween.endLat - tween.startLat) * t,
        tween.startLng + (tween.endLng - tween.startLng) * t,
      ),
      heading: (tween.startHeading + tween.headingDelta * t) % 360.0,
    );
  }

  void _onPuckAnimationStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    final tween = _activePuckTween;
    if (tween == null || !mounted) return;
    _activePuckTween = null;
    _navPuckNotifier.value = _RenderedNavPuck(
      displayPosition: ll.LatLng(tween.endLat, tween.endLng),
      heading: tween.endHeading,
    );
  }

  void _applyNavigationFollowCamera(NavigationCameraTarget cam) {
    final displayPuck = _toDisplay(cam.target);
    final targetZoom = cam.zoom;
    final targetRotation = -cam.bearing;
    var cameraCenter = displayPuck;

    try {
      final currentCam = _mapController.camera;
      final crs = currentCam.crs;
      final viewportHeight = currentCam.nonRotatedSize.height > 0
          ? currentCam.nonRotatedSize.height
          : 640.0;
      final effectiveBottom = math.max(
        cam.bottomObstructionPx,
        widget.attributionBottomInset,
      );
      final effectiveHeight = math.max(
        120.0,
        viewportHeight - cam.topObstructionPx - effectiveBottom,
      );

      final double lookAheadPx;
      if (cam.lookAheadMetersOverride != null) {
        final latRad = displayPuck.latitude * math.pi / 180.0;
        final metersPerPx = math.max(
          1e-4,
          (156543.03392 * math.cos(latRad)) /
              math.pow(2.0, targetZoom).toDouble(),
        );
        lookAheadPx = cam.lookAheadMetersOverride! / metersPerPx;
      } else {
        lookAheadPx = effectiveHeight * cam.lookAheadScreenRatio;
      }

      final verticalShiftPx = (effectiveBottom - cam.topObstructionPx) * 0.5;
      final forwardShiftPx = lookAheadPx - verticalShiftPx;
      if (forwardShiftPx.abs() > 0.5) {
        final projected = crs.latLngToOffset(displayPuck, targetZoom);
        final rad = cam.bearing * math.pi / 180.0;
        final shifted = Offset(
          projected.dx + forwardShiftPx * math.sin(rad),
          projected.dy - forwardShiftPx * math.cos(rad),
        );
        cameraCenter = crs.offsetToLatLng(shifted, targetZoom);
      }
    } catch (_) {
      cameraCenter = displayPuck;
    }

    _startSmoothCameraTransition(
      targetCenter: cameraCenter,
      targetZoom: targetZoom,
      targetRotation: targetRotation,
      animated: cam.duration > Duration.zero,
      customDuration: cam.duration,
      curve: Curves.linear,
      isNavigationFollow: true,
    );
  }

  void _startSmoothCameraTransition({
    required ll.LatLng targetCenter,
    required double targetZoom,
    required double? targetRotation,
    required bool animated,
    Duration customDuration = const Duration(milliseconds: 260),
    Curve curve = Curves.easeOutCubic,
    bool isNavigationFollow = false,
  }) {
    if (!isNavigationFollow) {
      _exitNavigationFollowFor2DCommand();
    }
    _cancelActiveCameraAnimation();
    if (!mounted) return;

    fmap.MapCamera currentCam;
    try {
      currentCam = _mapController.camera;
    } catch (_) {
      return;
    }

    final effectiveEndRotation = targetRotation ?? currentCam.rotation;
    if (!animated) {
      if (targetRotation != null) {
        _mapController.moveAndRotate(
          targetCenter,
          targetZoom,
          effectiveEndRotation,
        );
      } else {
        _mapController.move(targetCenter, targetZoom);
      }
      if (!isNavigationFollow) {
        _emitProgrammaticCameraMoveEnd();
      }
      return;
    }

    final crs = currentCam.crs;
    final startWorld = crs.latLngToOffset(currentCam.center, 0.0);
    final endWorld = crs.latLngToOffset(targetCenter, 0.0);
    final screenScale = math.pow(2.0, currentCam.zoom).toDouble();
    final approxScreenDist = (endWorld - startWorld).distance * screenScale;
    final zoomDelta = (targetZoom - currentCam.zoom).abs();
    final rotDelta = _shortestAngleDelta(
      currentCam.rotation,
      effectiveEndRotation,
    );

    // 原地微小变动直接一步落盘，避免空跑动画
    if (approxScreenDist < 0.5 && zoomDelta < 0.002 && rotDelta.abs() < 0.05) {
      if (targetRotation != null) {
        _mapController.moveAndRotate(
          targetCenter,
          targetZoom,
          effectiveEndRotation,
        );
      } else {
        _mapController.move(targetCenter, targetZoom);
      }
      if (!isNavigationFollow) {
        _emitProgrammaticCameraMoveEnd();
      }
      return;
    }

    _activeCameraTween = _TileCameraTween(
      crs: crs,
      startWorldAtZ0: startWorld,
      endWorldAtZ0: endWorld,
      endCenter: targetCenter,
      startZoom: currentCam.zoom,
      endZoom: targetZoom,
      startRotation: currentCam.rotation,
      rotationDelta: rotDelta,
      endRotation: effectiveEndRotation,
      applyRotation: targetRotation != null || rotDelta.abs() >= 0.05,
      curve: curve,
      isNavigationFollow: isNavigationFollow,
    );
    _cameraAnimController.duration = customDuration;
    _cameraAnimController.forward(from: 0.0);
  }

  static double _shortestAngleDelta(double fromDeg, double toDeg) {
    var delta = (toDeg - fromDeg) % 360.0;
    if (delta > 180.0) delta -= 360.0;
    if (delta < -180.0) delta += 360.0;
    return delta;
  }

  void _onCameraAnimationTick() {
    final tween = _activeCameraTween;
    if (tween == null || !mounted) return;

    final t = tween.curve.transform(_cameraAnimController.value);
    final z = tween.startZoom + (tween.endZoom - tween.startZoom) * t;

    // 跨缩放平移时按屏幕尺度指数插值空间进度，消除先平移冲过头再缩放的弧线漂移
    final double spatialT;
    if ((tween.endZoom - tween.startZoom).abs() <= 0.05) {
      spatialT = t;
    } else {
      final s0 = math.pow(2.0, -tween.startZoom).toDouble();
      final s1 = math.pow(2.0, -tween.endZoom).toDouble();
      final sz = math.pow(2.0, -z).toDouble();
      spatialT = ((s0 - sz) / (s0 - s1)).clamp(0.0, 1.0);
    }

    final worldPos = Offset(
      tween.startWorldAtZ0.dx +
          (tween.endWorldAtZ0.dx - tween.startWorldAtZ0.dx) * spatialT,
      tween.startWorldAtZ0.dy +
          (tween.endWorldAtZ0.dy - tween.startWorldAtZ0.dy) * spatialT,
    );
    final center = tween.crs.offsetToLatLng(worldPos, 0.0);

    if (tween.applyRotation) {
      final rot = tween.startRotation + tween.rotationDelta * t;
      _mapController.moveAndRotate(center, z, rot);
    } else {
      _mapController.move(center, z);
    }
  }

  void _onCameraAnimationStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    final tween = _activeCameraTween;
    if (tween == null || !mounted) return;
    _activeCameraTween = null;

    if (tween.applyRotation) {
      _mapController.moveAndRotate(
        tween.endCenter,
        tween.endZoom,
        tween.endRotation,
      );
    } else {
      _mapController.move(tween.endCenter, tween.endZoom);
    }
    if (!tween.isNavigationFollow) {
      _emitProgrammaticCameraMoveEnd();
    }
  }

  static String _headersSignature(Map<String, String> headers) {
    if (headers.isEmpty) return '';
    final keys = headers.keys.toList()..sort();
    return keys.map((k) => '$k=${headers[k]}').join('&');
  }

  String _computeBaseSignature(TileSourceConfig config, MapStyle style) {
    final useSatellite =
        style == MapStyle.satellite && config.supportsSatellite;
    final activeBaseUrl =
        useSatellite ? config.satelliteUrlTemplate! : config.baseUrlTemplate;
    return 'base_${activeBaseUrl}_${config.coordSystem.name}_${config.isTms}_${_headersSignature(config.headers)}';
  }

  void _syncAnnotationTileProvider(TileSourceConfig config) {
    final annoUrl = config.annotationUrlTemplate;
    if (annoUrl == null || annoUrl.isEmpty) {
      _annotationLayerProviderSignature = null;
      _annotationLayerTileProvider = null;
      return;
    }
    final nextSig =
        'anno_${annoUrl}_${config.isTms}_${_headersSignature(config.headers)}';
    if (nextSig != _annotationLayerProviderSignature ||
        _annotationLayerTileProvider == null) {
      _annotationLayerProviderSignature = nextSig;
      _annotationLayerTileProvider = _createIndependentTileProvider(config);
    }
  }

  /// 为单个 `TileLayer` 创建生命周期隔离的 [fmap.TileProvider]。
  ///
  /// - 传入 `tileProviderOverride`：用 [NonDisposingTileProviderProxy] 保护宿主实例不被图层切换误关。
  /// - 真机环境（非 Web 且非 `FLUTTER_TEST`）：默认使用 [CachedTileProvider]（离线磁盘缓存开箱即用）。
  /// - `FLUTTER_TEST` / Web 且未传 `cacheManager`：为该图层分配独立的 `NetworkTileProvider`。
  fmap.TileProvider _createIndependentTileProvider(TileSourceConfig config) {
    if (config.tileProviderOverride != null) {
      return NonDisposingTileProviderProxy(config.tileProviderOverride!);
    }
    if (config.cacheManager != null) {
      return CachedTileProvider(
        cacheManager: config.cacheManager,
        headers: config.headers,
      );
    }
    if (!MapSDKFactory.isRunningInTestEnvironment()) {
      return CachedTileProvider(headers: config.headers);
    }
    return fmap.NetworkTileProvider(
      headers: Map<String, String>.of(config.headers),
    );
  }

  ll.LatLng _toDisplay(LatLng wgs84) {
    final converted = CoordTransform.wgs84ToTile(
      wgs84,
      widget.tileSourceConfig.coordSystem,
    );
    return ll.LatLng(converted.latitude, converted.longitude);
  }

  LatLng _fromDisplay(ll.LatLng display) {
    return CoordTransform.tileToWgs84(
      LatLng(display.latitude, display.longitude),
      widget.tileSourceConfig.coordSystem,
    );
  }

  static bool _isGestureSource(fmap.MapEventSource source) {
    return source != fmap.MapEventSource.mapController &&
        source != fmap.MapEventSource.fitCamera &&
        source != fmap.MapEventSource.nonRotatedSizeChange &&
        source != fmap.MapEventSource.custom;
  }

  void _handleMapEvent(fmap.MapEvent event) {
    final hasGesture = _isGestureSource(event.source);
    if (hasGesture) {
      // 用户真实手势介入时立即停止编程过渡动画，若处于跟车态则立即释放所有权并通知宿主
      _cancelActiveCameraAnimation();
      final activeToken = _activeNavFollowToken;
      if (activeToken != null) {
        _activeNavFollowToken = null;
        _releasedFollowToken = math.max(_releasedFollowToken, activeToken);
        _backend.notifyUserCameraTakeover(activeToken);
      }
    } else if (_activeNavFollowToken != null) {
      // 导航跟车非手势态统一抑制高频 onCameraMove / onCameraMoveEnd 风暴（与 iOS 对齐）
      return;
    }
    final pos = CameraPosition(
      target: _fromDisplay(event.camera.center),
      zoom: event.camera.zoom,
      bearing: (-event.camera.rotation) % 360.0,
      hasGesture: hasGesture,
    );

    final isRealSizeChange = event is fmap.MapEventNonRotatedSizeChange &&
        event.oldCamera.nonRotatedSize.width > 0 &&
        event.oldCamera.nonRotatedSize.height > 0 &&
        event.oldCamera.nonRotatedSize != event.camera.nonRotatedSize;

    if (event is fmap.MapEventMove ||
        event is fmap.MapEventFlingAnimation ||
        event is fmap.MapEventRotate ||
        event is fmap.MapEventDoubleTapZoom ||
        event is fmap.MapEventScrollWheelZoom ||
        isRealSizeChange) {
      widget.onCameraMove?.call(pos);
    }

    if (event is fmap.MapEventFlingAnimationEnd ||
        event is fmap.MapEventFlingAnimationNotStarted ||
        event is fmap.MapEventRotateEnd ||
        event is fmap.MapEventDoubleTapZoomEnd ||
        event is fmap.MapEventScrollWheelZoom ||
        isRealSizeChange) {
      _scheduleCameraMoveEnd(pos);
    }
  }

  /// 同帧微任务合并去重：避免双指旋转+拖拽同时松手（`MapEventRotateEnd` + `MapEventFlingAnimationNotStarted`）
  /// 在同一帧重复派发 `onCameraMoveEnd`。
  void _scheduleCameraMoveEnd(CameraPosition pos) {
    _queuedMoveEndPosition = pos;
    if (_moveEndFlushScheduled) return;
    _moveEndFlushScheduled = true;
    scheduleMicrotask(() {
      _moveEndFlushScheduled = false;
      final latest = _queuedMoveEndPosition;
      _queuedMoveEndPosition = null;
      if (mounted && latest != null) {
        widget.onCameraMoveEnd?.call(latest);
      }
    });
  }

  /// 编程式移图（`moveCamera` / `fitBounds` / `resetNorth`）完成后补发 `onCameraMoveEnd(hasGesture: false)`，
  /// 与 iOS `AppleMapPlatformView` 保持 100% 一致的停稳语义。
  void _emitProgrammaticCameraMoveEnd() {
    if (!mounted) return;
    try {
      final cam = _mapController.camera;
      _scheduleCameraMoveEnd(
        CameraPosition(
          target: _fromDisplay(cam.center),
          zoom: cam.zoom,
          bearing: (-cam.rotation) % 360.0,
          hasGesture: false,
        ),
      );
    } catch (_) {
      // 地图尚未完成首帧布局时安全忽略
    }
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.tileSourceConfig;

    final useSatellite =
        widget.mapStyle == MapStyle.satellite && config.supportsSatellite;
    final activeBaseUrl =
        useSatellite ? config.satelliteUrlTemplate! : config.baseUrlTemplate;

    final headersSig = _headersSignature(config.headers);
    Widget baseTileLayer = fmap.TileLayer(
      key: ValueKey<String>(
        'base_${activeBaseUrl}_${config.coordSystem.name}_${config.isTms}_$headersSig',
      ),
      urlTemplate: activeBaseUrl,
      subdomains: config.subdomains,
      tms: config.isTms,
      userAgentPackageName: config.userAgentPackageName,
      maxNativeZoom: config.maxNativeZoom,
      tileProvider: _baseLayerTileProvider,
      evictErrorTileStrategy:
          fmap.EvictErrorTileStrategy.notVisibleRespectMargin,
      errorTileCallback: (tile, error, stackTrace) {
        CnUniversalMap.log(
          MapLogLevel.debug,
          '[TileMapAdapter] 瓦片加载失败: ${tile.coordinates}',
          error,
          stackTrace,
        );
      },
    );

    if (widget.isDark && !useSatellite) {
      baseTileLayer = ColorFiltered(
        colorFilter: _darkBaseTileFilter,
        child: baseTileLayer,
      );
    }

    Widget? annotationTileLayer;
    final annotationUrl = config.annotationUrlTemplate;
    if (annotationUrl != null && annotationUrl.isNotEmpty) {
      final annoProvider = _annotationLayerTileProvider ??
          _createIndependentTileProvider(config);
      _annotationLayerTileProvider = annoProvider;
      annotationTileLayer = fmap.TileLayer(
        key: ValueKey<String>(
          'anno_${annotationUrl}_${config.isTms}_$headersSig',
        ),
        urlTemplate: annotationUrl,
        subdomains: config.subdomains,
        tms: config.isTms,
        userAgentPackageName: config.userAgentPackageName,
        maxNativeZoom: config.maxNativeZoom,
        tileProvider: annoProvider,
        evictErrorTileStrategy:
            fmap.EvictErrorTileStrategy.notVisibleRespectMargin,
      );
      if (widget.isDark && !useSatellite) {
        annotationTileLayer = ColorFiltered(
          colorFilter: _darkAnnotationTileFilter,
          child: annotationTileLayer,
        );
      }
    }

    // 复用缓存的折线投影坐标与排序标点，避免父级高频 rebuild 反复在 UI 线程做三角变换
    final displayPolylines = _cachedDisplayPolylines;
    final sortedMarkers = _cachedSortedMarkers;

    final mapWidget = fmap.FlutterMap(
      mapController: _mapController,
      options: fmap.MapOptions(
        initialCenter: _toDisplay(widget.initialCameraPosition.target),
        initialZoom: widget.initialCameraPosition.zoom,
        initialRotation: -widget.initialCameraPosition.bearing,
        minZoom: 2.0,
        maxZoom: 18.5,
        backgroundColor: widget.isDark
            ? const Color(0xFF131820)
            : const Color(0xFFF2F3F5),
        onMapReady: () {
          widget.controller?.attachBackend(_backend);
          widget.onMapReady?.call();
        },
        onTap: (_, point) => widget.onTap?.call(_fromDisplay(point)),
      ),
      children: [
        baseTileLayer,
        ?annotationTileLayer,
        if (widget.polygons.isNotEmpty)
          fmap.PolygonLayer(
            polygons: widget.polygons
                .where((poly) => poly.points.length >= 3)
                .map(
                  (poly) => fmap.Polygon(
                    points: poly.points.map(_toDisplay).toList(growable: false),
                    color: poly.fillColor,
                    borderColor: poly.strokeColor,
                    borderStrokeWidth: poly.strokeWidth,
                  ),
                )
                .toList(growable: false),
          ),
        if (widget.circles.isNotEmpty)
          fmap.CircleLayer(
            circles: widget.circles
                .map(
                  (c) => fmap.CircleMarker(
                    point: _toDisplay(c.center),
                    radius: c.radiusMeters,
                    useRadiusInMeter: true,
                    color: c.fillColor,
                    borderColor: c.strokeColor,
                    borderStrokeWidth: c.strokeWidth,
                  ),
                )
                .toList(growable: false),
          ),
        if (displayPolylines.isNotEmpty)
          ValueListenableBuilder<String?>(
            valueListenable: _activeNavPolylineIdNotifier,
            builder: (context, activeNavPolyId, _) {
              final regularPolylines = activeNavPolyId == null
                  ? displayPolylines
                  : displayPolylines
                      .where((e) => e.source.id != activeNavPolyId)
                      .toList(growable: false);
              _DisplayPolyline? activeNavPoly;
              if (activeNavPolyId != null) {
                for (final item in displayPolylines) {
                  if (item.source.id == activeNavPolyId) {
                    activeNavPoly = item;
                    break;
                  }
                }
              }
              return Stack(
                fit: StackFit.expand,
                children: [
                  if (regularPolylines.isNotEmpty)
                    fmap.PolylineLayer(
                      polylines: [
                        for (final item in regularPolylines) ...[
                          if (item.source.borderColor != null &&
                              item.source.borderWidth > 0)
                            fmap.Polyline(
                              points: item.displayPoints,
                              color: item.source.borderColor!,
                              strokeWidth:
                                  item.source.width +
                                  item.source.borderWidth * 2.0,
                              pattern:
                                  item.source.dashPattern != null &&
                                      item.source.dashPattern!.length >= 2
                                  ? fmap.StrokePattern.dashed(
                                      segments: item.source.dashPattern!,
                                    )
                                  : const fmap.StrokePattern.solid(),
                            ),
                          fmap.Polyline(
                            points: item.displayPoints,
                            color: item.source.color,
                            strokeWidth: item.source.width,
                            pattern:
                                item.source.dashPattern != null &&
                                    item.source.dashPattern!.length >= 2
                                ? fmap.StrokePattern.dashed(
                                    segments: item.source.dashPattern!,
                                  )
                                : const fmap.StrokePattern.solid(),
                          ),
                        ],
                      ],
                    ),
                  if (regularPolylines.any((e) => e.source.showDirectionArrows))
                    _DirectionArrowLayer(
                      polylines: regularPolylines
                          .where((e) => e.source.showDirectionArrows)
                          .toList(growable: false),
                    ),
                  if (activeNavPoly != null)
                    _NavigationPolylineLayer(
                      polyline: activeNavPoly,
                      progressListenable: _navProgressNotifier,
                    ),
                ],
              );
            },
          ),
        if (sortedMarkers.isNotEmpty)
          _ClusteredMarkerLayer(
            markers: sortedMarkers,
            toDisplay: _toDisplay,
            buildMarker: _buildFlutterMapMarker,
            onClusterTap: _handleClusterTap,
          ),
        if (widget.myLocationEnabled && widget.myLocationOverride != null)
          ValueListenableBuilder<_RenderedNavPuck?>(
            valueListenable: _navPuckNotifier,
            builder: (context, navPuck, _) {
              // 导航态车标激活时自动抑制常规脉冲蓝点，杜绝双层重影
              if (navPuck != null) return const SizedBox.shrink();
              return fmap.MarkerLayer(
                markers: <fmap.Marker>[
                  _buildBuiltinUserLocationMarker(widget.myLocationOverride!),
                ],
              );
            },
          ),
        _NavigationPuckLayer(puckListenable: _navPuckNotifier),
      ],
    );

    if (defaultTargetPlatform == TargetPlatform.iOS) {
      // iOS 降级纯瓦片模式时，在屏幕左边缘 24pt 预留侧滑返回区，防止 FlutterMap 抢占 Cupertino 边缘滑返手势
      return Stack(
        fit: StackFit.expand,
        children: [
          mapWidget,
          const Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 24.0,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              child: SizedBox.expand(),
            ),
          ),
        ],
      );
    }
    return mapWidget;
  }

  void _handleClusterTap(List<MapMarker> members, ll.LatLng centerDisplay) {
    if (members.isEmpty) return;
    double minLat = members.first.position.latitude;
    double maxLat = minLat;
    double minLng = members.first.position.longitude;
    double maxLng = minLng;
    for (final m in members.skip(1)) {
      if (m.position.latitude < minLat) minLat = m.position.latitude;
      if (m.position.latitude > maxLat) maxLat = m.position.latitude;
      if (m.position.longitude < minLng) minLng = m.position.longitude;
      if (m.position.longitude > maxLng) maxLng = m.position.longitude;
    }
    final isCoLocated = (maxLat - minLat).abs() < 1e-5 &&
        (maxLng - minLng).abs() < 1e-5;
    double currentZoom = 15.0;
    try {
      currentZoom = _mapController.camera.zoom;
    } catch (e) {
      CnUniversalMap.log(
        MapLogLevel.debug,
        '[TileMapAdapter] 读取当前缩放级别失败，回退默认缩放 15.0',
        e,
      );
    }

    if (isCoLocated || currentZoom >= 17.5) {
      widget.onClusterTap?.call(members.map((m) => m.id).toList(growable: false));
      return;
    }
    _startSmoothCameraTransition(
      targetCenter: centerDisplay,
      targetZoom: (currentZoom + 2.0).clamp(2.0, 18.0),
      targetRotation: null,
      animated: true,
    );
  }

  fmap.Marker _buildFlutterMapMarker(MapMarker m) {
    final displayPoint = _toDisplay(m.position);
    final alignment = MapMarker.anchorToFlutterMapAlignment(m.anchor);

    Widget content;
    if (m.icon?.bytes != null) {
      content = Image.memory(
        m.icon!.bytes!,
        width: m.width,
        height: m.height,
        fit: BoxFit.contain,
        gaplessPlayback: true,
      );
    } else if (m.icon?.assetPath != null) {
      content = Image.asset(
        m.icon!.assetPath!,
        width: m.width,
        height: m.height,
        fit: BoxFit.contain,
      );
    } else if (m.child != null) {
      content = m.child!;
    } else {
      content = _DefaultPinIcon(
        color: m.color,
        type: m.type,
        width: m.width,
        height: m.height,
      );
    }

    if (m.rotation != 0.0) {
      content = Transform.rotate(
        angle: m.rotation * math.pi / 180.0,
        alignment: Alignment(m.anchor.dx * 2.0 - 1.0, m.anchor.dy * 2.0 - 1.0),
        child: content,
      );
    }

    return fmap.Marker(
      point: displayPoint,
      width: m.width,
      height: m.height,
      alignment: alignment,
      child: GestureDetector(
        onTap: m.onTap,
        child: content,
      ),
    );
  }

  fmap.Marker _buildBuiltinUserLocationMarker(LatLng wgs84) {
    const double outerSize = 24.0;
    const double innerCoreSize = 14.0;
    return fmap.Marker(
      point: _toDisplay(wgs84),
      width: outerSize,
      height: outerSize,
      alignment: Alignment.center,
      child: IgnorePointer(
        child: Container(
          width: outerSize,
          height: outerSize,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            color: Color(0x331677FF),
          ),
          alignment: Alignment.center,
          child: Container(
            width: innerCoreSize,
            height: innerCoreSize,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0xFF1677FF),
              border: Border.all(color: const Color(0xFFFFFFFF), width: 2.2),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x40000000),
                  blurRadius: 4,
                  offset: Offset(0, 1),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DisplayPolyline {
  final MapPolyline source;
  final List<ll.LatLng> displayPoints;

  const _DisplayPolyline({
    required this.source,
    required this.displayPoints,
  });
}

/// 瓦片端屏幕空间点聚合层（对标 iOS MapKit 原生点聚合）：
/// 仅对携带非空 `clusterGroupId` 的标点按屏幕像素距离（44dp）做轻量贪心聚合；
/// 未设置 `clusterGroupId` 的标点（如选中气泡、起终点大头针）直接原样透传。
class _ClusteredMarkerLayer extends StatelessWidget {
  static const double _clusterRadiusPx = 44.0;

  final List<MapMarker> markers;
  final ll.LatLng Function(LatLng wgs84) toDisplay;
  final fmap.Marker Function(MapMarker marker) buildMarker;
  final void Function(List<MapMarker> members, ll.LatLng centerDisplay)
      onClusterTap;

  const _ClusteredMarkerLayer({
    required this.markers,
    required this.toDisplay,
    required this.buildMarker,
    required this.onClusterTap,
  });

  @override
  Widget build(BuildContext context) {
    final camera = fmap.MapCamera.of(context);
    final result = <fmap.Marker>[];
    final grouped = <String, List<MapMarker>>{};

    for (final m in markers) {
      final gid = m.clusterGroupId;
      if (gid == null || gid.isEmpty) {
        result.add(buildMarker(m));
      } else {
        (grouped[gid] ??= <MapMarker>[]).add(m);
      }
    }

    const radiusSq = _clusterRadiusPx * _clusterRadiusPx;
    for (final group in grouped.values) {
      if (group.length <= 1) {
        for (final m in group) {
          result.add(buildMarker(m));
        }
        continue;
      }

      final clusters = <({
        Offset anchorPx,
        List<MapMarker> members,
        double sumLat,
        double sumLng,
      })>[];

      for (final m in group) {
        final display = toDisplay(m.position);
        final px = camera.latLngToScreenOffset(display);
        var merged = false;
        for (var i = 0; i < clusters.length; i++) {
          final c = clusters[i];
          final dx = px.dx - c.anchorPx.dx;
          final dy = px.dy - c.anchorPx.dy;
          if (dx * dx + dy * dy <= radiusSq) {
            c.members.add(m);
            clusters[i] = (
              anchorPx: c.anchorPx,
              members: c.members,
              sumLat: c.sumLat + display.latitude,
              sumLng: c.sumLng + display.longitude,
            );
            merged = true;
            break;
          }
        }
        if (!merged) {
          clusters.add((
            anchorPx: px,
            members: <MapMarker>[m],
            sumLat: display.latitude,
            sumLng: display.longitude,
          ));
        }
      }

      for (final c in clusters) {
        if (c.members.length == 1) {
          result.add(buildMarker(c.members.first));
          continue;
        }
        final count = c.members.length;
        final centerDisplay = ll.LatLng(
          c.sumLat / count,
          c.sumLng / count,
        );
        final badgeSize = count >= 100 ? 42.0 : (count >= 10 ? 38.0 : 34.0);
        final hitSize = math.max(44.0, badgeSize);
        final label = count > 99 ? '99+' : '$count';
        result.add(
          fmap.Marker(
            point: centerDisplay,
            width: hitSize,
            height: hitSize,
            alignment: Alignment.center,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => onClusterTap(c.members, centerDisplay),
              child: Center(
                child: Container(
                  width: badgeSize,
                  height: badgeSize,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color(0xFFFF6A00),
                    border: Border.all(
                      color: const Color(0xFFFFFFFF),
                      width: 2.2,
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x4D000000),
                        blurRadius: 6,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    label,
                    style: const TextStyle(
                      color: Color(0xFFFFFFFF),
                      fontSize: 13.0,
                      fontWeight: FontWeight.w800,
                      height: 1.0,
                      decoration: TextDecoration.none,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      }
    }

    return fmap.MarkerLayer(markers: result);
  }
}

/// 瓦片端导航风格方向箭头层：按固定屏幕像素步长（48dp）+ 视口裁剪绘制。
class _DirectionArrowLayer extends StatelessWidget {
  final List<_DisplayPolyline> polylines;

  const _DirectionArrowLayer({required this.polylines});

  @override
  Widget build(BuildContext context) {
    final camera = fmap.MapCamera.of(context);
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _DirectionArrowPainter(
            camera: camera,
            polylines: polylines,
          ),
        ),
      ),
    );
  }
}

class _DirectionArrowPainter extends CustomPainter {
  static const double _stepPx = 48.0;
  static const double _arrowHalfSize = 4.5;

  final fmap.MapCamera camera;
  final List<_DisplayPolyline> polylines;

  _DirectionArrowPainter({
    required this.camera,
    required this.polylines,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final visibleRect = Offset.zero & size;
    final clipRect = visibleRect.inflate(16.0);

    final paint = Paint()
      ..color = const Color(0xEBFFFFFF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    for (final polyline in polylines) {
      final pts = polyline.displayPoints;
      if (pts.length < 2) continue;

      final lineW = polyline.source.width;
      final arrowHalf = (lineW * 0.34).clamp(2.2, _arrowHalfSize);
      paint.strokeWidth = (lineW * 0.18).clamp(1.3, 2.1);

      var carryDistance = _stepPx * 0.5;
      Offset prev = camera.latLngToScreenOffset(pts.first);

      for (var i = 1; i < pts.length; i++) {
        final curr = camera.latLngToScreenOffset(pts[i]);
        final dx = curr.dx - prev.dx;
        final dy = curr.dy - prev.dy;
        final segLen = math.sqrt(dx * dx + dy * dy);

        if (segLen > 0.5) {
          final segBounds = Rect.fromPoints(prev, curr);
          if (segBounds.overlaps(clipRect)) {
            final angle = math.atan2(dy, dx);
            var dist = carryDistance;
            while (dist <= segLen) {
              final t = dist / segLen;
              final pos = Offset(prev.dx + dx * t, prev.dy + dy * t);
              if (clipRect.contains(pos)) {
                _drawChevron(canvas, pos, angle, paint, arrowHalf);
              }
              dist += _stepPx;
            }
            carryDistance = dist - segLen;
          } else {
            carryDistance = (carryDistance - segLen) % _stepPx;
            if (carryDistance < 0) carryDistance += _stepPx;
          }
        }
        prev = curr;
      }
    }
  }

  void _drawChevron(
    Canvas canvas,
    Offset center,
    double angle,
    Paint paint,
    double halfSize,
  ) {
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(angle);
    final path = Path()
      ..moveTo(-halfSize * 0.7, -halfSize)
      ..lineTo(halfSize * 0.7, 0)
      ..lineTo(-halfSize * 0.7, halfSize);
    canvas.drawPath(path, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _DirectionArrowPainter oldDelegate) {
    return oldDelegate.camera != camera || oldDelegate.polylines != polylines;
  }
}

class _TileCameraTween {
  final fmap.Crs crs;
  final Offset startWorldAtZ0;
  final Offset endWorldAtZ0;
  final ll.LatLng endCenter;
  final double startZoom;
  final double endZoom;
  final double startRotation;
  final double rotationDelta;
  final double endRotation;
  final bool applyRotation;
  final Curve curve;
  final bool isNavigationFollow;

  const _TileCameraTween({
    required this.crs,
    required this.startWorldAtZ0,
    required this.endWorldAtZ0,
    required this.endCenter,
    required this.startZoom,
    required this.endZoom,
    required this.startRotation,
    required this.rotationDelta,
    required this.endRotation,
    required this.applyRotation,
    this.curve = Curves.easeOutCubic,
    this.isNavigationFollow = false,
  });
}

class _NavPuckTween {
  final double startLat;
  final double startLng;
  final double endLat;
  final double endLng;
  final double startHeading;
  final double headingDelta;
  final double endHeading;

  const _NavPuckTween({
    required this.startLat,
    required this.startLng,
    required this.endLat,
    required this.endLng,
    required this.startHeading,
    required this.headingDelta,
    required this.endHeading,
  });
}

@immutable
class _RenderedNavPuck {
  final ll.LatLng displayPosition;
  final double heading;

  const _RenderedNavPuck({
    required this.displayPosition,
    required this.heading,
  });
}

@immutable
class _RenderedPolylineProgress {
  final String polylineId;
  final int passedSegmentIndex;
  final ll.LatLng displaySplitPoint;
  final Color passedColor;

  const _RenderedPolylineProgress({
    required this.polylineId,
    required this.passedSegmentIndex,
    required this.displaySplitPoint,
    required this.passedColor,
  });
}

/// 零 `sublist` GC 的双段导航折线与未走段方向箭头层。
class _NavigationPolylineLayer extends StatelessWidget {
  final _DisplayPolyline polyline;
  final ValueListenable<_RenderedPolylineProgress?> progressListenable;

  const _NavigationPolylineLayer({
    required this.polyline,
    required this.progressListenable,
  });

  @override
  Widget build(BuildContext context) {
    final camera = fmap.MapCamera.of(context);
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _NavigationPolylinePainter(
            camera: camera,
            polyline: polyline,
            progressListenable: progressListenable,
          ),
        ),
      ),
    );
  }
}

class _NavigationPolylinePainter extends CustomPainter {
  static const double _stepPx = 48.0;
  static const double _arrowHalfSize = 4.5;

  final fmap.MapCamera camera;
  final _DisplayPolyline polyline;
  final ValueListenable<_RenderedPolylineProgress?> progressListenable;

  _NavigationPolylinePainter({
    required this.camera,
    required this.polyline,
    required this.progressListenable,
  }) : super(repaint: progressListenable);

  @override
  void paint(Canvas canvas, Size size) {
    final pts = polyline.displayPoints;
    if (pts.length < 2) return;

    final progress = progressListenable.value;
    final source = polyline.source;
    final strokeWidth = source.width;
    final arrowHalf = (strokeWidth * 0.34).clamp(2.2, _arrowHalfSize);
    final arrowStroke = (strokeWidth * 0.18).clamp(1.3, 2.1);
    final hasBorder = source.borderColor != null && source.borderWidth > 0;
    final borderPaint = hasBorder
        ? (Paint()
            ..color = source.borderColor!
            ..style = PaintingStyle.stroke
            ..strokeWidth = strokeWidth + source.borderWidth * 2.0
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..isAntiAlias = true)
        : null;
    final visibleRect = Offset.zero & size;
    final clipRect = visibleRect.inflate(
      math.max(24.0, (strokeWidth + source.borderWidth * 2.0) * 2.0),
    );

    final remainingPaint = Paint()
      ..color = source.color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    if (progress == null || progress.polylineId != source.id) {
      final fullPath = Path();
      final arrowPath = Path();
      var inSubpath = false;
      var carryDistance = _stepPx * 0.5;
      var prev = camera.latLngToScreenOffset(pts.first);
      for (var i = 1; i < pts.length; i++) {
        final curr = camera.latLngToScreenOffset(pts[i]);
        inSubpath = _appendClippedSegmentAndArrows(
          path: fullPath,
          arrowPath: source.showDirectionArrows ? arrowPath : null,
          prev: prev,
          curr: curr,
          clipRect: clipRect,
          inSubpath: inSubpath,
          carryDistanceRef: (carryDistance, (v) => carryDistance = v),
          arrowHalfSize: arrowHalf,
        );
        prev = curr;
      }
      if (borderPaint != null) {
        _drawStyledPath(canvas, fullPath, borderPaint, source.dashPattern);
      }
      _drawStyledPath(canvas, fullPath, remainingPaint, source.dashPattern);
      if (source.showDirectionArrows) {
        _drawArrowPath(canvas, arrowPath, strokeWidth: arrowStroke);
      }
      return;
    }

    final splitIdx = progress.passedSegmentIndex.clamp(0, pts.length - 2);
    final splitScreen = camera.latLngToScreenOffset(progress.displaySplitPoint);

    // 1. 已走过段：0 .. splitIdx -> splitScreen（累计屏幕长度用于锚定未走段箭头相位；透明色跳过绘制实现擦除）
    final drawPassed = progress.passedColor.a > 0;
    final passedPath = drawPassed ? Path() : null;
    var inPassedSubpath = false;
    var passedScreenLength = 0.0;
    var p0 = camera.latLngToScreenOffset(pts.first);
    for (var i = 0; i <= splitIdx; i++) {
      final p1 = i == splitIdx
          ? splitScreen
          : camera.latLngToScreenOffset(pts[i + 1]);
      passedScreenLength += (p1 - p0).distance;
      if (passedPath != null) {
        if (Rect.fromPoints(p0, p1).overlaps(clipRect)) {
          if (!inPassedSubpath) {
            passedPath.moveTo(p0.dx, p0.dy);
            inPassedSubpath = true;
          }
          passedPath.lineTo(p1.dx, p1.dy);
        } else {
          inPassedSubpath = false;
        }
      }
      p0 = p1;
    }

    if (passedPath != null) {
      final passedPaint = Paint()
        ..color = progress.passedColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..isAntiAlias = true;
      _drawStyledPath(canvas, passedPath, passedPaint, source.dashPattern);
    }

    // 2. 未走剩余段：splitScreen -> pts[splitIdx + 1 .. N - 1]（箭头相位按路线起点锚定，绝不随车蠕动）
    final remPath = Path();
    final arrowPath = Path();
    var inRemSubpath = false;
    var carryDistance = (_stepPx * 0.5 - passedScreenLength) % _stepPx;
    var prev = splitScreen;
    for (var i = splitIdx + 1; i < pts.length; i++) {
      final curr = camera.latLngToScreenOffset(pts[i]);
      inRemSubpath = _appendClippedSegmentAndArrows(
        path: remPath,
        arrowPath: source.showDirectionArrows ? arrowPath : null,
        prev: prev,
        curr: curr,
        clipRect: clipRect,
        inSubpath: inRemSubpath,
        carryDistanceRef: (carryDistance, (v) => carryDistance = v),
        arrowHalfSize: arrowHalf,
      );
      prev = curr;
    }

    if (borderPaint != null) {
      _drawStyledPath(canvas, remPath, borderPaint, source.dashPattern);
    }
    _drawStyledPath(canvas, remPath, remainingPaint, source.dashPattern);
    if (source.showDirectionArrows) {
      _drawArrowPath(canvas, arrowPath, strokeWidth: arrowStroke);
    }
  }

  bool _appendClippedSegmentAndArrows({
    required Path path,
    required Path? arrowPath,
    required Offset prev,
    required Offset curr,
    required Rect clipRect,
    required bool inSubpath,
    required (double, void Function(double)) carryDistanceRef,
    required double arrowHalfSize,
  }) {
    final visible = Rect.fromPoints(prev, curr).overlaps(clipRect);
    var nextInSubpath = inSubpath;
    if (visible) {
      if (!nextInSubpath) {
        path.moveTo(prev.dx, prev.dy);
        nextInSubpath = true;
      }
      path.lineTo(curr.dx, curr.dy);
    } else {
      nextInSubpath = false;
    }

    if (arrowPath != null) {
      final dx = curr.dx - prev.dx;
      final dy = curr.dy - prev.dy;
      final segLen = math.sqrt(dx * dx + dy * dy);
      var carryDistance = carryDistanceRef.$1;
      if (segLen > 0.5) {
        if (visible) {
          final ux = dx / segLen;
          final uy = dy / segLen;
          var dist = carryDistance;
          while (dist <= segLen) {
            final t = dist / segLen;
            final pos = Offset(prev.dx + dx * t, prev.dy + dy * t);
            if (clipRect.contains(pos)) {
              _appendChevron(arrowPath, pos, ux, uy, arrowHalfSize);
            }
            dist += _stepPx;
          }
          carryDistance = dist - segLen;
        } else {
          carryDistance = (carryDistance - segLen) % _stepPx;
          if (carryDistance < 0) carryDistance += _stepPx;
        }
        carryDistanceRef.$2(carryDistance);
      }
    }
    return nextInSubpath;
  }

  static void _appendChevron(
    Path arrowPath,
    Offset pos,
    double ux,
    double uy,
    double halfSize,
  ) {
    final lxBack = -halfSize * 0.7;
    final lxTip = halfSize * 0.7;
    final lyWing = halfSize;
    arrowPath
      ..moveTo(
        pos.dx + lxBack * ux + lyWing * uy,
        pos.dy + lxBack * uy - lyWing * ux,
      )
      ..lineTo(
        pos.dx + lxTip * ux,
        pos.dy + lxTip * uy,
      )
      ..lineTo(
        pos.dx + lxBack * ux - lyWing * uy,
        pos.dy + lxBack * uy + lyWing * ux,
      );
  }

  static void _drawStyledPath(
    Canvas canvas,
    Path path,
    Paint paint,
    List<double>? dashPattern,
  ) {
    if (dashPattern == null || dashPattern.length < 2) {
      canvas.drawPath(path, paint);
      return;
    }
    final dashed = Path();
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      var index = 0;
      var draw = true;
      while (distance < metric.length) {
        final len = math.max(1.0, dashPattern[index % dashPattern.length]);
        final next = math.min(distance + len, metric.length);
        if (draw) {
          dashed.addPath(metric.extractPath(distance, next), Offset.zero);
        }
        distance = next;
        draw = !draw;
        index++;
      }
    }
    canvas.drawPath(dashed, paint);
  }

  static void _drawArrowPath(
    Canvas canvas,
    Path arrowPath, {
    double strokeWidth = 1.8,
  }) {
    final arrowPaint = Paint()
      ..color = const Color(0xEBFFFFFF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    canvas.drawPath(arrowPath, arrowPaint);
  }

  @override
  bool shouldRepaint(covariant _NavigationPolylinePainter oldDelegate) {
    return oldDelegate.camera != camera || oldDelegate.polyline != polyline;
  }
}

/// 独立高频导航车标渲染层（零 `UniversalMapView` / `_TileMapWidget` 重建，绝对不拦截手势）。
class _NavigationPuckLayer extends StatelessWidget {
  final ValueListenable<_RenderedNavPuck?> puckListenable;

  const _NavigationPuckLayer({required this.puckListenable});

  @override
  Widget build(BuildContext context) {
    final camera = fmap.MapCamera.of(context);
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _NavigationPuckPainter(
            camera: camera,
            puckListenable: puckListenable,
          ),
        ),
      ),
    );
  }
}

class _NavigationPuckPainter extends CustomPainter {
  final fmap.MapCamera camera;
  final ValueListenable<_RenderedNavPuck?> puckListenable;

  _NavigationPuckPainter({
    required this.camera,
    required this.puckListenable,
  }) : super(repaint: puckListenable);

  @override
  void paint(Canvas canvas, Size size) {
    final puck = puckListenable.value;
    if (puck == null) return;

    final center = camera.latLngToScreenOffset(puck.displayPosition);
    final visibleRect = (Offset.zero & size).inflate(32.0);
    if (!visibleRect.contains(center)) return;

    final screenAngleRad =
        (puck.heading + camera.rotation) * math.pi / 180.0;

    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(screenAngleRad);

    // 柔和外阴影 + 纯白底座圆盘 + 导航蓝方向箭头
    canvas.drawCircle(
      const Offset(0, 1.5),
      17.0,
      Paint()
        ..color = const Color(0x33000000)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3.0),
    );
    canvas.drawCircle(
      Offset.zero,
      16.0,
      Paint()
        ..color = const Color(0xFFFFFFFF)
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );

    final arrow = Path()
      ..moveTo(0, -10.5)
      ..lineTo(8.0, 8.5)
      ..lineTo(0, 4.5)
      ..lineTo(-8.0, 8.5)
      ..close();
    canvas.drawPath(
      arrow,
      Paint()
        ..color = const Color(0xFF1677FF)
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _NavigationPuckPainter oldDelegate) {
    return oldDelegate.camera != camera;
  }
}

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

/// 零 Material 依赖的默认矢量标点图标（与 iOS 原生默认水滴针视觉一致）。
class _DefaultPinIcon extends StatelessWidget {
  final Color color;
  final MarkerType type;
  final double width;
  final double height;

  const _DefaultPinIcon({
    required this.color,
    required this.type,
    required this.width,
    required this.height,
  });

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size(width, height),
      painter: _DefaultPinPainter(color: color, type: type),
    );
  }
}

class _DefaultPinPainter extends CustomPainter {
  final Color color;
  final MarkerType type;

  const _DefaultPinPainter({required this.color, required this.type});

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width * 0.5;
    final radius = math.min(size.width, size.height) * 0.34;
    final cy = radius + 2.0;

    final path = Path()
      ..moveTo(cx, size.height - 2.0)
      ..quadraticBezierTo(cx - radius, cy + radius * 1.1, cx - radius, cy)
      ..arcTo(
        Rect.fromCircle(center: Offset(cx, cy), radius: radius),
        math.pi,
        math.pi,
        false,
      )
      ..quadraticBezierTo(cx + radius, cy + radius * 1.1, cx, size.height - 2.0)
      ..close();

    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );
    canvas.drawPath(
      path,
      Paint()
        ..color = const Color(0xFFFFFFFF)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..isAntiAlias = true,
    );
    canvas.drawCircle(
      Offset(cx, cy),
      type == MarkerType.flag ? radius * 0.28 : radius * 0.36,
      Paint()
        ..color = const Color(0xFFFFFFFF)
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );
  }

  @override
  bool shouldRepaint(covariant _DefaultPinPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.type != type;
}

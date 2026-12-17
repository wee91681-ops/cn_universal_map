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

part 'tile/tile_map_camera_motion.dart';
part 'tile/tile_map_cluster_layer.dart';
part 'tile/tile_map_direction_arrow_layer.dart';
part 'tile/tile_map_navigation_layers.dart';
part 'tile/tile_map_controller_backend.dart';
part 'tile/tile_map_default_pin.dart';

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


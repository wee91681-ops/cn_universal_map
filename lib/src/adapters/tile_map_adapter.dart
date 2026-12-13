import 'dart:async';
import 'dart:math' as math;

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
      onMapReady: onMapReady,
      myLocationEnabled: myLocationEnabled,
      myLocationOverride: myLocationOverride,
      mapStyle: mapStyle,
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
  final VoidCallback? onMapReady;
  final bool myLocationEnabled;
  final LatLng? myLocationOverride;
  final MapStyle mapStyle;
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
    required this.onMapReady,
    required this.myLocationEnabled,
    required this.myLocationOverride,
    required this.mapStyle,
    required this.controller,
    required this.isDark,
  });

  @override
  State<_TileMapWidget> createState() => _TileMapWidgetState();
}

class _TileMapWidgetState extends State<_TileMapWidget>
    with SingleTickerProviderStateMixin {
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

  @override
  void initState() {
    super.initState();
    _cameraAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
    )
      ..addListener(_onCameraAnimationTick)
      ..addStatusListener(_onCameraAnimationStatus);
    _mapController = fmap.MapController();
    _backend = _TileMapControllerBackend(
      mapController: _mapController,
      coordSystemGetter: () => widget.tileSourceConfig.coordSystem,
      supportsSatelliteGetter: () => widget.tileSourceConfig.supportsSatellite,
      onProgrammaticMoveEnd: _emitProgrammaticCameraMoveEnd,
      onStartSmoothMove: _startSmoothCameraTransition,
      onCancelSmoothMove: _cancelActiveCameraAnimation,
    );
    _baseLayerProviderSignature = _computeBaseSignature(
      widget.tileSourceConfig,
      widget.mapStyle,
    );
    _baseLayerTileProvider = _createIndependentTileProvider(
      widget.tileSourceConfig,
    );
    _syncAnnotationTileProvider(widget.tileSourceConfig);
    _eventSub = _mapController.mapEventStream.listen(_handleMapEvent);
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
  }

  @override
  void dispose() {
    // 必须先停止活跃动画并清空上下文，再销毁 Ticker，杜绝 active Ticker 断言异常与销毁后假停稳回调
    _cancelActiveCameraAnimation();
    _cameraAnimController.dispose();
    _eventSub?.cancel();
    widget.controller?.detachBackend(_backend);
    _backend.dispose();
    super.dispose();
  }

  /// 立即中止当前平滑移图动画，且绝不为被中断的旧动画派发 `onProgrammaticMoveEnd`。
  void _cancelActiveCameraAnimation() {
    _activeCameraTween = null;
    if (_cameraAnimController.isAnimating) {
      _cameraAnimController.stop();
    }
  }

  void _startSmoothCameraTransition({
    required ll.LatLng targetCenter,
    required double targetZoom,
    required double? targetRotation,
    required bool animated,
  }) {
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
      _emitProgrammaticCameraMoveEnd();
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

    // 原地微小变动直接一步落盘，避免空跑 260ms 动画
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
      _emitProgrammaticCameraMoveEnd();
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
    );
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

    final t = Curves.easeOutCubic.transform(_cameraAnimController.value);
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
    _emitProgrammaticCameraMoveEnd();
  }

  String _computeBaseSignature(TileSourceConfig config, MapStyle style) {
    final useSatellite =
        style == MapStyle.satellite && config.supportsSatellite;
    final activeBaseUrl =
        useSatellite ? config.satelliteUrlTemplate! : config.baseUrlTemplate;
    return 'base_${activeBaseUrl}_${config.coordSystem.name}';
  }

  void _syncAnnotationTileProvider(TileSourceConfig config) {
    final annoUrl = config.annotationUrlTemplate;
    if (annoUrl == null || annoUrl.isEmpty) {
      _annotationLayerProviderSignature = null;
      _annotationLayerTileProvider = null;
      return;
    }
    final nextSig = 'anno_$annoUrl';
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
      // 用户真实手势介入时立即停止编程过渡动画，且不派发被中断动画的假停稳回调
      _cancelActiveCameraAnimation();
    }
    final pos = CameraPosition(
      target: _fromDisplay(event.camera.center),
      zoom: event.camera.zoom,
      bearing: (-event.camera.rotation) % 360.0,
      hasGesture: hasGesture,
    );

    if (event is fmap.MapEventMove ||
        event is fmap.MapEventFlingAnimation ||
        event is fmap.MapEventRotate ||
        event is fmap.MapEventDoubleTapZoom ||
        event is fmap.MapEventScrollWheelZoom) {
      widget.onCameraMove?.call(pos);
    }

    if (event is fmap.MapEventFlingAnimationEnd ||
        event is fmap.MapEventFlingAnimationNotStarted ||
        event is fmap.MapEventRotateEnd ||
        event is fmap.MapEventDoubleTapZoomEnd ||
        event is fmap.MapEventScrollWheelZoom) {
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

    Widget baseTileLayer = fmap.TileLayer(
      key: ValueKey<String>('base_${activeBaseUrl}_${config.coordSystem.name}'),
      urlTemplate: activeBaseUrl,
      subdomains: config.subdomains,
      userAgentPackageName: config.userAgentPackageName,
      tileProvider: _baseLayerTileProvider,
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
        key: ValueKey<String>('anno_$annotationUrl'),
        urlTemplate: annotationUrl,
        subdomains: config.subdomains,
        userAgentPackageName: config.userAgentPackageName,
        tileProvider: annoProvider,
      );
      if (widget.isDark && !useSatellite) {
        annotationTileLayer = ColorFiltered(
          colorFilter: _darkAnnotationTileFilter,
          child: annotationTileLayer,
        );
      }
    }

    // 转换折线与方向箭头数据
    final displayPolylines = <_DisplayPolyline>[];
    for (final p in widget.polylines) {
      if (p.points.length < 2) continue;
      final pts = p.points.map(_toDisplay).toList(growable: false);
      displayPolylines.add(_DisplayPolyline(source: p, displayPoints: pts));
    }

    // 按 zIndex 升序排列标点，确保高优先级标点在最上层
    final sortedMarkers = widget.markers.toList()
      ..sort((a, b) => a.zIndex.compareTo(b.zIndex));

    final fmapMarkers = <fmap.Marker>[
      for (final m in sortedMarkers) _buildFlutterMapMarker(m),
      if (widget.myLocationEnabled && widget.myLocationOverride != null)
        _buildBuiltinUserLocationMarker(widget.myLocationOverride!),
    ];

    return fmap.FlutterMap(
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
          fmap.PolylineLayer(
            polylines: displayPolylines
                .map(
                  (item) => fmap.Polyline(
                    points: item.displayPoints,
                    color: item.source.color,
                    strokeWidth: item.source.width,
                    pattern: item.source.dashPattern != null &&
                            item.source.dashPattern!.length >= 2
                        ? fmap.StrokePattern.dashed(
                            segments: item.source.dashPattern!,
                          )
                        : const fmap.StrokePattern.solid(),
                  ),
                )
                .toList(growable: false),
          ),
        if (displayPolylines.any((e) => e.source.showDirectionArrows))
          _DirectionArrowLayer(
            polylines: displayPolylines
                .where((e) => e.source.showDirectionArrows)
                .toList(growable: false),
          ),
        if (fmapMarkers.isNotEmpty) fmap.MarkerLayer(markers: fmapMarkers),
      ],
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
                _drawChevron(canvas, pos, angle, paint);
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

  void _drawChevron(Canvas canvas, Offset center, double angle, Paint paint) {
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(angle);
    final path = Path()
      ..moveTo(-_arrowHalfSize * 0.7, -_arrowHalfSize)
      ..lineTo(_arrowHalfSize * 0.7, 0)
      ..lineTo(-_arrowHalfSize * 0.7, _arrowHalfSize);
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
  });
}

typedef _SmoothMoveStarter = void Function({
  required ll.LatLng targetCenter,
  required double targetZoom,
  required double? targetRotation,
  required bool animated,
});

class _TileMapControllerBackend implements MapControllerBackend {
  final fmap.MapController mapController;
  final TileCoordSystem Function() coordSystemGetter;
  final bool Function() supportsSatelliteGetter;
  final VoidCallback? onProgrammaticMoveEnd;
  final _SmoothMoveStarter? onStartSmoothMove;
  final VoidCallback? onCancelSmoothMove;
  bool _disposed = false;

  _TileMapControllerBackend({
    required this.mapController,
    required this.coordSystemGetter,
    required this.supportsSatelliteGetter,
    this.onProgrammaticMoveEnd,
    this.onStartSmoothMove,
    this.onCancelSmoothMove,
  });

  @override
  MapCapabilities get capabilities => MapCapabilities.tileEngine(
        supportsSatellite: supportsSatelliteGetter(),
      );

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
    onCancelSmoothMove?.call();
    try {
      if (resetRotation) {
        mapController.rotate(0.0);
      }
      final displayPoints = points.map(_toDisplay).toList(growable: false);
      final bounds = fmap.LatLngBounds.fromPoints(displayPoints);
      mapController.fitCamera(
        fmap.CameraFit.bounds(
          bounds: bounds,
          padding: padding,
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

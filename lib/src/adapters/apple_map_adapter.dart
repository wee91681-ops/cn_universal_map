import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';

import '../cn_universal_map_facade.dart';
import '../config/map_plugin_config.dart';
import '../controller/map_controller_backend.dart';
import '../controller/universal_map_controller.dart';
import '../coord/coord_transform.dart';
import '../types/map_capabilities.dart';
import '../types/map_types.dart';
import '../types/navigation_render_types.dart';
import 'edge_back_gesture_recognizer.dart';
import 'map_sdk_adapter.dart';

/// 通道工厂签名（支持单元测试注入自定义 `MethodChannel`）。
typedef AppleMapChannelFactory = MethodChannel Function(int viewId);

/// PlatformView 构造器签名（支持单元测试替换原生 `UiKitView` 并主动回调 `onPlatformViewCreated`）。
typedef AppleMapViewBuilder = Widget Function(
  BuildContext context,
  String viewType,
  Map<String, dynamic> creationParams,
  PlatformViewCreatedCallback onPlatformViewCreated,
  Set<Factory<OneSequenceGestureRecognizer>> gestureRecognizers,
);

/// iOS 原生 Apple `MapKit` 适配器。
///
/// 核心架构保障：
/// 1. **WGS-84 空间先 Diff、后纠偏**：仅对实际 `add` / `update` 的标点与折线计算 GCJ-02。
/// 2. **回调表与渲染快照彻底隔离**：`MapMarker.onTap` 与 `child` 永不触发跨通道通信。
/// 3. **`MapIcon.bytes` 按 `cacheKey` 跨通道去重**：同一 `cacheKey` 字节流全局只传一次。
/// 4. **`EdgeBackFriendlyEagerGestureRecognizer`**：左边缘 24pt 让位侧滑返回，其余裸露区域直达 `MKMapView`。
class AppleMapAdapter extends MapSDKAdapter {
  static const String viewType = 'cn_universal_map/apple_map_view';
  static const String channelPrefix = 'cn_universal_map/view_';

  final AppleMapChannelFactory _channelFactory;
  final AppleMapViewBuilder? _platformViewBuilder;

  AppleMapAdapter({
    AppleMapChannelFactory? channelFactory,
    AppleMapViewBuilder? platformViewBuilder,
  })  : _channelFactory = channelFactory ?? _defaultChannelFactory,
        _platformViewBuilder = platformViewBuilder;

  static MethodChannel _defaultChannelFactory(int viewId) =>
      MethodChannel('$channelPrefix$viewId');

  @override
  MapCapabilities get capabilities => MapCapabilities.appleMapKit;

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
    return _AppleMapPlatformWidget(
      initialCameraPosition: initialCameraPosition,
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
      showTraffic: showTraffic,
      mapStyle: mapStyle,
      attributionBottomInset: attributionBottomInset,
      attributionTopSafeClearance: attributionTopSafeClearance,
      controller: controller,
      isDark: isDark,
      channelFactory: _channelFactory,
      platformViewBuilder: _platformViewBuilder,
    );
  }
}

class _AppleMapPlatformWidget extends StatefulWidget {
  final CameraPosition initialCameraPosition;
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
  final bool showTraffic;
  final MapStyle mapStyle;
  final double attributionBottomInset;
  final double? attributionTopSafeClearance;
  final UniversalMapController? controller;
  final bool isDark;
  final AppleMapChannelFactory channelFactory;
  final AppleMapViewBuilder? platformViewBuilder;

  const _AppleMapPlatformWidget({
    required this.initialCameraPosition,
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
    required this.showTraffic,
    required this.mapStyle,
    required this.attributionBottomInset,
    required this.attributionTopSafeClearance,
    required this.controller,
    required this.isDark,
    required this.channelFactory,
    required this.platformViewBuilder,
  });

  @override
  State<_AppleMapPlatformWidget> createState() =>
      _AppleMapPlatformWidgetState();
}

class _AppleMapPlatformWidgetState extends State<_AppleMapPlatformWidget> {
  MethodChannel? _channel;
  _AppleMapControllerBackend? _backend;
  bool _isNativeReady = false;
  bool _disposed = false;

  /// 纯 Dart 标点点击回调表（O(1) 更新，永不触发原生同步）。
  final Map<String, VoidCallback?> _markerTapHandlers =
      <String, VoidCallback?>{};

  /// 已同步至原生层的地图选项快照（确保握手等待窗口内 options 变更绝不丢失）。
  late _OptionsRenderSnapshot _syncedOptions;

  /// 已同步至原生层的标点渲染快照（按 id 索引，仅含影响视觉渲染的 WGS-84 属性）。
  final Map<String, _MarkerRenderSnapshot> _syncedMarkers =
      <String, _MarkerRenderSnapshot>{};

  /// 单地图实例字节图标缓存上限（与原生端 LRU 上限保持一致，防止长会话内存泄漏）。
  static const int _maxUploadedIconKeys = 256;

  /// 已同步至原生层的字节图标 cacheKey 有序集合（LRU 热度维护，同一活跃 cacheKey 仅传一次）。
  final LinkedHashSet<String> _uploadedIconKeys = LinkedHashSet<String>();

  /// 已同步至原生层的折线快照。
  final Map<String, _PolylineRenderSnapshot> _syncedPolylines =
      <String, _PolylineRenderSnapshot>{};

  /// 已同步至原生层的圆形围栏快照。
  final Map<String, _CircleRenderSnapshot> _syncedCircles =
      <String, _CircleRenderSnapshot>{};

  /// 已同步至原生层的多边形围栏快照。
  final Map<String, _PolygonRenderSnapshot> _syncedPolygons =
      <String, _PolygonRenderSnapshot>{};

  late Map<String, dynamic> _initialCreationParams;
  late final Set<Factory<OneSequenceGestureRecognizer>> _gestureRecognizers;

  @override
  void initState() {
    super.initState();
    _gestureRecognizers = <Factory<OneSequenceGestureRecognizer>>{
      Factory<OneSequenceGestureRecognizer>(
        () => EdgeBackFriendlyEagerGestureRecognizer(),
      ),
    };
    _refreshTapHandlers(widget.markers);
    _initialCreationParams = _buildCreationParams();
  }

  Map<String, dynamic> _buildCreationParams() {
    _syncedOptions = _OptionsRenderSnapshot.fromWidget(widget);
    final initialGcj =
        CoordTransform.wgs84ToGcj02(widget.initialCameraPosition.target);

    final initialIcons = <String, Uint8List>{};
    final initialMarkers = <Map<String, dynamic>>[];
    for (final m in widget.markers) {
      final snap = _MarkerRenderSnapshot.fromMarker(m);
      _syncedMarkers[m.id] = snap;
      _collectNewIconBytes(m, initialIcons);
      initialMarkers.add(_serializeMarkerForNative(m));
    }

    final initialPolylines = <Map<String, dynamic>>[];
    for (final p in widget.polylines) {
      if (p.points.length < 2) continue;
      _syncedPolylines[p.id] = _PolylineRenderSnapshot.fromPolyline(p);
      initialPolylines.add(_serializePolylineForNative(p));
    }

    final initialCircles = <Map<String, dynamic>>[];
    for (final c in widget.circles) {
      _syncedCircles[c.id] = _CircleRenderSnapshot.fromCircle(c);
      initialCircles.add(_serializeCircleForNative(c));
    }

    final initialPolygons = <Map<String, dynamic>>[];
    for (final poly in widget.polygons) {
      if (poly.points.length < 3) continue;
      _syncedPolygons[poly.id] = _PolygonRenderSnapshot.fromPolygon(poly);
      initialPolygons.add(_serializePolygonForNative(poly));
    }

    return <String, dynamic>{
      'initialTarget': <String, double>{
        'lat': initialGcj.latitude,
        'lng': initialGcj.longitude,
      },
      'initialZoom': widget.initialCameraPosition.zoom,
      'initialBearing': widget.initialCameraPosition.bearing,
      'isDark': widget.isDark,
      'myLocationEnabled': widget.myLocationEnabled,
      'showTraffic': widget.showTraffic,
      'mapStyle': widget.mapStyle.name,
      'attributionBottomInset': widget.attributionBottomInset,
      if (widget.attributionTopSafeClearance != null)
        'attributionTopSafeClearance': widget.attributionTopSafeClearance,
      'icons': initialIcons,
      'markers': initialMarkers,
      'polylines': initialPolylines,
      'circles': initialCircles,
      'polygons': initialPolygons,
    };
  }

  void _refreshTapHandlers(Set<MapMarker> markers) {
    _markerTapHandlers.clear();
    for (final m in markers) {
      _markerTapHandlers[m.id] = m.onTap;
    }
  }

  void _collectNewIconBytes(MapMarker marker, Map<String, Uint8List> outIcons) {
    final icon = marker.icon;
    if (icon != null && icon.bytes != null) {
      final key = icon.cacheKey;
      if (_uploadedIconKeys.remove(key)) {
        _uploadedIconKeys.add(key); // 刷新 LRU 热度
      } else {
        _uploadedIconKeys.add(key);
        outIcons[key] = icon.bytes!;
      }
    }
  }

  List<String> _evictOverflowIconKeys() {
    if (_uploadedIconKeys.length <= _maxUploadedIconKeys) {
      return const <String>[];
    }
    final activeKeys = <String>{
      for (final snap in _syncedMarkers.values)
        if (snap.iconCacheKey != null) snap.iconCacheKey!,
    };
    final evicted = <String>[];
    final targetEvict = _uploadedIconKeys.length - _maxUploadedIconKeys;
    for (final key in _uploadedIconKeys.toList(growable: false)) {
      if (evicted.length >= targetEvict) break;
      if (!activeKeys.contains(key)) {
        _uploadedIconKeys.remove(key);
        evicted.add(key);
      }
    }
    return evicted;
  }

  void _onPlatformViewCreated(int viewId) {
    if (_disposed) return;
    final channel = widget.channelFactory(viewId);
    _channel = channel;
    channel.setMethodCallHandler(_handleNativeCall);
    unawaited(_completeNativeHandshake(channel));
  }

  Future<void> _completeNativeHandshake(MethodChannel channel) async {
    Map<dynamic, dynamic>? readyPayload;
    try {
      final raw = await channel.invokeMethod<dynamic>('map#waitForReady');
      if (raw is Map) {
        readyPayload = raw;
      }
    } catch (error, stackTrace) {
      CnUniversalMap.log(
        MapLogLevel.warning,
        '[AppleMapAdapter] map#waitForReady 握手失败',
        error,
        stackTrace,
      );
      return;
    }

    if (_disposed || !mounted || !identical(_channel, channel)) return;
    // 若原生容器在获得有效布局前已被销毁，返回 null，安全中止就绪流程
    if (readyPayload == null) return;

    _isNativeReady = true;
    final backend = _AppleMapControllerBackend(channel: channel);
    _backend = backend;

    // 1. 先按确定性顺序补齐等待窗口内发生的所有属性变更（options + 4 类覆盖物）
    _syncAllChangesSync();

    // 2. 挂载控制器后端（自动重放等待期间缓冲的最新相机指令）
    widget.controller?.attachBackend(backend);

    // 3. 通知宿主地图已完成真实非零布局且初始相机已落盘
    widget.onMapReady?.call();
  }

  @override
  void didUpdateWidget(covariant _AppleMapPlatformWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    _refreshTapHandlers(widget.markers);

    if (!identical(oldWidget.controller, widget.controller)) {
      final backend = _backend;
      if (backend != null && _isNativeReady) {
        oldWidget.controller?.detachBackend(backend);
        widget.controller?.attachBackend(backend);
      }
    }

    if (!_isNativeReady || _channel == null) return;
    _syncAllChangesSync();
  }

  /// 在单帧同步栈内原子完成地图选项与全部 4 类图层的快照 Diff 与状态更新，并按确定性顺序写入 FIFO 通道，
  /// 彻底消除跨帧 `await` 挂起导致的状态交错竞态与握手窗口属性丢失。
  void _syncAllChangesSync() {
    if (!_isNativeReady || _channel == null || _disposed) return;

    final optionsPayload = _computeOptionsDiffPayload();
    final markersPayload = _computeMarkersDiffPayload();
    final polylinesPayload = _computePolylinesDiffPayload();
    final circlesPayload = _computeCirclesDiffPayload();
    final polygonsPayload = _computePolygonsDiffPayload();

    if (optionsPayload != null) {
      unawaited(_safeInvoke('map#setOptions', optionsPayload));
    }
    if (markersPayload != null) {
      unawaited(_safeInvoke('markers#sync', markersPayload));
    }
    if (polylinesPayload != null) {
      unawaited(_safeInvoke('polylines#sync', polylinesPayload));
    }
    if (circlesPayload != null) {
      unawaited(_safeInvoke('circles#sync', circlesPayload));
    }
    if (polygonsPayload != null) {
      unawaited(_safeInvoke('polygons#sync', polygonsPayload));
    }
  }

  Map<String, dynamic>? _computeOptionsDiffPayload() {
    final next = _OptionsRenderSnapshot.fromWidget(widget);
    final prev = _syncedOptions;
    if (prev == next) return null;
    _syncedOptions = next;

    return <String, dynamic>{
      if (prev.isDark != next.isDark) 'isDark': next.isDark,
      if (prev.myLocationEnabled != next.myLocationEnabled)
        'myLocationEnabled': next.myLocationEnabled,
      if (prev.showTraffic != next.showTraffic) 'showTraffic': next.showTraffic,
      if (prev.mapStyle != next.mapStyle) 'mapStyle': next.mapStyle.name,
      if (prev.attributionBottomInset != next.attributionBottomInset)
        'attributionBottomInset': next.attributionBottomInset,
      if (prev.attributionTopSafeClearance != next.attributionTopSafeClearance)
        'attributionTopSafeClearance': next.attributionTopSafeClearance ?? -1.0,
    };
  }

  Map<String, dynamic>? _computeMarkersDiffPayload() {
    final nextById = <String, MapMarker>{
      for (final m in widget.markers) m.id: m,
    };
    final addList = <Map<String, dynamic>>[];
    final updateList = <Map<String, dynamic>>[];
    final removeIds = <String>[];
    final newIcons = <String, Uint8List>{};

    for (final existingId in _syncedMarkers.keys.toList(growable: false)) {
      if (!nextById.containsKey(existingId)) {
        removeIds.add(existingId);
        _syncedMarkers.remove(existingId);
      }
    }

    for (final entry in nextById.entries) {
      final id = entry.key;
      final marker = entry.value;
      final nextSnap = _MarkerRenderSnapshot.fromMarker(marker);
      final prevSnap = _syncedMarkers[id];

      if (prevSnap == null) {
        _syncedMarkers[id] = nextSnap;
        _collectNewIconBytes(marker, newIcons);
        addList.add(_serializeMarkerForNative(marker));
      } else if (prevSnap != nextSnap) {
        _syncedMarkers[id] = nextSnap;
        _collectNewIconBytes(marker, newIcons);
        updateList.add(_serializeMarkerForNative(marker));
      }
    }

    final evictIconKeys = _evictOverflowIconKeys();

    if (addList.isEmpty &&
        updateList.isEmpty &&
        removeIds.isEmpty &&
        evictIconKeys.isEmpty) {
      return null;
    }

    return <String, dynamic>{
      'add': addList,
      'update': updateList,
      'removeIds': removeIds,
      if (newIcons.isNotEmpty) 'icons': newIcons,
      if (evictIconKeys.isNotEmpty) 'evictIconKeys': evictIconKeys,
    };
  }

  Map<String, dynamic>? _computePolylinesDiffPayload() {
    final nextById = <String, MapPolyline>{
      for (final p in widget.polylines)
        if (p.points.length >= 2) p.id: p,
    };
    final addList = <Map<String, dynamic>>[];
    final updateList = <Map<String, dynamic>>[];
    final removeIds = <String>[];

    for (final existingId in _syncedPolylines.keys.toList(growable: false)) {
      if (!nextById.containsKey(existingId)) {
        removeIds.add(existingId);
        _syncedPolylines.remove(existingId);
      }
    }

    for (final entry in nextById.entries) {
      final id = entry.key;
      final polyline = entry.value;
      final nextSnap = _PolylineRenderSnapshot.fromPolyline(polyline);
      final prevSnap = _syncedPolylines[id];

      if (prevSnap == null) {
        _syncedPolylines[id] = nextSnap;
        addList.add(_serializePolylineForNative(polyline));
      } else if (!prevSnap.equals(nextSnap)) {
        _syncedPolylines[id] = nextSnap;
        updateList.add(_serializePolylineForNative(polyline));
      }
    }

    if (addList.isEmpty && updateList.isEmpty && removeIds.isEmpty) {
      return null;
    }

    return <String, dynamic>{
      'add': addList,
      'update': updateList,
      'removeIds': removeIds,
    };
  }

  Map<String, dynamic>? _computeCirclesDiffPayload() {
    final nextById = <String, MapCircle>{
      for (final c in widget.circles) c.id: c,
    };
    final addList = <Map<String, dynamic>>[];
    final updateList = <Map<String, dynamic>>[];
    final removeIds = <String>[];

    for (final existingId in _syncedCircles.keys.toList(growable: false)) {
      if (!nextById.containsKey(existingId)) {
        removeIds.add(existingId);
        _syncedCircles.remove(existingId);
      }
    }

    for (final entry in nextById.entries) {
      final nextSnap = _CircleRenderSnapshot.fromCircle(entry.value);
      final prevSnap = _syncedCircles[entry.key];
      if (prevSnap == null) {
        _syncedCircles[entry.key] = nextSnap;
        addList.add(_serializeCircleForNative(entry.value));
      } else if (prevSnap != nextSnap) {
        _syncedCircles[entry.key] = nextSnap;
        updateList.add(_serializeCircleForNative(entry.value));
      }
    }

    if (addList.isEmpty && updateList.isEmpty && removeIds.isEmpty) {
      return null;
    }

    return <String, dynamic>{
      'add': addList,
      'update': updateList,
      'removeIds': removeIds,
    };
  }

  Map<String, dynamic>? _computePolygonsDiffPayload() {
    final nextById = <String, MapPolygon>{
      for (final poly in widget.polygons)
        if (poly.points.length >= 3) poly.id: poly,
    };
    final addList = <Map<String, dynamic>>[];
    final updateList = <Map<String, dynamic>>[];
    final removeIds = <String>[];

    for (final existingId in _syncedPolygons.keys.toList(growable: false)) {
      if (!nextById.containsKey(existingId)) {
        removeIds.add(existingId);
        _syncedPolygons.remove(existingId);
      }
    }

    for (final entry in nextById.entries) {
      final nextSnap = _PolygonRenderSnapshot.fromPolygon(entry.value);
      final prevSnap = _syncedPolygons[entry.key];
      if (prevSnap == null) {
        _syncedPolygons[entry.key] = nextSnap;
        addList.add(_serializePolygonForNative(entry.value));
      } else if (!prevSnap.equals(nextSnap)) {
        _syncedPolygons[entry.key] = nextSnap;
        updateList.add(_serializePolygonForNative(entry.value));
      }
    }

    if (addList.isEmpty && updateList.isEmpty && removeIds.isEmpty) {
      return null;
    }

    return <String, dynamic>{
      'add': addList,
      'update': updateList,
      'removeIds': removeIds,
    };
  }

  Map<String, dynamic> _serializeMarkerForNative(MapMarker marker) {
    final gcj = CoordTransform.wgs84ToGcj02(marker.position);
    return <String, dynamic>{
      'id': marker.id,
      'lat': gcj.latitude,
      'lng': gcj.longitude,
      if (marker.title != null) 'title': marker.title,
      if (marker.snippet != null) 'snippet': marker.snippet,
      'color': marker.color.toARGB32(),
      'type': marker.type.name,
      if (marker.icon?.assetPath != null) 'iconPath': marker.icon!.assetPath,
      if (marker.icon != null) 'iconCacheKey': marker.icon!.cacheKey,
      'width': marker.width,
      'height': marker.height,
      'anchorX': marker.anchor.dx,
      'anchorY': marker.anchor.dy,
      'rotation': marker.rotation,
      'zIndex': marker.zIndex,
      if (marker.clusterGroupId != null)
        'clusterGroupId': marker.clusterGroupId,
    };
  }

  Map<String, dynamic> _serializePolylineForNative(MapPolyline polyline) {
    final gcjPoints = polyline.points.map((pt) {
      final gcj = CoordTransform.wgs84ToGcj02(pt);
      return <String, double>{'lat': gcj.latitude, 'lng': gcj.longitude};
    }).toList(growable: false);

    return <String, dynamic>{
      'id': polyline.id,
      'points': gcjPoints,
      'color': polyline.color.toARGB32(),
      'width': polyline.width,
      if (polyline.borderColor != null)
        'borderColor': polyline.borderColor!.toARGB32(),
      if (polyline.borderWidth > 0) 'borderWidth': polyline.borderWidth,
      'showDirectionArrows': polyline.showDirectionArrows,
      if (polyline.dashPattern != null) 'dashPattern': polyline.dashPattern,
    };
  }

  Map<String, dynamic> _serializeCircleForNative(MapCircle circle) {
    final gcj = CoordTransform.wgs84ToGcj02(circle.center);
    return <String, dynamic>{
      'id': circle.id,
      'lat': gcj.latitude,
      'lng': gcj.longitude,
      'radiusMeters': circle.radiusMeters,
      'fillColor': circle.fillColor.toARGB32(),
      'strokeColor': circle.strokeColor.toARGB32(),
      'strokeWidth': circle.strokeWidth,
    };
  }

  Map<String, dynamic> _serializePolygonForNative(MapPolygon polygon) {
    final gcjPoints = polygon.points.map((pt) {
      final gcj = CoordTransform.wgs84ToGcj02(pt);
      return <String, double>{'lat': gcj.latitude, 'lng': gcj.longitude};
    }).toList(growable: false);

    return <String, dynamic>{
      'id': polygon.id,
      'points': gcjPoints,
      'fillColor': polygon.fillColor.toARGB32(),
      'strokeColor': polygon.strokeColor.toARGB32(),
      'strokeWidth': polygon.strokeWidth,
    };
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (_disposed || !_isNativeReady) return null;
    final args = call.arguments;
    if (args is! Map) return null;

    switch (call.method) {
      case 'event#onCameraMove':
        final pos = _parseCameraPosition(args);
        if (pos != null) widget.onCameraMove?.call(pos);
        return null;
      case 'event#onCameraMoveEnd':
        final pos = _parseCameraPosition(args);
        if (pos != null) widget.onCameraMoveEnd?.call(pos);
        return null;
      case 'event#onTap':
        final lat = (args['lat'] as num?)?.toDouble();
        final lng = (args['lng'] as num?)?.toDouble();
        if (lat != null && lng != null) {
          final wgs84 = CoordTransform.gcj02ToWgs84(LatLng(lat, lng));
          widget.onTap?.call(wgs84);
        }
        return null;
      case 'event#onMarkerTap':
        final markerId = args['markerId'] as String?;
        if (markerId != null) {
          _markerTapHandlers[markerId]?.call();
        }
        return null;
      case 'event#onClusterTap':
        final rawIds = args['markerIds'];
        if (rawIds is List) {
          final markerIds = rawIds.whereType<String>().toList(growable: false);
          if (markerIds.isNotEmpty) {
            widget.onClusterTap?.call(markerIds);
          }
        }
        return null;
      case 'event#onUserCameraTakeover':
        final token = (args['releasedFollowToken'] as num?)?.toInt();
        if (token != null) {
          _backend?.notifyUserCameraTakeover(token);
        }
        return null;
      default:
        return null;
    }
  }

  CameraPosition? _parseCameraPosition(Map<dynamic, dynamic> map) {
    final lat = (map['lat'] as num?)?.toDouble();
    final lng = (map['lng'] as num?)?.toDouble();
    if (lat == null || lng == null) return null;
    final wgs84 = CoordTransform.gcj02ToWgs84(LatLng(lat, lng));
    return CameraPosition(
      target: wgs84,
      zoom: (map['zoom'] as num?)?.toDouble() ?? 15.0,
      bearing: (map['bearing'] as num?)?.toDouble() ?? 0.0,
      tilt: (map['tilt'] as num?)?.toDouble() ?? 0.0,
      hasGesture: (map['hasGesture'] as bool?) ?? false,
    );
  }

  Future<void> _safeInvoke(String method, [Map<String, dynamic>? args]) async {
    final channel = _channel;
    if (channel == null || _disposed) return;
    try {
      await channel.invokeMethod<void>(method, args);
    } catch (error, stackTrace) {
      CnUniversalMap.log(
        MapLogLevel.warning,
        '[AppleMapAdapter] MethodChannel 调用失败: $method',
        error,
        stackTrace,
      );
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _isNativeReady = false;
    final backend = _backend;
    final channel = _channel;
    _backend = null;
    _channel = null;

    if (backend != null) {
      widget.controller?.detachBackend(backend);
    }
    if (channel != null) {
      channel.setMethodCallHandler(null);
      unawaited(
        channel.invokeMethod<void>('map#dispose').catchError((Object e) {
          CnUniversalMap.log(
            MapLogLevel.debug,
            '[AppleMapAdapter] 销毁原生视图通道失败',
            e,
          );
        }),
      );
    }
    backend?.dispose();
    _markerTapHandlers.clear();
    _syncedMarkers.clear();
    _syncedPolylines.clear();
    _syncedCircles.clear();
    _syncedPolygons.clear();
    _uploadedIconKeys.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final customBuilder = widget.platformViewBuilder;
    if (customBuilder != null) {
      return customBuilder(
        context,
        AppleMapAdapter.viewType,
        _initialCreationParams,
        _onPlatformViewCreated,
        _gestureRecognizers,
      );
    }

    return UiKitView(
      viewType: AppleMapAdapter.viewType,
      layoutDirection: TextDirection.ltr,
      creationParams: _initialCreationParams,
      creationParamsCodec: const StandardMessageCodec(),
      onPlatformViewCreated: _onPlatformViewCreated,
      gestureRecognizers: _gestureRecognizers,
    );
  }
}

class _AppleMapControllerBackend implements NavigationControllerBackend {
  final MethodChannel channel;
  bool _disposed = false;
  void Function(int releasedFollowToken)? _takeoverCallback;

  _AppleMapControllerBackend({required this.channel});

  @override
  MapCapabilities get capabilities => MapCapabilities.appleMapKit;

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

  Future<T?> _safeInvoke<T>(String method, [Object? args]) async {
    if (_disposed) return null;
    try {
      return await channel.invokeMethod<T>(method, args);
    } catch (error, stackTrace) {
      CnUniversalMap.log(
        MapLogLevel.warning,
        '[AppleMapControllerBackend] MethodChannel 调用失败: $method',
        error,
        stackTrace,
      );
      return null;
    }
  }

  @override
  Future<void> syncNavigationFrame(NavigationFrameUpdate frame) async {
    if (_disposed) return;

    Map<String, dynamic>? cameraMap;
    final cam = frame.camera;
    if (cam != null) {
      final gcjTarget = CoordTransform.wgs84ToGcj02(cam.target);
      cameraMap = <String, dynamic>{
        'lat': gcjTarget.latitude,
        'lng': gcjTarget.longitude,
        'zoom': cam.zoom,
        'bearing': cam.bearing,
        'tilt': cam.tilt,
        'lookAheadScreenRatio': cam.lookAheadScreenRatio,
        'lookAheadMetersOverride': ?cam.lookAheadMetersOverride,
        'topObstructionPx': cam.topObstructionPx,
        'bottomObstructionPx': cam.bottomObstructionPx,
        'durationMs': cam.duration.inMilliseconds,
      };
    }

    Map<String, dynamic>? puckMap;
    final puck = frame.puck;
    if (puck != null) {
      final gcjPos = CoordTransform.wgs84ToGcj02(puck.position);
      puckMap = <String, dynamic>{
        'lat': gcjPos.latitude,
        'lng': gcjPos.longitude,
        'heading': puck.heading,
        'visible': puck.visible,
        'durationMs': puck.duration.inMilliseconds,
      };
    }

    Map<String, dynamic>? progressMap;
    final prog = frame.polylineProgress;
    if (prog != null) {
      final gcjSplit = CoordTransform.wgs84ToGcj02(prog.splitPoint);
      progressMap = <String, dynamic>{
        'polylineId': prog.polylineId,
        'passedSegmentIndex': prog.passedSegmentIndex,
        'splitLat': gcjSplit.latitude,
        'splitLng': gcjSplit.longitude,
        'passedColor': prog.passedColor.toARGB32(),
      };
    }

    await _safeInvoke<void>('navigation#syncFrame', <String, dynamic>{
      'frameSeq': frame.frameSeq,
      'followToken': frame.followToken,
      'camera': ?cameraMap,
      'puck': ?puckMap,
      'polylineProgress': ?progressMap,
    });
  }

  @override
  Future<void> clearNavigationSession({
    required int clearSeq,
    String? polylineId,
    bool resetPitchToZero = true,
  }) async {
    if (_disposed) return;
    await _safeInvoke<void>('navigation#clear', <String, dynamic>{
      'clearSeq': clearSeq,
      'polylineId': ?polylineId,
      'resetPitchToZero': resetPitchToZero,
    });
  }

  @override
  Future<Map<String, dynamic>?> calculateNativeDirections({
    required LatLng origin,
    required LatLng destination,
    String mode = 'driving',
  }) async {
    if (_disposed) return null;
    final normalizedMode = mode.trim().toLowerCase();
    if (normalizedMode != 'driving' && normalizedMode != 'walking') {
      return null;
    }
    final gcjOrigin = CoordTransform.wgs84ToGcj02(origin);
    final gcjDest = CoordTransform.wgs84ToGcj02(destination);
    final raw = await _safeInvoke<dynamic>(
      'navigation#calculateDirections',
      <String, dynamic>{
        'originLat': gcjOrigin.latitude,
        'originLng': gcjOrigin.longitude,
        'destLat': gcjDest.latitude,
        'destLng': gcjDest.longitude,
        'mode': normalizedMode,
      },
    );
    if (raw is! Map) return null;
    final rawPoints = raw['points'];
    if (rawPoints is! List || rawPoints.length < 2) return null;

    final wgsBuffer = StringBuffer();
    var validCount = 0;
    for (final pt in rawPoints) {
      if (pt is List && pt.length >= 2) {
        final lat = (pt[0] as num?)?.toDouble();
        final lng = (pt[1] as num?)?.toDouble();
        if (lat != null && lng != null && lat.isFinite && lng.isFinite) {
          final wgs = CoordTransform.gcj02ToWgs84(LatLng(lat, lng));
          if (validCount > 0) wgsBuffer.write(';');
          wgsBuffer.write(
            '${wgs.longitude.toStringAsFixed(6)},${wgs.latitude.toStringAsFixed(6)}',
          );
          validCount++;
        }
      }
    }
    if (validCount < 2) return null;

    final distance = (raw['distance'] as num?)?.toDouble() ?? 0.0;
    final duration = (raw['duration'] as num?)?.toDouble() ?? 0.0;
    final rawSteps = raw['steps'] is List ? raw['steps'] as List : const [];
    final steps = <Map<String, dynamic>>[];
    for (final item in rawSteps) {
      if (item is Map) {
        steps.add(Map<String, dynamic>.from(item));
      }
    }
    final maxPtIdx = validCount - 1;
    final maxStepIdx = steps.isEmpty ? 0 : steps.length - 1;
    return <String, dynamic>{
      'provider': 'apple_mapkit',
      'mode': normalizedMode,
      'distance': distance,
      'duration': duration,
      'polyline': wgsBuffer.toString(),
      'steps': steps,
      'legs': <Map<String, dynamic>>[
        <String, dynamic>{
          'startPointIndex': 0,
          'endPointIndex': maxPtIdx,
          'startStepIndex': 0,
          'endStepIndex': maxStepIdx,
          'distance': distance,
          'duration': duration,
        },
      ],
    };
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
    final gcj = CoordTransform.wgs84ToGcj02(target);
    await _safeInvoke<void>('camera#move', <String, dynamic>{
      'lat': gcj.latitude,
      'lng': gcj.longitude,
      'zoom': ?zoom,
      'resetRotation': resetRotation,
      'animated': animated,
      'topOverlayHeight': topOverlayHeight,
      'bottomOverlayHeight': bottomOverlayHeight,
    });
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
    final gcjPoints = points.map((pt) {
      final gcj = CoordTransform.wgs84ToGcj02(pt);
      return <String, double>{'lat': gcj.latitude, 'lng': gcj.longitude};
    }).toList(growable: false);

    await _safeInvoke<void>('camera#fitBounds', <String, dynamic>{
      'points': gcjPoints,
      'padding': <String, double>{
        'top': padding.top,
        'left': padding.left,
        'bottom': padding.bottom,
        'right': padding.right,
      },
      'maxZoom': maxZoom,
      'resetRotation': resetRotation,
      'animated': animated,
    });
  }

  @override
  Future<void> resetNorth({bool animated = true}) async {
    if (_disposed) return;
    await _safeInvoke<void>('camera#resetNorth', <String, dynamic>{
      'animated': animated,
    });
  }

  @override
  Future<LatLng?> pointToLatLng(Offset localPoint) async {
    if (_disposed) return null;
    final result = await _safeInvoke<dynamic>(
      'camera#pointToLatLng',
      <String, double>{'x': localPoint.dx, 'y': localPoint.dy},
    );
    if (result is! Map) return null;
    final lat = (result['lat'] as num?)?.toDouble();
    final lng = (result['lng'] as num?)?.toDouble();
    if (lat == null || lng == null) return null;
    return CoordTransform.gcj02ToWgs84(LatLng(lat, lng));
  }

  @override
  void dispose() {
    _disposed = true;
    _takeoverCallback = null;
  }
}

/// 地图选项渲染快照，保证原生握手等待窗口内的任何选项变更均可原子对比补发。
@immutable
class _OptionsRenderSnapshot {
  final bool isDark;
  final bool myLocationEnabled;
  final bool showTraffic;
  final MapStyle mapStyle;
  final double attributionBottomInset;
  final double? attributionTopSafeClearance;

  const _OptionsRenderSnapshot({
    required this.isDark,
    required this.myLocationEnabled,
    required this.showTraffic,
    required this.mapStyle,
    required this.attributionBottomInset,
    required this.attributionTopSafeClearance,
  });

  factory _OptionsRenderSnapshot.fromWidget(_AppleMapPlatformWidget w) {
    return _OptionsRenderSnapshot(
      isDark: w.isDark,
      myLocationEnabled: w.myLocationEnabled,
      showTraffic: w.showTraffic,
      mapStyle: w.mapStyle,
      attributionBottomInset: w.attributionBottomInset,
      attributionTopSafeClearance: w.attributionTopSafeClearance,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is _OptionsRenderSnapshot &&
        other.isDark == isDark &&
        other.myLocationEnabled == myLocationEnabled &&
        other.showTraffic == showTraffic &&
        other.mapStyle == mapStyle &&
        other.attributionBottomInset == attributionBottomInset &&
        other.attributionTopSafeClearance == attributionTopSafeClearance;
  }

  @override
  int get hashCode => Object.hash(
        isDark,
        myLocationEnabled,
        showTraffic,
        mapStyle,
        attributionBottomInset,
        attributionTopSafeClearance,
      );
}

/// 仅记录影响原生渲染的标点属性快照（彻底排除 `onTap` 闭包与 `child` Widget）。
@immutable
class _MarkerRenderSnapshot {
  final String id;
  final LatLng position;
  final String? title;
  final String? snippet;
  final int colorValue;
  final MarkerType type;
  final String? iconCacheKey;
  final double width;
  final double height;
  final Offset anchor;
  final double rotation;
  final int zIndex;
  final String? clusterGroupId;

  const _MarkerRenderSnapshot({
    required this.id,
    required this.position,
    required this.title,
    required this.snippet,
    required this.colorValue,
    required this.type,
    required this.iconCacheKey,
    required this.width,
    required this.height,
    required this.anchor,
    required this.rotation,
    required this.zIndex,
    required this.clusterGroupId,
  });

  factory _MarkerRenderSnapshot.fromMarker(MapMarker m) {
    return _MarkerRenderSnapshot(
      id: m.id,
      position: m.position,
      title: m.title,
      snippet: m.snippet,
      colorValue: m.color.toARGB32(),
      type: m.type,
      iconCacheKey: m.icon?.cacheKey,
      width: m.width,
      height: m.height,
      anchor: m.anchor,
      rotation: m.rotation,
      zIndex: m.zIndex,
      clusterGroupId: m.clusterGroupId,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is _MarkerRenderSnapshot &&
        other.id == id &&
        other.position == position &&
        other.title == title &&
        other.snippet == snippet &&
        other.colorValue == colorValue &&
        other.type == type &&
        other.iconCacheKey == iconCacheKey &&
        other.width == width &&
        other.height == height &&
        other.anchor == anchor &&
        other.rotation == rotation &&
        other.zIndex == zIndex &&
        other.clusterGroupId == clusterGroupId;
  }

  @override
  int get hashCode => Object.hash(
        id,
        position,
        title,
        snippet,
        colorValue,
        type,
        iconCacheKey,
        width,
        height,
        anchor,
        rotation,
        zIndex,
        clusterGroupId,
      );
}

class _PolylineRenderSnapshot {
  final String id;
  final List<LatLng> points;
  final int colorValue;
  final double width;
  final int? borderColorValue;
  final double borderWidth;
  final bool showDirectionArrows;
  final List<double>? dashPattern;

  const _PolylineRenderSnapshot({
    required this.id,
    required this.points,
    required this.colorValue,
    required this.width,
    required this.borderColorValue,
    required this.borderWidth,
    required this.showDirectionArrows,
    required this.dashPattern,
  });

  factory _PolylineRenderSnapshot.fromPolyline(MapPolyline p) {
    return _PolylineRenderSnapshot(
      id: p.id,
      points: p.points,
      colorValue: p.color.toARGB32(),
      width: p.width,
      borderColorValue: p.borderColor?.toARGB32(),
      borderWidth: p.borderWidth,
      showDirectionArrows: p.showDirectionArrows,
      dashPattern: p.dashPattern,
    );
  }

  bool equals(_PolylineRenderSnapshot other) {
    if (identical(this, other)) return true;
    if (id != other.id ||
        colorValue != other.colorValue ||
        width != other.width ||
        borderColorValue != other.borderColorValue ||
        borderWidth != other.borderWidth ||
        showDirectionArrows != other.showDirectionArrows ||
        !listEquals(dashPattern, other.dashPattern)) {
      return false;
    }
    // 快速引用短路：宿主复用同一 points 列表时 O(1) 返回
    if (identical(points, other.points)) return true;
    if (points.length != other.points.length) return false;
    if (points.isEmpty) return true;
    // 首尾中三点快筛
    if (points.first != other.points.first ||
        points.last != other.points.last ||
        points[points.length >> 1] != other.points[other.points.length >> 1]) {
      return false;
    }
    return listEquals(points, other.points);
  }
}

@immutable
class _CircleRenderSnapshot {
  final String id;
  final LatLng center;
  final double radiusMeters;
  final int fillColor;
  final int strokeColor;
  final double strokeWidth;

  const _CircleRenderSnapshot({
    required this.id,
    required this.center,
    required this.radiusMeters,
    required this.fillColor,
    required this.strokeColor,
    required this.strokeWidth,
  });

  factory _CircleRenderSnapshot.fromCircle(MapCircle c) {
    return _CircleRenderSnapshot(
      id: c.id,
      center: c.center,
      radiusMeters: c.radiusMeters,
      fillColor: c.fillColor.toARGB32(),
      strokeColor: c.strokeColor.toARGB32(),
      strokeWidth: c.strokeWidth,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is _CircleRenderSnapshot &&
        other.id == id &&
        other.center == center &&
        other.radiusMeters == radiusMeters &&
        other.fillColor == fillColor &&
        other.strokeColor == strokeColor &&
        other.strokeWidth == strokeWidth;
  }

  @override
  int get hashCode =>
      Object.hash(id, center, radiusMeters, fillColor, strokeColor, strokeWidth);
}

class _PolygonRenderSnapshot {
  final String id;
  final List<LatLng> points;
  final int fillColor;
  final int strokeColor;
  final double strokeWidth;

  const _PolygonRenderSnapshot({
    required this.id,
    required this.points,
    required this.fillColor,
    required this.strokeColor,
    required this.strokeWidth,
  });

  factory _PolygonRenderSnapshot.fromPolygon(MapPolygon p) {
    return _PolygonRenderSnapshot(
      id: p.id,
      points: p.points,
      fillColor: p.fillColor.toARGB32(),
      strokeColor: p.strokeColor.toARGB32(),
      strokeWidth: p.strokeWidth,
    );
  }

  bool equals(_PolygonRenderSnapshot other) {
    if (identical(this, other)) return true;
    if (id != other.id ||
        fillColor != other.fillColor ||
        strokeColor != other.strokeColor ||
        strokeWidth != other.strokeWidth) {
      return false;
    }
    if (identical(points, other.points)) return true;
    return listEquals(points, other.points);
  }
}

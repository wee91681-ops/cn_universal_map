import 'package:flutter/widgets.dart';

import '../adapters/map_sdk_adapter.dart';
import '../cn_universal_map_facade.dart';
import '../config/map_plugin_config.dart';
import '../controller/universal_map_controller.dart';
import '../types/map_types.dart';

/// 跨端国内统一地图组件。
///
/// 职责边界：
/// - 统一路由至最优引擎（iOS Apple MapKit / Android `flutter_map` 瓦片 / 一键 `tileOnly` 降级）。
/// - 统一收口深浅色热同步、用户定位蓝点渲染（iOS 原生蓝点 + Android 内置脉冲蓝点）与
///   `TileSourceConfig` 响应式更新。
/// - 严禁在顶层添加无脑 300ms 防抖：`onCameraMoveEnd` 的真实停稳语义由各引擎适配器精确保证。
class UniversalMapView extends StatefulWidget {
  final CameraPosition initialCameraPosition;
  final Set<MapMarker> markers;
  final Set<MapPolyline> polylines;
  final Set<MapCircle> circles;
  final Set<MapPolygon> polygons;
  final CameraCallback? onCameraMove;
  final CameraCallback? onCameraMoveEnd;
  final TapCallback? onTap;
  final ClusterTapCallback? onClusterTap;

  /// 地图视图几何与相机模型真正就绪回调（iOS 与 Android 双端契约严格对齐）：
  /// - 触发时底层视图已完成有效非零尺寸布局，且 `initialCameraPosition` 已同步落盘；
  /// - `controller` 已完成后端挂载（此前排队的相机指令已重放），`pointToLatLng` 立即可用；
  /// - 不阻塞等待网络瓦片渲染完成，飞行模式或弱网环境下同样即时触发。
  final VoidCallback? onMapReady;

  /// 是否显示用户当前位置蓝点。
  final bool myLocationEnabled;

  /// 供 Android 瓦片引擎内置蓝点层渲染的用户坐标（严格 WGS-84）；
  /// iOS 原生 `MapKit` 直接使用带朝向光束的原生蓝点并自动忽略该覆盖点，消除业务层平台判断。
  final LatLng? myLocationOverride;

  /// 是否开启实时路况（仅 `MapCapabilities.supportsTraffic == true` 的引擎生效）。
  final bool showTraffic;

  /// 地图图层风格（标准/卫星）。
  final MapStyle mapStyle;

  /// 是否使用深色地图底图（不强制跟系统，支持 App 内手动切换热同步）。
  final bool isDark;

  /// 静态法律水印安全底边距（仅用于全屏地图 + 底部常驻抽屉场景合规避让，不随瞬时 moveCamera 抖动）。
  final double attributionBottomInset;

  /// 可选顶部安全净空（供 iOS 原生 `layoutMargins` 上界钳制与 Dart `computeBottomSafeMetrics` 严格对齐）。
  final double? attributionTopSafeClearance;

  /// 可选地图控制器。
  final UniversalMapController? controller;

  /// 引擎路由偏好（不传时沿用 `CnUniversalMap.config.enginePreference`）。
  final MapEnginePreference? enginePreference;

  /// 瓦片源配置（支持响应式热更新；不传时沿用全局配置或默认高德瓦片源）。
  final TileSourceConfig? tileSourceConfig;

  /// 可选自定义适配器注入（用于单测或扩展第三方矢量引擎）。
  final MapSDKAdapter? adapterOverride;

  const UniversalMapView({
    super.key,
    required this.initialCameraPosition,
    this.markers = const {},
    this.polylines = const {},
    this.circles = const {},
    this.polygons = const {},
    this.onCameraMove,
    this.onCameraMoveEnd,
    this.onTap,
    this.onClusterTap,
    this.onMapReady,
    this.myLocationEnabled = true,
    this.myLocationOverride,
    this.showTraffic = false,
    this.mapStyle = MapStyle.standard,
    this.isDark = false,
    this.attributionBottomInset = 0.0,
    this.attributionTopSafeClearance,
    this.controller,
    this.enginePreference,
    this.tileSourceConfig,
    this.adapterOverride,
  });

  @override
  State<UniversalMapView> createState() => _UniversalMapViewState();
}

class _UniversalMapViewState extends State<UniversalMapView> {
  late MapSDKAdapter _adapter;
  late TileSourceConfig _fallbackTileSource;

  @override
  void initState() {
    super.initState();
    _fallbackTileSource = TileSourceConfig.amapDefault();
    _adapter = _createAdapter();
  }

  MapSDKAdapter _createAdapter() {
    if (widget.adapterOverride != null) {
      return widget.adapterOverride!;
    }
    return MapSDKFactory.create(
      enginePreference: widget.enginePreference,
      tileSourceConfig: _resolveTileSourceConfig(),
      supportsSatelliteGetter: () =>
          _resolveTileSourceConfig().supportsSatellite,
    );
  }

  TileSourceConfig _resolveTileSourceConfig() {
    return widget.tileSourceConfig ??
        CnUniversalMap.config.defaultTileSource ??
        _fallbackTileSource;
  }

  @override
  void didUpdateWidget(covariant UniversalMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enginePreference != widget.enginePreference ||
        !identical(oldWidget.adapterOverride, widget.adapterOverride)) {
      _adapter.dispose();
      _adapter = _createAdapter();
    }
  }

  @override
  void dispose() {
    _adapter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _adapter.buildMapView(
      initialCameraPosition: widget.initialCameraPosition,
      tileSourceConfig: _resolveTileSourceConfig(),
      markers: widget.markers,
      polylines: widget.polylines,
      circles: widget.circles,
      polygons: widget.polygons,
      onCameraMove: (widget.onCameraMove != null || widget.controller != null)
          ? (pos) {
              widget.controller?.handleCameraMove(pos);
              widget.onCameraMove?.call(pos);
            }
          : null,
      onCameraMoveEnd:
          (widget.onCameraMoveEnd != null || widget.controller != null)
          ? (pos) {
              widget.controller?.handleCameraMove(pos);
              widget.onCameraMoveEnd?.call(pos);
            }
          : null,
      onTap: widget.onTap,
      onClusterTap: widget.onClusterTap,
      onMapReady: widget.onMapReady,
      myLocationEnabled: widget.myLocationEnabled,
      myLocationOverride: widget.myLocationOverride,
      showTraffic: widget.showTraffic,
      mapStyle: widget.mapStyle,
      attributionBottomInset: widget.attributionBottomInset,
      attributionTopSafeClearance: widget.attributionTopSafeClearance,
      controller: widget.controller,
      isDark: widget.isDark,
    );
  }
}

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../cn_universal_map_facade.dart';
import '../config/map_plugin_config.dart';
import '../controller/universal_map_controller.dart';
import '../types/map_capabilities.dart';
import '../types/map_types.dart';
import '../utils/runtime_env_stub.dart'
    if (dart.library.io) '../utils/runtime_env_io.dart';
import 'apple_map_adapter.dart';
import 'tile_map_adapter.dart';

/// 底层地图引擎适配器抽象。
abstract class MapSDKAdapter {
  /// 当前适配器对应的能力集合。
  MapCapabilities get capabilities;

  /// 构建底层地图视图。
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
  });

  /// 适配器随宿主视图销毁时释放资源。
  void dispose() {}
}

/// 地图引擎路由工厂。
class MapSDKFactory {
  MapSDKFactory._();

  /// 检测当前是否运行在无原生 PlatformView 环境的 `flutter test` 中。
  static bool isRunningInTestEnvironment() {
    if (kIsWeb) return false;
    return isFlutterTestEnvironment();
  }

  /// 按平台、偏好设置与运行环境创建最优引擎适配器。
  static MapSDKAdapter create({
    MapEnginePreference? enginePreference,
    TileSourceConfig? tileSourceConfig,
    bool Function()? supportsSatelliteGetter,
    TargetPlatform? platformOverride,
    bool? isTestOverride,
  }) {
    final effectivePref =
        enginePreference ?? CnUniversalMap.config.enginePreference;
    final inTest = isTestOverride ?? isRunningInTestEnvironment();
    final targetPlatform = platformOverride ?? defaultTargetPlatform;
    final satelliteGetter = supportsSatelliteGetter ??
        (() => tileSourceConfig?.supportsSatellite ?? false);

    if (effectivePref == MapEnginePreference.tileOnly || inTest || kIsWeb) {
      return TileMapAdapter(supportsSatelliteGetter: satelliteGetter);
    }

    if (targetPlatform == TargetPlatform.iOS) {
      return AppleMapAdapter();
    }

    return TileMapAdapter(supportsSatelliteGetter: satelliteGetter);
  }
}

import 'package:flutter/foundation.dart';

/// 当前活跃地图引擎的能力探测快照（只读）。
///
/// 业务 UI 可据此按需显隐高阶交互控件（如实时路况、卫星图层切换等），
/// 无需硬编码平台判断。
@immutable
class MapCapabilities {
  final String engineName;
  final bool supportsTraffic;
  final bool supports3DBuildings;
  final bool supportsNativeClustering;
  final bool supportsSatellite;
  final bool supportsNativeUserLocationHeading;
  final bool supports3DPitch;
  final bool supportsNavigationPuck;

  const MapCapabilities({
    required this.engineName,
    required this.supportsTraffic,
    required this.supports3DBuildings,
    required this.supportsNativeClustering,
    required this.supportsSatellite,
    required this.supportsNativeUserLocationHeading,
    this.supports3DPitch = false,
    this.supportsNavigationPuck = true,
  });

  /// iOS Apple MapKit 矢量引擎能力集合。
  static const MapCapabilities appleMapKit = MapCapabilities(
    engineName: 'apple_mapkit',
    supportsTraffic: true,
    supports3DBuildings: true,
    supportsNativeClustering: true,
    supportsSatellite: true,
    supportsNativeUserLocationHeading: true,
    supports3DPitch: true,
    supportsNavigationPuck: true,
  );

  /// 通用 `flutter_map` 瓦片引擎能力集合。
  factory MapCapabilities.tileEngine({bool supportsSatellite = false}) {
    return MapCapabilities(
      engineName: 'flutter_map_tile',
      supportsTraffic: false,
      supports3DBuildings: false,
      supportsNativeClustering: false,
      supportsSatellite: supportsSatellite,
      supportsNativeUserLocationHeading: false,
      supports3DPitch: false,
      supportsNavigationPuck: true,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is MapCapabilities &&
        other.engineName == engineName &&
        other.supportsTraffic == supportsTraffic &&
        other.supports3DBuildings == supports3DBuildings &&
        other.supportsNativeClustering == supportsNativeClustering &&
        other.supportsSatellite == supportsSatellite &&
        other.supportsNativeUserLocationHeading ==
            supportsNativeUserLocationHeading &&
        other.supports3DPitch == supports3DPitch &&
        other.supportsNavigationPuck == supportsNavigationPuck;
  }

  @override
  int get hashCode => Object.hash(
        engineName,
        supportsTraffic,
        supports3DBuildings,
        supportsNativeClustering,
        supportsSatellite,
        supportsNativeUserLocationHeading,
        supports3DPitch,
        supportsNavigationPuck,
      );

  @override
  String toString() =>
      'MapCapabilities(engine=$engineName, traffic=$supportsTraffic, satellite=$supportsSatellite, heading=$supportsNativeUserLocationHeading, pitch3D=$supports3DPitch, navPuck=$supportsNavigationPuck)';
}

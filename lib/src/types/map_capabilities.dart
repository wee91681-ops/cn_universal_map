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

  const MapCapabilities({
    required this.engineName,
    required this.supportsTraffic,
    required this.supports3DBuildings,
    required this.supportsNativeClustering,
    required this.supportsSatellite,
    required this.supportsNativeUserLocationHeading,
  });

  /// iOS Apple MapKit 矢量引擎能力集合。
  static const MapCapabilities appleMapKit = MapCapabilities(
    engineName: 'apple_mapkit',
    supportsTraffic: true,
    supports3DBuildings: true,
    supportsNativeClustering: true,
    supportsSatellite: true,
    supportsNativeUserLocationHeading: true,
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
            supportsNativeUserLocationHeading;
  }

  @override
  int get hashCode => Object.hash(
        engineName,
        supportsTraffic,
        supports3DBuildings,
        supportsNativeClustering,
        supportsSatellite,
        supportsNativeUserLocationHeading,
      );

  @override
  String toString() =>
      'MapCapabilities(engine=$engineName, traffic=$supportsTraffic, satellite=$supportsSatellite, heading=$supportsNativeUserLocationHeading)';
}

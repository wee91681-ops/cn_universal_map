import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// 地图底部业务遮挡与引擎版权保护带统一几何契约（跨端单一真相源）。
///
/// 宿主 App 只需上报底部业务面板顶边高度 [bottomPanelHeight]，即可一次性拿到：
/// - [attributionBottomInset]：直接传给 `UniversalMapView.attributionBottomInset`；
/// - [floatingControlsBottom]：悬浮按钮 / 胶囊的安全底边距（物理上永不压底图版权水印）；
/// - [cameraBottomObstruction]：相机构图与导航跟车应扣除的净底部遮挡高度。
@immutable
class MapBottomSafeMetrics {
  final double bottomPanelHeight;
  final double attributionBandHeight;
  final double attributionBottomInset;
  final double floatingControlsBottom;
  final double cameraBottomObstruction;

  const MapBottomSafeMetrics({
    required this.bottomPanelHeight,
    required this.attributionBandHeight,
    required this.attributionBottomInset,
    required this.floatingControlsBottom,
    required this.cameraBottomObstruction,
  });

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is MapBottomSafeMetrics &&
        other.bottomPanelHeight == bottomPanelHeight &&
        other.attributionBandHeight == attributionBandHeight &&
        other.attributionBottomInset == attributionBottomInset &&
        other.floatingControlsBottom == floatingControlsBottom &&
        other.cameraBottomObstruction == cameraBottomObstruction;
  }

  @override
  int get hashCode => Object.hash(
        bottomPanelHeight,
        attributionBandHeight,
        attributionBottomInset,
        floatingControlsBottom,
        cameraBottomObstruction,
      );
}

/// 当前活跃地图引擎的能力探测快照（只读）。
///
/// 业务 UI 可据此按需显隐高阶交互控件（如实时路况、卫星图层切换等），
/// 并统一查询当前引擎的版权保护带高度，无需在业务层硬编码平台判断与水印魔数。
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

  /// 当前底层地图引擎底部原生版权/法律信息水印保护带高度（逻辑 pt/dp）。
  ///
  /// - Apple MapKit（iOS）：34.0pt（左下「法律信息」+ 右下「高德地图」Logo + 留白）
  /// - `flutter_map` 瓦片引擎（Android）：0.0dp（无原生叠加水印）
  final double attributionBandHeight;

  const MapCapabilities({
    required this.engineName,
    required this.supportsTraffic,
    required this.supports3DBuildings,
    required this.supportsNativeClustering,
    required this.supportsSatellite,
    required this.supportsNativeUserLocationHeading,
    this.supports3DPitch = false,
    this.supportsNavigationPuck = true,
    this.attributionBandHeight = 0.0,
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
    attributionBandHeight: 34.0,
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
      attributionBandHeight: 0.0,
    );
  }

  /// 基于业务底部面板顶边高度 [bottomPanelHeight]，按当前引擎版权保护带统一换算安全区。
  MapBottomSafeMetrics computeBottomSafeMetrics({
    required double bottomPanelHeight,
    double? stageHeight,
    double topSafeClearance = 96.0,
    double attributionGap = 4.0,
    double controlsGap = 10.0,
  }) {
    final panel = math.max(0.0, bottomPanelHeight);
    final hasBand = attributionBandHeight > 0.0;
    final maxInset = (stageHeight != null && stageHeight > 0.0)
        ? math.max(0.0, stageHeight - topSafeClearance - attributionBandHeight)
        : double.infinity;
    final rawInset = hasBand ? (panel + attributionGap) : panel;
    final inset = rawInset.clamp(0.0, maxInset).toDouble();
    final controlsBottom = hasBand
        ? (inset + attributionBandHeight + controlsGap)
        : (panel + controlsGap);
    final cameraObstruction = hasBand
        ? math.max(panel, inset + attributionBandHeight)
        : panel;
    return MapBottomSafeMetrics(
      bottomPanelHeight: panel,
      attributionBandHeight: attributionBandHeight,
      attributionBottomInset: inset,
      floatingControlsBottom: controlsBottom,
      cameraBottomObstruction: cameraObstruction,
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
        other.supportsNavigationPuck == supportsNavigationPuck &&
        other.attributionBandHeight == attributionBandHeight;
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
        attributionBandHeight,
      );

  @override
  String toString() =>
      'MapCapabilities(engine=$engineName, traffic=$supportsTraffic, satellite=$supportsSatellite, heading=$supportsNativeUserLocationHeading, pitch3D=$supports3DPitch, navPuck=$supportsNavigationPuck, attributionBand=$attributionBandHeight)';
}

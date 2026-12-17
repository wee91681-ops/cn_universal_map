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

/// 悬浮控件相对底部面板与顶部安全区的避让定位及渐隐结果（UI 与相机构图共享单一真相源）。
@immutable
class MapFloatingControlLayout {
  final double bottomOffset;
  final double opacity;

  const MapFloatingControlLayout({
    required this.bottomOffset,
    required this.opacity,
  });

  bool get isVisible => opacity >= 0.05;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is MapFloatingControlLayout &&
        other.bottomOffset == bottomOffset &&
        other.opacity == opacity;
  }

  @override
  int get hashCode => Object.hash(bottomOffset, opacity);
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
  final bool supportsNativeDirections;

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
    this.supportsNativeDirections = false,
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
    supportsNativeDirections: true,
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
  ///
  /// [bottomSafeInset] 为容器自身底部系统安全区（如 Home Indicator），用于与 iOS 原生
  /// `safeAreaInsets.bottom` 兜底严格对齐，避免宽屏/无底栏场景下水印被系统抬高后压住悬浮控件。
  MapBottomSafeMetrics computeBottomSafeMetrics({
    required double bottomPanelHeight,
    double? stageHeight,
    double topSafeClearance = 96.0,
    double bottomSafeInset = 0.0,
    double attributionGap = 4.0,
    double controlsGap = 10.0,
  }) {
    final panel = math.max(0.0, bottomPanelHeight);
    final safeBottom = math.max(0.0, bottomSafeInset);
    final effectivePanel = math.max(panel, safeBottom);
    final hasBand = attributionBandHeight > 0.0;
    final maxInset = (stageHeight != null && stageHeight > 0.0)
        ? math.max(
            safeBottom,
            stageHeight - topSafeClearance - attributionBandHeight,
          )
        : double.infinity;
    final rawInset = hasBand
        ? math.max(panel + attributionGap, safeBottom)
        : effectivePanel;
    final inset = rawInset.clamp(0.0, maxInset).toDouble();
    final controlsBottom = hasBand
        ? (inset + attributionBandHeight + controlsGap)
        : (effectivePanel + controlsGap);
    final cameraObstruction = hasBand
        ? math.max(effectivePanel, inset + attributionBandHeight)
        : effectivePanel;
    return MapBottomSafeMetrics(
      bottomPanelHeight: effectivePanel,
      attributionBandHeight: attributionBandHeight,
      attributionBottomInset: inset,
      floatingControlsBottom: controlsBottom,
      cameraBottomObstruction: cameraObstruction,
    );
  }

  /// 计算标准竖排悬浮按钮列总高度（默认 44pt 按钮 + 10pt 间距）。
  static double rightToolbarHeightForCount(
    int buttonCount, {
    double buttonSize = 44.0,
    double gap = 10.0,
  }) {
    if (buttonCount <= 0) return 0.0;
    return buttonCount * buttonSize + (buttonCount - 1) * gap;
  }

  /// 计算悬浮控件在底部面板抬高逼近 [topSafeClearance] 时的安全底边距与渐隐透明度。
  ///
  /// 当底部面板顶边逼近顶部安全区时，悬浮控件停靠在 `stageHeight - topSafeClearance - controlHeight`，
  /// 并在 [fadeRangePx] 区间内平滑渐隐，避免冲撞状态栏或返回按钮。
  MapFloatingControlLayout computeFloatingControlLayout({
    required double bottomPanelHeight,
    double? stageHeight,
    double topSafeClearance = 96.0,
    double bottomSafeInset = 0.0,
    double attributionGap = 4.0,
    double controlsGap = 10.0,
    required double controlHeight,
    double fadeRangePx = 36.0,
  }) {
    final metrics = computeBottomSafeMetrics(
      bottomPanelHeight: bottomPanelHeight,
      stageHeight: stageHeight,
      topSafeClearance: topSafeClearance,
      bottomSafeInset: bottomSafeInset,
      attributionGap: attributionGap,
      controlsGap: controlsGap,
    );
    if (stageHeight == null || stageHeight <= 0.0) {
      return MapFloatingControlLayout(
        bottomOffset: metrics.floatingControlsBottom,
        opacity: 1.0,
      );
    }
    final maxBottom = math.max(
      0.0,
      stageHeight - topSafeClearance - math.max(0.0, controlHeight),
    );
    final rawBottom = metrics.floatingControlsBottom;
    final clampedBottom = rawBottom.clamp(0.0, maxBottom).toDouble();
    final overlap = rawBottom - maxBottom;
    final double opacity;
    if (overlap <= 0.0) {
      opacity = 1.0;
    } else if (fadeRangePx <= 0.0) {
      opacity = 0.0;
    } else {
      opacity = (1.0 - (overlap / fadeRangePx)).clamp(0.0, 1.0).toDouble();
    }
    return MapFloatingControlLayout(
      bottomOffset: clampedBottom,
      opacity: opacity,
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
        other.supportsNativeDirections == supportsNativeDirections &&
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
        supportsNativeDirections,
        attributionBandHeight,
      );

  @override
  String toString() =>
      'MapCapabilities(engine=$engineName, traffic=$supportsTraffic, satellite=$supportsSatellite, heading=$supportsNativeUserLocationHeading, pitch3D=$supports3DPitch, navPuck=$supportsNavigationPuck, nativeDirections=$supportsNativeDirections, attributionBand=$attributionBandHeight)';
}

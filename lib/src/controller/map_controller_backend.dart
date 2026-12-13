import 'package:flutter/widgets.dart';

import '../types/map_capabilities.dart';
import '../types/map_types.dart';

/// 底层地图引擎控制器后端契约。
///
/// 所有经纬度出入参均严格为 WGS-84，由各引擎后端自行完成坐标系透明适配。
abstract class MapControllerBackend {
  /// 当前引擎真实能力描述。
  MapCapabilities get capabilities;

  /// 移动相机至 [target]（WGS-84），支持上下遮挡安全区视觉居中。
  Future<void> moveCamera({
    required LatLng target,
    double? zoom,
    bool resetRotation = true,
    bool animated = true,
    double bottomOverlayHeight = 0,
    double topOverlayHeight = 0,
  });

  /// 自动缩放视野完整框选所有 [points]（WGS-84）。
  Future<void> fitBounds({
    required List<LatLng> points,
    EdgeInsets padding = const EdgeInsets.all(48),
    double maxZoom = 16.0,
    bool resetRotation = true,
    bool animated = true,
  });

  /// 恢复地图正北（0°）朝向。
  Future<void> resetNorth({bool animated = true});

  /// 将相对于 `UniversalMapView` 左上角的局部逻辑坐标（dp/pt）转为 WGS-84 经纬度。
  Future<LatLng?> pointToLatLng(Offset localPoint);

  /// 释放底层后端资源。
  void dispose();
}

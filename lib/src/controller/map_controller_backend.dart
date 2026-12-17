import 'package:flutter/widgets.dart';

import '../types/map_capabilities.dart';
import '../types/map_types.dart';
import '../types/navigation_render_types.dart';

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

/// 支持高频导航原子帧渲染的扩展控制器后端契约。
///
/// 独立于 [MapControllerBackend] 以保持 `v0.3.1` 自定义 `implements MapControllerBackend` 100% 零破坏向后兼容。
abstract class NavigationControllerBackend extends MapControllerBackend {
  /// 原子同步单帧高频导航状态（相机、车标与路线已走进度）。
  Future<void> syncNavigationFrame(NavigationFrameUpdate frame);

  /// 清理导航会话状态，并以单调递增 [clearSeq] 推进底层帧水位防止在途残帧复活。
  Future<void> clearNavigationSession({
    required int clearSeq,
    String? polylineId,
    bool resetPitchToZero = true,
  });

  /// 绑定或解绑用户手势接管导航跟车相机的回调。
  void bindUserCameraTakeoverCallback(
    void Function(int releasedFollowToken)? callback,
  );

  /// 使用原生地图引擎执行单点实时算路（如 iOS `MKDirections`，WGS-84 出入参）。
  ///
  /// 不支持的平台或模式返回 `null`，由业务层透明回退后端算路。
  Future<Map<String, dynamic>?> calculateNativeDirections({
    required LatLng origin,
    required LatLng destination,
    String mode = 'driving',
  }) async => null;
}

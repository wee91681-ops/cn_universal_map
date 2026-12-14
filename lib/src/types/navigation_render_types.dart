import 'package:flutter/widgets.dart';

import 'map_types.dart';

/// 单帧原子导航渲染载荷（所有字段可选，按需增量下发）。
///
/// 通过单条高频通道原子同步相机、车标与路线已走进度，避免宿主触发 `UniversalMapView.build`。
@immutable
class NavigationFrameUpdate {
  /// 全局单调递增帧序号（由 Dart 进程级 static 计数器分配；底层严格丢弃 `<= lastAppliedFrameSeq` 的帧）。
  final int frameSeq;

  /// 全局单调递增跟车令牌（每次开始导航或点击「回到车标」恢复跟车时自增；用于拦截用户拖拽后的在途旧帧）。
  final int followToken;

  /// 可选：3D/航向跟车相机目标（用户手动自由浏览态下传 `null`，仅更新车标与折线进度）。
  final NavigationCameraTarget? camera;

  /// 可选：独立导航车标状态（严禁走 `UniversalMapView.markers` 全量 Diff）。
  final NavigationPuckState? puck;

  /// 可选：路线已走进度（零重建局部脏矩形刷新）。
  final PolylineProgressUpdate? polylineProgress;

  const NavigationFrameUpdate({
    required this.frameSeq,
    required this.followToken,
    this.camera,
    this.puck,
    this.polylineProgress,
  });

  /// 生成瞬时落盘副本（用于视图延迟挂载就绪或切回前台首帧无动画恢复）。
  NavigationFrameUpdate asImmediate() {
    return NavigationFrameUpdate(
      frameSeq: frameSeq,
      followToken: followToken,
      camera: camera?.copyWith(duration: Duration.zero),
      puck: puck?.copyWith(duration: Duration.zero),
      polylineProgress: polylineProgress,
    );
  }
}

/// 导航跟车相机目标参数。
@immutable
class NavigationCameraTarget {
  /// 车标基准位置（严格 WGS-84）。
  final LatLng target;

  /// 目标缩放级别（建议 `16.5 ~ 17.8`）。
  final double zoom;

  /// 车头朝向（顺时针角度 `0~360°`，`0` 为正北）。
  final double bearing;

  /// 3D 俯仰角（iOS MapKit 生效，默认 `50.0°`；Android 瓦片引擎安全忽略）。
  final double tilt;

  /// 沿 [bearing] 前移占净可视高度的比例（默认 `0.20`，使车标落在净可视区中下方约 30% 处）。
  final double lookAheadScreenRatio;

  /// 可选：强制指定固定前瞻米数（默认 `null`，优先使用 [lookAheadScreenRatio] 随缩放自适应）。
  final double? lookAheadMetersOverride;

  /// 顶部悬浮转向诱导卡片遮挡高度（逻辑 pt/dp，默认 `0.0`）。
  final double topObstructionPx;

  /// 底部导航面板遮挡高度（逻辑 pt/dp，默认 `0.0`，与 `attributionBottomInset` 自动去重对齐）。
  final double bottomObstructionPx;

  /// 插值过渡时长（默认 `850ms`，匹配 1Hz 定位线性衔接；`Duration.zero` 表示瞬时落盘）。
  final Duration duration;

  const NavigationCameraTarget({
    required this.target,
    this.zoom = 17.0,
    this.bearing = 0.0,
    this.tilt = 50.0,
    this.lookAheadScreenRatio = 0.20,
    this.lookAheadMetersOverride,
    this.topObstructionPx = 0.0,
    this.bottomObstructionPx = 0.0,
    this.duration = const Duration(milliseconds: 850),
  });

  NavigationCameraTarget copyWith({
    LatLng? target,
    double? zoom,
    double? bearing,
    double? tilt,
    double? lookAheadScreenRatio,
    double? lookAheadMetersOverride,
    double? topObstructionPx,
    double? bottomObstructionPx,
    Duration? duration,
  }) {
    return NavigationCameraTarget(
      target: target ?? this.target,
      zoom: zoom ?? this.zoom,
      bearing: bearing ?? this.bearing,
      tilt: tilt ?? this.tilt,
      lookAheadScreenRatio: lookAheadScreenRatio ?? this.lookAheadScreenRatio,
      lookAheadMetersOverride:
          lookAheadMetersOverride ?? this.lookAheadMetersOverride,
      topObstructionPx: topObstructionPx ?? this.topObstructionPx,
      bottomObstructionPx: bottomObstructionPx ?? this.bottomObstructionPx,
      duration: duration ?? this.duration,
    );
  }
}

/// 独立高频导航车标状态。
@immutable
class NavigationPuckState {
  /// 绑路后或真实车标坐标（严格 WGS-84）。
  final LatLng position;

  /// 车头朝向（顺时针 `0~360°`，双端底层均做最短弧度角连续解缠）。
  final double heading;

  /// 是否可见。
  final bool visible;

  /// 插值过渡时长（默认 `850ms`，与相机插值周期同拍）。
  final Duration duration;

  const NavigationPuckState({
    required this.position,
    this.heading = 0.0,
    this.visible = true,
    this.duration = const Duration(milliseconds: 850),
  });

  NavigationPuckState copyWith({
    LatLng? position,
    double? heading,
    bool? visible,
    Duration? duration,
  }) {
    return NavigationPuckState(
      position: position ?? this.position,
      heading: heading ?? this.heading,
      visible: visible ?? this.visible,
      duration: duration ?? this.duration,
    );
  }
}

/// 路线折线已走进度增量描述。
@immutable
class PolylineProgressUpdate {
  /// 目标折线 ID（需对应已挂载在 `UniversalMapView.polylines` 中的 `MapPolyline.id`）。
  final String polylineId;

  /// 当前所在折线段下标（严格锚定原始输入 `MapPolyline.points` 的下标 `i`，对应 `points[i] -> points[i + 1]`）。
  final int passedSegmentIndex;

  /// 当前段上的垂足拆分点（严格 WGS-84）。
  final LatLng splitPoint;

  /// 已走过路段的描边颜色（建议使用不透明柔和灰如 `Color(0xFFB8C0CC)`，双路径独立绘制零 Alpha 混色）。
  final Color passedColor;

  const PolylineProgressUpdate({
    required this.polylineId,
    required this.passedSegmentIndex,
    required this.splitPoint,
    this.passedColor = const Color(0xFFB8C0CC),
  });
}

/// 极简高频导航渲染桥接契约（由 `UniversalMapController` 直接实现，供 P1 纯函数导航会话消费）。
abstract class NavMapRenderer {
  /// 分配下一个全局单调递增的帧序号（跨偏航重算、跨 Controller 热替换永不回退）。
  int nextNavigationFrameSeq();

  /// 分配下一个全局单调递增的跟车令牌（开始导航或点击「回到车标」恢复跟车时调用）。
  int nextNavigationFollowToken();

  /// 原子同步单帧导航画面（相机、车标、路线进度）。
  Future<void> syncNavigationFrame(NavigationFrameUpdate frame);

  /// 清理导航渲染会话（隐藏车标、清除折线进度、退出跟车所有权；[resetPitchToZero] 为 `true` 时平滑归零 3D 俯仰角）。
  Future<void> clearNavigationSession({
    String? polylineId,
    bool resetPitchToZero = true,
  });

  /// 用户手势主动接管地图相机时触发，发射被中断的 `releasedFollowToken`。
  Stream<int> get onUserCameraTakeover;
}

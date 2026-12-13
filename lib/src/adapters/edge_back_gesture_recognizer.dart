import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';

/// iOS 左侧边缘滑返友好的地图独占手势识别器。
///
/// 核心保障：
/// 1. 当地图上尚无活跃触点（`_activeMapPointers.isEmpty`）且首指落在屏幕左边缘
///    `0..edgeBackExclusionWidth`（默认 `24.0pt`）时，主动 `reject` 并**立即调用
///    `stopTrackingPointer` 注销全局 `PointerRouter` 监听**，零路由泄漏且无损让渡给 iOS 侧滑返回。
/// 2. 当地图上已有活跃触点（例如首指已在地图中心按下，第二指落在左边缘捏合缩放）时，
///    直接放行第二指进入地图，确保宽幅双指缩放/旋转不断触。
/// 3. 在 `PointerUpEvent` / `PointerCancelEvent` 时精确回收活跃触点并停止追踪。
class EdgeBackFriendlyEagerGestureRecognizer
    extends OneSequenceGestureRecognizer {
  /// 屏幕左侧保留给边缘返回手势的宽度（逻辑 pt，默认 24.0）。
  final double edgeBackExclusionWidth;

  /// 当触摸被地图接受时可选触发（例如通知外部收起输入框焦点）。
  final VoidCallback? onMapTouchDown;

  final Set<int> _activeMapPointers = <int>{};

  EdgeBackFriendlyEagerGestureRecognizer({
    this.edgeBackExclusionWidth = 24.0,
    this.onMapTouchDown,
    super.debugOwner,
    super.supportedDevices,
  });

  /// 当前正在地图上活跃的触点数量（供单元测试断言指针生命周期与零泄漏）。
  @visibleForTesting
  int get debugActivePointerCount => _activeMapPointers.length;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    // 仅当无已按下的地图触点且首指位于屏幕左边缘时，才让位给侧滑返回并立即注销追踪
    if (_activeMapPointers.isEmpty &&
        event.position.dx <= edgeBackExclusionWidth) {
      resolve(GestureDisposition.rejected);
      stopTrackingPointer(event.pointer);
      return;
    }
    _activeMapPointers.add(event.pointer);
    onMapTouchDown?.call();
    resolve(GestureDisposition.accepted);
  }

  @override
  String get debugDescription => 'edge_back_friendly_eager';

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerUpEvent || event is PointerCancelEvent) {
      _activeMapPointers.remove(event.pointer);
      stopTrackingPointer(event.pointer);
    }
  }

  @override
  void dispose() {
    _activeMapPointers.clear();
    super.dispose();
  }
}

import '../types/map_types.dart';
import 'map_viewport_bounds.dart';

/// 通用地图可视区标点裁剪与数量收敛工具（零业务语义）。
///
/// 职责：
/// - 依据 [MapViewportBounds] 剔除屏幕视口之外的标点；
/// - 强制保留命中 [alwaysKeepKeys] 的标点（如当前选中高亮态），不受边缘裁剪与数量上限影响并排在首位；
/// - 按调用方提供的 [comparator] 排序后截取最多 [maxCount] 个，防止海量标点卡顿低端机。
class MapViewportCuller {
  const MapViewportCuller._();

  static List<T> selectVisible<T>({
    required Iterable<T> items,
    required LatLng? Function(T item) positionOf,
    required MapViewportBounds viewportBounds,
    int maxCount = 40,
    Set<Object> alwaysKeepKeys = const <Object>{},
    Object? Function(T item)? keyOf,
    int Function(T a, T b)? comparator,
  }) {
    final pinned = <T>[];
    final regular = <T>[];

    for (final item in items) {
      final pos = positionOf(item);
      if (pos == null || !pos.isValid) continue;

      final key = keyOf?.call(item);
      final isPinned = key != null && alwaysKeepKeys.contains(key);
      if (isPinned) {
        pinned.add(item);
        continue;
      }
      if (viewportBounds.containsLatLng(pos)) {
        regular.add(item);
      }
    }

    if (comparator != null) {
      if (pinned.length > 1) pinned.sort(comparator);
      if (regular.length > 1) regular.sort(comparator);
    }

    if (maxCount <= 0) return const [];
    if (pinned.length >= maxCount) {
      return pinned;
    }

    final remainingSlots = maxCount - pinned.length;
    if (regular.length <= remainingSlots) {
      return <T>[...pinned, ...regular];
    }
    return <T>[...pinned, ...regular.take(remainingSlots)];
  }
}

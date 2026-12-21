part of '../tile_map_adapter.dart';

/// 瓦片端屏幕空间点聚合层（对标 iOS MapKit 原生点聚合）：
/// 仅对携带非空 `clusterGroupId` 的标点按屏幕像素距离（44dp）做轻量贪心聚合；
/// 未设置 `clusterGroupId` 的标点（如选中气泡、起终点大头针）直接原样透传。
class _ClusteredMarkerLayer extends StatelessWidget {
  static const double _clusterRadiusPx = 44.0;

  final List<MapMarker> markers;
  final ll.LatLng Function(LatLng wgs84) toDisplay;
  final fmap.Marker Function(MapMarker marker) buildMarker;
  final void Function(List<MapMarker> members, ll.LatLng centerDisplay)
      onClusterTap;

  const _ClusteredMarkerLayer({
    required this.markers,
    required this.toDisplay,
    required this.buildMarker,
    required this.onClusterTap,
  });

  @override
  Widget build(BuildContext context) {
    final camera = fmap.MapCamera.of(context);
    final positioned = <({int zIndex, int order, fmap.Marker marker})>[];
    final grouped = <String, List<({int order, MapMarker marker})>>{};

    for (var idx = 0; idx < markers.length; idx++) {
      final m = markers[idx];
      final gid = m.clusterGroupId;
      if (gid == null || gid.isEmpty) {
        positioned.add((zIndex: m.zIndex, order: idx, marker: buildMarker(m)));
      } else {
        (grouped[gid] ??= <({int order, MapMarker marker})>[])
            .add((order: idx, marker: m));
      }
    }

    const radiusSq = _clusterRadiusPx * _clusterRadiusPx;
    for (final group in grouped.values) {
      if (group.length <= 1) {
        for (final entry in group) {
          positioned.add((
            zIndex: entry.marker.zIndex,
            order: entry.order,
            marker: buildMarker(entry.marker),
          ));
        }
        continue;
      }

      final clusters = <({
        Offset anchorPx,
        List<MapMarker> members,
        double sumLat,
        double sumLng,
        int maxZIndex,
        int maxOrder,
      })>[];

      for (final entry in group) {
        final m = entry.marker;
        final display = toDisplay(m.position);
        final px = camera.latLngToScreenOffset(display);
        var merged = false;
        for (var i = 0; i < clusters.length; i++) {
          final c = clusters[i];
          final dx = px.dx - c.anchorPx.dx;
          final dy = px.dy - c.anchorPx.dy;
          if (dx * dx + dy * dy <= radiusSq) {
            c.members.add(m);
            clusters[i] = (
              anchorPx: c.anchorPx,
              members: c.members,
              sumLat: c.sumLat + display.latitude,
              sumLng: c.sumLng + display.longitude,
              maxZIndex: math.max(c.maxZIndex, m.zIndex),
              maxOrder: math.max(c.maxOrder, entry.order),
            );
            merged = true;
            break;
          }
        }
        if (!merged) {
          clusters.add((
            anchorPx: px,
            members: <MapMarker>[m],
            sumLat: display.latitude,
            sumLng: display.longitude,
            maxZIndex: m.zIndex,
            maxOrder: entry.order,
          ));
        }
      }

      for (final c in clusters) {
        if (c.members.length == 1) {
          positioned.add((
            zIndex: c.maxZIndex,
            order: c.maxOrder,
            marker: buildMarker(c.members.first),
          ));
          continue;
        }
        final count = c.members.length;
        final centerDisplay = ll.LatLng(
          c.sumLat / count,
          c.sumLng / count,
        );
        final badgeSize = count >= 100 ? 42.0 : (count >= 10 ? 38.0 : 34.0);
        final hitSize = math.max(44.0, badgeSize);
        final label = count > 99 ? '99+' : '$count';
        positioned.add((
          zIndex: c.maxZIndex,
          order: c.maxOrder,
          marker: fmap.Marker(
            point: centerDisplay,
            width: hitSize,
            height: hitSize,
            alignment: Alignment.center,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => onClusterTap(c.members, centerDisplay),
              child: Center(
                child: Container(
                  width: badgeSize,
                  height: badgeSize,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color(0xFFFF6A00),
                    border: Border.all(
                      color: const Color(0xFFFFFFFF),
                      width: 2.2,
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x4D000000),
                        blurRadius: 6,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    label,
                    style: const TextStyle(
                      color: Color(0xFFFFFFFF),
                      fontSize: 13.0,
                      fontWeight: FontWeight.w800,
                      height: 1.0,
                      decoration: TextDecoration.none,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ));
      }
    }

    // 严格恢复 zIndex 升序（同 zIndex 保持输入顺序），防止退出聚合组的高优先级标点
    // （如选中气泡）被后续追加的普通聚合组标点反压在底层。
    positioned.sort((a, b) {
      final zCmp = a.zIndex.compareTo(b.zIndex);
      return zCmp != 0 ? zCmp : a.order.compareTo(b.order);
    });
    return fmap.MarkerLayer(
      markers: positioned.map((e) => e.marker).toList(growable: false),
    );
  }
}


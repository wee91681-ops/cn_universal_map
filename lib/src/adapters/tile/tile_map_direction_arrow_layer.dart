part of '../tile_map_adapter.dart';

class _DisplayPolyline {
  final MapPolyline source;
  final List<ll.LatLng> displayPoints;

  const _DisplayPolyline({
    required this.source,
    required this.displayPoints,
  });
}


/// 瓦片端导航风格方向箭头层：按固定屏幕像素步长（48dp）+ 视口裁剪绘制。
class _DirectionArrowLayer extends StatelessWidget {
  final List<_DisplayPolyline> polylines;

  const _DirectionArrowLayer({required this.polylines});

  @override
  Widget build(BuildContext context) {
    final camera = fmap.MapCamera.of(context);
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _DirectionArrowPainter(
            camera: camera,
            polylines: polylines,
          ),
        ),
      ),
    );
  }
}

class _DirectionArrowPainter extends CustomPainter {
  static const double _stepPx = 48.0;
  static const double _arrowHalfSize = 4.5;

  final fmap.MapCamera camera;
  final List<_DisplayPolyline> polylines;

  _DirectionArrowPainter({
    required this.camera,
    required this.polylines,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final visibleRect = Offset.zero & size;
    final clipRect = visibleRect.inflate(16.0);

    final paint = Paint()
      ..color = const Color(0xEBFFFFFF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    for (final polyline in polylines) {
      final pts = polyline.displayPoints;
      if (pts.length < 2) continue;

      final lineW = polyline.source.width;
      final arrowHalf = (lineW * 0.34).clamp(2.2, _arrowHalfSize);
      paint.strokeWidth = (lineW * 0.18).clamp(1.3, 2.1);

      var carryDistance = _stepPx * 0.5;
      Offset prev = camera.latLngToScreenOffset(pts.first);

      for (var i = 1; i < pts.length; i++) {
        final curr = camera.latLngToScreenOffset(pts[i]);
        final dx = curr.dx - prev.dx;
        final dy = curr.dy - prev.dy;
        final segLen = math.sqrt(dx * dx + dy * dy);

        if (segLen > 0.5) {
          final segBounds = Rect.fromPoints(prev, curr);
          if (segBounds.overlaps(clipRect)) {
            final angle = math.atan2(dy, dx);
            var dist = carryDistance;
            while (dist <= segLen) {
              final t = dist / segLen;
              final pos = Offset(prev.dx + dx * t, prev.dy + dy * t);
              if (clipRect.contains(pos)) {
                _drawChevron(canvas, pos, angle, paint, arrowHalf);
              }
              dist += _stepPx;
            }
            carryDistance = dist - segLen;
          } else {
            carryDistance = (carryDistance - segLen) % _stepPx;
            if (carryDistance < 0) carryDistance += _stepPx;
          }
        }
        prev = curr;
      }
    }
  }

  void _drawChevron(
    Canvas canvas,
    Offset center,
    double angle,
    Paint paint,
    double halfSize,
  ) {
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(angle);
    final path = Path()
      ..moveTo(-halfSize * 0.7, -halfSize)
      ..lineTo(halfSize * 0.7, 0)
      ..lineTo(-halfSize * 0.7, halfSize);
    canvas.drawPath(path, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _DirectionArrowPainter oldDelegate) {
    return oldDelegate.camera != camera || oldDelegate.polylines != polylines;
  }
}


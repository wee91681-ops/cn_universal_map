part of '../tile_map_adapter.dart';

/// 零 `sublist` GC 的双段导航折线与未走段方向箭头层。
class _NavigationPolylineLayer extends StatelessWidget {
  final _DisplayPolyline polyline;
  final ValueListenable<_RenderedPolylineProgress?> progressListenable;

  const _NavigationPolylineLayer({
    required this.polyline,
    required this.progressListenable,
  });

  @override
  Widget build(BuildContext context) {
    final camera = fmap.MapCamera.of(context);
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _NavigationPolylinePainter(
            camera: camera,
            polyline: polyline,
            progressListenable: progressListenable,
          ),
        ),
      ),
    );
  }
}

class _NavigationPolylinePainter extends CustomPainter {
  static const double _stepPx = 48.0;
  static const double _arrowHalfSize = 4.5;

  final fmap.MapCamera camera;
  final _DisplayPolyline polyline;
  final ValueListenable<_RenderedPolylineProgress?> progressListenable;

  _NavigationPolylinePainter({
    required this.camera,
    required this.polyline,
    required this.progressListenable,
  }) : super(repaint: progressListenable);

  @override
  void paint(Canvas canvas, Size size) {
    final pts = polyline.displayPoints;
    if (pts.length < 2) return;

    final progress = progressListenable.value;
    final source = polyline.source;
    final strokeWidth = source.width;
    final arrowHalf = (strokeWidth * 0.34).clamp(2.2, _arrowHalfSize);
    final arrowStroke = (strokeWidth * 0.18).clamp(1.3, 2.1);
    final hasBorder = source.borderColor != null && source.borderWidth > 0;
    final borderPaint = hasBorder
        ? (Paint()
            ..color = source.borderColor!
            ..style = PaintingStyle.stroke
            ..strokeWidth = strokeWidth + source.borderWidth * 2.0
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..isAntiAlias = true)
        : null;
    final visibleRect = Offset.zero & size;
    final clipRect = visibleRect.inflate(
      math.max(24.0, (strokeWidth + source.borderWidth * 2.0) * 2.0),
    );

    final remainingPaint = Paint()
      ..color = source.color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    if (progress == null || progress.polylineId != source.id) {
      final fullPath = Path();
      final arrowPath = Path();
      var inSubpath = false;
      var carryDistance = _stepPx * 0.5;
      var prev = camera.latLngToScreenOffset(pts.first);
      for (var i = 1; i < pts.length; i++) {
        final curr = camera.latLngToScreenOffset(pts[i]);
        inSubpath = _appendClippedSegmentAndArrows(
          path: fullPath,
          arrowPath: source.showDirectionArrows ? arrowPath : null,
          prev: prev,
          curr: curr,
          clipRect: clipRect,
          inSubpath: inSubpath,
          carryDistanceRef: (carryDistance, (v) => carryDistance = v),
          arrowHalfSize: arrowHalf,
        );
        prev = curr;
      }
      if (borderPaint != null) {
        _drawStyledPath(canvas, fullPath, borderPaint, source.dashPattern);
      }
      _drawStyledPath(canvas, fullPath, remainingPaint, source.dashPattern);
      if (source.showDirectionArrows) {
        _drawArrowPath(canvas, arrowPath, strokeWidth: arrowStroke);
      }
      return;
    }

    final splitIdx = progress.passedSegmentIndex.clamp(0, pts.length - 2);
    final splitScreen = camera.latLngToScreenOffset(progress.displaySplitPoint);

    // 1. 已走过段：0 .. splitIdx -> splitScreen（累计屏幕长度用于锚定未走段箭头相位；透明色跳过绘制实现擦除）
    final drawPassed = progress.passedColor.a > 0;
    final passedPath = drawPassed ? Path() : null;
    var inPassedSubpath = false;
    var passedScreenLength = 0.0;
    var p0 = camera.latLngToScreenOffset(pts.first);
    for (var i = 0; i <= splitIdx; i++) {
      final p1 = i == splitIdx
          ? splitScreen
          : camera.latLngToScreenOffset(pts[i + 1]);
      passedScreenLength += (p1 - p0).distance;
      if (passedPath != null) {
        if (Rect.fromPoints(p0, p1).overlaps(clipRect)) {
          if (!inPassedSubpath) {
            passedPath.moveTo(p0.dx, p0.dy);
            inPassedSubpath = true;
          }
          passedPath.lineTo(p1.dx, p1.dy);
        } else {
          inPassedSubpath = false;
        }
      }
      p0 = p1;
    }

    if (passedPath != null) {
      final passedPaint = Paint()
        ..color = progress.passedColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..isAntiAlias = true;
      _drawStyledPath(canvas, passedPath, passedPaint, source.dashPattern);
    }

    // 2. 未走剩余段：splitScreen -> pts[splitIdx + 1 .. N - 1]（箭头相位按路线起点锚定，绝不随车蠕动）
    final remPath = Path();
    final arrowPath = Path();
    var inRemSubpath = false;
    var carryDistance = (_stepPx * 0.5 - passedScreenLength) % _stepPx;
    var prev = splitScreen;
    for (var i = splitIdx + 1; i < pts.length; i++) {
      final curr = camera.latLngToScreenOffset(pts[i]);
      inRemSubpath = _appendClippedSegmentAndArrows(
        path: remPath,
        arrowPath: source.showDirectionArrows ? arrowPath : null,
        prev: prev,
        curr: curr,
        clipRect: clipRect,
        inSubpath: inRemSubpath,
        carryDistanceRef: (carryDistance, (v) => carryDistance = v),
        arrowHalfSize: arrowHalf,
      );
      prev = curr;
    }

    if (borderPaint != null) {
      _drawStyledPath(canvas, remPath, borderPaint, source.dashPattern);
    }
    _drawStyledPath(canvas, remPath, remainingPaint, source.dashPattern);
    if (source.showDirectionArrows) {
      _drawArrowPath(canvas, arrowPath, strokeWidth: arrowStroke);
    }
  }

  bool _appendClippedSegmentAndArrows({
    required Path path,
    required Path? arrowPath,
    required Offset prev,
    required Offset curr,
    required Rect clipRect,
    required bool inSubpath,
    required (double, void Function(double)) carryDistanceRef,
    required double arrowHalfSize,
  }) {
    final visible = Rect.fromPoints(prev, curr).overlaps(clipRect);
    var nextInSubpath = inSubpath;
    if (visible) {
      if (!nextInSubpath) {
        path.moveTo(prev.dx, prev.dy);
        nextInSubpath = true;
      }
      path.lineTo(curr.dx, curr.dy);
    } else {
      nextInSubpath = false;
    }

    if (arrowPath != null) {
      final dx = curr.dx - prev.dx;
      final dy = curr.dy - prev.dy;
      final segLen = math.sqrt(dx * dx + dy * dy);
      var carryDistance = carryDistanceRef.$1;
      if (segLen > 0.5) {
        if (visible) {
          final ux = dx / segLen;
          final uy = dy / segLen;
          var dist = carryDistance;
          while (dist <= segLen) {
            final t = dist / segLen;
            final pos = Offset(prev.dx + dx * t, prev.dy + dy * t);
            if (clipRect.contains(pos)) {
              _appendChevron(arrowPath, pos, ux, uy, arrowHalfSize);
            }
            dist += _stepPx;
          }
          carryDistance = dist - segLen;
        } else {
          carryDistance = (carryDistance - segLen) % _stepPx;
          if (carryDistance < 0) carryDistance += _stepPx;
        }
        carryDistanceRef.$2(carryDistance);
      }
    }
    return nextInSubpath;
  }

  static void _appendChevron(
    Path arrowPath,
    Offset pos,
    double ux,
    double uy,
    double halfSize,
  ) {
    final lxBack = -halfSize * 0.7;
    final lxTip = halfSize * 0.7;
    final lyWing = halfSize;
    arrowPath
      ..moveTo(
        pos.dx + lxBack * ux + lyWing * uy,
        pos.dy + lxBack * uy - lyWing * ux,
      )
      ..lineTo(
        pos.dx + lxTip * ux,
        pos.dy + lxTip * uy,
      )
      ..lineTo(
        pos.dx + lxBack * ux - lyWing * uy,
        pos.dy + lxBack * uy + lyWing * ux,
      );
  }

  static void _drawStyledPath(
    Canvas canvas,
    Path path,
    Paint paint,
    List<double>? dashPattern,
  ) {
    if (dashPattern == null || dashPattern.length < 2) {
      canvas.drawPath(path, paint);
      return;
    }
    final dashed = Path();
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      var index = 0;
      var draw = true;
      while (distance < metric.length) {
        final len = math.max(1.0, dashPattern[index % dashPattern.length]);
        final next = math.min(distance + len, metric.length);
        if (draw) {
          dashed.addPath(metric.extractPath(distance, next), Offset.zero);
        }
        distance = next;
        draw = !draw;
        index++;
      }
    }
    canvas.drawPath(dashed, paint);
  }

  static void _drawArrowPath(
    Canvas canvas,
    Path arrowPath, {
    double strokeWidth = 1.8,
  }) {
    final arrowPaint = Paint()
      ..color = const Color(0xEBFFFFFF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    canvas.drawPath(arrowPath, arrowPaint);
  }

  @override
  bool shouldRepaint(covariant _NavigationPolylinePainter oldDelegate) {
    return oldDelegate.camera != camera || oldDelegate.polyline != polyline;
  }
}

/// 独立高频导航车标渲染层（零 `UniversalMapView` / `_TileMapWidget` 重建，绝对不拦截手势）。
class _NavigationPuckLayer extends StatelessWidget {
  final ValueListenable<_RenderedNavPuck?> puckListenable;

  const _NavigationPuckLayer({required this.puckListenable});

  @override
  Widget build(BuildContext context) {
    final camera = fmap.MapCamera.of(context);
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _NavigationPuckPainter(
            camera: camera,
            puckListenable: puckListenable,
          ),
        ),
      ),
    );
  }
}

class _NavigationPuckPainter extends CustomPainter {
  final fmap.MapCamera camera;
  final ValueListenable<_RenderedNavPuck?> puckListenable;

  _NavigationPuckPainter({
    required this.camera,
    required this.puckListenable,
  }) : super(repaint: puckListenable);

  @override
  void paint(Canvas canvas, Size size) {
    final puck = puckListenable.value;
    if (puck == null) return;

    final center = camera.latLngToScreenOffset(puck.displayPosition);
    final visibleRect = (Offset.zero & size).inflate(32.0);
    if (!visibleRect.contains(center)) return;

    final screenAngleRad =
        (puck.heading + camera.rotation) * math.pi / 180.0;

    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(screenAngleRad);

    // 柔和外阴影 + 纯白底座圆盘 + 导航蓝方向箭头
    canvas.drawCircle(
      const Offset(0, 1.5),
      17.0,
      Paint()
        ..color = const Color(0x33000000)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3.0),
    );
    canvas.drawCircle(
      Offset.zero,
      16.0,
      Paint()
        ..color = const Color(0xFFFFFFFF)
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );

    final arrow = Path()
      ..moveTo(0, -10.5)
      ..lineTo(8.0, 8.5)
      ..lineTo(0, 4.5)
      ..lineTo(-8.0, 8.5)
      ..close();
    canvas.drawPath(
      arrow,
      Paint()
        ..color = const Color(0xFF1677FF)
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _NavigationPuckPainter oldDelegate) {
    return oldDelegate.camera != camera;
  }
}


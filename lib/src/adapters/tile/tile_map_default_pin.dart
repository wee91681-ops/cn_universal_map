part of '../tile_map_adapter.dart';

/// 零 Material 依赖的默认矢量标点图标（与 iOS 原生默认水滴针视觉一致）。
class _DefaultPinIcon extends StatelessWidget {
  final Color color;
  final MarkerType type;
  final double width;
  final double height;

  const _DefaultPinIcon({
    required this.color,
    required this.type,
    required this.width,
    required this.height,
  });

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size(width, height),
      painter: _DefaultPinPainter(color: color, type: type),
    );
  }
}

class _DefaultPinPainter extends CustomPainter {
  final Color color;
  final MarkerType type;

  const _DefaultPinPainter({required this.color, required this.type});

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width * 0.5;
    final radius = math.min(size.width, size.height) * 0.34;
    final cy = radius + 2.0;

    final path = Path()
      ..moveTo(cx, size.height - 2.0)
      ..quadraticBezierTo(cx - radius, cy + radius * 1.1, cx - radius, cy)
      ..arcTo(
        Rect.fromCircle(center: Offset(cx, cy), radius: radius),
        math.pi,
        math.pi,
        false,
      )
      ..quadraticBezierTo(cx + radius, cy + radius * 1.1, cx, size.height - 2.0)
      ..close();

    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );
    canvas.drawPath(
      path,
      Paint()
        ..color = const Color(0xFFFFFFFF)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..isAntiAlias = true,
    );
    canvas.drawCircle(
      Offset(cx, cy),
      type == MarkerType.flag ? radius * 0.28 : radius * 0.36,
      Paint()
        ..color = const Color(0xFFFFFFFF)
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );
  }

  @override
  bool shouldRepaint(covariant _DefaultPinPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.type != type;
}


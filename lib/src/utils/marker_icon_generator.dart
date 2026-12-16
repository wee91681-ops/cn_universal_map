import 'dart:collection';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../types/map_types.dart';

/// 动态气泡图标样式定义（用于 L2 价格标签/文字气泡转 PNG 缓存）。
@immutable
class MarkerBubbleStyle {
  final Color backgroundColor;
  final Color textColor;
  final Color? borderColor;
  final double borderWidth;
  final double fontSize;
  final FontWeight fontWeight;
  final EdgeInsets padding;
  final double borderRadius;
  final double pointerHeight;
  final double devicePixelRatio;

  const MarkerBubbleStyle({
    this.backgroundColor = const Color(0xFFFF6A00),
    this.textColor = const Color(0xFFFFFFFF),
    this.borderColor = const Color(0xFFFFFFFF),
    this.borderWidth = 1.5,
    this.fontSize = 13.0,
    this.fontWeight = FontWeight.w600,
    this.padding = const EdgeInsets.symmetric(horizontal: 10.0, vertical: 5.0),
    this.borderRadius = 14.0,
    this.pointerHeight = 6.0,
    this.devicePixelRatio = 3.0,
  });

  String get styleSignature =>
      '${backgroundColor.toARGB32()}_${textColor.toARGB32()}_'
      '${borderColor?.toARGB32() ?? 0}_${borderWidth}_'
      '${fontSize}_${fontWeight.value}_'
      '${padding.left}_${padding.top}_${padding.right}_${padding.bottom}_'
      '${borderRadius}_${pointerHeight}_$devicePixelRatio';
}

/// L2 动态文字/价格气泡图标生成器（Canvas → PNG `MapIcon` + LRU 内存缓存）。
///
/// 解决原生 `MKAnnotationView` 不支持直接渲染 Flutter Widget 的痛点：
/// 生成的 [MapIcon] 携带确定性 `cacheKey`，在 `AppleMapAdapter` 中跨通道仅传 1 次字节。
class MarkerIconGenerator {
  final int maxEntries;
  final LinkedHashMap<String, ({MapIcon icon, Size logicalSize})> _cache =
      LinkedHashMap<String, ({MapIcon icon, Size logicalSize})>();
  final Map<String, Future<({MapIcon icon, Size logicalSize})>> _inFlight = {};

  MarkerIconGenerator({this.maxEntries = 128});

  /// 当前已缓存条目数。
  int get cacheLength => _cache.length;

  /// 清空内存缓存。
  void clear() {
    _cache.clear();
    _inFlight.clear();
  }

  /// 将文本绘制为带底部小三角指针的胶囊气泡 [MapIcon] 与推荐逻辑尺寸。
  Future<({MapIcon icon, Size logicalSize})> createTextBubble({
    required String text,
    MarkerBubbleStyle style = const MarkerBubbleStyle(),
    String? customCacheKey,
  }) {
    final cacheKey = customCacheKey ?? 'bubble_${text}_${style.styleSignature}';
    final cached = _cache.remove(cacheKey);
    if (cached != null) {
      _cache[cacheKey] = cached; // 刷新 LRU 热度
      return Future<({MapIcon icon, Size logicalSize})>.value(cached);
    }

    final pending = _inFlight[cacheKey];
    if (pending != null) {
      return pending;
    }

    final future = _renderTextBubble(
      text: text,
      style: style,
      cacheKey: cacheKey,
    );
    _inFlight[cacheKey] = future;
    return future.whenComplete(() {
      if (identical(_inFlight[cacheKey], future)) {
        _inFlight.remove(cacheKey);
      }
    });
  }

  Future<({MapIcon icon, Size logicalSize})> _renderTextBubble({
    required String text,
    required MarkerBubbleStyle style,
    required String cacheKey,
  }) async {
    final dpr = style.devicePixelRatio.clamp(1.0, 4.0);
    final textPainter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: style.textColor,
          fontSize: style.fontSize,
          fontWeight: style.fontWeight,
          height: 1.15,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    );

    ui.Picture? picture;
    ui.Image? image;
    try {
      textPainter.layout();
      final bodyWidth = textPainter.width + style.padding.horizontal;
      final bodyHeight = textPainter.height + style.padding.vertical;
      final totalWidth = bodyWidth + style.borderWidth * 2 + 4.0;
      final totalHeight =
          bodyHeight + style.pointerHeight + style.borderWidth * 2 + 4.0;

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.scale(dpr, dpr);

      final bodyRect = Rect.fromLTWH(
        style.borderWidth + 2.0,
        style.borderWidth + 1.0,
        bodyWidth,
        bodyHeight,
      );
      final rrect = RRect.fromRectAndRadius(
        bodyRect,
        Radius.circular(style.borderRadius),
      );

      final bubblePath = Path()..addRRect(rrect);
      if (style.pointerHeight > 0) {
        final tipX = bodyRect.center.dx;
        final tipY = bodyRect.bottom + style.pointerHeight;
        final pointerHalfWidth = style.pointerHeight * 0.85;
        bubblePath
          ..moveTo(tipX - pointerHalfWidth, bodyRect.bottom - 1.0)
          ..lineTo(tipX, tipY)
          ..lineTo(tipX + pointerHalfWidth, bodyRect.bottom - 1.0)
          ..close();
      }

      // 轻微阴影增强地图底图上的对比度
      canvas.drawShadow(bubblePath, const Color(0x59000000), 3.0, false);

      final fillPaint = Paint()
        ..color = style.backgroundColor
        ..style = PaintingStyle.fill
        ..isAntiAlias = true;
      canvas.drawPath(bubblePath, fillPaint);

      if (style.borderColor != null && style.borderWidth > 0) {
        final strokePaint = Paint()
          ..color = style.borderColor!
          ..style = PaintingStyle.stroke
          ..strokeWidth = style.borderWidth
          ..isAntiAlias = true;
        canvas.drawPath(bubblePath, strokePaint);
      }

      textPainter.paint(
        canvas,
        Offset(
          bodyRect.left + style.padding.left,
          bodyRect.top + style.padding.top,
        ),
      );

      picture = recorder.endRecording();
      image = await picture.toImage(
        (totalWidth * dpr).ceil(),
        (totalHeight * dpr).ceil(),
      );
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) {
        throw StateError('Failed to encode marker bubble PNG for $cacheKey');
      }

      final bytes = byteData.buffer.asUint8List(
        byteData.offsetInBytes,
        byteData.lengthInBytes,
      );
      final result = (
        icon: MapIcon.bytes(bytes, cacheKey: cacheKey),
        logicalSize: Size(totalWidth, totalHeight),
      );

      if (_cache.length >= maxEntries) {
        _cache.remove(_cache.keys.first);
      }
      _cache[cacheKey] = result;
      return result;
    } finally {
      image?.dispose();
      picture?.dispose();
      textPainter.dispose();
    }
  }
}

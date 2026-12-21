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

  /// Vulkan / ARM Mali 等移动 GPU 在 `ui.Image.toByteData(png)` 回读时要求
  /// 行步长对齐（通常 64~256 字节，即 16~64 个 RGBA 像素）；非对齐像素宽度会触发
  /// 扫描线水平折行花屏。向上对齐至 64px 整数倍可全 GPU 根治该缺陷。
  static int alignPixelWidthForReadback(int rawPixelWidth) {
    if (rawPixelWidth <= 0) return 64;
    return ((rawPixelWidth + 63) ~/ 64) * 64;
  }

  /// 当前已缓存条目数。
  int get cacheLength => _cache.length;

  /// 清空内存缓存。
  void clear() {
    _cache.clear();
    _inFlight.clear();
  }

  /// 同步读取已缓存的气泡图标（未命中返回 null，命中时刷新 LRU 热度）。
  ({MapIcon icon, Size logicalSize})? getCached(String cacheKey) {
    final cached = _cache.remove(cacheKey);
    if (cached != null) {
      _cache[cacheKey] = cached;
    }
    return cached;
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
          fontFeatures: const [ui.FontFeature.tabularFigures()],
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
      const shadowPad = 3.0;
      final totalWidth = bodyWidth + (style.borderWidth + shadowPad) * 2;
      final totalHeight =
          bodyHeight +
          style.pointerHeight +
          (style.borderWidth + shadowPad) * 2;

      final rawPixelWidth = (totalWidth * dpr).ceil();
      final alignedPixelWidth = alignPixelWidthForReadback(rawPixelWidth);
      final alignedLogicalWidth = alignedPixelWidth / dpr;
      final pixelHeight = (totalHeight * dpr).ceil();

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.scale(dpr, dpr);
      // 水平居中绘制到 64px 对齐画布内，保证 anchor(0.5, 1.0) 与尖角顶点 tipX 像素级重合
      canvas.translate((alignedLogicalWidth - totalWidth) * 0.5, 0.0);

      // 严格水平居中，确保 anchor(0.5, 1.0) 与尖角顶点 tipX 像素级重合
      final bodyRect = Rect.fromLTWH(
        (totalWidth - bodyWidth) * 0.5,
        style.borderWidth + shadowPad * 0.5,
        bodyWidth,
        bodyHeight,
      );
      final pillPath = Path()
        ..addRRect(
          RRect.fromRectAndRadius(bodyRect, Radius.circular(style.borderRadius)),
        );

      Path bubblePath = pillPath;
      if (style.pointerHeight > 0) {
        final tipX = totalWidth * 0.5;
        final tipY = bodyRect.bottom + style.pointerHeight;
        final pointerHalfWidth = style.pointerHeight * 0.95;
        final pointerPath = Path()
          ..moveTo(tipX - pointerHalfWidth, bodyRect.bottom - 2.0)
          ..lineTo(tipX, tipY)
          ..lineTo(tipX + pointerHalfWidth, bodyRect.bottom - 2.0)
          ..close();
        bubblePath = Path.combine(PathOperation.union, pillPath, pointerPath);
      }

      // 轻微阴影增强地图底图上的对比度
      canvas.drawShadow(bubblePath, const Color(0x52000000), 3.0, false);

      // 先画 2× 外描边，再盖实心填充：白边 100% 落在轮廓外侧，无接缝白线且不侵占尖角内部
      if (style.borderColor != null && style.borderWidth > 0) {
        final strokePaint = Paint()
          ..color = style.borderColor!
          ..style = PaintingStyle.stroke
          ..strokeWidth = style.borderWidth * 2
          ..strokeJoin = StrokeJoin.round
          ..strokeCap = StrokeCap.round
          ..isAntiAlias = true;
        canvas.drawPath(bubblePath, strokePaint);
      }

      final fillPaint = Paint()
        ..color = style.backgroundColor
        ..style = PaintingStyle.fill
        ..isAntiAlias = true;
      canvas.drawPath(bubblePath, fillPaint);

      textPainter.paint(
        canvas,
        Offset(
          bodyRect.left + (bodyWidth - textPainter.width) * 0.5,
          bodyRect.top + (bodyHeight - textPainter.height) * 0.5,
        ),
      );

      picture = recorder.endRecording();
      image = await picture.toImage(alignedPixelWidth, pixelHeight);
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
        logicalSize: Size(alignedLogicalWidth, totalHeight),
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

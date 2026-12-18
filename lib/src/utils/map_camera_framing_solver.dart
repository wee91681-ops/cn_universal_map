import 'dart:math' as math;
import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter/foundation.dart';

import '../types/map_types.dart';

/// 参与感知构图的折线图元描述（原生支持由 [MapPolyline] 一键转换并附带显著性权重）。
@immutable
class MapFramingPolyline {
  final List<LatLng> points;
  final double strokeWidth;

  /// 视觉显著性权重（例如：核心目标路线 1.0，引导段路线 0.45）。
  final double salienceWeight;

  const MapFramingPolyline({
    required this.points,
    this.strokeWidth = 5.0,
    this.salienceWeight = 1.0,
  });

  factory MapFramingPolyline.fromMapPolyline(
    MapPolyline polyline, {
    double salienceWeight = 1.0,
  }) {
    return MapFramingPolyline(
      points: polyline.points,
      strokeWidth: polyline.width,
      salienceWeight: salienceWeight,
    );
  }
}

/// 参与感知构图的标点像素包络描述（原生读取 [MapMarker] 的 `width / height / anchor`）。
@immutable
class MapFramingMarker {
  final LatLng position;
  final double width;
  final double height;

  /// 归一化锚点：`(0.5, 1.0)` 表示底部针尖对准坐标点，图标实体向上伸出 [height] 像素。
  final Offset anchor;
  final double salienceWeight;

  const MapFramingMarker({
    required this.position,
    this.width = 36.0,
    this.height = 45.0,
    this.anchor = const Offset(0.5, 1.0),
    this.salienceWeight = 1.0,
  });

  factory MapFramingMarker.fromMapMarker(
    MapMarker marker, {
    double salienceWeight = 1.0,
  }) {
    return MapFramingMarker(
      position: marker.position,
      width: marker.width,
      height: marker.height,
      anchor: marker.anchor,
      salienceWeight: salienceWeight,
    );
  }
}

/// 感知构图求解产出的精确相机目标。
@immutable
class MapFramingSolution {
  final LatLng targetCenter;
  final double targetZoom;

  /// 净舞台安全内容框（供调试与几何断言使用）。
  final Rect safeContentRect;

  /// 是否触发了局部悬浮控件障碍盒碰撞避让。
  final bool avoidedObstacle;

  const MapFramingSolution({
    required this.targetCenter,
    required this.targetZoom,
    required this.safeContentRect,
    this.avoidedObstacle = false,
  });
}

/// 引导段跨度 vs 主体节点跨度的焦点平衡评估结果。
@immutable
class MapRouteFocusEvaluation {
  final bool showFocusToggle;
  final bool preferPrimaryRouteByDefault;

  const MapRouteFocusEvaluation({
    required this.showFocusToggle,
    required this.preferPrimaryRouteByDefault,
  });
}

/// 主次双层场景的焦点模式判定结果（供业务 UI 胶囊显隐与相机构图共享单一真相源）。
@immutable
class MapDualLayerFocusState {
  final MapRouteFocusEvaluation evaluation;
  final bool showFocusToggle;
  final bool effectivePrimaryOnly;

  const MapDualLayerFocusState({
    required this.evaluation,
    required this.showFocusToggle,
    required this.effectivePrimaryOnly,
  });
}

/// 主次双层场景构图描述（零业务语义：由宿主将订单/房源/行程映射为纯几何主次层）。
@immutable
class MapDualLayerScene {
  final List<LatLng> primaryNodes;
  final List<MapFramingPolyline> primaryPolylines;
  final List<MapFramingMarker> primaryMarkers;
  final LatLng? approachOrigin;
  final MapFramingMarker? approachMarker;
  final List<MapFramingPolyline> approachPolylines;
  final double singleTargetToggleDistanceMeters;
  final double multiNodeMinToggleDistanceMeters;

  const MapDualLayerScene({
    required this.primaryNodes,
    this.primaryPolylines = const [],
    this.primaryMarkers = const [],
    this.approachOrigin,
    this.approachMarker,
    this.approachPolylines = const [],
    this.singleTargetToggleDistanceMeters = 3000.0,
    this.multiNodeMinToggleDistanceMeters = double.infinity,
  });
}

/// 主次双层场景构图求解结果。
@immutable
class MapDualLayerFramingResult {
  final MapFramingSolution? solution;
  final MapRouteFocusEvaluation evaluation;
  final bool showFocusToggle;
  final bool effectivePrimaryOnly;

  const MapDualLayerFramingResult({
    required this.solution,
    required this.evaluation,
    required this.showFocusToggle,
    required this.effectivePrimaryOnly,
  });
}

/// 跨端统一的 Web Mercator 感知型地图相机智能构图求解器。
///
/// 核心能力：
/// 1. O(N) 单次归一化预投影 + 折线弧长质心与标点图标实体重心合成；
/// 2. 耦合地理坐标指数缩放与标点恒定屏幕像素包络（`width / height / anchor`）的 20 步标量二分，
///    以最小街区上下文跨度（默认 250m）连续自然封顶；
/// 3. 在最优缩放的自然安全余量内将视觉质量中心对齐至净舞台温和光学焦点（水平正居中、垂直偏上 3.8%），
///    不牺牲缩放、不切弯道或水滴针头；
/// 4. 支持任意局部悬浮控件矩形障碍集合 [obstacles] 的碰撞检测：优先在安全余量内零损平移逃逸，
///    余量不足时对各避让边界重解并择取最高 `zoom`，严防另一侧标点被挤出屏幕。
class MapCameraFramingSolver {
  static const double _tileSize = 256.0;
  static const double _earthCircumferenceMeters = 40075016.68557849;
  static const double _maxMercatorLat = 85.05112878;
  static const double _opticalUpwardBiasRatio = 0.038;

  const MapCameraFramingSolver._();

  /// Web Mercator 正向投影：WGS-84 -> Z=0 归一化世界像素坐标 `[0, 256]`。
  static Offset projectToWorldZ0(LatLng coord) {
    final clampedLat = coord.latitude.clamp(-_maxMercatorLat, _maxMercatorLat);
    final clampedLng = coord.longitude.clamp(-180.0, 180.0);
    final u = ((clampedLng + 180.0) / 360.0) * _tileSize;
    final latRad = clampedLat * math.pi / 180.0;
    final mercN = math.log(math.tan(math.pi / 4.0 + latRad / 2.0));
    final v = (0.5 - mercN / (2.0 * math.pi)) * _tileSize;
    return Offset(u, v);
  }

  /// Web Mercator 反向投影：Z=0 归一化世界像素坐标 -> WGS-84。
  static LatLng unprojectFromWorldZ0(Offset worldZ0) {
    final clampedU = worldZ0.dx.clamp(0.0, _tileSize);
    final clampedV = worldZ0.dy.clamp(0.0, _tileSize);
    final lng = (clampedU / _tileSize) * 360.0 - 180.0;
    final n = math.pi * (1.0 - (2.0 * clampedV) / _tileSize);
    final latRad = 2.0 * (math.atan(math.exp(n)) - math.pi / 4.0);
    final lat = (latRad * 180.0 / math.pi).clamp(
      -_maxMercatorLat,
      _maxMercatorLat,
    );
    return LatLng(lat, lng);
  }

  /// 将地理点在给定相机状态下投影为视图局部屏幕像素坐标。
  static Offset projectToScreen({
    required LatLng point,
    required LatLng cameraCenter,
    required double zoom,
    required Size viewportSize,
  }) {
    final p = projectToWorldZ0(point);
    final c = projectToWorldZ0(cameraCenter);
    final scale = math.pow(2.0, zoom).toDouble();
    return Offset(
      viewportSize.width * 0.5 + (p.dx - c.dx) * scale,
      viewportSize.height * 0.5 + (p.dy - c.dy) * scale,
    );
  }

  /// 评估外部起点（如当前用户位置）与主体路线节点集的跨度失衡程度。
  static MapRouteFocusEvaluation evaluateFocus({
    required LatLng? approachOrigin,
    required List<LatLng> primaryNodes,
    double singleTargetToggleDistanceMeters = 3000.0,
  }) {
    if (approachOrigin == null || primaryNodes.isEmpty) {
      return const MapRouteFocusEvaluation(
        showFocusToggle: false,
        preferPrimaryRouteByDefault: false,
      );
    }

    final approachMeters = _approxDistanceMeters(
      approachOrigin,
      primaryNodes.first,
    );
    double primarySpanMeters = 0.0;
    for (var i = 0; i < primaryNodes.length; i++) {
      for (var j = i + 1; j < primaryNodes.length; j++) {
        final d = _approxDistanceMeters(primaryNodes[i], primaryNodes[j]);
        if (d > primarySpanMeters) primarySpanMeters = d;
      }
    }

    if (primaryNodes.length < 2 || primarySpanMeters < 50.0) {
      return MapRouteFocusEvaluation(
        showFocusToggle: approachMeters >= singleTargetToggleDistanceMeters,
        preferPrimaryRouteByDefault: false,
      );
    }

    final ratio = approachMeters / math.max(primarySpanMeters, 100.0);
    return MapRouteFocusEvaluation(
      showFocusToggle: ratio > 3.0 && approachMeters >= 1800.0,
      preferPrimaryRouteByDefault: ratio > 5.0 && approachMeters >= 3500.0,
    );
  }

  /// 统一解析主次双层场景下的焦点切换开关显隐与实际生效焦点模式。
  static MapDualLayerFocusState resolveDualLayerFocus({
    required List<LatLng> primaryNodes,
    required LatLng? approachOrigin,
    bool? userPrimaryOnlyOverride,
    double singleTargetToggleDistanceMeters = 3000.0,
    double multiNodeMinToggleDistanceMeters = 0.0,
  }) {
    final evaluation = evaluateFocus(
      approachOrigin: approachOrigin,
      primaryNodes: primaryNodes,
      singleTargetToggleDistanceMeters: singleTargetToggleDistanceMeters,
    );
    final bool showFocusToggle;
    if (approachOrigin == null || primaryNodes.isEmpty) {
      showFocusToggle = false;
    } else if (primaryNodes.length >= 2) {
      showFocusToggle = evaluation.showFocusToggle ||
          _approxDistanceMeters(approachOrigin, primaryNodes.first) >=
              multiNodeMinToggleDistanceMeters;
    } else {
      showFocusToggle = evaluation.showFocusToggle;
    }
    final effectivePrimaryOnly = showFocusToggle
        ? (userPrimaryOnlyOverride ?? evaluation.preferPrimaryRouteByDefault)
        : false;
    return MapDualLayerFocusState(
      evaluation: evaluation,
      showFocusToggle: showFocusToggle,
      effectivePrimaryOnly: effectivePrimaryOnly,
    );
  }

  /// 主次双层场景一键构图：自动评估全览/主体焦点态、拼装悬浮按钮与胶囊障碍盒并求解最优视角。
  static MapDualLayerFramingResult composeDualLayer({
    required MapDualLayerScene scene,
    required Size viewportSize,
    double topObstruction = 0.0,
    double bottomObstruction = 0.0,
    double leftObstruction = 0.0,
    double rightObstruction = 0.0,
    double rightToolbarBottomOffset = 0.0,
    int rightToolbarButtonCount = 0,
    double rightToolbarButtonSize = 44.0,
    double? focusToggleBottomOffset,
    double focusToggleWidth = 152.0,
    double focusToggleHeight = 40.0,
    List<Rect> extraObstacles = const [],
    bool? userPrimaryOnlyOverride,
    double minStageHeight = 120.0,
    double minStageWidth = 120.0,
    double minContextSpanMeters = 250.0,
  }) {
    final focusState = resolveDualLayerFocus(
      primaryNodes: scene.primaryNodes,
      approachOrigin: scene.approachOrigin,
      userPrimaryOnlyOverride: userPrimaryOnlyOverride,
      singleTargetToggleDistanceMeters: scene.singleTargetToggleDistanceMeters,
      multiNodeMinToggleDistanceMeters: scene.multiNodeMinToggleDistanceMeters,
    );
    final effectivePrimaryOnly = focusState.effectivePrimaryOnly;

    final markers = <MapFramingMarker>[
      ...scene.primaryMarkers,
      if (!effectivePrimaryOnly && scene.approachMarker != null)
        scene.approachMarker!,
    ];
    final polylines = <MapFramingPolyline>[
      ...scene.primaryPolylines,
      if (!effectivePrimaryOnly) ...scene.approachPolylines,
    ];

    final clampedLeftObs = math.max(0.0, leftObstruction);
    final clampedRightObs = math.max(0.0, rightObstruction);
    final usableWidth = viewportSize.width - clampedLeftObs - clampedRightObs;

    final obstacles = <Rect>[...extraObstacles];
    if (rightToolbarButtonCount > 0 &&
        usableWidth > 80.0 &&
        viewportSize.height > 80.0) {
      final toolbarHeight = rightToolbarButtonCount * rightToolbarButtonSize +
          (rightToolbarButtonCount - 1) * 10.0;
      final fabTop =
          viewportSize.height - rightToolbarBottomOffset - toolbarHeight;
      final fabLeft = viewportSize.width -
          clampedRightObs -
          14.0 -
          rightToolbarButtonSize;
      obstacles.add(
        Rect.fromLTWH(fabLeft, fabTop, rightToolbarButtonSize, toolbarHeight),
      );
    }

    if (focusState.showFocusToggle &&
        focusToggleWidth > 0.0 &&
        focusToggleHeight > 0.0 &&
        usableWidth > (focusToggleWidth + 28.0) &&
        viewportSize.height > 80.0) {
      final pillBottom = focusToggleBottomOffset ?? rightToolbarBottomOffset;
      final pillTop = viewportSize.height - pillBottom - focusToggleHeight;
      obstacles.add(
        Rect.fromLTWH(
          clampedLeftObs + 14.0,
          pillTop,
          focusToggleWidth,
          focusToggleHeight,
        ),
      );
    }

    final solution = solve(
      viewportSize: viewportSize,
      topObstruction: topObstruction,
      bottomObstruction: bottomObstruction,
      leftObstruction: clampedLeftObs,
      rightObstruction: clampedRightObs,
      polylines: polylines,
      markers: markers,
      obstacles: obstacles,
      minStageHeight: minStageHeight,
      minStageWidth: minStageWidth,
      minContextSpanMeters: minContextSpanMeters,
    );

    return MapDualLayerFramingResult(
      solution: solution,
      evaluation: focusState.evaluation,
      showFocusToggle: focusState.showFocusToggle,
      effectivePrimaryOnly: effectivePrimaryOnly,
    );
  }

  /// 求解最优 `(targetCenter, targetZoom)`。
  static MapFramingSolution? solve({
    required Size viewportSize,
    double topObstruction = 0.0,
    double bottomObstruction = 0.0,
    double leftObstruction = 0.0,
    double rightObstruction = 0.0,
    List<MapFramingPolyline> polylines = const [],
    List<MapFramingMarker> markers = const [],
    List<Rect> obstacles = const [],
    double minStageHeight = 120.0,
    double minStageWidth = 120.0,
    double minContextSpanMeters = 250.0,
    double minZoom = 3.0,
    double maxZoomLimit = 17.6,
  }) {
    final w = viewportSize.width;
    final h = viewportSize.height;
    if (!w.isFinite || !h.isFinite || w <= 64.0 || h <= 64.0) {
      return null;
    }

    final clampedTop = topObstruction.clamp(0.0, h);
    final clampedBottom = bottomObstruction.clamp(0.0, h);
    final clampedLeft = leftObstruction.clamp(0.0, w);
    final clampedRight = rightObstruction.clamp(0.0, w);
    final stageWidth = w - clampedLeft - clampedRight;
    final stageHeight = h - clampedTop - clampedBottom;
    if (stageHeight < minStageHeight || stageWidth < minStageWidth) {
      return null;
    }

    final scene = _PreprojectedScene.build(
      polylines: polylines,
      markers: markers,
    );
    if (scene == null) return null;

    final shortSide = math.min(stageWidth, stageHeight);
    final hMargin = (stageWidth * 0.075).clamp(16.0, 56.0);
    final vMargin = (shortSide * 0.085).clamp(16.0, 44.0);

    final baseSafeRect = Rect.fromLTRB(
      clampedLeft + hMargin,
      clampedTop + vMargin,
      w - clampedRight - hMargin,
      h - clampedBottom - vMargin,
    );
    if (baseSafeRect.width <= 24.0 || baseSafeRect.height <= 24.0) {
      return null;
    }

    // 仅在净舞台纵向空间充裕时施加温和光学上偏；高抽屉/矮窗保持严格几何居中，严防顶标点贴近状态栏
    final applyOpticalBias =
        stageHeight >= 320.0 && clampedBottom > clampedTop + 20.0;
    final baseAttempt = _solveWithinSafeRect(
      scene: scene,
      viewportSize: viewportSize,
      safeRect: baseSafeRect,
      applyOpticalBias: applyOpticalBias,
      minContextSpanMeters: minContextSpanMeters,
      minZoom: minZoom,
      maxZoomLimit: maxZoomLimit,
    );

    final activeObstacles = obstacles
        .where((r) => !r.isEmpty && r.overlaps(baseSafeRect))
        .toList(growable: false);
    if (activeObstacles.isEmpty) {
      return baseAttempt.toSolution(avoidedObstacle: false);
    }

    if (!_intersectsAnyObstacle(
      scene: scene,
      obstacles: activeObstacles,
      cameraCenterZ0: baseAttempt.cameraCenterZ0,
      zoom: baseAttempt.zoom,
      viewportSize: viewportSize,
    )) {
      return baseAttempt.toSolution(avoidedObstacle: false);
    }

    // 1. 优先尝试在当前 Z* 的安全余量 [-slackX, +slackX] × [-slackY, +slackY] 内零损平移逃逸
    final escapedCenterZ0 = _tryZeroLossSlackEscape(
      scene: scene,
      attempt: baseAttempt,
      obstacles: activeObstacles,
      viewportSize: viewportSize,
    );
    if (escapedCenterZ0 != null) {
      return MapFramingSolution(
        targetCenter: unprojectFromWorldZ0(escapedCenterZ0),
        targetZoom: baseAttempt.zoom,
        safeContentRect: baseSafeRect,
        avoidedObstacle: true,
      );
    }

    // 2. 余量不足以平移逃逸时：按障碍所在方位生成单边与多障碍联合收缩候选框重解，取无碰撞且 zoom 最高的解
    const clearance = 8.0;
    final candidateRects = <Rect>[];
    void addCandidate(Rect rect) {
      if (rect.width < 36.0 || rect.height < 36.0) return;
      if (!candidateRects.contains(rect)) {
        candidateRects.add(rect);
      }
    }

    double jointLeft = baseSafeRect.left;
    double jointRight = baseSafeRect.right;
    double jointTop = baseSafeRect.top;
    double jointBottom = baseSafeRect.bottom;

    for (final obs in activeObstacles) {
      if (obs.center.dx >= baseSafeRect.center.dx) {
        final r = math.min(baseSafeRect.right, obs.left - clearance);
        jointRight = math.min(jointRight, r);
        addCandidate(
          Rect.fromLTRB(baseSafeRect.left, baseSafeRect.top, r, baseSafeRect.bottom),
        );
      } else {
        final l = math.max(baseSafeRect.left, obs.right + clearance);
        jointLeft = math.max(jointLeft, l);
        addCandidate(
          Rect.fromLTRB(l, baseSafeRect.top, baseSafeRect.right, baseSafeRect.bottom),
        );
      }

      if (obs.center.dy >= baseSafeRect.center.dy) {
        final b = math.min(baseSafeRect.bottom, obs.top - clearance);
        jointBottom = math.min(jointBottom, b);
        addCandidate(
          Rect.fromLTRB(baseSafeRect.left, baseSafeRect.top, baseSafeRect.right, b),
        );
      } else {
        final t = math.max(baseSafeRect.top, obs.bottom + clearance);
        jointTop = math.max(jointTop, t);
        addCandidate(
          Rect.fromLTRB(baseSafeRect.left, t, baseSafeRect.right, baseSafeRect.bottom),
        );
      }
    }

    if (activeObstacles.length > 1) {
      // 联合收缩：解决左右双障碍（左下胶囊 + 右侧工具栏）或顶底组合障碍同时碰撞时单边裁切无解的问题
      addCandidate(
        Rect.fromLTRB(jointLeft, baseSafeRect.top, jointRight, baseSafeRect.bottom),
      );
      addCandidate(
        Rect.fromLTRB(baseSafeRect.left, jointTop, baseSafeRect.right, jointBottom),
      );
      addCandidate(
        Rect.fromLTRB(jointLeft, baseSafeRect.top, jointRight, jointBottom),
      );
      addCandidate(
        Rect.fromLTRB(jointLeft, jointTop, jointRight, baseSafeRect.bottom),
      );
      addCandidate(
        Rect.fromLTRB(jointLeft, jointTop, jointRight, jointBottom),
      );
    }

    _InternalSolveAttempt? bestClean;
    _InternalSolveAttempt? bestFallback;
    for (final rect in candidateRects) {
      final attempt = _solveWithinSafeRect(
        scene: scene,
        viewportSize: viewportSize,
        safeRect: rect,
        applyOpticalBias: applyOpticalBias && rect.bottom == baseSafeRect.bottom,
        minContextSpanMeters: minContextSpanMeters,
        minZoom: minZoom,
        maxZoomLimit: maxZoomLimit,
      );
      if (bestFallback == null || attempt.zoom > bestFallback.zoom) {
        bestFallback = attempt;
      }
      final hit = _intersectsAnyObstacle(
        scene: scene,
        obstacles: activeObstacles,
        cameraCenterZ0: attempt.cameraCenterZ0,
        zoom: attempt.zoom,
        viewportSize: viewportSize,
      );
      if (!hit && (bestClean == null || attempt.zoom > bestClean.zoom)) {
        bestClean = attempt;
      }
    }

    if (bestClean != null) {
      return bestClean.toSolution(avoidedObstacle: true);
    }
    if (bestFallback != null) {
      return bestFallback.toSolution(avoidedObstacle: true);
    }
    return baseAttempt.toSolution(avoidedObstacle: false);
  }

  static bool _intersectsAnyObstacle({
    required _PreprojectedScene scene,
    required List<Rect> obstacles,
    required Offset cameraCenterZ0,
    required double zoom,
    required Size viewportSize,
  }) {
    for (final obs in obstacles) {
      if (scene.intersectsScreenRect(
        targetRect: obs,
        cameraCenterZ0: cameraCenterZ0,
        zoom: zoom,
        viewportSize: viewportSize,
      )) {
        return true;
      }
    }
    return false;
  }

  static _InternalSolveAttempt _solveWithinSafeRect({
    required _PreprojectedScene scene,
    required Size viewportSize,
    required Rect safeRect,
    required bool applyOpticalBias,
    required double minContextSpanMeters,
    required double minZoom,
    required double maxZoomLimit,
  }) {
    final cosLat = math
        .cos(scene.meanLatitude * math.pi / 180.0)
        .clamp(0.15, 1.0);
    final primarySafeSpan = math.max(safeRect.width, safeRect.height);
    final contextCapZoom =
        math.log(
          (_earthCircumferenceMeters * cosLat * primarySafeSpan) /
              (_tileSize * math.max(minContextSpanMeters, 40.0)),
        ) /
        math.ln2;
    final effectiveMaxZoom = contextCapZoom.clamp(minZoom, maxZoomLimit);

    double low = minZoom;
    double high = effectiveMaxZoom;
    for (var iter = 0; iter < 20; iter++) {
      final mid = (low + high) * 0.5;
      final env = scene.computeScaledEnvelope(math.pow(2.0, mid).toDouble());
      if (env.width <= safeRect.width && env.height <= safeRect.height) {
        low = mid;
      } else {
        high = mid;
      }
    }

    final solvedZoom = low;
    final scale = math.pow(2.0, solvedZoom).toDouble();
    final env = scene.computeScaledEnvelope(scale);

    final slackX = math.max(0.0, (safeRect.width - env.width) * 0.5);
    final slackY = math.max(0.0, (safeRect.height - env.height) * 0.5);

    final envMidX = (env.left + env.right) * 0.5;
    final envMidY = (env.top + env.bottom) * 0.5;
    final massAtScale = scene.computeVisualMassAtScale(scale);

    final safeMidX = safeRect.center.dx;
    final safeMidY = safeRect.center.dy;
    final focalX = safeMidX;
    final focalY = applyOpticalBias
        ? safeMidY - safeRect.height * _opticalUpwardBiasRatio
        : safeMidY;

    final idealShiftX = (focalX - safeMidX) - (massAtScale.dx - envMidX);
    final idealShiftY = (focalY - safeMidY) - (massAtScale.dy - envMidY);
    final appliedShiftX = idealShiftX.clamp(-slackX, slackX);
    final appliedShiftY = idealShiftY.clamp(-slackY, slackY);

    final baseCenterScaledX = envMidX + (viewportSize.width * 0.5 - safeMidX);
    final baseCenterScaledY = envMidY + (viewportSize.height * 0.5 - safeMidY);

    final finalCenterZ0 = Offset(
      (baseCenterScaledX - appliedShiftX) / scale,
      (baseCenterScaledY - appliedShiftY) / scale,
    );

    return _InternalSolveAttempt(
      zoom: solvedZoom,
      scale: scale,
      safeRect: safeRect,
      baseCenterScaled: Offset(baseCenterScaledX, baseCenterScaledY),
      appliedShift: Offset(appliedShiftX, appliedShiftY),
      slackX: slackX,
      slackY: slackY,
      cameraCenterZ0: finalCenterZ0,
    );
  }

  static Offset? _tryZeroLossSlackEscape({
    required _PreprojectedScene scene,
    required _InternalSolveAttempt attempt,
    required List<Rect> obstacles,
    required Size viewportSize,
  }) {
    const pad = 6.0;
    double needLeft = 0.0;
    double needRight = 0.0;
    double needUp = 0.0;
    double needDown = 0.0;

    for (final obs in obstacles) {
      for (final item in scene.collisionItems) {
        final rect = item.toScreenRect(
          cameraCenterZ0: attempt.cameraCenterZ0,
          scale: attempt.scale,
          viewportSize: viewportSize,
        );
        if (!rect.overlaps(obs)) continue;
        needLeft = math.max(needLeft, (rect.right + pad) - obs.left);
        needRight = math.max(needRight, (obs.right + pad) - rect.left);
        needUp = math.max(needUp, (rect.bottom + pad) - obs.top);
        needDown = math.max(needDown, (obs.bottom + pad) - rect.top);
      }

      for (final seg in scene.segments) {
        final escape = seg.computeEscapeNeeds(
          obstacle: obs,
          cameraCenterZ0: attempt.cameraCenterZ0,
          scale: attempt.scale,
          viewportSize: viewportSize,
          pad: pad,
        );
        if (escape == null) continue;
        needLeft = math.max(needLeft, escape.left);
        needRight = math.max(needRight, escape.right);
        needUp = math.max(needUp, escape.up);
        needDown = math.max(needDown, escape.down);
      }
    }

    final candidates = <({Offset shift, double cost})>[];

    void tryCandidate(double dx, double dy, double cost) {
      if (cost <= 0) return;
      final nextX = attempt.appliedShift.dx + dx;
      final nextY = attempt.appliedShift.dy + dy;
      if (nextX < -attempt.slackX - 1e-6 || nextX > attempt.slackX + 1e-6) {
        return;
      }
      if (nextY < -attempt.slackY - 1e-6 || nextY > attempt.slackY + 1e-6) {
        return;
      }
      final clamped = Offset(
        nextX.clamp(-attempt.slackX, attempt.slackX),
        nextY.clamp(-attempt.slackY, attempt.slackY),
      );
      final centerZ0 = attempt.centerZ0ForShift(clamped);
      if (!_intersectsAnyObstacle(
        scene: scene,
        obstacles: obstacles,
        cameraCenterZ0: centerZ0,
        zoom: attempt.zoom,
        viewportSize: viewportSize,
      )) {
        candidates.add((shift: clamped, cost: cost));
      }
    }

    tryCandidate(-needLeft, 0.0, needLeft);
    tryCandidate(needRight, 0.0, needRight);
    tryCandidate(0.0, -needUp, needUp);
    tryCandidate(0.0, needDown, needDown);

    if (candidates.isEmpty) return null;
    candidates.sort((a, b) => a.cost.compareTo(b.cost));
    return attempt.centerZ0ForShift(candidates.first.shift);
  }

  static double _approxDistanceMeters(LatLng a, LatLng b) {
    const earthRadius = 6371000.0;
    final dLat = (b.latitude - a.latitude) * math.pi / 180.0;
    final dLng = (b.longitude - a.longitude) * math.pi / 180.0;
    final meanLat = (a.latitude + b.latitude) * 0.5 * math.pi / 180.0;
    final x = dLng * math.cos(meanLat);
    return math.sqrt(x * x + dLat * dLat) * earthRadius;
  }
}

class _HullPrimitive {
  final double u;
  final double v;
  final double padL;
  final double padR;
  final double padT;
  final double padB;

  const _HullPrimitive({
    required this.u,
    required this.v,
    required this.padL,
    required this.padR,
    required this.padT,
    required this.padB,
  });

  Rect toScreenRect({
    required Offset cameraCenterZ0,
    required double scale,
    required Size viewportSize,
  }) {
    final sx = viewportSize.width * 0.5 + (u - cameraCenterZ0.dx) * scale;
    final sy = viewportSize.height * 0.5 + (v - cameraCenterZ0.dy) * scale;
    return Rect.fromLTRB(sx - padL, sy - padT, sx + padR, sy + padB);
  }
}

class _PolylineSegmentZ0 {
  final Offset a;
  final Offset b;
  final double halfStroke;

  const _PolylineSegmentZ0({
    required this.a,
    required this.b,
    required this.halfStroke,
  });

  bool intersectsScreenRect({
    required Rect target,
    required Offset cameraCenterZ0,
    required double scale,
    required Size viewportSize,
  }) {
    final halfW = viewportSize.width * 0.5;
    final halfH = viewportSize.height * 0.5;
    final p0 = Offset(
      halfW + (a.dx - cameraCenterZ0.dx) * scale,
      halfH + (a.dy - cameraCenterZ0.dy) * scale,
    );
    final p1 = Offset(
      halfW + (b.dx - cameraCenterZ0.dx) * scale,
      halfH + (b.dy - cameraCenterZ0.dy) * scale,
    );
    return _segmentIntersectsRect(p0, p1, target.inflate(halfStroke));
  }

  /// 计算当线段穿透 [obstacle] 时，沿四向纯平移完全脱离该障碍所需的最小像素位移。
  ///
  /// 水平平移不改变 `y`，因此将线段裁剪到障碍水平带 `[obs.top - halfStroke, obs.bottom + halfStroke]`
  /// 得到的 `x` 跨度决定了完全避让的精确水平位移；垂直方向同理。
  ({double left, double right, double up, double down})? computeEscapeNeeds({
    required Rect obstacle,
    required Offset cameraCenterZ0,
    required double scale,
    required Size viewportSize,
    required double pad,
  }) {
    final halfW = viewportSize.width * 0.5;
    final halfH = viewportSize.height * 0.5;
    final p0 = Offset(
      halfW + (a.dx - cameraCenterZ0.dx) * scale,
      halfH + (a.dy - cameraCenterZ0.dy) * scale,
    );
    final p1 = Offset(
      halfW + (b.dx - cameraCenterZ0.dx) * scale,
      halfH + (b.dy - cameraCenterZ0.dy) * scale,
    );
    final inflated = obstacle.inflate(halfStroke);
    if (!_segmentIntersectsRect(p0, p1, inflated)) {
      return null;
    }

    final hBand = _clipToRange(p0.dy, p1.dy, inflated.top, inflated.bottom);
    final vBand = _clipToRange(p0.dx, p1.dx, inflated.left, inflated.right);

    double left = 0.0;
    double right = 0.0;
    if (hBand != null) {
      final x0 = p0.dx + (p1.dx - p0.dx) * hBand.$1;
      final x1 = p0.dx + (p1.dx - p0.dx) * hBand.$2;
      final bandMinX = math.min(x0, x1) - halfStroke;
      final bandMaxX = math.max(x0, x1) + halfStroke;
      left = math.max(0.0, (bandMaxX + pad) - obstacle.left);
      right = math.max(0.0, (obstacle.right + pad) - bandMinX);
    }

    double up = 0.0;
    double down = 0.0;
    if (vBand != null) {
      final y0 = p0.dy + (p1.dy - p0.dy) * vBand.$1;
      final y1 = p0.dy + (p1.dy - p0.dy) * vBand.$2;
      final bandMinY = math.min(y0, y1) - halfStroke;
      final bandMaxY = math.max(y0, y1) + halfStroke;
      up = math.max(0.0, (bandMaxY + pad) - obstacle.top);
      down = math.max(0.0, (obstacle.bottom + pad) - bandMinY);
    }

    return (left: left, right: right, up: up, down: down);
  }

  static (double, double)? _clipToRange(
    double v0,
    double v1,
    double minVal,
    double maxVal,
  ) {
    final dv = v1 - v0;
    if (dv.abs() < 1e-9) {
      if (v0 < minVal || v0 > maxVal) return null;
      return (0.0, 1.0);
    }
    var t0 = (minVal - v0) / dv;
    var t1 = (maxVal - v0) / dv;
    if (t0 > t1) {
      final tmp = t0;
      t0 = t1;
      t1 = tmp;
    }
    final clampedStart = math.max(0.0, t0);
    final clampedEnd = math.min(1.0, t1);
    if (clampedStart > clampedEnd) return null;
    return (clampedStart, clampedEnd);
  }

  static bool _segmentIntersectsRect(Offset p0, Offset p1, Rect r) {
    if (r.contains(p0) || r.contains(p1)) return true;
    final minX = math.min(p0.dx, p1.dx);
    final maxX = math.max(p0.dx, p1.dx);
    final minY = math.min(p0.dy, p1.dy);
    final maxY = math.max(p0.dy, p1.dy);
    if (maxX < r.left || minX > r.right || maxY < r.top || minY > r.bottom) {
      return false;
    }

    final dx = p1.dx - p0.dx;
    final dy = p1.dy - p0.dy;
    double t0 = 0.0;
    double t1 = 1.0;

    bool clip(double p, double q) {
      if (p.abs() < 1e-9) return q >= 0.0;
      final t = q / p;
      if (p < 0.0) {
        if (t > t1) return false;
        if (t > t0) t0 = t;
      } else {
        if (t < t0) return false;
        if (t < t1) t1 = t;
      }
      return true;
    }

    return clip(-dx, p0.dx - r.left) &&
        clip(dx, r.right - p0.dx) &&
        clip(-dy, p0.dy - r.top) &&
        clip(dy, r.bottom - p0.dy);
  }
}

class _PreprojectedScene {
  final List<_HullPrimitive> binarySearchHull;
  final List<_HullPrimitive> collisionItems;
  final List<_PolylineSegmentZ0> segments;
  final Offset weightedWorldCentroidZ0;
  final Offset weightedPixelBodyBias;
  final double meanLatitude;

  const _PreprojectedScene({
    required this.binarySearchHull,
    required this.collisionItems,
    required this.segments,
    required this.weightedWorldCentroidZ0,
    required this.weightedPixelBodyBias,
    required this.meanLatitude,
  });

  static _PreprojectedScene? build({
    required List<MapFramingPolyline> polylines,
    required List<MapFramingMarker> markers,
  }) {
    final binaryHull = <_HullPrimitive>[];
    final collisionItems = <_HullPrimitive>[];
    final segments = <_PolylineSegmentZ0>[];

    double latSum = 0.0;
    int latCount = 0;

    double polyWeightSum = 0.0;
    double polyWeightedU = 0.0;
    double polyWeightedV = 0.0;

    for (final poly in polylines) {
      if (poly.points.isEmpty) continue;
      final halfStroke = math.max(1.0, poly.strokeWidth * 0.5);
      double minU = double.infinity;
      double maxU = -double.infinity;
      double minV = double.infinity;
      double maxV = -double.infinity;

      double thisArcLen = 0.0;
      double thisArcU = 0.0;
      double thisArcV = 0.0;

      Offset? prevZ0;
      for (final pt in poly.points) {
        if (!pt.latitude.isFinite || !pt.longitude.isFinite) continue;
        latSum += pt.latitude;
        latCount++;

        final z0 = MapCameraFramingSolver.projectToWorldZ0(pt);
        if (z0.dx < minU) minU = z0.dx;
        if (z0.dx > maxU) maxU = z0.dx;
        if (z0.dy < minV) minV = z0.dy;
        if (z0.dy > maxV) maxV = z0.dy;

        collisionItems.add(
          _HullPrimitive(
            u: z0.dx,
            v: z0.dy,
            padL: halfStroke,
            padR: halfStroke,
            padT: halfStroke,
            padB: halfStroke,
          ),
        );

        if (prevZ0 != null) {
          final segLen = (z0 - prevZ0).distance;
          if (segLen > 1e-12) {
            thisArcLen += segLen;
            thisArcU += (prevZ0.dx + z0.dx) * 0.5 * segLen;
            thisArcV += (prevZ0.dy + z0.dy) * 0.5 * segLen;
            segments.add(
              _PolylineSegmentZ0(a: prevZ0, b: z0, halfStroke: halfStroke),
            );
          }
        }
        prevZ0 = z0;
      }

      if (minU.isFinite) {
        binaryHull.add(
          _HullPrimitive(
            u: minU,
            v: minV,
            padL: halfStroke,
            padR: halfStroke,
            padT: halfStroke,
            padB: halfStroke,
          ),
        );
        if (maxU > minU || maxV > minV) {
          binaryHull.add(
            _HullPrimitive(
              u: maxU,
              v: maxV,
              padL: halfStroke,
              padR: halfStroke,
              padT: halfStroke,
              padB: halfStroke,
            ),
          );
        }

        final w = math.max(0.05, poly.salienceWeight);
        if (thisArcLen > 1e-12) {
          polyWeightedU += (thisArcU / thisArcLen) * w;
          polyWeightedV += (thisArcV / thisArcLen) * w;
          polyWeightSum += w;
        } else {
          polyWeightedU += ((minU + maxU) * 0.5) * w;
          polyWeightedV += ((minV + maxV) * 0.5) * w;
          polyWeightSum += w;
        }
      }
    }

    double markerWeightSum = 0.0;
    double markerWeightedU = 0.0;
    double markerWeightedV = 0.0;
    double markerBiasX = 0.0;
    double markerBiasY = 0.0;

    for (final m in markers) {
      if (!m.position.latitude.isFinite || !m.position.longitude.isFinite) {
        continue;
      }
      latSum += m.position.latitude;
      latCount++;

      final z0 = MapCameraFramingSolver.projectToWorldZ0(m.position);
      final padL = math.max(0.0, m.width * m.anchor.dx);
      final padR = math.max(0.0, m.width * (1.0 - m.anchor.dx));
      final padT = math.max(0.0, m.height * m.anchor.dy);
      final padB = math.max(0.0, m.height * (1.0 - m.anchor.dy));

      final prim = _HullPrimitive(
        u: z0.dx,
        v: z0.dy,
        padL: padL,
        padR: padR,
        padT: padT,
        padB: padB,
      );
      binaryHull.add(prim);
      collisionItems.add(prim);

      final w = math.max(0.05, m.salienceWeight);
      markerWeightedU += z0.dx * w;
      markerWeightedV += z0.dy * w;
      markerBiasX += ((padR - padL) * 0.5) * w;
      markerBiasY += ((padB - padT) * 0.5) * w;
      markerWeightSum += w;
    }

    if (binaryHull.isEmpty || latCount == 0) return null;

    final Offset worldCentroid;
    final Offset pixelBias;
    if (polyWeightSum > 0 && markerWeightSum > 0) {
      final polyU = polyWeightedU / polyWeightSum;
      final polyV = polyWeightedV / polyWeightSum;
      final markU = markerWeightedU / markerWeightSum;
      final markV = markerWeightedV / markerWeightSum;
      worldCentroid = Offset(
        polyU * 0.72 + markU * 0.28,
        polyV * 0.72 + markV * 0.28,
      );
      pixelBias = Offset(
        (markerBiasX / markerWeightSum) * 0.28,
        (markerBiasY / markerWeightSum) * 0.28,
      );
    } else if (polyWeightSum > 0) {
      worldCentroid = Offset(
        polyWeightedU / polyWeightSum,
        polyWeightedV / polyWeightSum,
      );
      pixelBias = Offset.zero;
    } else {
      worldCentroid = Offset(
        markerWeightedU / markerWeightSum,
        markerWeightedV / markerWeightSum,
      );
      pixelBias = Offset(
        markerBiasX / markerWeightSum,
        markerBiasY / markerWeightSum,
      );
    }

    return _PreprojectedScene(
      binarySearchHull: binaryHull,
      collisionItems: collisionItems,
      segments: segments,
      weightedWorldCentroidZ0: worldCentroid,
      weightedPixelBodyBias: pixelBias,
      meanLatitude: latSum / latCount,
    );
  }

  Rect computeScaledEnvelope(double scale) {
    double minX = double.infinity;
    double maxX = -double.infinity;
    double minY = double.infinity;
    double maxY = -double.infinity;

    for (final p in binarySearchHull) {
      final sx = p.u * scale;
      final sy = p.v * scale;
      if (sx - p.padL < minX) minX = sx - p.padL;
      if (sx + p.padR > maxX) maxX = sx + p.padR;
      if (sy - p.padT < minY) minY = sy - p.padT;
      if (sy + p.padB > maxY) maxY = sy + p.padB;
    }
    return Rect.fromLTRB(minX, minY, maxX, maxY);
  }

  Offset computeVisualMassAtScale(double scale) {
    return Offset(
      weightedWorldCentroidZ0.dx * scale + weightedPixelBodyBias.dx,
      weightedWorldCentroidZ0.dy * scale + weightedPixelBodyBias.dy,
    );
  }

  bool intersectsScreenRect({
    required Rect targetRect,
    required Offset cameraCenterZ0,
    required double zoom,
    required Size viewportSize,
  }) {
    final scale = math.pow(2.0, zoom).toDouble();
    for (final item in collisionItems) {
      if (item
          .toScreenRect(
            cameraCenterZ0: cameraCenterZ0,
            scale: scale,
            viewportSize: viewportSize,
          )
          .overlaps(targetRect)) {
        return true;
      }
    }
    for (final seg in segments) {
      if (seg.intersectsScreenRect(
        target: targetRect,
        cameraCenterZ0: cameraCenterZ0,
        scale: scale,
        viewportSize: viewportSize,
      )) {
        return true;
      }
    }
    return false;
  }
}

class _InternalSolveAttempt {
  final double zoom;
  final double scale;
  final Rect safeRect;
  final Offset baseCenterScaled;
  final Offset appliedShift;
  final double slackX;
  final double slackY;
  final Offset cameraCenterZ0;

  const _InternalSolveAttempt({
    required this.zoom,
    required this.scale,
    required this.safeRect,
    required this.baseCenterScaled,
    required this.appliedShift,
    required this.slackX,
    required this.slackY,
    required this.cameraCenterZ0,
  });

  Offset centerZ0ForShift(Offset shift) {
    return Offset(
      (baseCenterScaled.dx - shift.dx) / scale,
      (baseCenterScaled.dy - shift.dy) / scale,
    );
  }

  MapFramingSolution toSolution({required bool avoidedObstacle}) {
    return MapFramingSolution(
      targetCenter: MapCameraFramingSolver.unprojectFromWorldZ0(cameraCenterZ0),
      targetZoom: zoom,
      safeContentRect: safeRect,
      avoidedObstacle: avoidedObstacle,
    );
  }
}

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../adapters/map_sdk_adapter.dart';
import '../cn_universal_map_facade.dart';
import '../config/map_plugin_config.dart';
import '../types/map_capabilities.dart';
import '../types/map_types.dart';
import '../types/navigation_render_types.dart';
import '../utils/map_camera_framing_solver.dart';
import '../utils/map_viewport_bounds.dart';
import 'map_controller_backend.dart';

/// 跨端统一地图控制器。
///
/// 核心职责：
/// 1. 屏蔽底层引擎差异（Apple MapKit / flutter_map / 未来商业矢量 SDK）。
/// 2. 解决原生 `PlatformView` 异步创建竞态：在底层后端尚未 `attachBackend` 前，
///    将最新的相机控制指令暂存在单槽缓冲队列中，待原生通道就绪瞬间自动重放，
///    确保首帧 `addPostFrameCallback` 中的 `moveCamera` / `fitBounds` 绝不静默丢失。
/// 3. 直接实现 [NavMapRenderer] 高频导航原子渲染契约，使用进程级 `static` 单调递增水位，
///    与常规 `_pendingCameraCommand` 物理隔离。
class UniversalMapController implements NavMapRenderer {
  /// 进程级全局单调递增序列（兼容偏航重算及 `didUpdateWidget` 控制器热替换，永不回退）。
  static int _nextGlobalFrameSeq = 0;
  static int _nextGlobalFollowToken = 0;

  MapControllerBackend? _backend;
  bool _isDisposed = false;

  /// 仅保留最新一条未执行的常规相机指令（避免首帧连续触发堆积旧位移）。
  Future<void> Function(MapControllerBackend backend)? _pendingCameraCommand;
  Completer<void>? _pendingCommandCompleter;

  /// 与 `_pendingCameraCommand` 物理隔离的未挂载态最新导航帧快照。
  NavigationFrameUpdate? _pendingNavigationFrame;

  /// 用户手势接管锁（用户主动拖放地图后置 true，防止抽屉停稳/接口刷新强抢镜头）。
  bool _hasUserMovedCamera = false;

  /// 主次双层焦点模式的用户手动覆盖值（`true` 仅主体、`false` 全览、`null` 自动）。
  bool? _focusPrimaryOnlyOverride;

  /// 最近一次编程式相机调度时间戳（用于过滤动画期间平台层回传的伪手势）。
  DateTime? _lastProgrammaticMoveAt;

  final StreamController<int> _takeoverController =
      StreamController<int>.broadcast();

  late final ValueNotifier<MapCapabilities> _capabilitiesNotifier =
      ValueNotifier<MapCapabilities>(_resolveUnattachedCapabilities());

  static MapCapabilities _resolveUnattachedCapabilities() {
    final config = CnUniversalMap.config;
    if (!kIsWeb &&
        !MapSDKFactory.isRunningInTestEnvironment() &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        config.enginePreference != MapEnginePreference.tileOnly) {
      return MapCapabilities.appleMapKit;
    }
    return MapCapabilities.tileEngine(
      supportsSatellite: config.defaultTileSource?.supportsSatellite ?? false,
    );
  }

  /// 控制器是否已绑定到底层活跃引擎。
  bool get isAttached => _backend != null && !_isDisposed;

  /// 当前运行引擎能力快照（未绑定前按平台与全局偏好预判，绑定后与底层引擎严格同步）。
  MapCapabilities get capabilities =>
      _backend?.capabilities ?? _capabilitiesNotifier.value;

  /// 引擎能力响应式通知源（供宿主在 `attachBackend` / `detachBackend` 时自动刷新 UI 与安全区）。
  ValueListenable<MapCapabilities> get capabilitiesListenable =>
      _capabilitiesNotifier;

  /// 根据底部业务面板高度统一计算版权水印避让与悬浮控件安全底边距。
  MapBottomSafeMetrics computeBottomSafeMetrics({
    required double bottomPanelHeight,
    double? stageHeight,
    double topSafeClearance = 96.0,
    double bottomSafeInset = 0.0,
    double attributionGap = 4.0,
    double controlsGap = 10.0,
  }) =>
      capabilities.computeBottomSafeMetrics(
        bottomPanelHeight: bottomPanelHeight,
        stageHeight: stageHeight,
        topSafeClearance: topSafeClearance,
        bottomSafeInset: bottomSafeInset,
        attributionGap: attributionGap,
        controlsGap: controlsGap,
      );

  /// 计算悬浮控件在底部面板抬高逼近 [topSafeClearance] 时的安全底边距与渐隐透明度。
  MapFloatingControlLayout computeFloatingControlLayout({
    required double bottomPanelHeight,
    double? stageHeight,
    double topSafeClearance = 96.0,
    double bottomSafeInset = 0.0,
    double attributionGap = 4.0,
    double controlsGap = 10.0,
    required double controlHeight,
    double fadeRangePx = 36.0,
  }) =>
      capabilities.computeFloatingControlLayout(
        bottomPanelHeight: bottomPanelHeight,
        stageHeight: stageHeight,
        topSafeClearance: topSafeClearance,
        bottomSafeInset: bottomSafeInset,
        attributionGap: attributionGap,
        controlsGap: controlsGap,
        controlHeight: controlHeight,
        fadeRangePx: fadeRangePx,
      );

  /// 用户是否已手动移动过地图（此时不应由抽屉停稳等被动事件强抢相机）。
  bool get hasUserMovedCamera => _hasUserMovedCamera;

  /// 主次双层焦点模式的用户手动覆盖值。
  bool? get focusPrimaryOnlyOverride => _focusPrimaryOnlyOverride;

  /// 标记即将发生编程式相机移动，开启防伪手势保护窗口。
  void markProgrammaticCameraMove() {
    _lastProgrammaticMoveAt = DateTime.now();
  }

  /// 处理平台回传的相机移动事件。
  ///
  /// iOS MapKit（`hasActiveUserMapGesture`）与 Android FlutterMap（`MapEventSource`）
  /// 均已在底层精准区分真实用户手势与编程/窗口缩放移动，因此默认直接信任
  /// [CameraPosition.hasGesture]（`programmaticGuard = Duration.zero`），避免程序移图后
  /// 短时间内的真实拖拽被时间窗误吞。
  /// 若自定义适配器无法区分手势源，调用方仍可显式传入非零 [programmaticGuard]。
  void handleCameraMove(
    CameraPosition position, {
    Duration programmaticGuard = Duration.zero,
  }) {
    if (!position.hasGesture) return;
    if (programmaticGuard > Duration.zero) {
      final last = _lastProgrammaticMoveAt;
      if (last != null && DateTime.now().difference(last) < programmaticGuard) {
        return;
      }
    }
    _hasUserMovedCamera = true;
  }

  /// 解除用户手势锁（如点击定位回中或切换目标对象时调用）。
  void resetUserCameraLock() {
    _hasUserMovedCamera = false;
  }

  /// 设置用户手动切换的主次焦点覆盖状态，并同步解除手势锁以允许立即重聚焦。
  void setFocusPrimaryOnlyOverride(bool? primaryOnly) {
    _focusPrimaryOnlyOverride = primaryOnly;
    _hasUserMovedCamera = false;
  }

  /// 清空焦点覆盖与手势锁（切换新任务/新对象时调用）。
  void clearFocusOverride() {
    _focusPrimaryOnlyOverride = null;
    _hasUserMovedCamera = false;
  }

  @override
  Stream<int> get onUserCameraTakeover => _takeoverController.stream;

  @override
  int nextNavigationFrameSeq() => ++_nextGlobalFrameSeq;

  @override
  int nextNavigationFollowToken() => ++_nextGlobalFollowToken;

  void _emitTakeover(int releasedFollowToken) {
    if (!_isDisposed && !_takeoverController.isClosed) {
      _takeoverController.add(releasedFollowToken);
    }
  }

  /// 由适配器在视图初始化/PlatformView 就绪后挂载后端。
  void attachBackend(MapControllerBackend backend) {
    if (_isDisposed) {
      backend.dispose();
      return;
    }
    final prevBackend = _backend;
    if (prevBackend is NavigationControllerBackend) {
      prevBackend.bindUserCameraTakeoverCallback(null);
    }
    _backend = backend;
    _capabilitiesNotifier.value = backend.capabilities;
    if (backend is NavigationControllerBackend) {
      backend.bindUserCameraTakeoverCallback(_emitTakeover);
    }

    final pending = _pendingCameraCommand;
    final completer = _pendingCommandCompleter;
    _pendingCameraCommand = null;
    _pendingCommandCompleter = null;

    if (pending != null) {
      unawaited(
        pending(backend).then(
          (_) {
            if (completer != null && !completer.isCompleted) {
              completer.complete();
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            if (completer != null && !completer.isCompleted) {
              completer.completeError(error, stackTrace);
            }
          },
        ),
      );
    }

    final pendingNav = _pendingNavigationFrame;
    _pendingNavigationFrame = null;
    if (pendingNav != null && backend is NavigationControllerBackend) {
      unawaited(backend.syncNavigationFrame(pendingNav.asImmediate()));
    }
  }

  /// 适配器销毁时解绑自身（防止卸载旧视图误解绑新视图后端）。
  void detachBackend(MapControllerBackend backend) {
    if (identical(_backend, backend)) {
      if (backend is NavigationControllerBackend) {
        backend.bindUserCameraTakeoverCallback(null);
      }
      _backend = null;
      if (!_isDisposed) {
        _capabilitiesNotifier.value = _resolveUnattachedCapabilities();
      }
    }
  }

  @override
  Future<void> syncNavigationFrame(NavigationFrameUpdate frame) {
    if (_isDisposed) return Future<void>.value();
    final backend = _backend;
    if (backend != null) {
      if (backend is NavigationControllerBackend) {
        return backend.syncNavigationFrame(frame);
      }
      return Future<void>.value();
    }
    final existing = _pendingNavigationFrame;
    if (existing == null || frame.frameSeq > existing.frameSeq) {
      _pendingNavigationFrame = frame;
    }
    return Future<void>.value();
  }

  @override
  Future<void> clearNavigationSession({
    String? polylineId,
    bool resetPitchToZero = true,
  }) {
    if (_isDisposed) return Future<void>.value();
    final clearSeq = nextNavigationFrameSeq();
    _pendingNavigationFrame = null;
    final backend = _backend;
    if (backend is NavigationControllerBackend) {
      return backend.clearNavigationSession(
        clearSeq: clearSeq,
        polylineId: polylineId,
        resetPitchToZero: resetPitchToZero,
      );
    }
    return Future<void>.value();
  }

  /// 移动地图至目标 WGS-84 坐标，并按上下遮挡高度将目标视觉居中到可视区域正中。
  Future<void> moveCamera({
    required LatLng target,
    double? zoom,
    bool resetRotation = true,
    bool animated = true,
    double bottomOverlayHeight = 0,
    double topOverlayHeight = 0,
  }) {
    if (_isDisposed) return Future<void>.value();
    markProgrammaticCameraMove();
    final backend = _backend;
    if (backend != null) {
      return backend.moveCamera(
        target: target,
        zoom: zoom,
        resetRotation: resetRotation,
        animated: animated,
        bottomOverlayHeight: bottomOverlayHeight,
        topOverlayHeight: topOverlayHeight,
      );
    }
    return _enqueueCameraCommand(
      (b) => b.moveCamera(
        target: target,
        zoom: zoom,
        resetRotation: resetRotation,
        animated: animated,
        bottomOverlayHeight: bottomOverlayHeight,
        topOverlayHeight: topOverlayHeight,
      ),
    );
  }

  /// 自动缩放视角完整框选所有 WGS-84 点位。
  ///
  /// - 空点列表：安全忽略。
  /// - 单点列表：自动降级为 `moveCamera(target: points.first, zoom: min(15.0, maxZoom))` 并继承上下边距视觉居中。
  Future<void> fitBounds({
    required List<LatLng> points,
    EdgeInsets padding = const EdgeInsets.all(48),
    double maxZoom = 16.0,
    bool resetRotation = true,
    bool animated = true,
  }) {
    if (_isDisposed || points.isEmpty) return Future<void>.value();
    markProgrammaticCameraMove();

    if (points.length == 1) {
      return moveCamera(
        target: points.first,
        zoom: maxZoom < 15.0 ? maxZoom : 15.0,
        resetRotation: resetRotation,
        animated: animated,
        topOverlayHeight: padding.top,
        bottomOverlayHeight: padding.bottom,
      );
    }

    final snapshot = List<LatLng>.unmodifiable(points);
    final backend = _backend;
    if (backend != null) {
      return backend.fitBounds(
        points: snapshot,
        padding: padding,
        maxZoom: maxZoom,
        resetRotation: resetRotation,
        animated: animated,
      );
    }
    return _enqueueCameraCommand(
      (b) => b.fitBounds(
        points: snapshot,
        padding: padding,
        maxZoom: maxZoom,
        resetRotation: resetRotation,
        animated: animated,
      ),
    );
  }

  /// 恢复地图上北下南（0°）正北朝向。
  Future<void> resetNorth({bool animated = true}) {
    if (_isDisposed) return Future<void>.value();
    markProgrammaticCameraMove();
    final backend = _backend;
    if (backend != null) {
      return backend.resetNorth(animated: animated);
    }
    return _enqueueCameraCommand((b) => b.resetNorth(animated: animated));
  }

  /// 将相对于 `UniversalMapView` 左上角的局部逻辑坐标（dp/pt）转为 WGS-84 经纬度。
  Future<LatLng?> pointToLatLng(Offset localPoint) {
    if (_isDisposed) return Future<LatLng?>.value(null);
    final backend = _backend;
    if (backend == null) return Future<LatLng?>.value(null);
    return backend.pointToLatLng(localPoint);
  }

  /// 智能感知场景构图：自动耦合 [markers] / [weightedMarkers] 的真实像素包络、
  /// [polylines] / [weightedPolylines] 的弧长视觉质心、顶底遮挡净舞台与局部悬浮控件障碍框 [obstacles]，
  /// 一次性求解最优 `(targetCenter, targetZoom)` 并以正北、零二次偏移驱动相机。
  ///
  /// 若当前净舞台高度不足 [minStageHeight]（如底部抽屉拉至全屏阅读态），安全跳过移图并返回 `null`。
  Future<MapFramingSolution?> frameScene({
    required Size viewportSize,
    double topObstruction = 0.0,
    double bottomObstruction = 0.0,
    double leftObstruction = 0.0,
    double rightObstruction = 0.0,
    Iterable<MapPolyline> polylines = const [],
    Iterable<MapFramingPolyline>? weightedPolylines,
    Iterable<MapMarker> markers = const [],
    Iterable<MapFramingMarker>? weightedMarkers,
    List<Rect> obstacles = const [],
    double minStageHeight = 120.0,
    double minStageWidth = 120.0,
    double minContextSpanMeters = 250.0,
    bool animated = true,
  }) async {
    if (_isDisposed) return null;

    final resolvedPolylines = <MapFramingPolyline>[
      for (final p in polylines) MapFramingPolyline.fromMapPolyline(p),
      ...?weightedPolylines,
    ];
    final resolvedMarkers = <MapFramingMarker>[
      for (final m in markers) MapFramingMarker.fromMapMarker(m),
      ...?weightedMarkers,
    ];

    final solution = MapCameraFramingSolver.solve(
      viewportSize: viewportSize,
      topObstruction: topObstruction,
      bottomObstruction: bottomObstruction,
      leftObstruction: leftObstruction,
      rightObstruction: rightObstruction,
      polylines: resolvedPolylines,
      markers: resolvedMarkers,
      obstacles: obstacles,
      minStageHeight: minStageHeight,
      minStageWidth: minStageWidth,
      minContextSpanMeters: minContextSpanMeters,
    );
    if (solution == null) return null;

    await moveCamera(
      target: solution.targetCenter,
      zoom: solution.targetZoom,
      resetRotation: true,
      animated: animated,
      topOverlayHeight: 0.0,
      bottomOverlayHeight: 0.0,
    );
    return solution;
  }

  /// 主次双层场景一键智能构图：
  /// 自动联动底部面板安全区、悬浮控件退让可见性、焦点模式状态与障碍盒碰撞避让，并驱动相机就位。
  Future<MapDualLayerFramingResult?> frameDualLayerScene({
    required MapDualLayerScene scene,
    required Size viewportSize,
    double topObstruction = 0.0,
    double bottomPanelHeight = 0.0,
    double leftObstruction = 0.0,
    double rightObstruction = 0.0,
    double bottomSafeInset = 0.0,
    double? bottomMetricsTopClearance,
    int rightToolbarButtonCount = 0,
    double rightToolbarButtonSize = 44.0,
    double focusToggleWidth = 152.0,
    double focusToggleHeight = 40.0,
    List<Rect> extraObstacles = const [],
    bool? useFocusPrimaryOnlyOverride,
    double minStageHeight = 120.0,
    double minStageWidth = 120.0,
    double minContextSpanMeters = 250.0,
    bool animated = true,
  }) async {
    if (_isDisposed) return null;

    final metricsTopClearance = bottomMetricsTopClearance ?? topObstruction;
    final bottomMetrics = computeBottomSafeMetrics(
      bottomPanelHeight: bottomPanelHeight,
      stageHeight: viewportSize.height > 0 ? viewportSize.height : null,
      topSafeClearance: metricsTopClearance,
      bottomSafeInset: bottomSafeInset,
    );
    final toolbarLayout = computeFloatingControlLayout(
      bottomPanelHeight: bottomPanelHeight,
      stageHeight: viewportSize.height > 0 ? viewportSize.height : null,
      topSafeClearance: metricsTopClearance,
      bottomSafeInset: bottomSafeInset,
      controlHeight: MapCapabilities.rightToolbarHeightForCount(
        rightToolbarButtonCount,
        buttonSize: rightToolbarButtonSize,
      ),
    );
    final pillLayout = computeFloatingControlLayout(
      bottomPanelHeight: bottomPanelHeight,
      stageHeight: viewportSize.height > 0 ? viewportSize.height : null,
      topSafeClearance: metricsTopClearance,
      bottomSafeInset: bottomSafeInset,
      controlHeight: focusToggleHeight,
    );

    final result = MapCameraFramingSolver.composeDualLayer(
      scene: scene,
      viewportSize: viewportSize,
      topObstruction: topObstruction,
      bottomObstruction: bottomMetrics.cameraBottomObstruction,
      leftObstruction: leftObstruction,
      rightObstruction: rightObstruction,
      rightToolbarBottomOffset: toolbarLayout.bottomOffset,
      rightToolbarButtonCount:
          toolbarLayout.isVisible ? rightToolbarButtonCount : 0,
      rightToolbarButtonSize: rightToolbarButtonSize,
      focusToggleBottomOffset: pillLayout.bottomOffset,
      focusToggleWidth: focusToggleWidth,
      focusToggleHeight: pillLayout.isVisible ? focusToggleHeight : 0.0,
      extraObstacles: extraObstacles,
      userPrimaryOnlyOverride:
          useFocusPrimaryOnlyOverride ?? _focusPrimaryOnlyOverride,
      minStageHeight: minStageHeight,
      minStageWidth: minStageWidth,
      minContextSpanMeters: minContextSpanMeters,
    );

    final sol = result.solution;
    if (sol != null) {
      await moveCamera(
        target: sol.targetCenter,
        zoom: sol.targetZoom,
        resetRotation: true,
        animated: animated,
        topOverlayHeight: 0.0,
        bottomOverlayHeight: 0.0,
      );
    }
    return result;
  }

  /// 读取当前屏幕可视经纬度边界（优先通过引擎真实屏幕角点反投，未挂载时自动退回 Web Mercator 估算）。
  Future<MapViewportBounds> resolveViewportBounds({
    required Size viewportSize,
    required LatLng fallbackCenter,
    required double fallbackZoom,
    double bufferRatio = 0.10,
  }) async {
    if (isAttached && viewportSize.width > 0 && viewportSize.height > 0) {
      try {
        final results = await Future.wait<LatLng?>([
          pointToLatLng(Offset.zero),
          pointToLatLng(Offset(viewportSize.width, 0)),
          pointToLatLng(Offset(0, viewportSize.height)),
          pointToLatLng(Offset(viewportSize.width, viewportSize.height)),
        ]);
        final validPoints = results
            .whereType<LatLng>()
            .where((pt) => pt.isValid)
            .toList(growable: false);
        if (validPoints.length >= 2) {
          var minLat = validPoints.first.latitude;
          var maxLat = validPoints.first.latitude;
          var minLng = validPoints.first.longitude;
          var maxLng = validPoints.first.longitude;
          for (var i = 1; i < validPoints.length; i++) {
            final pt = validPoints[i];
            if (pt.latitude < minLat) minLat = pt.latitude;
            if (pt.latitude > maxLat) maxLat = pt.latitude;
            if (pt.longitude < minLng) minLng = pt.longitude;
            if (pt.longitude > maxLng) maxLng = pt.longitude;
          }
          final raw = MapViewportBounds(
            minLat: minLat,
            maxLat: maxLat,
            minLng: minLng,
            maxLng: maxLng,
          );
          if ((raw.maxLat - raw.minLat) > 1e-5 &&
              (raw.maxLng - raw.minLng) > 1e-5) {
            return raw.expandedBy(bufferRatio);
          }
        }
      } catch (_) {
        // 退回 Web Mercator 相机估算
      }
    }
    return MapViewportBounds.estimateFromCamera(
      center: fallbackCenter,
      zoom: fallbackZoom,
      viewportSize: viewportSize,
    ).expandedBy(bufferRatio);
  }

  Future<void> _enqueueCameraCommand(
    Future<void> Function(MapControllerBackend backend) command,
  ) {
    // 若先前已有挂起指令，直接让其安全完成，避免旧调用者永久挂起。
    final previousCompleter = _pendingCommandCompleter;
    if (previousCompleter != null && !previousCompleter.isCompleted) {
      previousCompleter.complete();
    }
    final completer = Completer<void>();
    _pendingCameraCommand = command;
    _pendingCommandCompleter = completer;
    return completer.future;
  }

  /// 使用底层原生引擎执行单点实时算路（iOS `MKDirections`，WGS-84 出入参）。
  ///
  /// 非 iOS 平台、未就绪或不支持的出行方式（如骑行）返回 `null`，调用方透明回退后端算路。
  Future<Map<String, dynamic>?> calculateNativeDirections({
    required LatLng origin,
    required LatLng destination,
    String mode = 'driving',
  }) async {
    if (_isDisposed) return null;
    final backend = _backend;
    if (backend is NavigationControllerBackend &&
        backend.capabilities.supportsNativeDirections) {
      return backend.calculateNativeDirections(
        origin: origin,
        destination: destination,
        mode: mode,
      );
    }
    return null;
  }

  /// 释放控制器及关联后端。
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    final completer = _pendingCommandCompleter;
    _pendingCameraCommand = null;
    _pendingCommandCompleter = null;
    _pendingNavigationFrame = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
    final backend = _backend;
    if (backend is NavigationControllerBackend) {
      backend.bindUserCameraTakeoverCallback(null);
    }
    backend?.dispose();
    _backend = null;
    _capabilitiesNotifier.dispose();
    unawaited(_takeoverController.close());
  }
}

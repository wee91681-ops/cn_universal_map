import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../cn_universal_map_facade.dart';
import '../config/map_plugin_config.dart';
import '../types/map_types.dart';
import '../types/navigation_render_types.dart';
import 'nav_engine.dart';
import 'nav_geometry.dart';
import 'nav_models.dart';

/// 导航会话对外暴露的聚合视图模型（供宿主顶部诱导卡、底部 ETA 栏、`回到车标` 按钮按需监听）。
@immutable
class NavSessionState {
  final NavState navState;
  final bool isFollowingCamera;
  final bool isOverview;
  final bool isAppInForeground;
  final bool isReroutingInFlight;

  /// 弱网无返回或未注入重算器时自动生成的当前位置至目标途经点虚线方位引导线。
  final MapPolyline? degradedGuidePolyline;
  final double? degradedDirectDistanceMeters;
  final NavVoiceEvent? lastVoiceEvent;

  const NavSessionState({
    required this.navState,
    this.isFollowingCamera = true,
    this.isOverview = false,
    this.isAppInForeground = true,
    this.isReroutingInFlight = false,
    this.degradedGuidePolyline,
    this.degradedDirectDistanceMeters,
    this.lastVoiceEvent,
  });

  NavSessionState copyWith({
    NavState? navState,
    bool? isFollowingCamera,
    bool? isOverview,
    bool? isAppInForeground,
    bool? isReroutingInFlight,
    MapPolyline? degradedGuidePolyline,
    bool clearDegradedGuide = false,
    double? degradedDirectDistanceMeters,
    NavVoiceEvent? lastVoiceEvent,
  }) {
    return NavSessionState(
      navState: navState ?? this.navState,
      isFollowingCamera: isFollowingCamera ?? this.isFollowingCamera,
      isOverview: isOverview ?? this.isOverview,
      isAppInForeground: isAppInForeground ?? this.isAppInForeground,
      isReroutingInFlight: isReroutingInFlight ?? this.isReroutingInFlight,
      degradedGuidePolyline: clearDegradedGuide
          ? null
          : (degradedGuidePolyline ?? this.degradedGuidePolyline),
      degradedDirectDistanceMeters: clearDegradedGuide
          ? null
          : (degradedDirectDistanceMeters ?? this.degradedDirectDistanceMeters),
      lastVoiceEvent: lastVoiceEvent ?? this.lastVoiceEvent,
    );
  }
}

/// 语音播报消费回调签名（可直连 P2 `NavTtsService.speakEvent` 或宿主自定义语音队列）。
typedef NavVoiceConsumer = FutureOr<void> Function(NavVoiceEvent event);

/// 导航会话生命周期、前后台帧启停、6~8s 单飞重算与高频原子渲染编排控制器。
///
/// 严格单向数据流：
/// `Stream<NavLocation> / ingestLocation` -> `NavEngine.reduce` ->
/// ① 更新轻量 `ValueListenable<NavSessionState>`（零 `UniversalMapView` 重建）
/// ② 前台态下发 `NavMapRenderer.syncNavigationFrame`（全局单调 `frameSeq` / `followToken`）
/// ③ 派发 `onVoiceEvent` 与单飞 `NavRerouteProvider`。
class NavSessionController
    with WidgetsBindingObserver
    implements ValueListenable<NavSessionState> {
  static const String defaultDegradedGuidePolylineId =
      'cn_universal_map_degraded_guide';

  final NavMapRenderer renderer;
  final NavEngine engine;
  final NavRerouteProvider? rerouteProvider;
  final NavVoiceConsumer? onVoiceEvent;
  final ValueChanged<NavRoute>? onRouteChanged;
  final void Function(Object error, StackTrace stackTrace)? onLocationError;

  /// 偏航重算冷却窗口（默认 `7s`，处于 `6~8s` 工业防雪崩区间）。
  final Duration rerouteCooldown;

  /// 用户拖图进入自由浏览态后，无操作自动恢复跟车的超时时间（默认 `7s`；传 `null` 或 `<= Duration.zero` 关闭）。
  final Duration? autoResumeFollowDuration;

  /// 主路线在 `UniversalMapView.polylines` 中的折线 ID（用于驱动双段进度变灰）。
  String routePolylineId;
  Color passedRouteColor;
  double followZoom;
  double followTilt;
  bool enableDynamicZoom;
  double lookAheadScreenRatio;
  double topObstructionPx;
  double bottomObstructionPx;
  Duration frameInterpolationDuration;

  final bool _hasCustomPolylineId;
  final bool _observeWidgetsBinding;
  late final ValueNotifier<NavSessionState> _stateNotifier;
  StreamSubscription<int>? _takeoverSub;
  StreamSubscription<NavLocation>? _locationSub;
  Timer? _autoResumeFollowTimer;

  int _currentFollowToken = 0;
  int _rerouteRequestSeq = 0;
  DateTime? _lastRerouteAttemptTimestamp;
  NavLocation? _latestLocation;
  double? _smoothedFollowZoom;
  bool _isDisposed = false;
  bool _isSessionActive = false;

  NavSessionController({
    required NavRoute initialRoute,
    required this.renderer,
    NavEngine? engine,
    this.rerouteProvider,
    this.onVoiceEvent,
    this.onRouteChanged,
    this.onLocationError,
    this.rerouteCooldown = const Duration(seconds: 7),
    this.autoResumeFollowDuration = const Duration(seconds: 7),
    String? routePolylineId,
    this.passedRouteColor = const Color(0xFFB8C0CC),
    this.followZoom = 17.0,
    this.followTilt = 50.0,
    this.enableDynamicZoom = true,
    this.lookAheadScreenRatio = 0.20,
    this.topObstructionPx = 0.0,
    this.bottomObstructionPx = 0.0,
    this.frameInterpolationDuration = const Duration(milliseconds: 850),
    bool observeAppLifecycle = true,
  })  : engine = engine ?? NavEngine(),
        routePolylineId = routePolylineId ?? initialRoute.id,
        _hasCustomPolylineId = routePolylineId != null,
        _observeWidgetsBinding = observeAppLifecycle {
    final initNav = NavState.initial(initialRoute);
    _stateNotifier = ValueNotifier<NavSessionState>(
      NavSessionState(navState: initNav),
    );
    _takeoverSub = renderer.onUserCameraTakeover.listen(_handleUserTakeover);
    if (_observeWidgetsBinding) {
      WidgetsBinding.instance.addObserver(this);
    }
  }

  @override
  NavSessionState get value => _stateNotifier.value;

  @override
  void addListener(VoidCallback listener) =>
      _stateNotifier.addListener(listener);

  @override
  void removeListener(VoidCallback listener) =>
      _stateNotifier.removeListener(listener);

  /// 启动导航会话，可选直接绑定宿主定位流 [locationStream]。
  void start({Stream<NavLocation>? locationStream}) {
    if (_isDisposed) return;
    _cancelAutoResumeFollowTimer();
    _isSessionActive = true;
    _currentFollowToken = renderer.nextNavigationFollowToken();
    _stateNotifier.value = _stateNotifier.value.copyWith(
      isFollowingCamera: true,
      isOverview: false,
    );
    if (locationStream != null) {
      _locationSub?.cancel();
      _locationSub = locationStream.listen(
        ingestLocation,
        onError: _handleLocationError,
      );
    }
    _dispatchRenderFrame(immediate: true);
  }

  void _handleLocationError(Object error, StackTrace stackTrace) {
    if (_isDisposed) return;
    CnUniversalMap.log(
      MapLogLevel.warning,
      '[NavSessionController] 定位流异常，已拦截以保持导航会话存活',
      error,
      stackTrace,
    );
    onLocationError?.call(error, stackTrace);
  }

  /// 动态更新顶底悬浮面板遮挡高度（无需重建 `UniversalMapView`）。
  ///
  /// 当窗口尺寸本身变化但顶底遮挡高度数值未变时，传 [forceRefresh] = `true` 可立即补发一帧
  /// 导航跟车相机以按新视口高度重算前瞻偏移。
  void updateViewportObstructions({
    double? topObstructionPx,
    double? bottomObstructionPx,
    bool forceRefresh = false,
  }) {
    if (_isDisposed) return;
    var changed = false;
    if (topObstructionPx != null && this.topObstructionPx != topObstructionPx) {
      this.topObstructionPx = topObstructionPx;
      changed = true;
    }
    if (bottomObstructionPx != null &&
        this.bottomObstructionPx != bottomObstructionPx) {
      this.bottomObstructionPx = bottomObstructionPx;
      changed = true;
    }
    if ((changed || forceRefresh) &&
        _isSessionActive &&
        value.isFollowingCamera &&
        value.isAppInForeground) {
      _dispatchRenderFrame(immediate: false);
    }
  }

  /// 进入全程路线全览态（暂停自动跟车且不触发超时自动回正，供用户查看全程路线是否绕路）。
  void enterOverview() {
    if (_isDisposed) return;
    _cancelAutoResumeFollowTimer();
    _stateNotifier.value = _stateNotifier.value.copyWith(
      isFollowingCamera: false,
      isOverview: true,
    );
  }

  /// 用户拖拽地图进入自由浏览态或处于全览态后，点击「回车头」或超时自动恢复跟车视角。
  void resumeFollow({bool immediate = false}) {
    if (_isDisposed) return;
    _cancelAutoResumeFollowTimer();
    _currentFollowToken = renderer.nextNavigationFollowToken();
    _stateNotifier.value = _stateNotifier.value.copyWith(
      isFollowingCamera: true,
      isOverview: false,
    );
    if (_isSessionActive && value.isAppInForeground) {
      _dispatchRenderFrame(immediate: immediate);
    }
  }

  /// 宿主主动切换新路线（`frameSeq` 与 `followToken` 严格保持全局单调递增，永不归零）。
  void updateRoute(NavRoute newRoute, {String? newPolylineId}) {
    if (_isDisposed) return;
    _rerouteRequestSeq++;
    if (newPolylineId != null) {
      routePolylineId = newPolylineId;
    } else if (!_hasCustomPolylineId) {
      routePolylineId = newRoute.id;
    }

    var nextNav = NavState.initial(
      newRoute,
      initialHeading: value.navState.effectiveHeading,
    );
    List<NavVoiceEvent> initialVoices = const <NavVoiceEvent>[];
    final loc = _latestLocation;
    if (loc != null) {
      final stepResult = engine.reduce(nextNav, loc);
      nextNav = stepResult.state;
      initialVoices = stepResult.voiceEvents;
    }

    final latestVoice =
        initialVoices.isNotEmpty ? initialVoices.last : value.lastVoiceEvent;

    _stateNotifier.value = value.copyWith(
      navState: nextNav,
      isReroutingInFlight: false,
      clearDegradedGuide: true,
      lastVoiceEvent: latestVoice,
    );
    // 先通知宿主换路（宿主会在此回调中重置语音去重窗口），再派发新路线首帧触发的紧迫语音事件，
    // 防止重算落点恰好处于新首转弯 <40m 时因 spokenMilestoneKeys 已标记而永久吞音。
    onRouteChanged?.call(newRoute);
    if (_isDisposed) return;

    for (final voice in initialVoices) {
      _dispatchVoiceEvent(voice);
    }

    if (_isSessionActive && value.isAppInForeground) {
      _dispatchRenderFrame(immediate: true);
    }
  }

  void _dispatchVoiceEvent(NavVoiceEvent voice) {
    final consumer = onVoiceEvent;
    if (consumer == null) return;
    unawaited(
      Future<void>.sync(() => consumer(voice)).catchError(
        (Object error, StackTrace stackTrace) {
          CnUniversalMap.log(
            MapLogLevel.warning,
            '[NavSessionController] 语音事件回调异常',
            error,
            stackTrace,
          );
        },
      ),
    );
  }

  /// 喂入单帧定位样本（纯同步状态计算 + 异步无阻塞语音/重算/渲染分发）。
  void ingestLocation(NavLocation location) {
    if (_isDisposed) return;
    if (!_isSessionActive) {
      _isSessionActive = true;
      if (_currentFollowToken == 0) {
        _currentFollowToken = renderer.nextNavigationFollowToken();
      }
    }

    final isFirstLocation = _latestLocation == null;
    _latestLocation = location;

    final prevSession = _stateNotifier.value;
    final stepResult = engine.reduce(prevSession.navState, location);
    var nextNav = stepResult.state;
    var clearDegraded = false;
    MapPolyline? nextDegradedPoly = prevSession.degradedGuidePolyline;
    double? nextDegradedDist = prevSession.degradedDirectDistanceMeters;
    var reroutingInFlight = prevSession.isReroutingInFlight;

    // 若重算请求飞行途中用户自行驶回原路线，立即废止在途旧请求并清理降级虚线
    if (stepResult.didRecoverToRoute) {
      _rerouteRequestSeq++;
      reroutingInFlight = false;
      clearDegraded = true;
    }

    NavVoiceEvent? latestVoice = prevSession.lastVoiceEvent;
    for (final voice in stepResult.voiceEvents) {
      latestVoice = voice;
      _dispatchVoiceEvent(voice);
    }

    // 处理偏航重算或离线虚线方位引导更新
    final isOffRouteLike = nextNav.status == NavStatus.offRoute ||
        nextNav.status == NavStatus.rerouting ||
        nextNav.status == NavStatus.degradedDirectGuide;

    if (isOffRouteLike && !stepResult.didRecoverToRoute) {
      final canTryReroute = rerouteProvider != null &&
          !reroutingInFlight &&
          (_lastRerouteAttemptTimestamp == null ||
              location.timestamp.difference(_lastRerouteAttemptTimestamp!) >=
                  rerouteCooldown);

      if (canTryReroute &&
          (stepResult.shouldTriggerReroute ||
              nextNav.status == NavStatus.offRoute ||
              nextNav.status == NavStatus.degradedDirectGuide)) {
        reroutingInFlight = true;
        nextNav = nextNav.copyWith(status: NavStatus.rerouting);
        _triggerSingleFlightReroute(location, nextNav);
      } else if (rerouteProvider == null ||
          nextNav.status == NavStatus.degradedDirectGuide) {
        nextNav = nextNav.copyWith(status: NavStatus.degradedDirectGuide);
        final targetWp = nextNav.currentLeg.targetWaypoint;
        nextDegradedDist =
            NavGeoMath.distanceMeters(location.position, targetWp);
        nextDegradedPoly = _buildDegradedPolyline(location.position, targetWp);
      }
    }

    _stateNotifier.value = prevSession.copyWith(
      navState: nextNav,
      isReroutingInFlight: reroutingInFlight,
      degradedGuidePolyline: nextDegradedPoly,
      degradedDirectDistanceMeters: nextDegradedDist,
      clearDegradedGuide: clearDegraded,
      lastVoiceEvent: latestVoice,
    );

    // 后台态零渲染通道调用；前台态下发单调原子帧
    if (value.isAppInForeground) {
      _dispatchRenderFrame(immediate: isFirstLocation);
    }
  }

  /// 显式切换前后台状态（默认由 [didChangeAppLifecycleState] 自动驱动，开放供单元测试精确验证）。
  void setAppForeground(bool inForeground) {
    if (_isDisposed || value.isAppInForeground == inForeground) return;
    _stateNotifier.value = value.copyWith(isAppInForeground: inForeground);
    if (!inForeground) {
      _cancelAutoResumeFollowTimer();
      return;
    }
    if (_isSessionActive) {
      // 切回前台瞬间以 Duration.zero 补发一帧全量快照瞬时对齐
      _dispatchRenderFrame(immediate: true);
      if (!value.isFollowingCamera && !value.isOverview) {
        _scheduleAutoResumeFollow();
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        setAppForeground(true);
        break;
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        setAppForeground(false);
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  /// 结束导航会话并清理底层车标、折线进度与 3D 俯仰角。
  Future<void> stop({bool resetPitchToZero = true}) async {
    if (_isDisposed) return;
    _cancelAutoResumeFollowTimer();
    _isSessionActive = false;
    _rerouteRequestSeq++;
    await _locationSub?.cancel();
    _locationSub = null;
    if (_isDisposed) return;
    _stateNotifier.value = value.copyWith(
      navState: value.navState.copyWith(status: NavStatus.idle),
      isOverview: false,
      isReroutingInFlight: false,
      clearDegradedGuide: true,
    );
    await renderer.clearNavigationSession(
      polylineId: routePolylineId,
      resetPitchToZero: resetPitchToZero,
    );
  }

  void dispose() {
    if (_isDisposed) return;
    final wasActive = _isSessionActive;
    _isDisposed = true;
    _isSessionActive = false;
    _cancelAutoResumeFollowTimer();
    _rerouteRequestSeq++;
    if (_observeWidgetsBinding) {
      WidgetsBinding.instance.removeObserver(this);
    }
    _takeoverSub?.cancel();
    _takeoverSub = null;
    _locationSub?.cancel();
    _locationSub = null;
    if (wasActive) {
      unawaited(
        renderer
            .clearNavigationSession(
              polylineId: routePolylineId,
              resetPitchToZero: true,
            )
            .catchError((Object e) {
          CnUniversalMap.log(
            MapLogLevel.debug,
            '[NavSessionController] 销毁时清理底层导航渲染态失败',
            e,
          );
        }),
      );
    }
    _stateNotifier.dispose();
  }

  void _cancelAutoResumeFollowTimer() {
    _autoResumeFollowTimer?.cancel();
    _autoResumeFollowTimer = null;
  }

  void _scheduleAutoResumeFollow() {
    _cancelAutoResumeFollowTimer();
    final delay = autoResumeFollowDuration;
    if (_isDisposed ||
        !_isSessionActive ||
        !value.isAppInForeground ||
        value.isOverview ||
        delay == null ||
        delay <= Duration.zero) {
      return;
    }
    _autoResumeFollowTimer = Timer(delay, () {
      _autoResumeFollowTimer = null;
      if (_isDisposed ||
          !_isSessionActive ||
          !value.isAppInForeground ||
          value.isFollowingCamera ||
          value.isOverview) {
        return;
      }
      resumeFollow(immediate: false);
    });
  }

  void _handleUserTakeover(int releasedToken) {
    if (_isDisposed) return;
    if (releasedToken == _currentFollowToken && value.isFollowingCamera) {
      _stateNotifier.value = value.copyWith(
        isFollowingCamera: false,
        isOverview: false,
      );
      _scheduleAutoResumeFollow();
    }
  }

  void _triggerSingleFlightReroute(
    NavLocation originLocation,
    NavState snapshotAtTrigger,
  ) {
    final provider = rerouteProvider;
    if (provider == null) return;

    final reqId = ++_rerouteRequestSeq;
    _lastRerouteAttemptTimestamp = originLocation.timestamp;

    final legs = snapshotAtTrigger.route.legs;
    final activeLegIdx =
        snapshotAtTrigger.currentLegIndex.clamp(0, legs.length - 1);
    final remainingWaypoints = <LatLng>[
      for (var i = activeLegIdx; i < legs.length - 1; i++)
        legs[i].targetWaypoint,
    ];
    final destination = legs.last.targetWaypoint;

    final request = NavRerouteRequest(
      origin: originLocation,
      remainingWaypoints: List<LatLng>.unmodifiable(remainingWaypoints),
      destination: destination,
      completedLegCount: activeLegIdx,
    );

    unawaited(
      Future<NavRoute?>.sync(() => provider(request)).then(
        (newRoute) {
          if (_isDisposed || reqId != _rerouteRequestSeq) return;
          if (newRoute != null && newRoute.points.length >= 2) {
            updateRoute(newRoute);
          } else {
            _activateDegradedDirectGuide();
          }
        },
        onError: (Object _) {
          if (_isDisposed || reqId != _rerouteRequestSeq) return;
          _activateDegradedDirectGuide();
        },
      ),
    );
  }

  void _activateDegradedDirectGuide() {
    final curNav = value.navState;
    final pos = _latestLocation?.position ?? curNav.snappedPosition;
    final targetWp = curNav.currentLeg.targetWaypoint;
    final directDist = NavGeoMath.distanceMeters(pos, targetWp);

    _stateNotifier.value = value.copyWith(
      navState: curNav.copyWith(status: NavStatus.degradedDirectGuide),
      isReroutingInFlight: false,
      degradedGuidePolyline: _buildDegradedPolyline(pos, targetWp),
      degradedDirectDistanceMeters: directDist,
    );
  }

  static MapPolyline _buildDegradedPolyline(LatLng from, LatLng to) {
    return MapPolyline(
      id: defaultDegradedGuidePolylineId,
      points: <LatLng>[from, to],
      color: const Color(0xFFFF7D00),
      width: 4.0,
      dashPattern: const <double>[8.0, 6.0],
      showDirectionArrows: false,
    );
  }

  /// 根据车速与距下一路口距离计算自适应跟车目标缩放级别。
  ///
  /// - 低速城区（`<= 8 m/s` ≈ 29 km/h）保持基准 `baseZoom`；
  /// - 中高速巡航（`8 ~ 22 m/s`）线性拉远最多 `-1.2` 级，`> 22 m/s` 封顶 `-1.4` 级，拓宽前方匝道视野；
  /// - 临近真实转向路口（`< 90m` 且车速 `< 16 m/s`）平滑拉近最多 `+0.6` 级，提升出口辨识度。
  @visibleForTesting
  static double computeTargetFollowZoom({
    required double baseZoom,
    required double speedMps,
    required double remainingStepMeters,
    required bool isTurningManeuver,
  }) {
    final safeSpeed = speedMps.isFinite && speedMps > 0.0 ? speedMps : 0.0;
    double speedOffset = 0.0;
    if (safeSpeed > 22.0) {
      speedOffset = -1.4;
    } else if (safeSpeed > 8.0) {
      final ratio = ((safeSpeed - 8.0) / 14.0).clamp(0.0, 1.0);
      speedOffset = -1.2 * ratio;
    }

    double turnBoost = 0.0;
    if (isTurningManeuver &&
        safeSpeed < 16.0 &&
        remainingStepMeters.isFinite &&
        remainingStepMeters >= 0.0 &&
        remainingStepMeters <= 90.0) {
      turnBoost = 0.6 * (1.0 - (remainingStepMeters / 90.0).clamp(0.0, 1.0));
    }

    return (baseZoom + speedOffset + turnBoost).clamp(14.5, 18.2);
  }

  double _resolveFollowZoom(NavState nav, {required bool immediate}) {
    if (!enableDynamicZoom) {
      _smoothedFollowZoom = followZoom;
      return followZoom;
    }
    final step = nav.currentStep;
    final maneuver = step?.maneuverType;
    final isTurningManeuver = maneuver != null &&
        maneuver != NavManeuverType.straight &&
        maneuver != NavManeuverType.depart &&
        maneuver != NavManeuverType.arrive &&
        maneuver != NavManeuverType.arriveWaypoint;

    final targetZoom = computeTargetFollowZoom(
      baseZoom: followZoom,
      speedMps: _latestLocation?.speedMps ?? 0.0,
      remainingStepMeters: nav.remainingStepDistanceMeters,
      isTurningManeuver: isTurningManeuver,
    );

    final prev = _smoothedFollowZoom;
    if (prev == null || immediate) {
      _smoothedFollowZoom = targetZoom;
      return targetZoom;
    }
    final delta = targetZoom - prev;
    if (delta.abs() < 0.04) {
      return prev;
    }
    final next = prev + delta * 0.25;
    _smoothedFollowZoom = next;
    return next;
  }

  void _dispatchRenderFrame({required bool immediate}) {
    if (_isDisposed || !_isSessionActive) return;
    final session = _stateNotifier.value;
    final nav = session.navState;
    final dur = immediate ? Duration.zero : frameInterpolationDuration;

    final isOnRoute = nav.status == NavStatus.onRoute ||
        nav.status == NavStatus.arrived;
    final resolvedZoom = session.isFollowingCamera
        ? _resolveFollowZoom(nav, immediate: immediate)
        : followZoom;

    final frame = NavigationFrameUpdate(
      frameSeq: renderer.nextNavigationFrameSeq(),
      followToken: _currentFollowToken,
      camera: session.isFollowingCamera
          ? NavigationCameraTarget(
              target: nav.snappedPosition,
              zoom: resolvedZoom,
              bearing: nav.effectiveHeading,
              tilt: followTilt,
              lookAheadScreenRatio: lookAheadScreenRatio,
              topObstructionPx: topObstructionPx,
              bottomObstructionPx: bottomObstructionPx,
              duration: dur,
            )
          : null,
      puck: NavigationPuckState(
        position: nav.snappedPosition,
        heading: nav.effectiveHeading,
        visible: nav.status != NavStatus.idle,
        duration: dur,
      ),
      polylineProgress: isOnRoute
          ? PolylineProgressUpdate(
              polylineId: routePolylineId,
              passedSegmentIndex: nav.rawPassedSegmentIndex,
              splitPoint: nav.snappedPosition,
              passedColor: passedRouteColor,
            )
          : null,
    );

    unawaited(renderer.syncNavigationFrame(frame));
  }
}

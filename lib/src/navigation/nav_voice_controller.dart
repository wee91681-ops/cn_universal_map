import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'nav_geometry.dart';
import 'nav_models.dart';
import 'nav_tts_service.dart';

/// 导航起步阶段的开场语音策略判定结果。
enum NavDepartureVoicePolicy {
  /// 首段距首个转向点充裕，可正常播报开场安全提示。
  normal,

  /// 首段已临近动令窗口（短路口或高速起步），应让位给首条转向指令，避免开场白被腰斩。
  yieldToAction,
}

/// 统一导航语音仲裁请求。
@immutable
class NavVoiceRequest {
  /// 幂等去重标识（例如 `leg0:step1:action`、`session:1:start`）。
  final String utteranceId;

  /// 待播报文本。
  final String text;

  /// 4 级优先级（`critical > action > guidance > intro`）。
  final NavVoicePriority priority;

  /// 排队最大有效时长（TTL）；超过该时长才轮到播报时自动淘汰，避免播报已驶过的路口。
  /// 为 `null` 表示不过期（默认仅 `critical` 不过期）。
  final Duration? maxQueueDelay;

  final double speechRate;
  final double volume;
  final bool speakDuringCall;
  final DateTime? enqueuedAt;

  const NavVoiceRequest({
    required this.utteranceId,
    required this.text,
    required this.priority,
    this.maxQueueDelay,
    this.speechRate = 0.52,
    this.volume = 1.0,
    this.speakDuringCall = false,
    this.enqueuedAt,
  });

  /// 各优先级的默认排队过期窗口（TTL）。
  static Duration? defaultMaxQueueDelayFor(NavVoicePriority priority) {
    switch (priority) {
      case NavVoicePriority.critical:
        return null;
      case NavVoicePriority.action:
        return const Duration(seconds: 4);
      case NavVoicePriority.guidance:
        return const Duration(seconds: 5);
      case NavVoicePriority.intro:
        return const Duration(seconds: 3);
    }
  }
}

class _QueuedVoiceItem {
  final NavVoiceRequest request;
  final DateTime enqueuedAt;
  final Duration? maxQueueDelay;

  const _QueuedVoiceItem({
    required this.request,
    required this.enqueuedAt,
    required this.maxQueueDelay,
  });

  bool isExpiredAt(DateTime now) {
    final ttl = maxQueueDelay;
    if (ttl == null) return false;
    return now.difference(enqueuedAt) > ttl;
  }
}

/// 工业级单入口导航语音仲裁器（对标 Ferrostar / Mapbox / 高德优先级队列模型）。
///
/// 核心能力：
/// 1. **单一控制面**：开场白、切站提示、远距预告、临近动令、偏航与到达统一经本类调度；
/// 2. **4 级优先级抢占与排队**：`critical(3) > action(2) > guidance(1) > intro(0)`；
/// 3. **TTL 过期淘汰**：排队期间超时的旧预告/旧动令自动丢弃，不播报已驶过的路口；
/// 4. **幂等去重**：基于有界 LRU `utteranceId` 集合防止同事件重复播报；
/// 5. **看门狗防死锁**：即使定制 ROM 丢失原生 `onDone` 回调，也会在估算时长 + 安全裕量后自动推进队列。
class NavVoiceController {
  static const int _maxRecentIds = 64;

  final NavTtsService _ttsService;
  final bool Function()? _isMutedReader;
  final bool Function()? _isSuppressedReader;
  final DateTime Function() _clock;
  final Duration _watchdogMargin;

  final List<_QueuedVoiceItem> _queue = <_QueuedVoiceItem>[];
  final LinkedHashSet<String> _recentUtteranceIds = LinkedHashSet<String>();
  final StreamController<String> _utteranceCompletedController =
      StreamController<String>.broadcast();

  StreamSubscription<NavTtsUtteranceEvent>? _eventSub;
  _QueuedVoiceItem? _activeItem;
  Timer? _watchdogTimer;
  int _speakDispatchSeq = 0;
  bool _isDisposed = false;

  NavVoiceController({
    required NavTtsService ttsService,
    bool Function()? isMutedReader,
    bool Function()? isSuppressedReader,
    DateTime Function()? clock,
    Duration watchdogMargin = const Duration(seconds: 3),
  })  : _ttsService = ttsService,
        _isMutedReader = isMutedReader,
        _isSuppressedReader = isSuppressedReader,
        _clock = clock ?? DateTime.now,
        _watchdogMargin = watchdogMargin {
    _eventSub = _ttsService.utteranceEvents.listen(_onNativeUtteranceEvent);
  }

  /// 当前正在播报的请求（只读，供诊断与单测观测）。
  NavVoiceRequest? get activeRequest => _activeItem?.request;

  /// 当前待播队列长度（只读，供诊断与单测观测）。
  int get queuedCount => _queue.length;

  /// 某条语音真正播毕、被取消或看门狗释放后发出的 `utteranceId` 流。
  Stream<String> get utteranceCompleted => _utteranceCompletedController.stream;

  /// 纯函数起步首段预检：只要首转已临近动令窗口（`max(60m, speed * 5s + safetyBufferMeters)`），
  /// 即便静止或在路口低速起步，也让位给首条转向指令，避免开场安全提示刚念一半就被路口动令腰斩。
  static NavDepartureVoicePolicy evaluateDeparturePolicy({
    required NavRoute route,
    double currentSpeedMps = 0.0,
    double safetyBufferMeters = 30.0,
  }) {
    final safeSpeed = currentSpeedMps.isFinite && currentSpeedMps > 0.0
        ? currentSpeedMps
        : 0.0;
    final yieldThreshold = math.max(
      60.0,
      safeSpeed * 5.0 + math.max(0.0, safetyBufferMeters),
    );

    final firstDist = _resolveFirstManeuverDistanceMeters(route);
    if (firstDist == null) {
      return NavDepartureVoicePolicy.normal;
    }
    if (firstDist <= yieldThreshold) {
      return NavDepartureVoicePolicy.yieldToAction;
    }
    return NavDepartureVoicePolicy.normal;
  }

  static double? _resolveFirstManeuverDistanceMeters(NavRoute route) {
    final steps = route.steps;
    if (steps.isEmpty || route.points.length < 2) {
      return route.totalDistanceMeters > 0 ? route.totalDistanceMeters : null;
    }
    final leg = route.legs.isNotEmpty ? route.legs.first : null;
    final legStartStep =
        (leg?.startStepIndex ?? 0).clamp(0, steps.length - 1);
    final legEndStep = math.max(
      legStartStep,
      (leg?.endStepIndex ?? (steps.length - 1)).clamp(0, steps.length - 1),
    );

    final geometry = PrecomputedRouteGeometry.fromRoute(route);
    final legStartsWithDepart =
        steps[legStartStep].maneuverType == NavManeuverType.depart;

    final int targetIdx;
    final double maneuverS;
    final double startS;
    if (legStartsWithDepart) {
      if (legStartStep + 1 <= legEndStep) {
        targetIdx = legStartStep + 1;
        final departStep = steps[legStartStep];
        startS = geometry.arcLengthAtPointIndex(departStep.startPointIndex);
        maneuverS = geometry.arcLengthAtPointIndex(departStep.endPointIndex);
        final dist = math.max(departStep.distanceMeters, maneuverS - startS);
        final nextType = steps[targetIdx].maneuverType;
        if (nextType == NavManeuverType.arrive ||
            nextType == NavManeuverType.arriveWaypoint) {
          return dist > 0 ? dist : route.totalDistanceMeters;
        }
        return dist;
      }
      return steps[legStartStep].distanceMeters;
    }

    final firstStep = steps[legStartStep];
    startS = geometry.arcLengthAtPointIndex(firstStep.startPointIndex);
    maneuverS = geometry.arcLengthAtPointIndex(firstStep.endPointIndex);
    return math.max(firstStep.distanceMeters, maneuverS - startS);
  }

  /// 直接消费 [NavSessionController.onVoiceEvent] 产出的 [NavVoiceEvent]。
  Future<void> handleNavVoiceEvent(
    NavVoiceEvent event, {
    double speechRate = 0.52,
    double volume = 1.0,
    bool speakDuringCall = false,
  }) {
    final id =
        'nav:${event.legIndex}:${event.stepIndex}:${event.milestone.name}';
    final priority = event.effectivePriority;
    return enqueue(
      NavVoiceRequest(
        utteranceId: id,
        text: event.text,
        priority: priority,
        maxQueueDelay: NavVoiceRequest.defaultMaxQueueDelayFor(priority),
        speechRate: speechRate,
        volume: volume,
        speakDuringCall: speakDuringCall,
      ),
    );
  }

  /// 统一入队与仲裁入口。
  Future<void> enqueue(NavVoiceRequest request) async {
    if (_isDisposed) return;
    if (_isMutedReader?.call() == true || _isSuppressedReader?.call() == true) {
      return;
    }
    final trimmed = request.text.trim();
    if (trimmed.isEmpty) return;

    // 幂等去重：critical 允许重复（例如连续偏航），其余按 utteranceId 去重
    if (request.priority != NavVoicePriority.critical &&
        _recentUtteranceIds.contains(request.utteranceId)) {
      return;
    }
    _recordRecentId(request.utteranceId);

    final now = request.enqueuedAt ?? _clock();
    final ttl = request.maxQueueDelay ??
        NavVoiceRequest.defaultMaxQueueDelayFor(request.priority);
    final item = _QueuedVoiceItem(
      request: request,
      enqueuedAt: now,
      maxQueueDelay: ttl,
    );

    if (item.isExpiredAt(now)) return;

    final active = _activeItem;
    if (active == null) {
      await _dispatchSpeak(item, interrupt: false);
      return;
    }

    // 抢占规则：
    // - critical（偏航/危险重算）可无条件打断任意级别；
    // - action 仅允许打断更低级别（intro / guidance），绝不互相硬掐正在念的同级 action，
    //   避免连续短路口或 stepIndex 瞬切时把当前转向播报拦腰截断。
    final canPreempt = request.priority == NavVoicePriority.critical ||
        (request.priority.rank >= NavVoicePriority.action.rank &&
            request.priority.rank > active.request.priority.rank);
    if (canPreempt) {
      final preemptedId = active.request.utteranceId;
      if (request.priority == NavVoicePriority.critical) {
        _queue.clear();
      } else {
        _queue.removeWhere(
          (queued) => queued.request.priority.rank <= request.priority.rank,
        );
      }
      _emitCompleted(preemptedId);
      await _dispatchSpeak(item, interrupt: true);
      return;
    }

    // 低优开场白在已有活跃播报时直接让位丢弃，绝不积压到路口后补播
    if (request.priority == NavVoicePriority.intro) {
      _emitCompleted(request.utteranceId);
      return;
    }

    // 同级 action 或中优 guidance 入队：同优先级及更低优先级仅保留最新一条，播完当前句后无缝接播
    if (request.priority == NavVoicePriority.action) {
      _queue.removeWhere(
        (queued) => queued.request.priority.rank <= request.priority.rank,
      );
    } else {
      _queue.removeWhere(
        (queued) => queued.request.priority == request.priority,
      );
    }
    _queue.add(item);
    _queue.sort(
      (a, b) => b.request.priority.rank.compareTo(a.request.priority.rank),
    );
  }

  /// 静音 / 退出导航 / 来电抑制：清空待播队列并立即停止原生 TTS。
  Future<void> clearAndStop() async {
    _speakDispatchSeq++;
    _queue.clear();
    _activeItem = null;
    _cancelWatchdog();
    await _ttsService.stop();
  }

  /// 开启新导航会话或切换站点时重置去重表与旧队列。
  void resetSession() {
    _speakDispatchSeq++;
    _queue.clear();
    _recentUtteranceIds.clear();
    _activeItem = null;
    _cancelWatchdog();
  }

  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    _speakDispatchSeq++;
    _queue.clear();
    _recentUtteranceIds.clear();
    _activeItem = null;
    _cancelWatchdog();
    unawaited(_eventSub?.cancel());
    _eventSub = null;
    unawaited(_utteranceCompletedController.close());
  }

  void _emitCompleted(String utteranceId) {
    if (_isDisposed || _utteranceCompletedController.isClosed) return;
    if (utteranceId.isEmpty) return;
    _utteranceCompletedController.add(utteranceId);
  }

  Future<void> _dispatchSpeak(
    _QueuedVoiceItem item, {
    required bool interrupt,
  }) async {
    if (_isDisposed) return;
    final seq = ++_speakDispatchSeq;
    _activeItem = item;
    _armWatchdog(item, seq);

    final result = await _ttsService.speak(
      item.request.text,
      interrupt: interrupt,
      speechRate: item.request.speechRate,
      volume: item.request.volume,
      speakDuringCall: item.request.speakDuringCall,
      utteranceId: item.request.utteranceId,
    );

    if (_isDisposed || seq != _speakDispatchSeq) return;

    // 原生通道同步返回跳过/失败/不可用时，立即释放槽位推进下一条
    if (result != NavTtsSpeakResult.spoken &&
        result != NavTtsSpeakResult.queued) {
      _cancelWatchdog();
      _activeItem = null;
      _emitCompleted(item.request.utteranceId);
      await _drainQueue();
    }
  }

  void _onNativeUtteranceEvent(NavTtsUtteranceEvent event) {
    if (_isDisposed) return;
    final active = _activeItem;
    if (active == null) return;
    if (active.request.utteranceId != event.utteranceId) return;

    _cancelWatchdog();
    _activeItem = null;
    _emitCompleted(event.utteranceId);
    unawaited(_drainQueue());
  }

  Future<void> _drainQueue() async {
    if (_isDisposed || _activeItem != null) return;
    if (_isMutedReader?.call() == true || _isSuppressedReader?.call() == true) {
      _queue.clear();
      return;
    }

    final now = _clock();
    while (_queue.isNotEmpty) {
      final next = _queue.removeAt(0);
      if (next.isExpiredAt(now)) {
        continue;
      }
      await _dispatchSpeak(next, interrupt: false);
      return;
    }
  }

  void _armWatchdog(_QueuedVoiceItem item, int seq) {
    _cancelWatchdog();
    // 估算中文语速约 4.5 字/秒 + 安全裕量，钳位在 [4s, 18s]
    final charCount = item.request.text.trim().length;
    final estMs = (charCount / 4.5 * 1000).round();
    final totalMs = (estMs + _watchdogMargin.inMilliseconds).clamp(4000, 18000);
    _watchdogTimer = Timer(Duration(milliseconds: totalMs), () {
      if (_isDisposed || seq != _speakDispatchSeq) return;
      if (_activeItem?.request.utteranceId == item.request.utteranceId) {
        _activeItem = null;
        _emitCompleted(item.request.utteranceId);
        unawaited(_drainQueue());
      }
    });
  }

  void _cancelWatchdog() {
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
  }

  void _recordRecentId(String id) {
    _recentUtteranceIds.remove(id);
    _recentUtteranceIds.add(id);
    while (_recentUtteranceIds.length > _maxRecentIds) {
      _recentUtteranceIds.remove(_recentUtteranceIds.first);
    }
  }
}

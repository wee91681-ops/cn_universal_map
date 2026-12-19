import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'nav_models.dart';

/// 原生 TTS 单句播报生命周期事件类型。
enum NavTtsUtteranceEventType {
  done,
  cancelled,
  error,
}

/// 原生 TTS 回推的单句终结事件（用于上层语音队列精确推进与焦点防抖）。
@immutable
class NavTtsUtteranceEvent {
  final String utteranceId;
  final NavTtsUtteranceEventType type;

  const NavTtsUtteranceEvent({
    required this.utteranceId,
    required this.type,
  });
}

/// 原生导航 TTS 播报执行结果。
enum NavTtsSpeakResult {
  /// 已立即进入原生语音引擎播报。
  spoken,

  /// 原生 TTS 引擎正在冷启动初始化，已存入待播单槽队列，就绪后自动补播。
  queued,

  /// 检测到宿主正在进行 VoIP / WebRTC 通话（`.playAndRecord` / `MODE_IN_COMMUNICATION`），按策略静默跳过。
  skippedInCall,

  /// 系统 TTS 缺少中文语音包或不支持中文播报，宿主可据此降级本地提示音。
  languageUnsupported,

  /// 当前平台未注册原生 TTS 通道或引擎不可用。
  unavailable,

  /// 原生 `speak()` 调用失败（底层已同步释放音频焦点）。
  failed,
}

/// 跨端原生导航语音播报与音频焦点（Audio Ducking / VoIP 共存）服务。
class NavTtsService {
  static const String defaultChannelName = 'cn_universal_map/tts';

  static final Map<String, StreamController<NavTtsUtteranceEvent>>
      _eventControllers = <String, StreamController<NavTtsUtteranceEvent>>{};
  static final Set<String> _registeredChannels = <String>{};

  final MethodChannel _channel;

  NavTtsService({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(defaultChannelName);

  /// 订阅原生 TTS 回推的单句终结事件流（同通道名多实例安全共享广播流，互不覆盖）。
  Stream<NavTtsUtteranceEvent> get utteranceEvents {
    final name = _channel.name;
    final controller = _eventControllers.putIfAbsent(
      name,
      () => StreamController<NavTtsUtteranceEvent>.broadcast(),
    );
    if (_registeredChannels.add(name)) {
      _channel.setMethodCallHandler((MethodCall call) async {
        if (call.method == 'tts#onEvent') {
          final args = call.arguments;
          if (args is Map) {
            final id = (args['utteranceId'] ?? '').toString();
            final rawType = (args['type'] ?? '').toString();
            if (id.isNotEmpty) {
              final type = switch (rawType) {
                'done' => NavTtsUtteranceEventType.done,
                'cancelled' => NavTtsUtteranceEventType.cancelled,
                _ => NavTtsUtteranceEventType.error,
              };
              if (!controller.isClosed) {
                controller.add(NavTtsUtteranceEvent(utteranceId: id, type: type));
              }
            }
          }
        }
      });
    }
    return controller.stream;
  }

  /// 仅用于单元测试向指定通道广播模拟原生播报完成事件。
  @visibleForTesting
  void emitUtteranceEventForTesting(NavTtsUtteranceEvent event) {
    final controller = _eventControllers[_channel.name];
    if (controller != null && !controller.isClosed) {
      controller.add(event);
    }
  }

  /// 检查当前设备原生导航 TTS（含中文语音支持）是否可用。
  Future<bool> isAvailable() async {
    try {
      final result = await _channel.invokeMethod<dynamic>('tts#isAvailable');
      return (result as bool?) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 播报单句导航指令，自动管理音乐压低（Ducking）与播毕恢复，并在 VoIP 通话期自动守卫音频会话。
  Future<NavTtsSpeakResult> speak(
    String text, {
    bool interrupt = false,
    double speechRate = 0.52,
    double volume = 1.0,
    bool speakDuringCall = false,
    String? utteranceId,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return NavTtsSpeakResult.spoken;

    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'tts#speak',
        <String, dynamic>{
          'text': trimmed,
          'interrupt': interrupt,
          'speechRate': speechRate.clamp(0.1, 1.0),
          'volume': volume.clamp(0.0, 1.0),
          'speakDuringCall': speakDuringCall,
          if (utteranceId != null && utteranceId.isNotEmpty)
            'utteranceId': utteranceId,
        },
      );
      return _parseSpeakStatus(raw as String?);
    } on MissingPluginException {
      return NavTtsSpeakResult.unavailable;
    } on PlatformException {
      return NavTtsSpeakResult.failed;
    }
  }

  /// 直接消费 [NavEngine] / [NavSessionController] 产出的 [NavVoiceEvent]（紧急动令自动打断旧预告）。
  Future<void> speakEvent(
    NavVoiceEvent event, {
    double speechRate = 0.52,
    double volume = 1.0,
    bool speakDuringCall = false,
    String? utteranceId,
  }) async {
    await speak(
      event.text,
      interrupt: event.isUrgent,
      speechRate: speechRate,
      volume: volume,
      speakDuringCall: speakDuringCall,
      utteranceId: utteranceId,
    );
  }

  /// 立即停止当前播报并释放音频焦点恢复外部背景音乐原音量。
  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('tts#stop');
    } on MissingPluginException {
      // 测试环境或桌面端安全忽略
    } on PlatformException {
      // 安全忽略
    }
  }

  static NavTtsSpeakResult _parseSpeakStatus(String? code) {
    switch (code) {
      case 'spoken':
        return NavTtsSpeakResult.spoken;
      case 'queued':
        return NavTtsSpeakResult.queued;
      case 'skipped_in_call':
        return NavTtsSpeakResult.skippedInCall;
      case 'language_unsupported':
        return NavTtsSpeakResult.languageUnsupported;
      case 'unavailable':
        return NavTtsSpeakResult.unavailable;
      default:
        return NavTtsSpeakResult.failed;
    }
  }
}

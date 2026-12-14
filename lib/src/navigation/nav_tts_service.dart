import 'package:flutter/services.dart';

import 'nav_models.dart';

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

  final MethodChannel _channel;

  NavTtsService({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(defaultChannelName);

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
  }) async {
    await speak(
      event.text,
      interrupt: event.isUrgent,
      speechRate: speechRate,
      volume: volume,
      speakDuringCall: speakDuringCall,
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

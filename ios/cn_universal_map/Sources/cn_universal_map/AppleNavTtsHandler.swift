import AVFoundation
import Flutter
import UIKit

/// iOS 原生导航语音播报与音频会话守卫处理器（`cn_universal_map/tts`）。
///
/// 核心保证：
/// 1. 持有长生命周期 `AVSpeechSynthesizer` 实例，规避 iOS 16+ 频繁销毁重建引发的语音死锁。
/// 2. **零主线程阻塞**：全部 `AVAudioSession`、`AVSpeechSynthesisVoice.speechVoices()` 与
///    `AVSpeechSynthesizer`（`speak` / `stopSpeaking` / `setActive(false)`）均在独立串行后台队列
///    `audioQueue` 执行，彻底消除 iOS 切页/打断播报时的 UI 主线程卡顿。
/// 3. **宿主 VoIP / WebRTC 通话共存护栏**：播报前检查 `AVAudioSession.sharedInstance().category`；
///    若处于 `.playAndRecord`，严禁篡改为 `.playback`，亦严禁在结束时调用 `setActive(false)` 掐断实时通话与蓝牙路由。
/// 4. 非通话态下使用 `.playback` + `[.duckOthers, .interruptSpokenAudioAndMixWithOthers]`，
///    并在 `didFinish`、`didCancel`、`interruptionNotification` 三出口安全释放会话恢复外部音乐原音量。
final class AppleNavTtsHandler: NSObject, FlutterPlugin, AVSpeechSynthesizerDelegate {
    static let channelName = "cn_universal_map/tts"

    private let audioQueue = DispatchQueue(
        label: "cn.universal.map.tts.audio",
        qos: .userInitiated
    )
    private let synthesizer = AVSpeechSynthesizer()
    private let channel: FlutterMethodChannel?
    private var cachedChineseVoice: AVSpeechSynthesisVoice?
    private var didResolveChineseVoice = false
    private var interruptionObserver: NSObjectProtocol?
    private var didActivatePlaybackSession = false
    private var activeUtterance: AVSpeechUtterance?
    private var pendingUtterance: AVSpeechUtterance?
    private var pendingSpeakWorkItem: DispatchWorkItem?
    private var utteranceIdMap: [ObjectIdentifier: String] = [:]
    private var pendingDeactivateWorkItem: DispatchWorkItem?

    init(channel: FlutterMethodChannel? = nil) {
        self.channel = channel
        super.init()
        synthesizer.delegate = self
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            self?.handleAudioInterruption(notification)
        }
    }

    deinit {
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        let synth = synthesizer
        let shouldDeactivate = didActivatePlaybackSession
        audioQueue.async {
            if synth.isSpeaking || synth.isPaused {
                synth.stopSpeaking(at: .immediate)
            }
            if shouldDeactivate {
                let session = AVAudioSession.sharedInstance()
                if session.category != .playAndRecord {
                    try? session.setActive(false, options: [.notifyOthersOnDeactivation])
                }
            }
        }
    }

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger()
        )
        let instance = AppleNavTtsHandler(channel: channel)
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "tts#isAvailable":
            audioQueue.async { [weak self] in
                guard let self = self else {
                    DispatchQueue.main.async { result(false) }
                    return
                }
                let available = self.resolveChineseVoiceOnAudioQueue() != nil
                DispatchQueue.main.async {
                    result(available)
                }
            }

        case "tts#speak":
            let args = call.arguments as? [String: Any] ?? [:]
            audioQueue.async { [weak self] in
                guard let self = self else {
                    DispatchQueue.main.async { result("failed") }
                    return
                }
                let status = self.handleSpeakOnAudioQueue(args)
                DispatchQueue.main.async {
                    result(status)
                }
            }

        case "tts#stop":
            // 立即返回 Dart，避免切页/关卡片主线程等待 mediaserverd 与 CoreAudio 释放会话
            result(nil)
            audioQueue.async { [weak self] in
                self?.handleStopOnAudioQueue()
            }

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func resolveChineseVoiceOnAudioQueue() -> AVSpeechSynthesisVoice? {
        if !didResolveChineseVoice {
            cachedChineseVoice = Self.selectBestChineseVoice()
            didResolveChineseVoice = true
        }
        return cachedChineseVoice ?? AVSpeechSynthesisVoice(language: "zh-CN")
    }

    private func handleSpeakOnAudioQueue(_ args: [String: Any]) -> String {
        guard let rawText = args["text"] as? String else { return "failed" }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "spoken" }

        guard let voice = resolveChineseVoiceOnAudioQueue() else {
            return "language_unsupported"
        }

        let interrupt = (args["interrupt"] as? Bool) ?? false
        let speakDuringCall = (args["speakDuringCall"] as? Bool) ?? false
        let utteranceId = args["utteranceId"] as? String
        let rateRatio = Float((args["speechRate"] as? NSNumber)?.doubleValue ?? 0.52)
        let volume = Float((args["volume"] as? NSNumber)?.doubleValue ?? 1.0)

        // 新播报到达时立即取消音频会话延迟释放，避免连播衔接期背景音乐忽大忽小
        pendingDeactivateWorkItem?.cancel()
        pendingDeactivateWorkItem = nil

        let session = AVAudioSession.sharedInstance()
        let isVoipCallActive = session.category == .playAndRecord

        if isVoipCallActive {
            // 宿主正在进行 WebRTC / VoIP 实时通话：严禁篡改 category 或在结束时 deactivate
            didActivatePlaybackSession = false
            if !speakDuringCall {
                return "skipped_in_call"
            }
        } else if !didActivatePlaybackSession || session.category != .playback {
            do {
                try session.setCategory(
                    .playback,
                    mode: .default,
                    options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers]
                )
                try session.setActive(true)
                didActivatePlaybackSession = true
            } catch {
                didActivatePlaybackSession = false
                return "failed"
            }
        }

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = min(max(rateRatio, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        utterance.volume = min(max(volume, 0.0), 1.0)

        // 清理尚未落地的旧打断待播任务
        pendingSpeakWorkItem?.cancel()
        pendingSpeakWorkItem = nil
        pendingUtterance = nil

        // 先登记当前活跃 utterance，避免异步 didCancel 回调误释放新播报的音频会话
        activeUtterance = utterance
        if let id = utteranceId, !id.isEmpty {
            utteranceIdMap[ObjectIdentifier(utterance)] = id
        }
        if interrupt, synthesizer.isSpeaking || synthesizer.isPaused {
            // 串行状态机：先等待 didCancel / didFinish 释放旧语音（附 90ms 兜底），
            // 避免 iOS 16–18（尤其蓝牙/CarPlay）同帧 stopSpeaking(.immediate) + speak() 引发吞字/静默
            pendingUtterance = utterance
            synthesizer.stopSpeaking(at: .immediate)
            let fallback = DispatchWorkItem { [weak self] in
                self?.flushPendingUtteranceOnAudioQueue()
            }
            pendingSpeakWorkItem = fallback
            audioQueue.asyncAfter(deadline: .now() + 0.09, execute: fallback)
            return "spoken"
        }
        synthesizer.speak(utterance)
        return "spoken"
    }

    private func flushPendingUtteranceOnAudioQueue() {
        pendingSpeakWorkItem?.cancel()
        pendingSpeakWorkItem = nil
        guard let next = pendingUtterance else { return }
        pendingUtterance = nil
        synthesizer.speak(next)
    }

    private func handleStopOnAudioQueue(emitCancelled: Bool = false) {
        pendingDeactivateWorkItem?.cancel()
        pendingDeactivateWorkItem = nil
        pendingSpeakWorkItem?.cancel()
        pendingSpeakWorkItem = nil
        pendingUtterance = nil
        activeUtterance = nil
        if emitCancelled, !utteranceIdMap.isEmpty, let ch = channel {
            let ids = Array(utteranceIdMap.values)
            utteranceIdMap.removeAll()
            DispatchQueue.main.async {
                for id in ids where !id.isEmpty {
                    ch.invokeMethod("tts#onEvent", arguments: [
                        "utteranceId": id,
                        "type": "cancelled",
                    ])
                }
            }
        } else {
            utteranceIdMap.removeAll()
        }
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        deactivatePlaybackSessionIfOwnedOnAudioQueue()
    }

    // MARK: - AVSpeechSynthesizerDelegate（出口 1 & 2）

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.emitUtteranceEventIfTrackedOnAudioQueue(utterance, type: "done")
            if self.pendingUtterance != nil && utterance !== self.pendingUtterance {
                self.flushPendingUtteranceOnAudioQueue()
                return
            }
            if utterance === self.activeUtterance {
                self.activeUtterance = nil
                self.scheduleDeferredDeactivateOnAudioQueue()
            } else if self.activeUtterance == nil && !self.synthesizer.isSpeaking {
                self.scheduleDeferredDeactivateOnAudioQueue()
            }
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.emitUtteranceEventIfTrackedOnAudioQueue(utterance, type: "cancelled")
            if self.pendingUtterance != nil && utterance !== self.pendingUtterance {
                self.flushPendingUtteranceOnAudioQueue()
                return
            }
            if utterance === self.activeUtterance {
                self.activeUtterance = nil
                self.scheduleDeferredDeactivateOnAudioQueue()
            } else if self.activeUtterance == nil && !self.synthesizer.isSpeaking {
                self.scheduleDeferredDeactivateOnAudioQueue()
            }
        }
    }

    private func emitUtteranceEventIfTrackedOnAudioQueue(_ utterance: AVSpeechUtterance, type: String) {
        let key = ObjectIdentifier(utterance)
        guard let id = utteranceIdMap.removeValue(forKey: key), !id.isEmpty else { return }
        guard let ch = channel else { return }
        DispatchQueue.main.async {
            ch.invokeMethod("tts#onEvent", arguments: [
                "utteranceId": id,
                "type": type,
            ])
        }
    }

    private func scheduleDeferredDeactivateOnAudioQueue() {
        pendingDeactivateWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingDeactivateWorkItem = nil
            if self.activeUtterance == nil && !self.synthesizer.isSpeaking {
                self.deactivatePlaybackSessionIfOwnedOnAudioQueue()
            }
        }
        pendingDeactivateWorkItem = work
        audioQueue.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    // MARK: - 音频中断监听（出口 3）

    private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }
        if type == .began {
            audioQueue.async { [weak self] in
                self?.handleStopOnAudioQueue(emitCancelled: true)
            }
        }
    }

    private func deactivatePlaybackSessionIfOwnedOnAudioQueue() {
        guard didActivatePlaybackSession else { return }
        didActivatePlaybackSession = false
        let session = AVAudioSession.sharedInstance()
        // 二次防御：即便播报中途宿主切入了 .playAndRecord 通话，也绝不关闭宿主会话
        guard session.category != .playAndRecord else { return }
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private static func selectBestChineseVoice() -> AVSpeechSynthesisVoice? {
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            let lang = voice.language.lowercased()
            return lang.hasPrefix("zh-cn") || lang == "zh_cn" || lang == "zh-hans-cn"
        }
        if let best = candidates.max(by: { $0.quality.rawValue < $1.quality.rawValue }) {
            return best
        }
        return AVSpeechSynthesisVoice(language: "zh-CN")
    }
}

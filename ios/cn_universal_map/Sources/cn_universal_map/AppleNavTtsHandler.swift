import AVFoundation
import Flutter
import UIKit

/// iOS 原生导航语音播报与音频会话守卫处理器（`cn_universal_map/tts`）。
///
/// 核心保证：
/// 1. 持有长生命周期 `AVSpeechSynthesizer` 实例，规避 iOS 16+ 频繁销毁重建引发的语音死锁。
/// 2. **宿主 VoIP / WebRTC 通话共存护栏**：播报前检查 `AVAudioSession.sharedInstance().category`；
///    若处于 `.playAndRecord`，严禁篡改为 `.playback`，亦严禁在结束时调用 `setActive(false)` 掐断实时通话与蓝牙路由。
/// 3. 非通话态下使用 `.playback` + `[.duckOthers, .interruptSpokenAudioAndMixWithOthers]`，
///    并在 `didFinish`、`didCancel`、`interruptionNotification` 三出口安全释放会话恢复外部音乐原音量。
final class AppleNavTtsHandler: NSObject, FlutterPlugin, AVSpeechSynthesizerDelegate {
    static let channelName = "cn_universal_map/tts"

    private let synthesizer = AVSpeechSynthesizer()
    private lazy var preferredChineseVoice: AVSpeechSynthesisVoice? = Self.selectBestChineseVoice()
    private var interruptionObserver: NSObjectProtocol?
    private var didActivatePlaybackSession = false
    private var activeUtterance: AVSpeechUtterance?

    override init() {
        super.init()
        synthesizer.delegate = self
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            self?.handleAudioInterruption(notification)
        }
    }

    deinit {
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        activeUtterance = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        deactivatePlaybackSessionIfOwned()
    }

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger()
        )
        let instance = AppleNavTtsHandler()
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "tts#isAvailable":
            result(preferredChineseVoice != nil || AVSpeechSynthesisVoice(language: "zh-CN") != nil)

        case "tts#speak":
            let args = call.arguments as? [String: Any] ?? [:]
            result(handleSpeak(args))

        case "tts#stop":
            activeUtterance = nil
            if synthesizer.isSpeaking || synthesizer.isPaused {
                synthesizer.stopSpeaking(at: .immediate)
            }
            deactivatePlaybackSessionIfOwned()
            result(nil)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func handleSpeak(_ args: [String: Any]) -> String {
        guard let rawText = args["text"] as? String else { return "failed" }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "spoken" }

        guard let voice = preferredChineseVoice ?? AVSpeechSynthesisVoice(language: "zh-CN") else {
            return "language_unsupported"
        }

        let interrupt = (args["interrupt"] as? Bool) ?? false
        let speakDuringCall = (args["speakDuringCall"] as? Bool) ?? false
        let rateRatio = Float((args["speechRate"] as? NSNumber)?.doubleValue ?? 0.52)
        let volume = Float((args["volume"] as? NSNumber)?.doubleValue ?? 1.0)

        let session = AVAudioSession.sharedInstance()
        let isVoipCallActive = session.category == .playAndRecord

        if isVoipCallActive {
            // 宿主正在进行 WebRTC / VoIP 实时通话：严禁篡改 category 或在结束时 deactivate
            didActivatePlaybackSession = false
            if !speakDuringCall {
                return "skipped_in_call"
            }
        } else {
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

        // 先登记当前活跃 utterance，避免异步 didCancel 回调误释放新播报的音频会话
        activeUtterance = utterance
        if interrupt, synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        synthesizer.speak(utterance)
        return "spoken"
    }

    // MARK: - AVSpeechSynthesizerDelegate（出口 1 & 2）

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if utterance === self.activeUtterance {
                self.activeUtterance = nil
                self.deactivatePlaybackSessionIfOwned()
            } else if self.activeUtterance == nil && !self.synthesizer.isSpeaking {
                self.deactivatePlaybackSessionIfOwned()
            }
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if utterance === self.activeUtterance {
                self.activeUtterance = nil
                self.deactivatePlaybackSessionIfOwned()
            } else if self.activeUtterance == nil && !self.synthesizer.isSpeaking {
                self.deactivatePlaybackSessionIfOwned()
            }
        }
    }

    // MARK: - 音频中断监听（出口 3）

    private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }
        if type == .began {
            activeUtterance = nil
            if synthesizer.isSpeaking {
                synthesizer.stopSpeaking(at: .immediate)
            }
            deactivatePlaybackSessionIfOwned()
        }
    }

    private func deactivatePlaybackSessionIfOwned() {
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

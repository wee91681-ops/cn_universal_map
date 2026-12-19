package cn.universal.map.cn_universal_map;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioFocusRequest;
import android.media.AudioManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.speech.tts.TextToSpeech;
import android.speech.tts.UtteranceProgressListener;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.atomic.AtomicLong;

import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/**
 * Android 原生导航 TTS 播报与音频焦点管理器（纯 Java 实现，零 Kotlin 依赖）。
 *
 * <p>核心防线：
 * <ul>
 *   <li>使用 {@code applicationContext} 初始化 {@link TextToSpeech}，杜绝 Activity 泄漏；</li>
 *   <li>国产 ROM 冷启动单槽待播缓冲：{@code onInit} 完成前到达的首句指令自动排队并在就绪后补播；</li>
 *   <li>VoIP / WebRTC 通话保护：{@code MODE_IN_COMMUNICATION} / {@code MODE_IN_CALL} 默认不抢焦点；</li>
 *   <li>API 26+ {@link AudioFocusRequest} 与旧版双分支兼容（{@code AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK}）；</li>
 *   <li>{@code tts.speak() != SUCCESS} 同步立即释放焦点 + 单句 {@code 15s} 超时看门狗，彻底杜绝背景音乐永久半静音。</li>
 * </ul>
 */
final class AndroidNavTtsHandler implements MethodChannel.MethodCallHandler {
    static final String CHANNEL_NAME = "cn_universal_map/tts";
    private static final long WATCHDOG_TIMEOUT_MS = 15_000L;
    private static final long INIT_TIMEOUT_MS = 10_000L;
    private static final long FOCUS_RELEASE_DEBOUNCE_MS = 300L;
    private static final int MAX_COLD_START_QUEUE = 2;

    private enum InitState {
        UNINITIALIZED,
        INITIALIZING,
        READY,
        LANGUAGE_UNSUPPORTED,
        FAILED
    }

    private static final class PendingUtterance {
        final String text;
        final boolean interrupt;
        final double speechRate;
        final double volume;
        final boolean speakDuringCall;
        @Nullable
        final String utteranceId;

        PendingUtterance(
                String text,
                boolean interrupt,
                double speechRate,
                double volume,
                boolean speakDuringCall,
                @Nullable String utteranceId) {
            this.text = text;
            this.interrupt = interrupt;
            this.speechRate = speechRate;
            this.volume = volume;
            this.speakDuringCall = speakDuringCall;
            this.utteranceId = utteranceId;
        }
    }

    private final Context appContext;
    private final MethodChannel channel;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final HandlerThread ttsThread;
    private final Handler ttsHandler;
    private final AudioManager audioManager;
    private final AtomicLong utteranceCounter = new AtomicLong(0);

    @Nullable
    private TextToSpeech tts;
    private InitState initState = InitState.UNINITIALIZED;
    private final List<PendingUtterance> coldStartQueue = new ArrayList<>();
    private final List<Runnable> pendingInitCallbacks = new ArrayList<>();
    private final Set<String> pendingUtteranceIds = new HashSet<>();
    private boolean holdsAudioFocus = false;
    @Nullable
    private AudioFocusRequest audioFocusRequestOreo;
    private boolean isDisposed = false;

    private final Runnable deferredFocusAbandonRunnable = () -> {
        if (!isDisposed && pendingUtteranceIds.isEmpty()) {
            abandonAudioFocusIfHeld();
        }
    };

    private final AudioManager.OnAudioFocusChangeListener focusChangeListener;

    private final Runnable focusWatchdogRunnable = () -> {
        if (isDisposed) return;
        stopSpeakingAndReleaseFocus();
    };
    private final Runnable initTimeoutRunnable = () -> {
        if (isDisposed || initState != InitState.INITIALIZING) return;
        initState = InitState.FAILED;
        failAndClearColdStartQueue();
        flushInitCallbacks();
    };

    AndroidNavTtsHandler(@NonNull Context context, @NonNull BinaryMessenger messenger) {
        this.appContext = context.getApplicationContext();
        this.audioManager = (AudioManager) this.appContext.getSystemService(Context.AUDIO_SERVICE);
        this.ttsThread = new HandlerThread("cn-universal-map-tts");
        this.ttsThread.start();
        this.ttsHandler = new Handler(this.ttsThread.getLooper());
        this.focusChangeListener = focusChange -> {
            if (focusChange == AudioManager.AUDIOFOCUS_LOSS
                    || focusChange == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) {
                this.ttsHandler.post(() -> {
                    if (isDisposed) return;
                    stopSpeakingAndReleaseFocus();
                });
            }
        };
        this.channel = new MethodChannel(messenger, CHANNEL_NAME);
        this.channel.setMethodCallHandler(this);
    }

    private void postResult(@NonNull MethodChannel.Result result, @Nullable Object value) {
        mainHandler.post(() -> result.success(value));
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        switch (call.method) {
            case "tts#isAvailable":
                ttsHandler.post(() -> {
                    if (isDisposed) {
                        postResult(result, false);
                        return;
                    }
                    handleIsAvailable(result);
                });
                break;
            case "tts#speak": {
                final Object rawArgs = call.arguments;
                ttsHandler.post(() -> {
                    if (isDisposed) {
                        postResult(result, "unavailable");
                        return;
                    }
                    postResult(result, handleSpeak(rawArgs));
                });
                break;
            }
            case "tts#stop":
                // 立即返回 Dart，避免切页/关卡片主线程等待系统 TTS / AudioService 同步 Binder
                result.success(null);
                ttsHandler.post(() -> {
                    if (isDisposed) return;
                    coldStartQueue.clear();
                    stopSpeakingAndReleaseFocus();
                });
                break;
            default:
                result.notImplemented();
                break;
        }
    }

    private void handleIsAvailable(@NonNull MethodChannel.Result result) {
        if (initState == InitState.READY) {
            postResult(result, true);
            return;
        }
        if (initState == InitState.LANGUAGE_UNSUPPORTED || initState == InitState.FAILED) {
            postResult(result, false);
            return;
        }
        ensureTtsInitializing(() -> postResult(result, initState == InitState.READY));
    }

    @NonNull
    private String handleSpeak(@Nullable Object rawArgs) {
        if (!(rawArgs instanceof Map)) {
            return "failed";
        }
        @SuppressWarnings("unchecked")
        Map<String, Object> args = (Map<String, Object>) rawArgs;
        Object rawText = args.get("text");
        if (!(rawText instanceof String)) {
            return "failed";
        }
        String text = ((String) rawText).trim();
        if (text.isEmpty()) {
            return "spoken";
        }

        boolean interrupt = Boolean.TRUE.equals(args.get("interrupt"));
        boolean speakDuringCall = Boolean.TRUE.equals(args.get("speakDuringCall"));
        String customUtteranceId = args.get("utteranceId") instanceof String
                ? ((String) args.get("utteranceId")).trim()
                : null;
        if (customUtteranceId != null && customUtteranceId.isEmpty()) {
            customUtteranceId = null;
        }
        double rate = args.get("speechRate") instanceof Number
                ? ((Number) args.get("speechRate")).doubleValue()
                : 0.52;
        double volume = args.get("volume") instanceof Number
                ? ((Number) args.get("volume")).doubleValue()
                : 1.0;

        if (isVoiceCallActive() && !speakDuringCall) {
            return "skipped_in_call";
        }

        if (initState == InitState.UNINITIALIZED || initState == InitState.INITIALIZING) {
            PendingUtterance incoming = new PendingUtterance(
                    text, interrupt, rate, volume, speakDuringCall, customUtteranceId);
            if (interrupt) {
                coldStartQueue.clear();
                coldStartQueue.add(incoming);
            } else {
                if (coldStartQueue.size() >= MAX_COLD_START_QUEUE) {
                    coldStartQueue.remove(coldStartQueue.size() - 1);
                }
                coldStartQueue.add(incoming);
            }
            ensureTtsInitializing(null);
            return "queued";
        }
        if (initState == InitState.LANGUAGE_UNSUPPORTED) {
            return "language_unsupported";
        }
        if (initState != InitState.READY || tts == null) {
            return "unavailable";
        }

        return speakNow(text, interrupt, rate, volume, speakDuringCall, customUtteranceId);
    }

    private void ensureTtsInitializing(@Nullable Runnable onCompleteCallback) {
        if (onCompleteCallback != null) {
            pendingInitCallbacks.add(onCompleteCallback);
        }
        if (initState == InitState.INITIALIZING) {
            return;
        }
        initState = InitState.INITIALIZING;
        ttsHandler.removeCallbacks(initTimeoutRunnable);
        ttsHandler.postDelayed(initTimeoutRunnable, INIT_TIMEOUT_MS);
        try {
            tts = new TextToSpeech(appContext, status -> ttsHandler.post(() -> {
                ttsHandler.removeCallbacks(initTimeoutRunnable);
                if (isDisposed || tts == null || initState != InitState.INITIALIZING) {
                    if (initState == InitState.INITIALIZING) {
                        initState = InitState.FAILED;
                    }
                    flushInitCallbacks();
                    return;
                }
                if (status != TextToSpeech.SUCCESS) {
                    initState = InitState.FAILED;
                    failAndClearColdStartQueue();
                    flushInitCallbacks();
                    return;
                }
                int langRes;
                try {
                    langRes = tts.setLanguage(Locale.SIMPLIFIED_CHINESE);
                } catch (Throwable t) {
                    langRes = TextToSpeech.LANG_NOT_SUPPORTED;
                }
                if (langRes == TextToSpeech.LANG_MISSING_DATA
                        || langRes == TextToSpeech.LANG_NOT_SUPPORTED) {
                    initState = InitState.LANGUAGE_UNSUPPORTED;
                    failAndClearColdStartQueue();
                    flushInitCallbacks();
                    return;
                }

                attachProgressListener(tts);
                initState = InitState.READY;
                List<PendingUtterance> bufferedList = new ArrayList<>(coldStartQueue);
                coldStartQueue.clear();
                for (int i = 0; i < bufferedList.size(); i++) {
                    PendingUtterance buffered = bufferedList.get(i);
                    speakNow(
                            buffered.text,
                            i == 0 && buffered.interrupt,
                            buffered.speechRate,
                            buffered.volume,
                            buffered.speakDuringCall,
                            buffered.utteranceId);
                }
                flushInitCallbacks();
            }));
        } catch (Throwable t) {
            ttsHandler.removeCallbacks(initTimeoutRunnable);
            initState = InitState.FAILED;
            failAndClearColdStartQueue();
            flushInitCallbacks();
        }
    }

    private void failAndClearColdStartQueue() {
        List<PendingUtterance> dropped = new ArrayList<>(coldStartQueue);
        coldStartQueue.clear();
        for (PendingUtterance item : dropped) {
            if (item.utteranceId != null && !item.utteranceId.isEmpty()) {
                final Map<String, Object> payload = new java.util.HashMap<>();
                payload.put("utteranceId", item.utteranceId);
                payload.put("type", "error");
                mainHandler.post(() -> {
                    if (!isDisposed) {
                        channel.invokeMethod("tts#onEvent", payload);
                    }
                });
            }
        }
    }

    private void flushInitCallbacks() {
        if (pendingInitCallbacks.isEmpty()) return;
        List<Runnable> callbacks = new ArrayList<>(pendingInitCallbacks);
        pendingInitCallbacks.clear();
        if (isDisposed) return;
        for (Runnable cb : callbacks) {
            cb.run();
        }
    }

    private void attachProgressListener(@NonNull TextToSpeech engine) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            AudioAttributes attrs = new AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build();
            try {
                engine.setAudioAttributes(attrs);
            } catch (Throwable ignored) {
                // 部分定制 ROM 可能拒绝自定义 AudioAttributes，忽略即可
            }
        }

        engine.setOnUtteranceProgressListener(new UtteranceProgressListener() {
            @Override
            public void onStart(String utteranceId) {}

            @Override
            public void onDone(String utteranceId) {
                onUtteranceTerminated(utteranceId, "done");
            }

            @Override
            @SuppressWarnings("deprecation")
            public void onError(String utteranceId) {
                onUtteranceTerminated(utteranceId, "error");
            }

            @Override
            public void onError(String utteranceId, int errorCode) {
                onUtteranceTerminated(utteranceId, "error");
            }

            @Override
            public void onStop(String utteranceId, boolean interrupted) {
                onUtteranceTerminated(utteranceId, "cancelled");
            }
        });
    }

    private void onUtteranceTerminated(@Nullable String utteranceId, @NonNull String eventType) {
        ttsHandler.post(() -> {
            if (isDisposed) return;
            if (utteranceId != null) {
                pendingUtteranceIds.remove(utteranceId);
                final Map<String, Object> payload = new java.util.HashMap<>();
                payload.put("utteranceId", utteranceId);
                payload.put("type", eventType);
                mainHandler.post(() -> {
                    if (!isDisposed) {
                        channel.invokeMethod("tts#onEvent", payload);
                    }
                });
            }
            if (pendingUtteranceIds.isEmpty()) {
                ttsHandler.removeCallbacks(focusWatchdogRunnable);
                ttsHandler.removeCallbacks(deferredFocusAbandonRunnable);
                ttsHandler.postDelayed(deferredFocusAbandonRunnable, FOCUS_RELEASE_DEBOUNCE_MS);
            }
        });
    }

    @NonNull
    private String speakNow(
            @NonNull String text,
            boolean interrupt,
            double normalizedRate,
            double volume,
            boolean speakDuringCall,
            @Nullable String customUtteranceId) {
        TextToSpeech engine = tts;
        if (engine == null) {
            return "unavailable";
        }
        boolean inCall = isVoiceCallActive();
        if (inCall && !speakDuringCall) {
            return "skipped_in_call";
        }

        ttsHandler.removeCallbacks(deferredFocusAbandonRunnable);

        // 通话态下混音轻播不抢占通话音频焦点；常规态下申请 MAY_DUCK 压低背景音乐
        if (!inCall) {
            requestTransientMayDuckFocus();
        }

        float androidRate = Math.max(0.5f, Math.min(2.0f, (float) (normalizedRate * 2.0)));
        float clampedVol = Math.max(0.0f, Math.min(1.0f, (float) volume));
        String utteranceId = (customUtteranceId != null && !customUtteranceId.isEmpty())
                ? customUtteranceId
                : ("cn_nav_utt_" + utteranceCounter.incrementAndGet());
        if (interrupt) {
            pendingUtteranceIds.clear();
        }
        pendingUtteranceIds.add(utteranceId);

        Bundle params = new Bundle();
        params.putFloat(TextToSpeech.Engine.KEY_PARAM_VOLUME, clampedVol);

        int queueMode = interrupt ? TextToSpeech.QUEUE_FLUSH : TextToSpeech.QUEUE_ADD;
        int speakResult;
        try {
            engine.setSpeechRate(androidRate);
            speakResult = engine.speak(text, queueMode, params, utteranceId);
        } catch (Throwable t) {
            speakResult = TextToSpeech.ERROR;
        }

        // 红线防死锁：一旦 speak() 返回非 SUCCESS，同步移除该句并在无待播句时立即释放音频焦点
        if (speakResult != TextToSpeech.SUCCESS) {
            pendingUtteranceIds.remove(utteranceId);
            if (pendingUtteranceIds.isEmpty()) {
                ttsHandler.removeCallbacks(focusWatchdogRunnable);
                abandonAudioFocusIfHeld();
            }
            return "failed";
        }

        ttsHandler.removeCallbacks(focusWatchdogRunnable);
        ttsHandler.postDelayed(focusWatchdogRunnable, WATCHDOG_TIMEOUT_MS);
        return "spoken";
    }

    private boolean isVoiceCallActive() {
        if (audioManager == null) return false;
        int mode = audioManager.getMode();
        return mode == AudioManager.MODE_IN_COMMUNICATION
                || mode == AudioManager.MODE_IN_CALL
                || mode == AudioManager.MODE_RINGTONE;
    }

    @SuppressWarnings("deprecation")
    private void requestTransientMayDuckFocus() {
        if (audioManager == null || holdsAudioFocus) return;
        int res;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (audioFocusRequestOreo == null) {
                AudioAttributes attrs = new AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build();
                audioFocusRequestOreo = new AudioFocusRequest.Builder(
                                AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                        .setAudioAttributes(attrs)
                        .setOnAudioFocusChangeListener(focusChangeListener, ttsHandler)
                        .build();
            }
            res = audioManager.requestAudioFocus(audioFocusRequestOreo);
        } else {
            res = audioManager.requestAudioFocus(
                    focusChangeListener,
                    AudioManager.STREAM_MUSIC,
                    AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK);
        }
        holdsAudioFocus = (res == AudioManager.AUDIOFOCUS_REQUEST_GRANTED);
    }

    @SuppressWarnings("deprecation")
    private void abandonAudioFocusIfHeld() {
        if (audioManager == null || !holdsAudioFocus) return;
        holdsAudioFocus = false;
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && audioFocusRequestOreo != null) {
                audioManager.abandonAudioFocusRequest(audioFocusRequestOreo);
            } else {
                audioManager.abandonAudioFocus(focusChangeListener);
            }
        } catch (Throwable ignored) {
        }
    }

    private void stopSpeakingAndReleaseFocus() {
        pendingUtteranceIds.clear();
        ttsHandler.removeCallbacks(focusWatchdogRunnable);
        ttsHandler.removeCallbacks(deferredFocusAbandonRunnable);
        if (tts != null) {
            try {
                tts.stop();
            } catch (Throwable ignored) {
            }
        }
        abandonAudioFocusIfHeld();
    }

    void dispose() {
        channel.setMethodCallHandler(null);
        ttsHandler.post(() -> {
            if (isDisposed) return;
            isDisposed = true;
            coldStartQueue.clear();
            pendingInitCallbacks.clear();
            pendingUtteranceIds.clear();
            ttsHandler.removeCallbacksAndMessages(null);
            if (tts != null) {
                try {
                    tts.stop();
                    tts.shutdown();
                } catch (Throwable ignored) {
                }
                tts = null;
            }
            abandonAudioFocusIfHeld();
            ttsThread.quitSafely();
        });
    }
}

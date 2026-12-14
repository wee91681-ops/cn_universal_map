package cn.universal.map.cn_universal_map;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;

import io.flutter.embedding.engine.plugins.FlutterPlugin;

/**
 * Android 端插件入口（100% 纯 Java 实现，零 Kotlin 版本冲突，兼容 AGP 8/9 与 API 21–35+）。
 *
 * <ul>
 *   <li>地图渲染层：Android 默认使用纯 Dart {@code TileMapAdapter}（flutter_map v8 多源离线瓦片 + 高频双段导航渲染）；</li>
 *   <li>原生导航能力层：挂载 {@link AndroidNavTtsHandler}（{@code cn_universal_map/tts} 音频焦点与国产 ROM 防死锁 TTS）
 *       与 {@link ExternalMapLauncher}（{@code cn_universal_map/external_nav} 外部地图检测与免偏移跳转）。</li>
 * </ul>
 */
public final class CnUniversalMapPlugin implements FlutterPlugin {
    @Nullable
    private AndroidNavTtsHandler ttsHandler;
    @Nullable
    private ExternalMapLauncher externalMapLauncher;

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        ttsHandler = new AndroidNavTtsHandler(
                binding.getApplicationContext(),
                binding.getBinaryMessenger());
        externalMapLauncher = new ExternalMapLauncher(
                binding.getApplicationContext(),
                binding.getBinaryMessenger());
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        if (ttsHandler != null) {
            ttsHandler.dispose();
            ttsHandler = null;
        }
        if (externalMapLauncher != null) {
            externalMapLauncher.dispose();
            externalMapLauncher = null;
        }
    }
}

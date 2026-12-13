package cn.universal.map.cn_universal_map;

import androidx.annotation.NonNull;
import io.flutter.embedding.engine.plugins.FlutterPlugin;

/**
 * Android 端预留标准 FlutterPlugin 空壳（纯 Java 实现，100% 兼容 AGP 8/9 与任意 Kotlin 版本）。
 *
 * 一期 Android 使用纯 Dart {@code TileMapAdapter}（flutter_map 多源离线瓦片）；
 * 后续接入商业矢量 SDK（高德/腾讯/MapLibre）时直接在此扩展 PlatformViewFactory 与隐私合规桥接。
 */
public final class CnUniversalMapPlugin implements FlutterPlugin {
    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        // Reserved for future native Android vector map engine integration.
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        // No-op in tile-only phase.
    }
}

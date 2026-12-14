package cn.universal.map.cn_universal_map;

import android.content.ActivityNotFoundException;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.net.Uri;
import android.os.Build;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Map;

import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/**
 * Android 外部地图检测与跳转处理器（纯 Java 实现，配合插件内置 {@code <queries>} 支持 Android 11–15+）。
 *
 * <p>接收经 Dart 侧 {@code CoordTransform.wgs84ToGcj02} 转换后的安全坐标：
 * <ul>
 *   <li>高德地图（{@code com.autonavi.minimap}）：强制 {@code dev=0}；</li>
 *   <li>百度地图（{@code com.baidu.BaiduMap}）：强制 {@code coord_type=gcj02}；</li>
 *   <li>腾讯地图（{@code com.tencent.map}）：强制附带非空 {@code referer}；</li>
 *   <li>系统标准 {@code geo:} Intent 兜底。</li>
 * </ul>
 */
final class ExternalMapLauncher implements MethodChannel.MethodCallHandler {
    static final String CHANNEL_NAME = "cn_universal_map/external_nav";

    private static final String PKG_AMAP = "com.autonavi.minimap";
    private static final String PKG_BAIDU = "com.baidu.BaiduMap";
    private static final String PKG_TENCENT = "com.tencent.map";

    private final Context appContext;
    private final MethodChannel channel;
    private boolean isDisposed = false;

    ExternalMapLauncher(@NonNull Context context, @NonNull BinaryMessenger messenger) {
        this.appContext = context.getApplicationContext();
        this.channel = new MethodChannel(messenger, CHANNEL_NAME);
        this.channel.setMethodCallHandler(this);
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        if (isDisposed) {
            result.success(null);
            return;
        }
        switch (call.method) {
            case "externalNav#getInstalledMaps":
                result.success(queryInstalledMaps());
                break;
            case "externalNav#launch":
                result.success(handleLaunch(call));
                break;
            default:
                result.notImplemented();
                break;
        }
    }

    @NonNull
    private List<String> queryInstalledMaps() {
        PackageManager pm = appContext.getPackageManager();
        List<String> installed = new ArrayList<>(4);
        if (isPackageInstalled(pm, PKG_AMAP)) {
            installed.add("amap");
        }
        if (isPackageInstalled(pm, PKG_BAIDU)) {
            installed.add("baidu");
        }
        if (isPackageInstalled(pm, PKG_TENCENT)) {
            installed.add("tencent");
        }
        if (canResolveGeoIntent(pm)) {
            installed.add("geo");
        }
        return installed;
    }

    private boolean handleLaunch(@NonNull MethodCall call) {
        Object rawArgs = call.arguments;
        if (!(rawArgs instanceof Map)) {
            return false;
        }
        @SuppressWarnings("unchecked")
        Map<String, Object> args = (Map<String, Object>) rawArgs;

        String provider = args.get("provider") instanceof String
                ? (String) args.get("provider")
                : "";
        if (!(args.get("destLat") instanceof Number) || !(args.get("destLng") instanceof Number)) {
            return false;
        }
        double destLat = ((Number) args.get("destLat")).doubleValue();
        double destLng = ((Number) args.get("destLng")).doubleValue();
        String destName = args.get("destName") instanceof String
                ? (String) args.get("destName")
                : "目的地";
        String mode = args.get("mode") instanceof String
                ? (String) args.get("mode")
                : "driving";
        String referer = args.get("referer") instanceof String
                ? (String) args.get("referer")
                : "cn_universal_map";

        Uri targetUri = null;
        if (args.get("uri") instanceof String) {
            String prebuilt = (String) args.get("uri");
            if (!prebuilt.isEmpty()) {
                targetUri = Uri.parse(prebuilt);
            }
        }
        if (targetUri == null) {
            targetUri = buildFallbackUri(provider, destLat, destLng, destName, mode, referer);
        }
        if (targetUri == null) {
            return false;
        }

        Intent intent = new Intent(Intent.ACTION_VIEW, targetUri);
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        String targetPkg = resolveTargetPackage(provider);
        if (targetPkg != null) {
            intent.setPackage(targetPkg);
        }

        try {
            appContext.startActivity(intent);
            return true;
        } catch (ActivityNotFoundException e) {
            return false;
        } catch (Throwable t) {
            return false;
        }
    }

    @Nullable
    private static String resolveTargetPackage(@NonNull String provider) {
        switch (provider) {
            case "amap":
                return PKG_AMAP;
            case "baidu":
                return PKG_BAIDU;
            case "tencent":
                return PKG_TENCENT;
            default:
                return null;
        }
    }

    @Nullable
    private static Uri buildFallbackUri(
            @NonNull String provider,
            double destLat,
            double destLng,
            @NonNull String destName,
            @NonNull String mode,
            @NonNull String referer) {
        String dLat = String.format(Locale.US, "%.6f", destLat);
        String dLng = String.format(Locale.US, "%.6f", destLng);
        String encName = Uri.encode(destName);
        String encRef = Uri.encode(referer);

        switch (provider) {
            case "amap": {
                int t = "transit".equals(mode) ? 1 : ("walking".equals(mode) ? 2 : ("cycling".equals(mode) ? 3 : 0));
                return Uri.parse("androidamap://route/plan/?sourceApplication=" + encRef
                        + "&dlat=" + dLat + "&dlon=" + dLng + "&dname=" + encName
                        + "&dev=0&t=" + t);
            }
            case "baidu": {
                String bdMode = "cycling".equals(mode) ? "riding" : mode;
                String destSpec = Uri.encode("latlng:" + dLat + "," + dLng + "|name:" + destName);
                return Uri.parse("baidumap://map/direction?destination=" + destSpec
                        + "&coord_type=gcj02&mode=" + bdMode + "&src=" + encRef);
            }
            case "tencent": {
                String qqType = "walking".equals(mode)
                        ? "walk"
                        : ("cycling".equals(mode) ? "bike" : ("transit".equals(mode) ? "bus" : "drive"));
                return Uri.parse("qqmap://map/routeplan?type=" + qqType
                        + "&to=" + encName + "&tocoord=" + dLat + "," + dLng
                        + "&referer=" + encRef);
            }
            case "geo": {
                String query = Uri.encode(dLat + "," + dLng + "(" + destName + ")");
                return Uri.parse("geo:" + dLat + "," + dLng + "?q=" + query);
            }
            default:
                return null;
        }
    }

    @SuppressWarnings("deprecation")
    private static boolean isPackageInstalled(@NonNull PackageManager pm, @NonNull String packageName) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0));
            } else {
                pm.getPackageInfo(packageName, 0);
            }
            return true;
        } catch (PackageManager.NameNotFoundException e) {
            return false;
        } catch (Throwable t) {
            return false;
        }
    }

    @SuppressWarnings("deprecation")
    private static boolean canResolveGeoIntent(@NonNull PackageManager pm) {
        Intent probe = new Intent(Intent.ACTION_VIEW, Uri.parse("geo:39.9042,116.4074"));
        try {
            ResolveInfo info;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                info = pm.resolveActivity(probe, PackageManager.ResolveInfoFlags.of(0));
            } else {
                info = pm.resolveActivity(probe, 0);
            }
            return info != null;
        } catch (Throwable t) {
            return false;
        }
    }

    void dispose() {
        if (isDisposed) return;
        isDisposed = true;
        channel.setMethodCallHandler(null);
    }
}

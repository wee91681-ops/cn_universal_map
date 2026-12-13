# `cn_universal_map` 使用文档

`cn_universal_map` 是面向国内业务场景的跨端统一地图 Flutter 插件：

- **iOS 端**：内置原生 Apple `MapKit`（`MKMapView`），中国内地免费使用高德矢量底图，支持 120Hz ProMotion、App 内深浅色热同步、原生朝向蓝点、原生聚合与实时路况，并提供 SwiftPM + CocoaPods 双轨打包。
- **Android / 降级 / 测试端**：基于 `flutter_map` v8+ 多源离线瓦片，支持整层深色滤镜、48dp 屏幕步长导航方向箭头、内置脉冲蓝点与 `TileSourceConfig` 响应式热更新；同时预留隐私合规门面与 Android 插件壳，便于后续零侵入切换商业矢量引擎。
- **统一 WGS-84 契约**：所有对外入参/出参经纬度严格为 **WGS-84**，插件内部按 GCJ-02 偏移区（中国内地及海南岛）精细边界多边形自动透明纠偏，业务层零感知且绝不误伤港澳台及日韩东南亚等非偏移区。

---

## 1. 环境要求与安装引入

### 环境要求
- Flutter `>= 3.41.0`（已在 Flutter `3.50.1` / Dart `3.14.0` 验证通过）
- Dart `^3.10.0`
- iOS `>= 15.0`（支持 SwiftPM 与 CocoaPods 双轨）
- Android `minSdk >= 21`

### 在宿主 `pubspec.yaml` 中引入

**本地路径依赖（推荐多仓同级开发）**：
```yaml
dependencies:
  cn_universal_map:
    path: ../../cn_universal_map
```

> **重要（SwiftPM 目录名约束）**：本地 `path` 引入时，插件目录名必须保持为 `cn_universal_map`，切勿随意改名，否则会触发 Flutter SwiftPM 回退拷贝模式。

**Git 仓库依赖**：
```yaml
dependencies:
  cn_universal_map:
    git:
      url: https://github.com/wee91681-ops/cn_universal_map.git
      ref: v0.1.0
```

### iOS 端原生配置（宿主）
1. **定位权限**：若开启 `myLocationEnabled: true`，请在宿主 `ios/Runner/Info.plist` 中声明：
   ```xml
   <key>NSLocationWhenInUseUsageDescription</key>
   <string>用于展示您的当前位置及周边服务距离</string>
   ```
2. **宿主 `AppDelegate` 零改动**：插件遵循标准 `FlutterPlugin` 自动注册机制，无需手动修改 `AppDelegate.swift`。
3. **多 Target 隔离**：若宿主包含 Widget / NotificationService 等 App Extension，请确保 `FlutterGeneratedPluginSwiftPackage` 仅链接到主 Target `Runner`。

---

## 2. 全局初始化与隐私合规

建议在 App 启动（`main()`）及用户同意《隐私政策》后调用全局门面 `CnUniversalMap`：

```dart
import 'package:cn_universal_map/cn_universal_map.dart';

void initMapPlugin({
  required BaseCacheManager tileCacheManager,
  required MapLogCallback logger,
}) {
  // 1. 注入全局默认配置（零宿主单例耦合）
  CnUniversalMap.configure(
    MapPluginConfig(
      enginePreference: MapEnginePreference.auto, // iOS -> MapKit, Android -> 瓦片
      defaultTileSource: TileSourceConfig.amapDefault(
        userAgentPackageName: 'com.yourcompany.app',
        headers: const {'Referer': 'https://your-domain.com/'},
        cacheManager: tileCacheManager,
      ),
      androidSurfaceMode: AndroidMapSurfaceMode.textureView,
      logger: logger,
      enableDebugCoordGuard: true, // Debug 模式自动告警 (0, 0) 或越界坐标
    ),
  );
}

// 2. 用户点击同意隐私协议后调用（预留给后续 Android 商业矢量 SDK 合规前置）
Future<void> onUserAgreedPrivacy() async {
  await CnUniversalMap.setPrivacyAgreed(isShow: true, isAgreed: true);
}
```

### 自定义多源瓦片（高德 / 天地图 / 卫星图）

```dart
// 示例：天地图（矢量底图 + 透明注记层，WGS-84 坐标系）
final tiandituConfig = TileSourceConfig(
  baseUrlTemplate:
      'https://t{s}.tianditu.gov.cn/vec_w/wmts?SERVICE=WMTS&REQUEST=GetTile&VERSION=1.0.0&LAYER=vec&STYLE=default&TILEMATRIXSET=w&FORMAT=tiles&TILEMATRIX={z}&TILEROW={y}&TILECOL={x}&tk=$tiandituKey',
  annotationUrlTemplate:
      'https://t{s}.tianditu.gov.cn/cva_w/wmts?SERVICE=WMTS&REQUEST=GetTile&VERSION=1.0.0&LAYER=cva&STYLE=default&TILEMATRIXSET=w&FORMAT=tiles&TILEMATRIX={z}&TILEROW={y}&TILECOL={x}&tk=$tiandituKey',
  subdomains: const ['0', '1', '2', '3', '4', '5', '6', '7'],
  coordSystem: TileCoordSystem.wgs84,
  userAgentPackageName: 'com.yourcompany.app',
  cacheManager: yourCacheManager,
);
```

> `UniversalMapView.tileSourceConfig` 支持**响应式热更新**：当宿主异步拉取完远程配置后直接 `setState` 传入新的 `TileSourceConfig`，底图与坐标系会自动切换。

---

## 3. 快速上手（基础地图 + 标点 + 路线 + 控制器）

```dart
import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:flutter/material.dart';

class OrderMapPage extends StatefulWidget {
  const OrderMapPage({super.key});

  @override
  State<OrderMapPage> createState() => _OrderMapPageState();
}

class _OrderMapPageState extends State<OrderMapPage> {
  final UniversalMapController _controller = UniversalMapController();

  // 所有坐标均严格传 WGS-84
  static const _start = LatLng(30.6635, 104.0580);
  static const _end = LatLng(30.6512, 104.0765);
  LatLng? _userWgs84 = const LatLng(30.6586, 104.0648);

  @override
  void initState() {
    super.initState();
    // 即使首帧原生 UiKitView 尚未就绪，控制器会自动入队缓冲并在就绪瞬间自动重放
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _controller.fitBounds(
        points: const [_start, _end],
        padding: const EdgeInsets.fromLTRB(44, 96, 44, 320),
        maxZoom: 15.8,
      );
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return UniversalMapView(
      controller: _controller,
      initialCameraPosition: const CameraPosition(target: _start, zoom: 14.5),
      isDark: isDark,
      myLocationEnabled: true,
      // iOS 使用原生带朝向蓝点并忽略此值；Android 瓦片自动渲染内置脉冲蓝点
      myLocationOverride: _userWgs84,
      markers: {
        MapMarker(
          id: 'start',
          position: _start,
          icon: const MapIcon.asset('assets/icons/map_marker_start.png'),
          width: 36,
          height: 45,
          anchor: const Offset(0.5, 1.0), // 水滴针尖底部对准坐标
          onTap: () => debugPrint('点击起点'),
        ),
        MapMarker(
          id: 'end',
          position: _end,
          icon: const MapIcon.asset('assets/icons/map_marker_end.png'),
          width: 36,
          height: 45,
          anchor: const Offset(0.5, 1.0),
          onTap: () => debugPrint('点击终点'),
        ),
      },
      polylines: const {
        MapPolyline(
          id: 'route',
          points: [_start, LatLng(30.6580, 104.0670), _end],
          color: Color(0xFF1677FF),
          width: 5.0,
          showDirectionArrows: true, // 双端统一 48dp/pt 步长方向箭头
        ),
      },
      onMapReady: () => setState(() {}), // 刷新 capabilities 驱动的功能按钮
      onTap: (latLng) => debugPrint('点击地图(WGS-84): $latLng'),
    );
  }
}
```

---

## 4. 核心场景实战指南

### 4.1 选点页（区分手势拖动与代码移图）

插件已彻底去除顶层 300ms 延迟补丁，`onCameraMoveEnd` 由双端引擎保证**真实停稳时触发**并携带 `pos.hasGesture`，业务层无需再写 `_isProgrammaticMove + Future.delayed(800ms)`：

```dart
UniversalMapView(
  controller: _controller,
  initialCameraPosition: CameraPosition(target: _center, zoom: 17.0),
  onCameraMove: (pos) {
    if (pos.hasGesture && !_isDragging) {
      setState(() => _isDragging = true); // 抬起中心大头针动画
    }
  },
  onCameraMoveEnd: (pos) {
    if (!pos.hasGesture) return; // 自动忽略代码调用 moveCamera 引发的回调
    setState(() {
      _isDragging = false;
      _center = pos.target; // 已还原为精确 WGS-84，与中心针 100% 对齐
    });
    _reverseGeocode(pos.target);
  },
);
```

### 4.2 全屏地图 + 底部抽屉避让居中

在有顶部浮岛和底部 `DraggableScrollableSheet` 的页面，直接传入上下遮挡高度即可将目标点视觉居中到可视区正中（底层采用纯数学旋转 Mercator 偏移，不破坏水印位置与 `pointToLatLng`）：

```dart
await _controller.moveCamera(
  target: userWgs84,
  zoom: 15.0,
  resetRotation: true,
  topOverlayHeight: MediaQuery.paddingOf(context).top + 64.0,
  bottomOverlayHeight: screenHeight * currentDrawerExtent,
);
```

> **手势共存说明**：iOS 端内置 `EdgeBackFriendlyEagerGestureRecognizer`，屏幕左侧 `0~24pt` 自动让位给系统边缘右滑返回，其余裸露地图区域多指操作直达 `MKMapView`，上层 `Stack` 中的抽屉与按钮不会穿透。

### 4.3 动态价格/文字气泡标点（L2 `MarkerIconGenerator`）

原生 `MKAnnotationView` 不支持直接渲染 Flutter Widget。需要展示价格气泡、门店标签等动态图标时，使用内置 `MarkerIconGenerator` 生成带确定性 `cacheKey` 的 `MapIcon`：

```dart
final _iconGen = MarkerIconGenerator(maxEntries: 128);

Future<MapMarker> buildPriceMarker(String orderId, LatLng pos, String price) async {
  final bubble = await _iconGen.createTextBubble(
    text: '¥$price',
    style: const MarkerBubbleStyle(
      backgroundColor: Color(0xFFFF6A00),
      textColor: Color(0xFFFFFFFF),
      fontSize: 13,
    ),
  );
  return MapMarker(
    id: orderId,
    position: pos,
    icon: bubble.icon, // 同一 cacheKey 在 iOS 通道上全局只传输一次字节流
    width: bubble.logicalSize.width,
    height: bubble.logicalSize.height,
    anchor: const Offset(0.5, 1.0),
  );
}
```

### 4.4 电子围栏（`MapCircle` / `MapPolygon`）与原生聚合

```dart
UniversalMapView(
  initialCameraPosition: const CameraPosition(target: center, zoom: 14),
  circles: const {
    MapCircle(
      id: 'dispatch_radius',
      center: center,
      radiusMeters: 1500,
      fillColor: Color(0x221677FF),
      strokeColor: Color(0xFF1677FF),
      strokeWidth: 2,
    ),
  },
  polygons: const {
    MapPolygon(
      id: 'service_zone',
      points: [p1, p2, p3, p4],
      fillColor: Color(0x2200B578),
      strokeColor: Color(0xFF00B578),
    ),
  },
  markers: {
    MapMarker(
      id: 'poi_1',
      position: p1,
      icon: const MapIcon.asset('assets/icons/poi.png'),
      clusterGroupId: 'nearby_orders', // iOS 自动启用原生 MKAnnotationView 聚合
    ),
  },
);
```

### 4.5 能力探测与一键降级

不要在业务层写 `if (Platform.isIOS)`，统一通过 `controller.capabilities` 按能力渲染控件：

```dart
final caps = _controller.capabilities;

Row(
  children: [
    if (caps.supportsTraffic)
      IconButton(
        icon: const Icon(Icons.traffic),
        onPressed: () => setState(() => _showTraffic = !_showTraffic),
      ),
    if (caps.supportsSatellite)
      IconButton(
        icon: const Icon(Icons.satellite_alt),
        onPressed: () => setState(() => _mapStyle =
            _mapStyle == MapStyle.standard ? MapStyle.satellite : MapStyle.standard),
      ),
  ],
);
```

**一键降级兜底**：任意页面或全局配置中设置 `enginePreference: MapEnginePreference.tileOnly` 即可在 iOS 上即时回退至纯 Dart 瓦片引擎。

---

## 5. 核心 API 速查表

### `UniversalMapView` 属性

| 属性 | 类型 | 默认值 | 说明 |
| :--- | :--- | :--- | :--- |
| `initialCameraPosition` | `CameraPosition` | 必填 | 初始中心（WGS-84）、缩放级别与朝向 |
| `controller` | `UniversalMapController?` | `null` | 相机控制与能力探测控制器 |
| `markers` | `Set<MapMarker>` | `{}` | 标注点集合（iOS 增量 Diff，忽略 `onTap`/`child` 变化） |
| `polylines` | `Set<MapPolyline>` | `{}` | 路线折线集合（支持虚线与 48dp/pt 方向箭头） |
| `circles` | `Set<MapCircle>` | `{}` | 圆形电子围栏集合 |
| `polygons` | `Set<MapPolygon>` | `{}` | 多边形电子围栏集合 |
| `myLocationEnabled` | `bool` | `true` | 是否显示用户定位蓝点 |
| `myLocationOverride` | `LatLng?` | `null` | 供 Android 瓦片渲染内置脉冲蓝点（WGS-84）；iOS 原生忽略 |
| `isDark` | `bool` | `false` | 深色地图底图热同步（不强制跟随系统） |
| `showTraffic` | `bool` | `false` | 实时路况开关（需 `capabilities.supportsTraffic`） |
| `mapStyle` | `MapStyle` | `standard` | 标准底图 / 卫星影像 |
| `attributionBottomInset` | `double` | `0.0` | 静态法律水印底边距（全屏抽屉合规避让用） |
| `tileSourceConfig` | `TileSourceConfig?` | 全局配置 | 瓦片源配置（支持响应式热切换） |
| `enginePreference` | `MapEnginePreference?` | `auto` | 引擎路由策略（`auto` / `tileOnly`） |
| `onCameraMove` | `CameraCallback?` | `null` | 拖动/缩放过程回调（带 `hasGesture`） |
| `onCameraMoveEnd` | `CameraCallback?` | `null` | 真实停稳回调（带 `hasGesture`） |
| `onTap` | `TapCallback?` | `null` | 点击空白地图回调（WGS-84） |
| `onMapReady` | `VoidCallback?` | `null` | 引擎视图与控制器就绪回调 |

### `UniversalMapController` 方法

| 方法 / 属性 | 说明 |
| :--- | :--- |
| `moveCamera({target, zoom, resetRotation, animated, topOverlayHeight, bottomOverlayHeight})` | 移动相机并按上下遮挡区视觉居中（未就绪自动缓冲重放） |
| `fitBounds({points, padding, maxZoom, resetRotation, animated})` | 框选多点；空点安全忽略，单点自动降级 `moveCamera` |
| `resetNorth({animated})` | 恢复 0° 正北朝向 |
| `pointToLatLng(Offset localPoint)` | 将相对地图左上角的局部逻辑坐标（dp/pt）转为 WGS-84 |
| `capabilities` | 只读 `MapCapabilities` 能力快照 |
| `isAttached` | 是否已绑定活跃底层引擎 |
| `dispose()` | 释放控制器及关联资源 |

### `CoordTransform` 静态工具

| 方法 | 说明 |
| :--- | :--- |
| `isInChinaMainland(lat, lng)` | GCJ-02 偏移区精细多边形判定（覆盖中国内地及海南岛，排除港澳台及日韩东南亚等非偏移区） |
| `wgs84ToGcj02(LatLng)` / `gcj02ToWgs84(LatLng)` | WGS-84 ↔ GCJ-02（3 次迭代逆算，误差 `< 0.01m`） |
| `wgs84ToBd09(LatLng)` / `bd09ToWgs84(LatLng)` | WGS-84 ↔ BD-09 |
| `wgs84ToTile(LatLng, TileCoordSystem)` / `tileToWgs84(...)` | 按瓦片坐标系自动转换 |

---

## 6. 单元测试与性能最佳实践

1. **在 `flutter test` 中零成本运行**：插件自动检测 `FLUTTER_TEST` 环境变量并切至纯 Dart 瓦片后端；测试时可通过 `TileSourceConfig(tileProviderOverride: yourMemoryTileProvider)` 屏蔽网络瓦片请求，或通过 `AppleMapAdapter(platformViewBuilder: ...)` 拦截并断言 iOS `MethodChannel` 协议。
2. **大路线性能优化**：请将算路得到的 `List<LatLng>` 缓存为状态字段（保持对象引用不变），`AppleMapAdapter` 在折线 Diff 时会先触发 `identical` O(1) 引用短路，在 120fps 拖动抽屉触发 `build()` 时实现零遍历、零通道开销。
3. **避免重复传图**：动态图标请务必使用 `MapIcon.bytes(bytes, cacheKey: '稳定语义键')`，切勿在每次 `build` 时使用随机 UUID 作为 `cacheKey`。
4. **切勿直接用 Xcode 单独打开 `ios/cn_universal_map/Package.swift`**：`../FlutterFramework` 由 `flutter build --config-only` 在宿主或 `example/` 的 `ios/Flutter/ephemeral/Packages/` 中生成，调试原生 Swift 代码请先在 `example/` 运行 `flutter pub get`，再用 Xcode 打开 `example/ios/Runner.xcworkspace`。

# `cn_universal_map` 使用文档

`cn_universal_map` 是面向国内业务场景的跨端统一地图与 App 内导航 Flutter 插件（当前版本：`v0.6.15`）：

- **iOS 端**：内置原生 Apple `MapKit`（`MKMapView`），中国内地免费使用高德矢量底图，支持 120Hz ProMotion、App 内深浅色热同步、原生朝向蓝点、原生聚合展开与 `onClusterTap`、实时路况，并提供 SwiftPM + CocoaPods 双轨打包；`v0.2.0+` 起支持延迟至真实非零尺寸挂载、RPC Ready 握手、冷启动相机防回弹守卫及 `layoutMargins` 与相机解耦。
- **Android / 降级 / 测试端**：基于 `flutter_map` v8+ 多源离线瓦片（支持 `maxNativeZoom` 高倍拉伸防破图），支持整层深色滤镜、48dp 屏幕步长导航方向箭头、内置脉冲蓝点、`TileSourceConfig` 响应式热更新与 **260ms 可手势打断平滑相机过渡动画**；Android 原生壳坚持 100% 纯 Java 零 Kotlin 依赖，兼容 AGP 8/9。
- **跨端智能相机构图与可视边界（v0.3.0）**：内置纯数学 Web Mercator 感知型构图求解器 `MapCameraFramingSolver`、`controller.frameScene(...)` 与 `controller.resolveViewportBounds(...)`，自动耦合标点像素包络、折线弧长质心、上下抽屉遮挡与局部悬浮控件障碍框，双端构图 100% 一致。
- **App 内逐转向导航、原生语音与外部地图兜底（v0.6.0）**：独立出口 `package:cn_universal_map/navigation.dart` 提供零后端锁定的纯函数多途经点导航内核（`NavEngine` / `NavSessionController` / `ValhallaRouteParser`）、零重建单通道原子帧跟车（iOS 60fps `CADisplayLink` 3D 跟车 + 双段无闪烁折线；Android `Curves.linear` + 自定义视口裁剪双段折线）、VoIP 共存与防焦点死锁的原生 TTS（`NavTtsService`）及国内外免偏移外部地图一键跳转（`ExternalMapLauncher`）。
- **统一 WGS-84 契约**：所有对外入参/出参经纬度严格为 **WGS-84**，插件内部按 GCJ-02 偏移区（中国内地及海南岛）精细边界多边形自动透明纠偏，业务层零感知且绝不误伤港澳台及日韩东南亚等非偏移区。

> 完整版本变更记录请参阅 [CHANGELOG.md](./CHANGELOG.md)。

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
      ref: v0.6.15
```

### iOS 端原生配置（宿主）
1. **定位权限**：若开启 `myLocationEnabled: true`，请在宿主 `ios/Runner/Info.plist` 中声明：
   ```xml
   <key>NSLocationWhenInUseUsageDescription</key>
   <string>用于展示您的当前位置及周边服务距离</string>
   ```
2. **外部导航地图检测（如使用 `ExternalMapLauncher`）**：请在宿主 `ios/Runner/Info.plist` 中声明：
   ```xml
   <key>LSApplicationQueriesSchemes</key>
   <array>
     <string>iosamap</string>
     <string>baidumap</string>
     <string>qqmap</string>
   </array>
   ```
   > Android 端插件已在 `android/src/main/AndroidManifest.xml` 内置 `<queries>` 声明（覆盖高德、百度、腾讯及 `geo:` Intent），由 Gradle Manifest Merger 自动合并，宿主无需额外配置。
3. **宿主 `AppDelegate` 零改动**：插件遵循标准 `FlutterPlugin` 自动注册机制，无需手动修改 `AppDelegate.swift`。
4. **多 Target 隔离**：若宿主包含 Widget / NotificationService 等 App Extension，请确保 `FlutterGeneratedPluginSwiftPackage` 仅链接到主 Target `Runner`。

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
      onMapReady: () => setState(() {}), // 视图几何与控制器就绪后刷新 capabilities 按钮
      onTap: (latLng) => debugPrint('点击地图(WGS-84): $latLng'),
    );
  }
}
```

---

## 4. 核心场景实战指南

### 4.1 选点页（区分手势拖动与代码移图）

插件已彻底去除顶层 300ms 延迟补丁，`onCameraMoveEnd` 由双端引擎保证**真实停稳时触发**（并自动合并去重），同时严格区分用户手势（`hasGesture: true`）与代码移图（`hasGesture: false`），业务层无需再写 `_isProgrammaticMove + Future.delayed(800ms)`：

- **iOS 端**：冷启动延迟至非零真实尺寸挂载 + 相机守卫，彻底杜绝初始化阶段误报 `hasGesture: true` 或跳回中国/世界全图的问题。
- **Android / 瓦片端**：`moveCamera` / `resetNorth` 支持 260ms 可手势打断平滑过渡动画，并在编程移图结束后同样对齐触发 `onCameraMoveEnd(hasGesture: false)`。
- **`onMapReady` 严格契约**：触发时保证底层视图已完成有效非零尺寸布局、`initialCameraPosition` 已落盘、`controller` 已挂载（并重放完排队指令）、`pointToLatLng` 立即可用；且不阻塞等待网络瓦片加载，飞行模式/弱网下同样即时触发。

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

### 4.2 感知型智能场景构图（`frameScene`）与悬浮障碍避让（v0.3.0）

对于包含**顶部浮岛、底部可拖拽抽屉、局部悬浮按钮、路线折线与带尺寸/锚点标点**的复杂业务页面，推荐使用 `controller.frameScene(...)` 替代手工估算 `fitBounds` 边距：

- **真实像素包络耦合**：自动读取 `MapMarker.width / height / anchor`（例如水滴针向上伸出 45pt）和 `MapPolyline` 弧长质心，确保标点头顶和路线弯道不被上下遮挡裁切。
- **显著性权重**：通过 `weightedPolylines` / `weightedMarkers` 为主路线（如 `1.0`）与引导段（如 `0.45`）分配视觉权重。
- **温和光学焦点**：当底部抽屉遮挡明显高于顶部时，自动在安全余量内将视觉重心对齐至净舞台水平正中、垂直偏上 3.8% 的光学舒适点。
- **悬浮控件障碍避让**：传入局部悬浮按钮/气泡的 `List<Rect> obstacles`，优先在安全余量内零损平移避让，余量不足时自动择取最高 `zoom` 的避让边界。
- **全屏抽屉安全跳过**：若净舞台高度低于 `minStageHeight`（默认 `120.0`），安全跳过移图并返回 `null`。

```dart
final solution = await _controller.frameScene(
  viewportSize: MediaQuery.sizeOf(context),
  topObstruction: MediaQuery.paddingOf(context).top + 64.0,
  bottomObstruction: screenHeight * currentDrawerExtent,
  weightedPolylines: [
    MapFramingPolyline.fromMapPolyline(mainRoute, salienceWeight: 1.0),
    MapFramingPolyline.fromMapPolyline(approachRoute, salienceWeight: 0.45),
  ],
  markers: currentMarkers,
  obstacles: [
    // 右下角悬浮定位/路况按钮的局部屏幕矩形（相对地图左上角）
    Rect.fromLTWH(screenWidth - 64, stageBottom - 120, 52, 108),
  ],
  minStageHeight: 120.0,
  minContextSpanMeters: 250.0,
  animated: true,
);
```

> **引导段 vs 主体路线焦点失衡评估**：当用户当前位置距离任务主路线非常远时，可调用 `MapCameraFramingSolver.evaluateFocus(approachOrigin: userPos, primaryNodes: [start, end])`，根据返回的 `showFocusToggle` 与 `preferPrimaryRouteByDefault` 决定是否展示「看全程 / 聚焦主路线」切换按钮。

#### 单点避让居中（`moveCamera`）

若只需将单个目标点视觉居中到可视区正中，可直接调用 `moveCamera` 并传入上下遮挡高度（底层采用纯数学旋转 Mercator 偏移；iOS 端 `attributionBottomInset` 已与相机解耦，不破坏水印位置与 `pointToLatLng`）：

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

### 4.3 读取当前屏幕可视边界（`resolveViewportBounds`）

按当前视野拉取周边订单/门店或做屏内覆盖物裁剪时，使用 `controller.resolveViewportBounds(...)`（优先通过引擎真实屏幕角点反投，未挂载时自动退回 Web Mercator 估算，并默认向外扩展 `10%` 缓冲区防边缘微移抖动）：

```dart
final bounds = await _controller.resolveViewportBounds(
  viewportSize: MediaQuery.sizeOf(context),
  fallbackCenter: _lastCameraPos.target,
  fallbackZoom: _lastCameraPos.zoom,
  bufferRatio: 0.10,
);

final visibleOrders = allOrders
    .where((o) => bounds.contains(o.lat, o.lng))
    .toList();
```

### 4.4 动态价格/文字气泡标点（L2 `MarkerIconGenerator`）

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

### 4.5 电子围栏（`MapCircle` / `MapPolygon`）与原生聚合（`onClusterTap`）

在 iOS 端配置 `clusterGroupId` 后自动启用原生 `MKAnnotationView` 聚合；点击聚合气泡时，插件会自动放大以展开成员标点；当多个标点完全同坐标或已达最大缩放级别无法继续散开时，触发 `onClusterTap(markerIds)` 交由业务层弹出列表选择：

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
  onClusterTap: (markerIds) {
    debugPrint('同坐标/最大缩放聚合点击，成员 ID: $markerIds');
  },
);
```

### 4.6 能力探测与一键降级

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
| `controller` | `UniversalMapController?` | `null` | 相机控制、智能构图与能力探测控制器 |
| `markers` | `Set<MapMarker>` | `{}` | 标注点集合（iOS 增量 Diff，忽略 `onTap`/`child` 变化） |
| `polylines` | `Set<MapPolyline>` | `{}` | 路线折线集合（支持虚线与 48dp/pt 方向箭头） |
| `circles` | `Set<MapCircle>` | `{}` | 圆形电子围栏集合 |
| `polygons` | `Set<MapPolygon>` | `{}` | 多边形电子围栏集合 |
| `myLocationEnabled` | `bool` | `true` | 是否显示用户定位蓝点 |
| `myLocationOverride` | `LatLng?` | `null` | 供 Android 瓦片渲染内置脉冲蓝点（WGS-84）；iOS 原生忽略 |
| `isDark` | `bool` | `false` | 深色地图底图热同步（不强制跟随系统） |
| `showTraffic` | `bool` | `false` | 实时路况开关（需 `capabilities.supportsTraffic`） |
| `mapStyle` | `MapStyle` | `standard` | 标准底图 / 卫星影像 |
| `attributionBottomInset` | `double` | `0.0` | 静态法律水印安全底边距（与相机数学中心解耦，仅作合规避让） |
| `attributionTopSafeClearance` | `double?` | `null` | 可选顶部安全净空（供 iOS 原生 `layoutMargins` 上界钳制与 Dart `computeBottomSafeMetrics` 严格对齐） |
| `tileSourceConfig` | `TileSourceConfig?` | 全局配置 | 瓦片源配置（支持响应式热切换） |
| `enginePreference` | `MapEnginePreference?` | `auto` | 引擎路由策略（`auto` / `tileOnly`） |
| `adapterOverride` | `MapSDKAdapter?` | `null` | 可选自定义适配器注入（单测或扩展第三方矢量引擎） |
| `onCameraMove` | `CameraCallback?` | `null` | 拖动/缩放过程回调（带 `hasGesture`） |
| `onCameraMoveEnd` | `CameraCallback?` | `null` | 真实停稳回调（双端统一去重合并，带 `hasGesture`） |
| `onTap` | `TapCallback?` | `null` | 点击空白地图回调（WGS-84） |
| `onClusterTap` | `ClusterTapCallback?` | `null` | 同坐标或最大缩放聚合无法继续展开时的成员 ID 列表回调 |
| `onMapReady` | `VoidCallback?` | `null` | 视图非零布局 + 初始相机 + 控制器就绪回调（不阻塞网络瓦片） |

### `UniversalMapController` 方法

| 方法 / 属性 | 说明 |
| :--- | :--- |
| `moveCamera({target, zoom, resetRotation, animated, topOverlayHeight, bottomOverlayHeight})` | 移动相机并按上下遮挡区视觉居中（未就绪自动缓冲重放；瓦片端支持 260ms 可打断平滑过渡） |
| `fitBounds({points, padding, maxZoom, resetRotation, animated})` | 框选多点；空点安全忽略，单点自动降级 `moveCamera` |
| `frameScene({viewportSize, topObstruction, bottomObstruction, polylines, weightedPolylines, markers, weightedMarkers, obstacles, minStageHeight, minContextSpanMeters, animated})` | 感知型智能场景构图，一次性求解最优 `(targetCenter, targetZoom)` 并驱动相机，返回 `MapFramingSolution?` |
| `resolveViewportBounds({viewportSize, fallbackCenter, fallbackZoom, bufferRatio})` | 读取当前屏幕 WGS-84 可视边界（优先真实角点反投，未挂载自动退回估算） |
| `resetNorth({animated})` | 恢复 0° 正北朝向（瓦片端支持 260ms 可打断平滑过渡） |
| `pointToLatLng(Offset localPoint)` | 将相对地图左上角的局部逻辑坐标（dp/pt）转为 WGS-84 |
| `nextNavigationFrameSeq()` / `nextNavigationFollowToken()` | 分配全局单调递增的导航原子帧序号与跟车令牌（跨重算/热替换永不回退） |
| `syncNavigationFrame(NavigationFrameUpdate)` | 命令式单通道原子同步 3D 跟车相机、独立导航车标与双段折线进度（零业务树重建） |
| `clearNavigationSession({polylineId, resetPitchToZero})` | 清理导航态、隐藏车标并复位折线与 3D 俯仰角 |
| `onUserCameraTakeover` | 原生/瓦片用户手势接管事件流（发射被中断的 `releasedFollowToken`） |
| `capabilities` | 只读 `MapCapabilities` 能力快照（含 `supports3DPitch`、`supportsNavigationPuck`、`attributionBandHeight`） |
| `capabilitiesListenable` | `ValueListenable<MapCapabilities>`，便于宿主响应式订阅引擎能力变化 |
| `computeBottomSafeMetrics(...)` | 基于底部面板高度计算跨端统一 `MapBottomSafeMetrics`（含水印底边距、悬浮控件安全底边与相机净底部遮挡） |
| `computeFloatingControlLayout(...)` | 计算悬浮控件相对底部面板与顶部安全区的避让定位与渐隐透明度（返回 `MapFloatingControlLayout`） |
| `isAttached` | 是否已绑定活跃底层引擎 |
| `dispose()` | 释放控制器及关联资源 |

---

## 5.1 App 内逐转向导航、原生语音与外部地图兜底（`v0.6.0`）

导航内核通过独立库出口 `package:cn_universal_map/navigation.dart` 提供，**零算路后端锁定**：

```dart
import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:cn_universal_map/navigation.dart';

// 1. 解析任意算路源（内置 ValhallaRouteParser 支持 multi-leg，或 SimplePolylineRouteParser 兜底）
final route = const ValhallaRouteParser().parse(valhallaJson);

// 2. 启动导航会话（纯函数 NavEngine + 前后台自动解耦 + 防雪崩重算）
final tts = NavTtsService();
final session = NavSessionController(
  initialRoute: route,
  renderer: mapController,
  routePolylineId: 'active_route',
  onVoiceEvent: tts.speakEvent,
  rerouteProvider: (req) async {
    // req.remainingWaypoints 已自动剔除已到达途经点；req.origin 携带当前航向与车速
    final newJson = await myRoutingApi.reroute(req);
    return const ValhallaRouteParser().parse(newJson);
  },
)..start();

// 3. 持续注入宿主定位流（严格 WGS-84，1Hz 零 Flutter rebuild）
session.ingestLocation(
  NavLocation(
    position: LatLng(lat, lng),
    heading: heading,
    speedMps: speed,
    horizontalAccuracyM: accuracy,
    timestamp: timestamp,
  ),
);

// 4. 复杂立交桥或用户主动切换时，一键唤起外部导航（自动按多边形转 GCJ-02 并固化各端免偏移参数）
final launcher = ExternalMapLauncher();
final installed = await launcher.getInstalledMaps();
if (installed.isNotEmpty) {
  await launcher.launchNavigation(
    provider: installed.first,
    destination: route.legs.last.targetWaypoint,
    destinationName: '目的地',
    appReferer: 'your_app_name',
  );
}
```

### `MapCameraFramingSolver` 与 `MapViewportBounds`

| 类 / 方法 | 说明 |
| :--- | :--- |
| `MapCameraFramingSolver.solve(...)` | 纯数学求解最优 `(targetCenter, targetZoom)` 与安全内容框 `safeContentRect` |
| `MapCameraFramingSolver.evaluateFocus({approachOrigin, primaryNodes})` | 评估外部起点与主体路线跨度失衡，返回 `MapRouteFocusEvaluation` |
| `MapCameraFramingSolver.projectToWorldZ0` / `unprojectFromWorldZ0` / `projectToScreen` | Web Mercator 正/反向投影与屏幕像素投影工具 |
| `MapViewportBounds.estimateFromCamera({center, zoom, viewportSize})` | 无引擎挂载时基于相机参数估算可视经纬度矩形 |
| `MapViewportBounds.expandedBy(ratio)` / `contains(lat, lng)` / `containsLatLng(point)` | 缓冲区扩展与点位包含判断 |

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

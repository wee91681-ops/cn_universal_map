# Changelog

All notable changes to `cn_universal_map` will be documented in this file.

## [0.6.32] - 2026-12-20

### Fixed
- **修复 Android `javac` 确定性赋值编译错误**：将 `AndroidNavTtsHandler.focusChangeListener` 初始化移入构造函数中 `this.ttsHandler` 赋值之后，确保 JDK 17/21 严格编译通过。

## [0.6.31] - 2026-12-20

### Fixed
- **修复 Android Java 前向引用编译错误**：将 `AndroidNavTtsHandler.deferredFocusAbandonRunnable` 声明调整至 `isDisposed` 字段之后，消除 `javac` 非法前向引用报错。

## [0.6.30] - 2026-12-20

### Fixed
- **修复 Android 原生编译缺陷**：修正 `AndroidNavTtsHandler.initTimeoutRunnable` 中遗留的 `pendingUtterance` 旧引用，改为调用 `failAndClearColdStartQueue()` 统一清理冷启动队列并回传 `error` 终结事件。
- **修复 iOS 系统音频中断回调**：`AppleNavTtsHandler` 在收到 `AVAudioSession.interruptionNotification(.began)` 中断时主动回传 `tts#onEvent(cancelled)`，即时释放上层活跃播报槽位。

## [0.6.29] - 2026-12-20

### Added
- **工业级统一导航语音仲裁器（`NavVoiceController` + `NavVoicePriority`）**：
  - 引入 4 级语音优先级模型（`critical > action > guidance > intro`）、`utteranceId` 有界 LRU 幂等去重、排队 TTL 过期淘汰与防死锁看门狗；
  - 提供纯函数起步预检 `NavVoiceController.evaluateDeparturePolicy`，按与 `NavEngine` 同源的首段几何距离和车速动令阈值自动判定开场白正常播报或让位首转；
  - `NavTtsService` 增量透传 `utteranceId` 并提供多实例安全共享的 `utteranceEvents` 广播流；
  - iOS `AppleNavTtsHandler` 与 Android `AndroidNavTtsHandler` 同步支持 `tts#onEvent` 播毕回推与 300ms 音频焦点释放防抖；Android 冷启动单槽升级为 2 槽队列。

## [0.6.15] - 2026-12-17

### Fixed
- **瓦片/Android 端聚合徽章点击热区对齐 iOS**：`TileMapAdapter._ClusteredMarkerLayer` 将聚合点 `fmap.Marker` 外层点击热区保底设为 `44.0dp`（配合 `HitTestBehavior.opaque` 居中渲染 `34/38/42dp` 视觉徽章），消除小簇聚合点易误触底图的问题。

## [0.6.14] - 2026-12-16

### Fixed
- **旋转视口四点反投边界修复**：`UniversalMapController.resolveViewportBounds` 从仅反投 2 个对角点升级为并行反投 4 个屏幕角点，消除地图旋转（非零 `bearing`）时可视包围盒坍缩导致的气泡误裁剪。
- **iOS 控制器通道异常保护**：`AppleMapAdapter._AppleMapControllerBackend` 全部 6 个 `MethodChannel` 方法统一经由 `_safeInvoke` 捕获 `PlatformException` / `MissingPluginException`，避免 iOS 视图销毁或热重启窗口期 1Hz 导航帧逃逸为未捕获异步异常。
- **导航几何缓存防碰撞**：`NavEngine.geometryFor` 替换仅比对首尾点与长度的启发式命中，改用点列引用或全量点列+总距校验，避免同 `routeId` 同点数重算误命中旧路线几何。
- **Valhalla 解析空分段防护与正北复位编程标记**：`ValhallaRouteParser.parse` 补充有效分段与点数 `< 2` 的 `FormatException` 校验；`UniversalMapController.resetNorth` 补齐 `markProgrammaticCameraMove()` 标记。

## [0.6.13] - 2026-12-16

### Fixed
- **iOS TTS 回调主线程收口**：`AppleNavTtsHandler` 的 `AVSpeechSynthesizerDelegate` 回调（`didFinish` / `didCancel`）统一派发至主线程，消除后台音频线程与主线程并发读写 `activeUtterance` 与 `didActivatePlaybackSession` 的数据竞争。
- **Android TTS 队列焦点与初始化超时保护**：`AndroidNavTtsHandler` 将单槽 `activeUtteranceId` 升级为 `pendingUtteranceIds` 集合追踪，仅在所有待播句子终结时释放音频焦点，避免 `QUEUE_ADD` 排队播报过早释放焦点；同时新增 `10s` 初始化超时看门狗，防止异常 ROM 下 `tts#isAvailable` 永久挂起。
- **导航定位流异常防崩溃**：`NavSessionController.start(locationStream: ...)` 显式注册 `onError` 监听与可选 `onLocationError` 回调，拦截上游定位流瞬时异常并维持导航会话存活。
- **动态气泡图标生成器防碰撞与防并发重绘**：`MarkerBubbleStyle.styleSignature` 补齐 `padding` 四边维度；`MarkerIconGenerator.createTextBubble` 新增并发在途去重（`_inFlight`）、`try/finally` 资源释放保护与 `byteData` 偏移切片安全读取。
- **iOS 导航态与原生蓝点自动互斥**：`AppleMapNavigationController` 暴露 `isPuckVisible`，`AppleMapPlatformView` 在导航车标挂载期间自动隐藏原生 `MKMapView.showsUserLocation`，退出导航后自动恢复。
- **离线瓦片取消加载静默退出**：`CachedTileProvider` 在 `cancelLoading` 触发时改为返回 `TileProvider.transparentImage` 并立即从 `ImageCache` 驱逐该 key，避免快速拖放缩放时持续抛出 `StateError` 污染错误上报，并移除 `as dynamic` 动态调用。
- **跨端版本元数据同步**：统一对齐 `pubspec.yaml`、`ios/cn_universal_map.podspec`、`android/build.gradle`、`README.md` 与 `CHANGELOG.md` 至 `0.6.13`。

## [0.6.6] - 2026-12-15

### Improved
- **iOS 导航折线跨级平滑过渡与方向箭头同步缩放**：`DirectionArrowPolylineRenderer` 在 `zoomScale ∈ [0.03125, 0.0625]` 区间采用 `smoothstep` 平滑过渡至路宽钳制，消除跨级跳变；同时按钳制后的等效屏幕线宽同步缩放白色方向箭头。
- **iOS 聚合徽章热区与阴影性能打磨**：`CnMapClusterAnnotationView` 外层保底 `44×44pt` 舒适点击热区（视觉圆球居中保持 `32/36/40pt`），并显式设置圆形 `shadowPath` 避免离屏阴影开销。

## [0.6.5] - 2026-12-15

### Improved
- **iOS 自定义数字聚合徽章**：新增 `CnMapClusterAnnotationView`，替换 MapKit 默认红色系统针与冗长成员副标题，展示简洁高对比活力橙圆形数字徽章（`2`–`99+`）。
- **iOS 导航/街道级线宽平滑稳定**：`DirectionArrowPolylineRenderer` 在中高缩放级别引入基于 `MKRoadWidthAtZoomScale` 的平滑宽度钳制，减轻离散 `2^k` 瓦片切换与 3D 俯仰时的线宽跳变感。

## [0.6.4] - 2026-12-15

### Fixed
- **iOS 地图布局与安全区修复**：
  - `AppleMapPlatformView.handleValidLayout` 在容器尺寸变化（旋转、分屏、折叠态切换）后同步重算 `layoutMargins`，并在 3D 导航/倾斜态下保留俯仰角与距离。
  - `AppleMapPlatformView.syncStoredOptions` 改用容器自身 `containerView.safeAreaInsets` 替代全局 `window?.safeAreaInsets`，并在 `LayoutNotifyingContainerView` 中补齐 `safeAreaInsetsDidChange()` 监听，避免内嵌卡片地图误继承底部安全区或首帧安全区漏刷。
- **双端图标字节缓存防 OOM 泄漏**：`AppleMapAdapter` 与 iOS `AppleMapMarkerManager` 同步引入上限 256 的 LRU 字节图标缓存淘汰机制（`evictIconKeys`），在标点增删改完成后再执行淘汰且绝不淘汰当前活跃标点正在引用的图标。
- **Android 瓦片导航箭头与坏缓存自愈**：
  - `TileMapAdapter._NavigationPolylinePainter` 基于已驶过屏幕累计长度锚定剩余路段箭头相位，彻底消除跟车时箭头随车蠕动的视觉漂移。
  - `CachedTileProvider` 在解码失败或命中 0 字节坏文件时自动异步清除损坏缓存项，避免 30 天持续加载失败。
- **iOS 原生 TTS 并发打断与外部地图 URL 编码**：
  - `AppleNavTtsHandler` 改为基于当前活跃 `AVSpeechUtterance` 实例身份比对，消除快速连播打断时旧播报异步回调误关闭音频会话的竞态。
  - `ExternalMapLauncher.swift` 对查询参数值使用严格字符集编码（过滤 `& = + # ? /`），避免含特殊字符的 POI 名称破坏外链参数。
- **导航控制器与能力监听**：
  - `NavSessionController.dispose()` 在导航激活态下自动触发 `clearNavigationSession(resetPitchToZero: true)` 并兜底异步异常，防止宿主未先调 `stop()` 直接销毁时遗留 3D 俯仰角与车标。
  - `UniversalMapController` 补齐未挂载态平台感知能力推断并新增 `capabilitiesListenable`，便于宿主响应式订阅引擎能力变化。
- **构建元数据对齐**：同步 `pubspec.yaml`、`ios/cn_universal_map.podspec` 与 `android/build.gradle` 版本号为 `0.6.4` 并清理占位邮箱。

## [0.6.3] - 2026-12-14

### Added
- 新增 `MapBottomSafeMetrics` 跨端底部安全区统一契约、`MapCapabilities.attributionBandHeight` 与 iOS 原生 `layoutMargins` 越界夹紧保护。

## [0.6.2] - 2026-12-14

### Added
- 双端导航折线支持外描边（casing）、自适应方向箭头与已驶过路段透明擦除。

## [0.6.1] - 2026-12-14

### Fixed
- iOS `ExternalMapLauncher` 切换为 `MKMapItem.openMaps(with:launchOptions:)` 原生唤起苹果地图，提升兼容性。

## [0.6.0] - 2026-12-14

### Added
- **P0 高频原子导航渲染底座（零业务树重建）**：
  - 新增 `NavigationFrameUpdate`、`NavigationCameraTarget`、`NavigationPuckState`、`PolylineProgressUpdate` 与极简 `NavMapRenderer` 桥接契约（由 `UniversalMapController` 直接实现）；高频原子帧采用进程级 `static` 全局单调递增 `frameSeq` / `followToken`，与冷启动 `_pendingCameraCommand` 物理隔离。
  - **iOS 3D 跟车与双段无闪烁折线**：新增 `AppleMapNavigationController.swift`（`WeakDisplayLinkProxy` + 按需 60fps `CADisplayLink` 原子同拍 3D 相机与独立导航车标，手势即时接管并拦截在途旧帧、`disposeResources()` 与 `deinit` 双出口防泄漏）；`DirectionArrowPolylineRenderer` 改为堆指针 `UnfairLock` 保护与 `rawSegmentIndex` 锚定双段独立 `CGPath` 描边，支持主线程含 3D 透视裕度的翼展脏矩形局部刷新；`syncStoredOptions` 修改 `layoutMargins` 时深拷贝保留 3D `MKMapCamera` 俯仰角与距离。
  - **Android 线性跟车、双段自定义绘制与防破图**：`TileMapAdapter` 完整透传 `attributionBottomInset` 并与 `bottomObstructionPx` / `topObstructionPx` 统一计算净舞台前瞻偏移；导航跟车采用 `Curves.linear` + 动态帧时长并抑制非手势相机事件风暴；新增独立 `ValueNotifier` 驱动的 `_NavigationPolylineLayer`（视口 AABB 剔除、零 `List.sublist` GC）与 `_NavigationPuckLayer`；`TileSourceConfig` 新增 `maxNativeZoom`（默认 `18`）防止 `z > 18` 404 灰块破图。
  - `MapCapabilities` 新增 `supports3DPitch` 与 `supportsNavigationPuck`。
- **P1 零后端依赖纯函数多途经点导航内核（独立出口 `package:cn_universal_map/navigation.dart`）**：
  - 新增 `NavRoute`、`NavLeg`、`NavStep`、`NavLocation`、`NavState`、`NavRerouteRequest`、`NavRerouteProvider` 与 `NavRouteParser`。
  - 新增 `NavEngine` 纯函数状态机：基于累计弧长二分查找的动态物理米数绑路窗口 + 航向一致性惩罚 + 全段重吸附兜底、重合退化点防御、乱序时间戳丢弃与 `5s` 隧道长间隔重置、多途经点 `NavLeg` 自动推进、车速自适应 `Time-to-Maneuver` 播报里程碑与 `< 80m` 短弯连贯合并。
  - 内置 `ValhallaRouteParser`（原生支持 multi-leg `trip.legs` 与 5/6 位精度 `EncodedPolylineDecoder`）与 `SimplePolylineRouteParser`。
  - 新增 `NavSessionController`：编排定位流、前后台生命周期渲染启停（后台零渲染但照常语音播报与重算、回前台 `Duration.zero` 瞬时补帧）以及 `6~8s` 单飞重算防雪崩闭环。
- **P2 原生语音焦点守卫与外部地图逃生舱**：
  - **iOS**：`Package.swift` 与 `.podspec` 双轨补齐 `AVFoundation` 链接；新增 `AppleNavTtsHandler.swift`（长生命周期 `AVSpeechSynthesizer` 单例、`.playAndRecord` 宿主 WebRTC/VoIP 通话共存护栏、三出口音频会话安全反激活）与 `ExternalMapLauncher.swift`（支持苹果地图、高德 `dev=0`、百度 `coord_type=gcj02`、腾讯 `referer`）。
  - **Android（100% 纯 Java）**：`AndroidManifest.xml` 内置 Android 11+ `<queries>`；新增 `AndroidNavTtsHandler.java`（异步 `onInit` 单槽待播队列、API 21–35 双分支音频焦点、`speak() != SUCCESS` 同步释焦与 `15s` 超时看门狗）与 `ExternalMapLauncher.java`（高德/百度/腾讯/`geo:` 兜底）。
- **测试门禁**：新增 `test/navigation/` 下 18 个单元测试与 Widget 测试（含 9 条离线确定性轨迹回放、60 帧零重建校验、全局单调水位防 ABA、自定义折线 ID 重算保持与 P2 通道契约），全仓 48/48 测试通过且 `flutter analyze` 零警告。

## [0.3.1] - 2026-12-14

### Fixed
- 修复 iOS `AppleMapPlatformView` 初始化阶段需先绑定 `mountedContext` 与 `MKMapView.delegate` 再应用初始覆盖物与标点的问题。

## [0.3.0] - 2026-12-14

### Added
- **感知型智能构图求解器 `MapCameraFramingSolver`**：基于 Web Mercator 纯数学模型，耦合标点恒定屏幕像素包络（`width / height / anchor`）、折线弧长视觉质心、显著性权重（`MapFramingPolyline` / `MapFramingMarker`）、上下遮挡净舞台与局部悬浮控件障碍框（`obstacles`），一次性求解最优 `(targetCenter, targetZoom)`。
- **`UniversalMapController.frameScene(...)`**：一键驱动感知型场景构图；净舞台高度低于 `minStageHeight` 时安全跳过并返回 `null`。
- **`MapCameraFramingSolver.evaluateFocus(...)`**：评估外部起点与主体路线的跨度失衡，产出 `MapRouteFocusEvaluation`。
- **`UniversalMapController.resolveViewportBounds(...)` 与 `MapViewportBounds`**：读取当前屏幕 WGS-84 可视边界（优先引擎真实角点反投，未挂载自动退回 Web Mercator 估算并支持缓冲区扩展）。

### Changed
- **iOS `layoutMargins` 与相机解耦**：将 `attributionBottomInset` 仅作用于法律水印/指南针等合规避让，不再干扰 `MKMapView` 相机中心与 `pointToLatLng` 投影一致性。

## [0.2.1] - 2026-12-14

### Added
- **瓦片引擎平滑相机过渡动画**：`TileMapAdapter` 为 `moveCamera` 与 `resetNorth` 新增 260ms 可手势打断的平滑过渡动画（用户拖动/缩放或新指令下发时即时中断）。

## [0.2.0] - 2026-12-14

### Added
- **iOS `MKMapView` 延迟真实尺寸挂载**：等待容器获得非零真实布局尺寸后再挂载 `MKMapView`，消除冷启动初期几何异常。
- **RPC Ready 握手协议**：严格对齐 iOS / Android 双端 `onMapReady` 契约（非零尺寸布局 + 初始相机落盘 + 控制器挂载 + `pointToLatLng` 即时可用，且不阻塞等待网络瓦片）。
- **相机快照守卫（Snapshot Camera Guard）**：拦截并恢复 MapKit 冷启动阶段偶发的中国/世界默认缩放覆盖。

## [0.1.10] - 2026-12-14

### Fixed
- 修复 iOS MapKit 冷启动时偶发被系统覆盖为中国/世界默认缩放的问题。

## [0.1.9] - 2026-12-14

### Fixed
- 修复 iOS MapKit 初始化及布局变更触发的 region 变化误报 `hasGesture = true` 的问题。

## [0.1.8] - 2026-12-14

### Fixed
- 延迟 iOS 初始相机移动到 `MKMapView` 真正挂载至 `UIWindow` 后执行。

## [0.1.7] - 2026-12-14

### Fixed
- 修复 iOS `DirectionArrowPolylineRenderer` 未重写 `init(overlay:)` 导致的运行时崩溃。

## [0.1.6] - 2026-12-14

### Added
- 新增 `UniversalMapView.onClusterTap`（`ClusterTapCallback`）：iOS 聚合点击在同坐标或最大缩放无法继续散开时回调成员标点 ID 列表。

### Fixed
- 瓦片引擎补齐编程式移图的 `onCameraMoveEnd(hasGesture: false)` 回调，并对 move-end 事件合并去重，对齐双端语义。

## [0.1.5] - 2026-12-14

### Fixed
- 瓦片引擎 `onCameraMoveEnd` 去重、iOS 聚合点击缩放上限钳制，并同步 podspec 版本。

## [0.1.4] - 2026-12-14

### Fixed
- iOS 点击 `MKClusterAnnotation` 时自动放大展开聚合内的成员标点。

## [0.1.3] - 2026-12-14

### Fixed
- 修复 `TileMapAdapter` 传入不可变 `headers` Map 导致 `flutter_map` 注入 `User-Agent` 时报错的问题。

## [0.1.2] - 2026-12-13

### Fixed
- 将 `pubspec.yaml` 中 `description` 改为纯 ASCII 文本，避免 Windows GBK 环境下 `git show` 解析异常。

## [0.1.1] - 2026-12-13

### Changed
- 统一文档、注释与单测中的「GCJ-02 偏移区」术语表述。

## [0.1.0] - 2026-12-13

### Added
- `cn_universal_map` 首个版本发布：iOS 原生 Apple `MapKit` + Android/降级 `flutter_map` 多源瓦片、统一 WGS-84 契约与 GCJ-02 精细边界纠偏、SwiftPM + CocoaPods 双轨打包。

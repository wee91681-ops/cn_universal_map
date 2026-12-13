# Changelog

All notable changes to `cn_universal_map` will be documented in this file.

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

import Flutter
import MapKit
import UIKit

/// 监听首次挂载到窗口且具备有效非零 `bounds` 的容器视图（杜绝使用 `UIScreen.main` 兜底，
/// 并避免在 `window == nil` 时提前执行 `setVisibleMapRect` 被 MapKit 默认世界视角覆盖）。
private final class LayoutNotifyingContainerView: UIView {
    var onValidLayout: (() -> Void)?
    private var lastValidSize: CGSize = .zero
    private var hasNotifiedInWindow = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        notifyIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        notifyIfReady()
    }

    private func notifyIfReady() {
        guard window != nil, bounds.width > 1.0, bounds.height > 1.0 else { return }
        if !hasNotifiedInWindow || bounds.size != lastValidSize {
            hasNotifiedInWindow = true
            lastValidSize = bounds.size
            onValidLayout?()
        }
    }
}

/// iOS 原生 Apple `MapKit` PlatformView 实现。
final class AppleMapPlatformView: NSObject, FlutterPlatformView, MKMapViewDelegate, UIGestureRecognizerDelegate {
    private let containerView: LayoutNotifyingContainerView
    private let mapView: MKMapView
    private let channel: FlutterMethodChannel
    private let markerManager: AppleMapMarkerManager
    private let overlayManager: AppleMapOverlayManager

    private var isDisposed = false
    private var hasValidLayout = false
    private var pendingCameraAction: (() -> Void)?
    private var lastProgrammaticCameraAction: (() -> Void)?
    private var lastProgrammaticRequestedZoom: Double?
    private var coldStartRecoveryCount = 0
    private var coldStartRecoveryWorkItem: DispatchWorkItem?

    /// 持久化图层与路况状态，确保 iOS 16+ `MKMapConfiguration` 热切换原子一致。
    private var currentMapStyle: String = "standard"
    private var currentShowTraffic: Bool = false

    /// 同步调用栈范围标记 + 活跃编程过渡计数器：
    /// 彻底解决重叠编程移图打断与原地 No-op 导致的 `hasGesture` 误报问题。
    private var isInvokingProgrammaticAPI = false
    private var programmaticTransitionDepth = 0
    private var lastCameraMoveHasGesture = false
    private var lastUserTouchTimestamp: CFTimeInterval = 0

    /// Trailing 节流（<= 30fps 且保证尾帧不丢）。
    private var lastMoveEmitTimestamp: CFTimeInterval = 0
    private let minMoveEmitInterval: CFTimeInterval = 1.0 / 30.0
    private var trailingMoveWorkItem: DispatchWorkItem?

    private var tapGesture: UITapGestureRecognizer?

    init(
        frame: CGRect,
        viewId: Int64,
        args: [String: Any]?,
        registrar: FlutterPluginRegistrar
    ) {
        let initialFrame = frame.isEmpty ? CGRect(x: 0, y: 0, width: 1, height: 1) : frame
        let container = LayoutNotifyingContainerView(frame: initialFrame)
        container.clipsToBounds = true

        let mkView = MKMapView(frame: container.bounds)
        mkView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mkView.showsCompass = false
        mkView.showsScale = false
        mkView.isPitchEnabled = false
        container.addSubview(mkView)

        self.containerView = container
        self.mapView = mkView
        self.channel = FlutterMethodChannel(
            name: "cn_universal_map/view_\(viewId)",
            binaryMessenger: registrar.messenger()
        )
        self.markerManager = AppleMapMarkerManager(mapView: mkView, registrar: registrar)
        self.overlayManager = AppleMapOverlayManager(mapView: mkView)

        super.init()

        mkView.delegate = self
        setupTapGesture()
        applyInitialArguments(args)

        container.onValidLayout = { [weak self] in
            self?.handleValidLayout()
        }

        channel.setMethodCallHandler { [weak self] call, result in
            guard let self = self else {
                result(nil)
                return
            }
            if Thread.isMainThread {
                self.handleMethodCall(call, result: result)
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else {
                        result(nil)
                        return
                    }
                    self.handleMethodCall(call, result: result)
                }
            }
        }
    }

    func view() -> UIView {
        containerView
    }

    deinit {
        let mv = mapView
        let ch = channel
        if Thread.isMainThread {
            ch.setMethodCallHandler(nil)
            mv.delegate = nil
            mv.showsUserLocation = false
            mv.removeAnnotations(mv.annotations)
            mv.removeOverlays(mv.overlays)
        } else {
            DispatchQueue.main.async {
                ch.setMethodCallHandler(nil)
                mv.delegate = nil
                mv.showsUserLocation = false
                mv.removeAnnotations(mv.annotations)
                mv.removeOverlays(mv.overlays)
            }
        }
    }

    // MARK: - 初始化与手势配置

    private func setupTapGesture() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleMapTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        tap.delegate = self

        // 防止双击缩放地图时第一下误触发 event#onTap
        for gesture in findDoubleTapRecognizers(in: mapView) {
            tap.require(toFail: gesture)
        }

        mapView.addGestureRecognizer(tap)
        self.tapGesture = tap
    }

    private func findDoubleTapRecognizers(in rootView: UIView) -> [UITapGestureRecognizer] {
        var found: [UITapGestureRecognizer] = []
        if let recognizers = rootView.gestureRecognizers {
            for r in recognizers {
                if let tap = r as? UITapGestureRecognizer, tap.numberOfTapsRequired == 2 {
                    found.append(tap)
                }
            }
        }
        for subview in rootView.subviews {
            found.append(contentsOf: findDoubleTapRecognizers(in: subview))
        }
        return found
    }

    private func applyInitialArguments(_ args: [String: Any]?) {
        guard let args = args else { return }

        applyOptions(args, forceSyncConfiguration: true)

        let icons = args["icons"] as? [String: FlutterStandardTypedData]
        markerManager.applyInitial(
            markers: args["markers"] as? [[String: Any]],
            icons: icons
        )
        overlayManager.applyInitial(
            polylines: args["polylines"] as? [[String: Any]],
            circles: args["circles"] as? [[String: Any]],
            polygons: args["polygons"] as? [[String: Any]]
        )

        if let initialTarget = args["initialTarget"] as? [String: Any],
           let lat = (initialTarget["lat"] as? NSNumber)?.doubleValue,
           let lng = (initialTarget["lng"] as? NSNumber)?.doubleValue {
            let zoom = (args["initialZoom"] as? NSNumber)?.doubleValue ?? 15.0
            let initialBearing = (args["initialBearing"] as? NSNumber)?.doubleValue ?? 0.0
            let coord = CLLocationCoordinate2D(latitude: lat, longitude: lng)
            let initialAction: () -> Void = { [weak self] in
                guard let self = self else { return }
                self.performProgrammaticMove {
                    AppleMapCameraHelper.moveCamera(
                        on: self.mapView,
                        target: coord,
                        zoom: zoom,
                        bearing: initialBearing,
                        resetRotation: abs(initialBearing) < 0.01,
                        animated: false,
                        topOverlayHeight: 0,
                        bottomOverlayHeight: 0
                    )
                }
            }
            lastProgrammaticCameraAction = initialAction
            lastProgrammaticRequestedZoom = zoom
            enqueueOrRunCameraAction(initialAction)
        }
    }

    private func scheduleColdStartZoomRecoveryIfNeeded() {
        coldStartRecoveryWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.recoverColdStartWorldZoomIfNeeded()
        }
        coldStartRecoveryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: item)
    }

    private func recoverColdStartWorldZoomIfNeeded() {
        guard !isDisposed,
              hasValidLayout,
              containerView.window != nil,
              lastUserTouchTimestamp == 0,
              coldStartRecoveryCount < 2,
              let requestedZoom = lastProgrammaticRequestedZoom,
              requestedZoom >= 8.0,
              AppleMapCameraHelper.currentZoom(for: mapView) < 5.5,
              let recovery = lastProgrammaticCameraAction else {
            return
        }
        coldStartRecoveryCount += 1
        recovery()
    }

    private func handleValidLayout() {
        guard !isDisposed,
              containerView.window != nil,
              containerView.bounds.width > 1.0,
              containerView.bounds.height > 1.0 else {
            return
        }
        if mapView.frame != containerView.bounds {
            mapView.frame = containerView.bounds
        }
        mapView.layoutIfNeeded()

        if !hasValidLayout {
            // 首次挂载至 UIWindow 时，延迟到下一个主线程 RunLoop 再执行挂起相机指令，
            // 避免 MKMapView 首次 attach 到窗口时用默认世界视角覆盖掉初始缩放与冷启动定位。
            DispatchQueue.main.async { [weak self] in
                guard let self = self,
                      !self.isDisposed,
                      self.containerView.window != nil,
                      self.mapView.bounds.width > 1.0,
                      self.mapView.bounds.height > 1.0 else {
                    return
                }
                self.hasValidLayout = true
                if let pending = self.pendingCameraAction {
                    self.pendingCameraAction = nil
                    pending()
                }
                self.scheduleColdStartZoomRecoveryIfNeeded()
            }
            return
        }

        if let pending = pendingCameraAction {
            pendingCameraAction = nil
            pending()
        }
    }

    private func enqueueOrRunCameraAction(_ action: @escaping () -> Void) {
        if hasValidLayout &&
            containerView.window != nil &&
            mapView.bounds.width > 1.0 &&
            mapView.bounds.height > 1.0 {
            action()
        } else {
            pendingCameraAction = action
        }
    }

    private func performProgrammaticMove(_ block: () -> Void) {
        isInvokingProgrammaticAPI = true
        defer { isInvokingProgrammaticAPI = false }
        block()
    }

    // MARK: - MethodChannel 路由

    private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard !isDisposed else {
            result(nil)
            return
        }
        let args = call.arguments as? [String: Any] ?? [:]

        switch call.method {
        case "camera#move":
            guard let lat = (args["lat"] as? NSNumber)?.doubleValue,
                  let lng = (args["lng"] as? NSNumber)?.doubleValue else {
                result(nil)
                return
            }
            let zoom = (args["zoom"] as? NSNumber)?.doubleValue
            let resetRotation = (args["resetRotation"] as? Bool) ?? true
            let animated = (args["animated"] as? Bool) ?? true
            let topOverlay = (args["topOverlayHeight"] as? NSNumber)?.doubleValue ?? 0.0
            let bottomOverlay = (args["bottomOverlayHeight"] as? NSNumber)?.doubleValue ?? 0.0
            let coord = CLLocationCoordinate2D(latitude: lat, longitude: lng)

            let moveAction: () -> Void = { [weak self] in
                guard let self = self else { return }
                self.performProgrammaticMove {
                    AppleMapCameraHelper.moveCamera(
                        on: self.mapView,
                        target: coord,
                        zoom: zoom,
                        resetRotation: resetRotation,
                        animated: animated,
                        topOverlayHeight: topOverlay,
                        bottomOverlayHeight: bottomOverlay
                    )
                }
            }
            if let explicitZoom = zoom, explicitZoom >= 8.0, lastUserTouchTimestamp == 0 {
                lastProgrammaticCameraAction = moveAction
                lastProgrammaticRequestedZoom = explicitZoom
            }
            enqueueOrRunCameraAction(moveAction)
            result(nil)

        case "camera#fitBounds":
            lastProgrammaticCameraAction = nil
            lastProgrammaticRequestedZoom = nil
            let rawPoints = args["points"] as? [[String: Any]] ?? []
            var coords: [CLLocationCoordinate2D] = []
            coords.reserveCapacity(rawPoints.count)
            for pt in rawPoints {
                if let lat = (pt["lat"] as? NSNumber)?.doubleValue,
                   let lng = (pt["lng"] as? NSNumber)?.doubleValue {
                    coords.append(CLLocationCoordinate2D(latitude: lat, longitude: lng))
                }
            }
            let pad = args["padding"] as? [String: Any] ?? [:]
            let insets = UIEdgeInsets(
                top: CGFloat((pad["top"] as? NSNumber)?.doubleValue ?? 48.0),
                left: CGFloat((pad["left"] as? NSNumber)?.doubleValue ?? 48.0),
                bottom: CGFloat((pad["bottom"] as? NSNumber)?.doubleValue ?? 48.0),
                right: CGFloat((pad["right"] as? NSNumber)?.doubleValue ?? 48.0)
            )
            let maxZoom = (args["maxZoom"] as? NSNumber)?.doubleValue ?? 16.0
            let resetRotation = (args["resetRotation"] as? Bool) ?? true
            let animated = (args["animated"] as? Bool) ?? true

            enqueueOrRunCameraAction { [weak self] in
                guard let self = self else { return }
                self.performProgrammaticMove {
                    AppleMapCameraHelper.fitBounds(
                        on: self.mapView,
                        points: coords,
                        padding: insets,
                        maxZoom: maxZoom,
                        resetRotation: resetRotation,
                        animated: animated
                    )
                }
            }
            result(nil)

        case "camera#resetNorth":
            let animated = (args["animated"] as? Bool) ?? true
            enqueueOrRunCameraAction { [weak self] in
                guard let self = self else { return }
                self.performProgrammaticMove {
                    AppleMapCameraHelper.resetNorth(on: self.mapView, animated: animated)
                }
            }
            result(nil)

        case "camera#pointToLatLng":
            guard let x = (args["x"] as? NSNumber)?.doubleValue,
                  let y = (args["y"] as? NSNumber)?.doubleValue,
                  mapView.bounds.width > 1.0,
                  mapView.bounds.height > 1.0 else {
                result(nil)
                return
            }
            let coord = mapView.convert(CGPoint(x: x, y: y), toCoordinateFrom: mapView)
            result(["lat": coord.latitude, "lng": coord.longitude])

        case "markers#sync":
            markerManager.sync(
                add: args["add"] as? [[String: Any]] ?? [],
                update: args["update"] as? [[String: Any]] ?? [],
                removeIds: args["removeIds"] as? [String] ?? [],
                icons: args["icons"] as? [String: FlutterStandardTypedData]
            )
            result(nil)

        case "polylines#sync":
            overlayManager.syncPolylines(
                add: args["add"] as? [[String: Any]] ?? [],
                update: args["update"] as? [[String: Any]] ?? [],
                removeIds: args["removeIds"] as? [String] ?? []
            )
            result(nil)

        case "circles#sync":
            overlayManager.syncCircles(
                add: args["add"] as? [[String: Any]] ?? [],
                update: args["update"] as? [[String: Any]] ?? [],
                removeIds: args["removeIds"] as? [String] ?? []
            )
            result(nil)

        case "polygons#sync":
            overlayManager.syncPolygons(
                add: args["add"] as? [[String: Any]] ?? [],
                update: args["update"] as? [[String: Any]] ?? [],
                removeIds: args["removeIds"] as? [String] ?? []
            )
            result(nil)

        case "map#setOptions":
            applyOptions(args, forceSyncConfiguration: false)
            result(nil)

        case "map#dispose":
            disposeResources()
            result(nil)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func applyOptions(_ args: [String: Any], forceSyncConfiguration: Bool) {
        if let isDark = args["isDark"] as? Bool {
            mapView.overrideUserInterfaceStyle = isDark ? .dark : .light
        }
        if let myLocationEnabled = args["myLocationEnabled"] as? Bool {
            mapView.showsUserLocation = myLocationEnabled
        }

        var needSyncConfig = forceSyncConfiguration
        if let showTraffic = args["showTraffic"] as? Bool, showTraffic != currentShowTraffic {
            currentShowTraffic = showTraffic
            needSyncConfig = true
        }
        if let mapStyle = args["mapStyle"] as? String, mapStyle != currentMapStyle {
            currentMapStyle = mapStyle
            needSyncConfig = true
        }
        if needSyncConfig {
            syncMapConfiguration()
        }

        if let bottomInset = (args["attributionBottomInset"] as? NSNumber)?.doubleValue {
            // 仅设置静态水印底边距，不随瞬时 moveCamera 变化
            let clampedBottom = max(0.0, CGFloat(bottomInset))
            mapView.layoutMargins = UIEdgeInsets(top: 0, left: 0, bottom: clampedBottom, right: 0)
        }
    }

    private func syncMapConfiguration() {
        if #available(iOS 16.0, *) {
            if currentMapStyle == "satellite" {
                if currentShowTraffic {
                    let config = MKHybridMapConfiguration(elevationStyle: .flat)
                    config.showsTraffic = true
                    mapView.preferredConfiguration = config
                } else {
                    let config = MKImageryMapConfiguration(elevationStyle: .flat)
                    mapView.preferredConfiguration = config
                }
            } else {
                let config = MKStandardMapConfiguration(elevationStyle: .flat)
                config.showsTraffic = currentShowTraffic
                mapView.preferredConfiguration = config
            }
        } else {
            if currentMapStyle == "satellite" {
                mapView.mapType = currentShowTraffic ? .hybrid : .satellite
            } else {
                mapView.mapType = .standard
            }
            mapView.showsTraffic = currentShowTraffic
        }
    }

    private func disposeResources() {
        guard !isDisposed else { return }
        isDisposed = true
        trailingMoveWorkItem?.cancel()
        trailingMoveWorkItem = nil
        coldStartRecoveryWorkItem?.cancel()
        coldStartRecoveryWorkItem = nil
        pendingCameraAction = nil
        lastProgrammaticCameraAction = nil
        lastProgrammaticRequestedZoom = nil
        containerView.onValidLayout = nil
        channel.setMethodCallHandler(nil)
        if let tap = tapGesture {
            mapView.removeGestureRecognizer(tap)
            tapGesture = nil
        }
        mapView.delegate = nil
        mapView.showsUserLocation = false
        mapView.removeAnnotations(mapView.annotations)
        mapView.removeOverlays(mapView.overlays)
        markerManager.clearInstanceResources()
        overlayManager.clearInstanceResources()
    }

    // MARK: - 手势与点击回调

    @objc private func handleMapTap(_ recognizer: UITapGestureRecognizer) {
        guard !isDisposed, recognizer.state == .ended else { return }
        let point = recognizer.location(in: mapView)
        let coord = mapView.convert(point, toCoordinateFrom: mapView)
        channel.invokeMethod("event#onTap", arguments: [
            "lat": coord.latitude,
            "lng": coord.longitude
        ])
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var currentView: UIView? = touch.view
        while let v = currentView {
            if v is MKAnnotationView || v is UIControl {
                return false
            }
            if #available(iOS 15.0, *), v is MKCompassButton {
                return false
            }
            if v === mapView {
                break
            }
            currentView = v.superview
        }
        lastUserTouchTimestamp = CACurrentMediaTime()
        coldStartRecoveryWorkItem?.cancel()
        coldStartRecoveryWorkItem = nil
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    private func hasActiveUserMapGesture() -> Bool {
        func check(_ view: UIView) -> Bool {
            if let recognizers = view.gestureRecognizers {
                for r in recognizers where r !== tapGesture {
                    if r.state == .began || r.state == .changed {
                        return true
                    }
                }
            }
            for subview in view.subviews {
                if check(subview) { return true }
            }
            return false
        }
        return check(mapView)
    }

    // MARK: - MKMapViewDelegate

    func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
        let recentlyTouched = (CACurrentMediaTime() - lastUserTouchTimestamp) < 0.35
        let isUserInitiated = hasValidLayout &&
            (hasActiveUserMapGesture() || (!isInvokingProgrammaticAPI && recentlyTouched))
        if isUserInitiated {
            programmaticTransitionDepth = 0
            lastCameraMoveHasGesture = true
        } else {
            programmaticTransitionDepth += 1
            lastCameraMoveHasGesture = false
        }
    }

    func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
        guard !isDisposed else { return }
        if hasActiveUserMapGesture() {
            programmaticTransitionDepth = 0
            lastCameraMoveHasGesture = true
        }
        emitCameraMoveThrottled()
    }

    func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
        guard !isDisposed else { return }
        trailingMoveWorkItem?.cancel()
        trailingMoveWorkItem = nil

        let effectiveHasGesture = (programmaticTransitionDepth == 0) && lastCameraMoveHasGesture
        if programmaticTransitionDepth > 0 {
            programmaticTransitionDepth -= 1
        }
        if programmaticTransitionDepth == 0 {
            lastCameraMoveHasGesture = false
        }

        // 若冷启动阶段 MapKit 内部复位到中国/世界级视野（zoom < 5.5）且用户从未触碰地图，自动补发一次初始定位
        if !effectiveHasGesture,
           lastUserTouchTimestamp == 0,
           coldStartRecoveryCount < 2,
           let requestedZoom = lastProgrammaticRequestedZoom,
           requestedZoom >= 8.0,
           AppleMapCameraHelper.currentZoom(for: mapView) < 5.5 {
            DispatchQueue.main.async { [weak self] in
                self?.recoverColdStartWorldZoomIfNeeded()
            }
        }

        let payload = currentCameraPayload(hasGesture: effectiveHasGesture)
        // 补发精确终态帧，彻底消除节流尾帧偏差
        channel.invokeMethod("event#onCameraMove", arguments: payload)
        channel.invokeMethod("event#onCameraMoveEnd", arguments: payload)
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        if annotation is MKUserLocation {
            return nil
        }
        return markerManager.annotationView(for: mapView, annotation: annotation)
    }

    func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
        guard !isDisposed else { return }
        if let cluster = view.annotation as? MKClusterAnnotation {
            mapView.deselectAnnotation(cluster, animated: false)
            let coordinates = cluster.memberAnnotations.map(\.coordinate)
            guard !coordinates.isEmpty else { return }
            let memberIds = cluster.memberAnnotations.compactMap {
                ($0 as? CnMapPointAnnotation)?.markerId
            }

            // 计算聚合内成员坐标包围盒对角跨度（米）：同小区/同坐标或已接近最大缩放时
            // 继续 fitBounds(maxZoom: 16.5) 无法散开聚合球，改为透传成员 ID 给宿主弹列表
            var minX = Double.greatestFiniteMagnitude
            var maxX = -Double.greatestFiniteMagnitude
            var minY = Double.greatestFiniteMagnitude
            var maxY = -Double.greatestFiniteMagnitude
            for coord in coordinates {
                let pt = MKMapPoint(coord)
                if pt.x < minX { minX = pt.x }
                if pt.x > maxX { maxX = pt.x }
                if pt.y < minY { minY = pt.y }
                if pt.y > maxY { maxY = pt.y }
            }
            let spanMeters = MKMapPoint(x: minX, y: minY).distance(to: MKMapPoint(x: maxX, y: maxY))
            let currentZoom = AppleMapCameraHelper.currentZoom(for: mapView)

            if (currentZoom >= 16.2 || spanMeters < 25.0), !memberIds.isEmpty {
                channel.invokeMethod("event#onClusterTap", arguments: [
                    "markerIds": memberIds
                ])
                return
            }

            performProgrammaticMove {
                AppleMapCameraHelper.fitBounds(
                    on: mapView,
                    points: coordinates,
                    padding: UIEdgeInsets(top: 72, left: 48, bottom: 120, right: 48),
                    maxZoom: 16.5,
                    resetRotation: false,
                    animated: true
                )
            }
            return
        }
        guard let model = view.annotation as? CnMapPointAnnotation else { return }
        // 立即取消选中态，保证同一标点可重复点击
        mapView.deselectAnnotation(model, animated: false)
        channel.invokeMethod("event#onMarkerTap", arguments: [
            "markerId": model.markerId
        ])
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        overlayManager.renderer(for: overlay)
    }

    private func emitCameraMoveThrottled() {
        let effectiveHasGesture = (programmaticTransitionDepth == 0) && lastCameraMoveHasGesture
        let now = CACurrentMediaTime()
        let elapsed = now - lastMoveEmitTimestamp
        if elapsed >= minMoveEmitInterval {
            trailingMoveWorkItem?.cancel()
            trailingMoveWorkItem = nil
            lastMoveEmitTimestamp = now
            let payload = currentCameraPayload(hasGesture: effectiveHasGesture)
            channel.invokeMethod("event#onCameraMove", arguments: payload)
        } else if trailingMoveWorkItem == nil {
            let delay = minMoveEmitInterval - elapsed
            let item = DispatchWorkItem { [weak self] in
                guard let self = self, !self.isDisposed else { return }
                self.trailingMoveWorkItem = nil
                self.lastMoveEmitTimestamp = CACurrentMediaTime()
                let hasGest = (self.programmaticTransitionDepth == 0) && self.lastCameraMoveHasGesture
                let payload = self.currentCameraPayload(hasGesture: hasGest)
                self.channel.invokeMethod("event#onCameraMove", arguments: payload)
            }
            trailingMoveWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func currentCameraPayload(hasGesture: Bool) -> [String: Any] {
        let center = mapView.centerCoordinate
        return [
            "lat": center.latitude,
            "lng": center.longitude,
            "zoom": AppleMapCameraHelper.currentZoom(for: mapView),
            "bearing": mapView.camera.heading,
            "tilt": Double(mapView.camera.pitch),
            "hasGesture": hasGesture
        ]
    }
}

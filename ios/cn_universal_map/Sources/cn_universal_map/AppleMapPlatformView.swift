import CoreLocation
import Flutter
import MapKit
import UIKit
#if DEBUG
import os
#endif

/// 监听首次挂载到窗口且具备有效非零 `bounds` 的容器视图。
/// 杜绝以 `0×0` 或 `1×1` 退化尺寸提前实例化 `MKMapView`。
private final class LayoutNotifyingContainerView: UIView {
    var onValidLayout: (() -> Void)?
    var onSafeAreaChanged: (() -> Void)?
    private var lastNotifiedSize: CGSize = .zero
    private var hasNotifiedInWindow = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        notifyIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        notifyIfReady()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        onSafeAreaChanged?()
    }

    private func notifyIfReady() {
        guard window != nil, bounds.width > 1.0, bounds.height > 1.0 else { return }
        if !hasNotifiedInWindow || bounds.size != lastNotifiedSize {
            hasNotifiedInWindow = true
            lastNotifiedSize = bounds.size
            onValidLayout?()
        }
    }
}

/// 保持插入顺序的字典存储，用于首次布局前安全归并多次增删改同步载荷。
private struct OrderedPayloadStore {
    private var orderedIds: [String] = []
    private var itemsById: [String: [String: Any]] = [:]

    var values: [[String: Any]] {
        orderedIds.compactMap { itemsById[$0] }
    }

    mutating func applyInitial(_ list: [[String: Any]]?) {
        guard let list = list else { return }
        for item in list {
            upsert(item)
        }
    }

    mutating func sync(add: [[String: Any]], update: [[String: Any]], removeIds: [String]) {
        if !removeIds.isEmpty {
            let removeSet = Set(removeIds)
            for id in removeSet {
                itemsById.removeValue(forKey: id)
            }
            orderedIds.removeAll { removeSet.contains($0) }
        }
        for item in add {
            upsert(item)
        }
        for item in update {
            upsert(item)
        }
    }

    private mutating func upsert(_ item: [String: Any]) {
        guard let id = item["id"] as? String else { return }
        if itemsById[id] == nil {
            orderedIds.append(id)
        }
        itemsById[id] = item
    }
}

/// 权威编程相机意图规约。
private enum CameraSpec {
    case move(
        target: CLLocationCoordinate2D,
        zoom: Double?,
        bearing: Double?,
        resetRotation: Bool,
        topOverlayHeight: Double,
        bottomOverlayHeight: Double
    )
    case fitBounds(
        points: [CLLocationCoordinate2D],
        padding: UIEdgeInsets,
        maxZoom: Double,
        resetRotation: Bool
    )

    func withResetNorth() -> CameraSpec {
        switch self {
        case let .move(target, zoom, _, _, topOverlayHeight, bottomOverlayHeight):
            return .move(
                target: target,
                zoom: zoom,
                bearing: 0.0,
                resetRotation: true,
                topOverlayHeight: topOverlayHeight,
                bottomOverlayHeight: bottomOverlayHeight
            )
        case let .fitBounds(points, padding, maxZoom, _):
            return .fitBounds(
                points: points,
                padding: padding,
                maxZoom: maxZoom,
                resetRotation: true
            )
        }
    }

    func apply(to mapView: MKMapView, animated: Bool) {
        switch self {
        case let .move(target, zoom, bearing, resetRotation, topOverlayHeight, bottomOverlayHeight):
            AppleMapCameraHelper.moveCamera(
                on: mapView,
                target: target,
                zoom: zoom,
                bearing: bearing,
                resetRotation: resetRotation,
                animated: animated,
                topOverlayHeight: topOverlayHeight,
                bottomOverlayHeight: bottomOverlayHeight
            )
        case let .fitBounds(points, padding, maxZoom, resetRotation):
            AppleMapCameraHelper.fitBounds(
                on: mapView,
                points: points,
                padding: padding,
                maxZoom: maxZoom,
                resetRotation: resetRotation,
                animated: animated
            )
        }
    }

    /// 校验异步编程动画落停时是否被系统默认世界/国家视野劫持。
    func isGrosslyViolated(by mapView: MKMapView) -> Bool {
        guard mapView.bounds.width > 1.0, mapView.bounds.height > 1.0 else {
            return false
        }
        let liveZoom = AppleMapCameraHelper.currentZoom(for: mapView)

        switch self {
        case let .move(target, zoom, bearing, resetRotation, topOverlayHeight, bottomOverlayHeight):
            let expectedZoom = AppleMapCameraHelper.clampZoomValue(zoom ?? liveZoom)
            if zoom != nil, abs(liveZoom - expectedZoom) > 0.85 {
                return true
            }
            let expectedHeading = bearing ?? (resetRotation ? 0.0 : mapView.camera.heading)
            let expectedCenter = AppleMapCameraHelper.visualShiftedCoordinate(
                target: target,
                targetZoom: expectedZoom,
                heading: expectedHeading,
                topOverlayHeight: topOverlayHeight,
                bottomOverlayHeight: bottomOverlayHeight
            )
            let projected = mapView.convert(expectedCenter, toPointTo: mapView)
            let driftPt = hypot(
                Double(projected.x - mapView.bounds.midX),
                Double(projected.y - mapView.bounds.midY)
            )
            let maxTolerancePt = max(
                24.0,
                Double(max(mapView.bounds.width, mapView.bounds.height)) * 0.08
            )
            return driftPt > maxTolerancePt

        case let .fitBounds(points, padding, maxZoom, resetRotation):
            guard !points.isEmpty else { return false }
            if points.count == 1 {
                let singleSpec = CameraSpec.move(
                    target: points[0],
                    zoom: min(15.0, maxZoom),
                    bearing: nil,
                    resetRotation: resetRotation,
                    topOverlayHeight: Double(padding.top),
                    bottomOverlayHeight: Double(padding.bottom)
                )
                return singleSpec.isGrosslyViolated(by: mapView)
            }
            let clampedMax = AppleMapCameraHelper.clampZoomValue(maxZoom)
            if liveZoom > clampedMax + 0.85 {
                return true
            }
            var unionRect = MKMapRect.null
            for coord in points {
                let pt = MKMapPoint(coord)
                unionRect = unionRect.union(MKMapRect(x: pt.x, y: pt.y, width: 0.1, height: 0.1))
            }
            let minMapPointsPerPt = MKMapSize.world.width / (256.0 * pow(2.0, clampedMax))
            let minViewportSpan = Double(max(mapView.bounds.width, mapView.bounds.height)) * minMapPointsPerPt
            let expectedBaseSpan = max(unionRect.size.width, unionRect.size.height, minViewportSpan)
            let visibleRect = mapView.visibleMapRect
            let visibleSpan = max(visibleRect.size.width, visibleRect.size.height)
            if visibleSpan > expectedBaseSpan * 8.0 {
                return true
            }
            let centerPoint = MKMapPoint(x: unionRect.midX, y: unionRect.midY)
            let expandedVisible = visibleRect.insetBy(
                dx: -visibleRect.size.width * 0.5,
                dy: -visibleRect.size.height * 0.5
            )
            return !expandedVisible.contains(centerPoint)
        }
    }
}

/// 同步写入 `MKMapView` 后立即读回的物理视口实测落盘快照（免疫 `layoutMargins` 影响，吸收旋转视场角与 `maxZoom` 钳制偏差）。
private struct AppliedCameraSnapshot {
    let centerCoordinate: CLLocationCoordinate2D
    let zoom: Double
    let heading: CLLocationDirection

    static func capture(from mapView: MKMapView) -> AppliedCameraSnapshot {
        AppliedCameraSnapshot(
            centerCoordinate: AppleMapCameraHelper.physicalCenterCoordinate(for: mapView),
            zoom: AppleMapCameraHelper.currentZoom(for: mapView),
            heading: mapView.camera.heading
        )
    }

    func hasSignificantDrift(on mapView: MKMapView) -> Bool {
        let liveZoom = AppleMapCameraHelper.currentZoom(for: mapView)
        if abs(liveZoom - zoom) > 0.15 {
            return true
        }
        guard mapView.bounds.width > 1.0, mapView.bounds.height > 1.0 else {
            return false
        }
        let projected = mapView.convert(centerCoordinate, toPointTo: mapView)
        let dx = Double(projected.x - mapView.bounds.midX)
        let dy = Double(projected.y - mapView.bounds.midY)
        return hypot(dx, dy) > 2.0
    }
}

/// 启动期与编程移图期间的相机所有权状态机。
private enum CameraOwnership {
    case guarding(spec: CameraSpec, applied: AppliedCameraSnapshot, corrections: Int)
    case animatingApi(spec: CameraSpec, corrections: Int)
    case navigationFollowing(followToken: Int)
    case userControlled
}

/// 首次有效布局前暂存的初始化与增量同步数据。
private struct PendingMapSpec {
    var cameraSpec: CameraSpec?
    var icons: [String: FlutterStandardTypedData] = [:]
    var markers = OrderedPayloadStore()
    var polylines = OrderedPayloadStore()
    var circles = OrderedPayloadStore()
    var polygons = OrderedPayloadStore()
    var navFrame: (args: [String: Any], allowFollow: Bool)?
}

/// 已完成真实非零尺寸实例化的运行时地图上下文（编译期杜绝未挂载空解包）。
private struct MountedMapContext {
    let mapView: MKMapView
    let markerManager: AppleMapMarkerManager
    let overlayManager: AppleMapOverlayManager
    let navigationController: AppleMapNavigationController
    var lastAppliedSize: CGSize
}

/// iOS 原生 Apple `MapKit` PlatformView 实现。
final class AppleMapPlatformView: NSObject, FlutterPlatformView, MKMapViewDelegate, UIGestureRecognizerDelegate {
    private static let maxGuardCorrections = 3

    #if DEBUG
    private static let logger = Logger(subsystem: "cn.universal.map", category: "AppleMap")
    #endif

    private let containerView: LayoutNotifyingContainerView
    private let channel: FlutterMethodChannel
    private let registrar: FlutterPluginRegistrar

    private var isDisposed = false
    private var pendingSpec: PendingMapSpec? = PendingMapSpec()
    private var mountedContext: MountedMapContext?
    private var pendingReadyResults: [FlutterResult] = []
    private var cameraOwnership: CameraOwnership = .userControlled
    private var hasLoggedFirstRender = false

    /// 持久化地图选项状态（跨延迟挂载与 iOS 16+ `MKMapConfiguration` 热切换保持原子一致）。
    private var currentIsDark: Bool?
    private var currentMyLocationEnabled: Bool?
    private var currentMapStyle: String = "standard"
    private var currentShowTraffic: Bool = false
    private var currentAttributionBottomInset: Double?
    private var currentAttributionTopSafeClearance: Double?

    /// 三路相机变更来源追踪：严格隔离用户手势（user）、编程接口（api）与系统自发变更（system）。
    private var isInvokingProgrammaticAPI = false
    private var apiTransitionDepth = 0
    private var apiTransitionSeq: UInt64 = 0
    private var systemTransitionDepth = 0
    private var lastCameraMoveHasGesture = false
    private var lastUserTouchTimestamp: CFTimeInterval = 0
    /// 当前仍在飞行中的 2D 编程相机意图（覆盖 `.userControlled` 下的动画期，确保 `layoutMargins` / `bounds` 变更时不丢目标）。
    private var inFlightProgrammaticSpec: CameraSpec?

    /// Trailing 节流（<= 30fps 且保证尾帧不丢）。
    private var lastMoveEmitTimestamp: CFTimeInterval = 0
    private let minMoveEmitInterval: CFTimeInterval = 1.0 / 30.0
    private var trailingMoveWorkItem: DispatchWorkItem?

    /// 高频导航单调递增水位（永不归零，防 ABA 在途残帧复活）。
    private var lastAppliedFrameSeq: Int = 0
    private var releasedFollowToken: Int = 0

    private var tapGesture: UITapGestureRecognizer?

    init(
        frame: CGRect,
        viewId: Int64,
        args: [String: Any]?,
        registrar: FlutterPluginRegistrar
    ) {
        let container = LayoutNotifyingContainerView(frame: frame)
        container.clipsToBounds = true

        self.containerView = container
        self.registrar = registrar
        self.channel = FlutterMethodChannel(
            name: "cn_universal_map/view_\(viewId)",
            binaryMessenger: registrar.messenger()
        )

        super.init()

        captureInitialArguments(args)

        container.onValidLayout = { [weak self] in
            self?.handleValidLayout()
        }
        container.onSafeAreaChanged = { [weak self] in
            self?.handleSafeAreaInsetsChanged()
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

        // 若外部构造时已传入有效尺寸且已挂载窗口，立即尝试初始化
        handleValidLayout()
    }

    func view() -> UIView {
        containerView
    }

    deinit {
        let ctx = mountedContext
        let ch = channel
        let callbacks = pendingReadyResults
        if Thread.isMainThread {
            ch.setMethodCallHandler(nil)
            ctx?.navigationController.dispose()
            for cb in callbacks {
                cb(nil)
            }
            if let mv = ctx?.mapView {
                mv.delegate = nil
                mv.showsUserLocation = false
                mv.removeAnnotations(mv.annotations)
                mv.removeOverlays(mv.overlays)
            }
        } else {
            DispatchQueue.main.async {
                ch.setMethodCallHandler(nil)
                ctx?.navigationController.dispose()
                for cb in callbacks {
                    cb(nil)
                }
                if let mv = ctx?.mapView {
                    mv.delegate = nil
                    mv.showsUserLocation = false
                    mv.removeAnnotations(mv.annotations)
                    mv.removeOverlays(mv.overlays)
                }
            }
        }
    }

    private func debugLog(_ message: String) {
        #if DEBUG
        Self.logger.debug("\(message, privacy: .public)")
        #endif
    }

    // MARK: - 延迟实例化与容器尺寸维持

    private func captureInitialArguments(_ args: [String: Any]?) {
        guard let args = args else { return }
        updateStoredOptions(from: args)

        if let icons = args["icons"] as? [String: FlutterStandardTypedData] {
            for (k, v) in icons {
                pendingSpec?.icons[k] = v
            }
        }
        pendingSpec?.markers.applyInitial(args["markers"] as? [[String: Any]])
        pendingSpec?.polylines.applyInitial(args["polylines"] as? [[String: Any]])
        pendingSpec?.circles.applyInitial(args["circles"] as? [[String: Any]])
        pendingSpec?.polygons.applyInitial(args["polygons"] as? [[String: Any]])

        if let initialTarget = args["initialTarget"] as? [String: Any],
           let lat = (initialTarget["lat"] as? NSNumber)?.doubleValue,
           let lng = (initialTarget["lng"] as? NSNumber)?.doubleValue {
            let zoom = (args["initialZoom"] as? NSNumber)?.doubleValue ?? 15.0
            let initialBearing = (args["initialBearing"] as? NSNumber)?.doubleValue ?? 0.0
            pendingSpec?.cameraSpec = .move(
                target: CLLocationCoordinate2D(latitude: lat, longitude: lng),
                zoom: zoom,
                bearing: initialBearing,
                resetRotation: abs(initialBearing) < 0.01,
                topOverlayHeight: 0.0,
                bottomOverlayHeight: 0.0
            )
        }
    }

    private func handleSafeAreaInsetsChanged() {
        guard !isDisposed, let ctx = mountedContext else { return }
        syncStoredOptions(
            to: ctx.mapView,
            forceSyncConfiguration: false,
            preserveCameraOnMarginChange: true
        )
    }

    private func handleValidLayout() {
        guard !isDisposed,
              containerView.window != nil,
              containerView.bounds.width > 1.0,
              containerView.bounds.height > 1.0 else {
            return
        }

        if var ctx = mountedContext {
            let newBounds = containerView.bounds
            let dw = abs(newBounds.width - ctx.lastAppliedSize.width)
            let dh = abs(newBounds.height - ctx.lastAppliedSize.height)
            guard dw > 0.5 || dh > 0.5 else { return }

            let preResizeCenter = AppleMapCameraHelper.physicalCenterCoordinate(for: ctx.mapView)
            let preResizeZoom = AppleMapCameraHelper.currentZoom(for: ctx.mapView)
            let preResizeHeading = ctx.mapView.camera.heading

            // 无条件先同步视图几何尺寸，避免手势或飞行动画期间旋转/分屏导致视图裁切，并按新高度重算安全区钳制
            let is3DCamera: Bool = {
                if case .navigationFollowing = cameraOwnership { return true }
                return ctx.mapView.camera.pitch > 0.1
            }()
            if is3DCamera {
                performProgrammaticMove {
                    AppleMapCameraHelper.preserve3DCameraAcrossLayoutChange(on: ctx.mapView) {
                        ctx.mapView.frame = newBounds
                        syncStoredOptions(
                            to: ctx.mapView,
                            forceSyncConfiguration: false,
                            preserveCameraOnMarginChange: false
                        )
                        ctx.mapView.layoutIfNeeded()
                    }
                }
                ctx.overlayManager.syncCamera3DZoomScale(for: ctx.mapView)
                ctx.lastAppliedSize = newBounds.size
                mountedContext = ctx
                return
            }

            ctx.mapView.frame = newBounds
            syncStoredOptions(
                to: ctx.mapView,
                forceSyncConfiguration: false,
                preserveCameraOnMarginChange: false
            )
            ctx.mapView.layoutIfNeeded()
            ctx.lastAppliedSize = newBounds.size
            mountedContext = ctx

            guard !hasActiveUserMapGesture() else {
                return
            }

            switch cameraOwnership {
            case let .animatingApi(spec, corrections):
                // 编程移图飞行中发生窗口 resize：按新 bounds 立即无动画落位并更新守卫，避免目标视口漂移
                apiTransitionSeq &+= 1
                performProgrammaticMove {
                    spec.apply(to: ctx.mapView, animated: false)
                }
                let refreshed = AppliedCameraSnapshot.capture(from: ctx.mapView)
                cameraOwnership = .guarding(
                    spec: spec,
                    applied: refreshed,
                    corrections: corrections
                )
                debugLog("[Lifecycle] Resized during animatingApi (\(newBounds.width)x\(newBounds.height)), reapplied spec zoom=\(refreshed.zoom)")

            case let .guarding(spec, _, corrections) where apiTransitionDepth == 0:
                performProgrammaticMove {
                    spec.apply(to: ctx.mapView, animated: false)
                }
                let refreshed = AppliedCameraSnapshot.capture(from: ctx.mapView)
                cameraOwnership = .guarding(
                    spec: spec,
                    applied: refreshed,
                    corrections: corrections
                )
                debugLog("[Lifecycle] Resized in guarding state (\(newBounds.width)x\(newBounds.height)), refreshed zoom=\(refreshed.zoom)")

            case .userControlled where apiTransitionDepth == 0 && ctx.mapView.camera.pitch <= 0.1:
                performProgrammaticMove {
                    AppleMapCameraHelper.moveCamera(
                        on: ctx.mapView,
                        target: preResizeCenter,
                        zoom: preResizeZoom,
                        bearing: preResizeHeading,
                        resetRotation: abs(preResizeHeading) < 0.01,
                        animated: false,
                        topOverlayHeight: 0.0,
                        bottomOverlayHeight: 0.0
                    )
                }

            case .userControlled where inFlightProgrammaticSpec != nil:
                if let activeSpec = inFlightProgrammaticSpec {
                    inFlightProgrammaticSpec = nil
                    apiTransitionSeq &+= 1
                    performProgrammaticMove {
                        activeSpec.apply(to: ctx.mapView, animated: false)
                    }
                    debugLog("[Lifecycle] Resized during userControlled programmatic animation (\(newBounds.width)x\(newBounds.height)), reapplied spec")
                }

            case .navigationFollowing, .guarding, .userControlled:
                break
            }
            return
        }

        mountMapViewIfNeeded()
    }

    private func mountMapViewIfNeeded() {
        guard mountedContext == nil,
              !isDisposed,
              containerView.window != nil,
              containerView.bounds.width > 1.0,
              containerView.bounds.height > 1.0 else {
            return
        }

        let spec = pendingSpec ?? PendingMapSpec()
        pendingSpec = nil

        // 以真实非零视口直接实例化 MKMapView（不设 autoresizingMask，由 handleValidLayout 显式维持相机不变性）
        let mkView = MKMapView(frame: containerView.bounds)
        mkView.insetsLayoutMarginsFromSafeArea = false
        mkView.showsCompass = false
        mkView.showsScale = false
        mkView.isPitchEnabled = false

        containerView.addSubview(mkView)
        syncStoredOptions(
            to: mkView,
            forceSyncConfiguration: true,
            preserveCameraOnMarginChange: false
        )
        mkView.layoutIfNeeded()

        // 在绑定 delegate 前同步落盘初始相机并捕获实测快照，消除冷启动 1x1 退化视口引发的系统重置
        if let initialCamera = spec.cameraSpec {
            performProgrammaticMove {
                initialCamera.apply(to: mkView, animated: false)
            }
            let applied = AppliedCameraSnapshot.capture(from: mkView)
            cameraOwnership = .guarding(spec: initialCamera, applied: applied, corrections: 0)
            debugLog("[Lifecycle] Mounted MKMapView (\(mkView.bounds.width)x\(mkView.bounds.height)), appliedZoom=\(applied.zoom)")
        } else {
            cameraOwnership = .userControlled
        }

        let markerMgr = AppleMapMarkerManager(mapView: mkView, registrar: registrar)
        let overlayMgr = AppleMapOverlayManager(mapView: mkView)
        let navCtrl = AppleMapNavigationController(mapView: mkView) { [weak self] block in
            self?.performProgrammaticMove(block)
        }

        mountedContext = MountedMapContext(
            mapView: mkView,
            markerManager: markerMgr,
            overlayManager: overlayMgr,
            navigationController: navCtrl,
            lastAppliedSize: containerView.bounds.size
        )

        // 先挂载 mountedContext 并绑定 delegate，再添加初始标点与覆盖物，
        // 避免 MKMapView.addOverlays 在 delegate/context 就绪前缓存空渲染器导致首屏折线/围栏隐身
        mkView.delegate = self
        setupTapGesture(on: mkView)

        let initialMarkers = spec.markers.values
        markerMgr.applyInitial(
            markers: initialMarkers.isEmpty ? nil : initialMarkers,
            icons: spec.icons.isEmpty ? nil : spec.icons
        )
        let initialPolylines = spec.polylines.values
        let initialCircles = spec.circles.values
        let initialPolygons = spec.polygons.values
        overlayMgr.applyInitial(
            polylines: initialPolylines.isEmpty ? nil : initialPolylines,
            circles: initialCircles.isEmpty ? nil : initialCircles,
            polygons: initialPolygons.isEmpty ? nil : initialPolygons
        )
        if let pendingNav = spec.navFrame {
            navCtrl.syncFrame(pendingNav.args, allowCameraFollow: pendingNav.allowFollow, overlayManager: overlayMgr)
        }

        if !pendingReadyResults.isEmpty {
            let readyPayload = currentCameraPayload(for: mkView, hasGesture: false)
            let callbacks = pendingReadyResults
            pendingReadyResults.removeAll()
            for cb in callbacks {
                cb(readyPayload)
            }
        }
    }

    private func setupTapGesture(on mapView: MKMapView) {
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

    private func performProgrammaticMove(_ block: () -> Void) {
        let previous = isInvokingProgrammaticAPI
        isInvokingProgrammaticAPI = true
        defer { isInvokingProgrammaticAPI = previous }
        block()
    }

    private func activeProgrammaticSpec() -> CameraSpec? {
        if case let .animatingApi(spec, _) = cameraOwnership {
            return spec
        }
        if apiTransitionDepth > 0 {
            return inFlightProgrammaticSpec
        }
        return nil
    }

    private func executeCameraSpec(_ spec: CameraSpec, animated: Bool) {
        guard let ctx = mountedContext else {
            pendingSpec?.cameraSpec = spec
            return
        }

        let mapView = ctx.mapView
        let preSeq = apiTransitionSeq

        switch cameraOwnership {
        case let .guarding(_, _, corrections), let .animatingApi(_, corrections):
            cameraOwnership = .animatingApi(spec: spec, corrections: corrections)
            inFlightProgrammaticSpec = animated ? spec : nil
            performProgrammaticMove {
                spec.apply(to: mapView, animated: animated)
            }
            if apiTransitionDepth == 0, case let .animatingApi(activeSpec, activeCorrections) = cameraOwnership {
                inFlightProgrammaticSpec = nil
                // 同步已完成（animated == false）或原地 No-op 未起异步动画
                if !animated || !activeSpec.isGrosslyViolated(by: mapView) {
                    let applied = AppliedCameraSnapshot.capture(from: mapView)
                    cameraOwnership = .guarding(
                        spec: activeSpec,
                        applied: applied,
                        corrections: activeCorrections
                    )
                    if apiTransitionSeq == preSeq {
                        emitSettledProgrammaticPayload(for: mapView)
                    }
                }
            }

        case let .navigationFollowing(token):
            releasedFollowToken = max(releasedFollowToken, token)
            ctx.navigationController.stopCameraInterpolation()
            cameraOwnership = .userControlled
            inFlightProgrammaticSpec = animated ? spec : nil
            performProgrammaticMove {
                spec.apply(to: mapView, animated: animated)
            }
            if apiTransitionDepth == 0 {
                inFlightProgrammaticSpec = nil
            }
            if apiTransitionSeq == preSeq {
                emitSettledProgrammaticPayload(for: mapView)
            }

        case .userControlled:
            inFlightProgrammaticSpec = animated ? spec : nil
            performProgrammaticMove {
                spec.apply(to: mapView, animated: animated)
            }
            if apiTransitionDepth == 0 {
                inFlightProgrammaticSpec = nil
            }
            if apiTransitionSeq == preSeq {
                emitSettledProgrammaticPayload(for: mapView)
            }
        }
    }

    private func emitSettledProgrammaticPayload(for mapView: MKMapView) {
        let payload = currentCameraPayload(for: mapView, hasGesture: false)
        channel.invokeMethod("event#onCameraMove", arguments: payload)
        channel.invokeMethod("event#onCameraMoveEnd", arguments: payload)
    }

    // MARK: - MethodChannel 路由

    private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard !isDisposed else {
            result(nil)
            return
        }
        let args = call.arguments as? [String: Any] ?? [:]

        switch call.method {
        case "map#waitForReady":
            if let ctx = mountedContext {
                result(currentCameraPayload(for: ctx.mapView, hasGesture: false))
            } else {
                pendingReadyResults.append(result)
                handleValidLayout()
            }

        case "camera#move":
            guard let lat = (args["lat"] as? NSNumber)?.doubleValue,
                  let lng = (args["lng"] as? NSNumber)?.doubleValue else {
                result(nil)
                return
            }
            let zoom = (args["zoom"] as? NSNumber)?.doubleValue
            let bearing = (args["bearing"] as? NSNumber)?.doubleValue
            let resetRotation = (args["resetRotation"] as? Bool) ?? true
            let animated = (args["animated"] as? Bool) ?? true
            let topOverlay = (args["topOverlayHeight"] as? NSNumber)?.doubleValue ?? 0.0
            let bottomOverlay = (args["bottomOverlayHeight"] as? NSNumber)?.doubleValue ?? 0.0
            let spec = CameraSpec.move(
                target: CLLocationCoordinate2D(latitude: lat, longitude: lng),
                zoom: zoom,
                bearing: bearing,
                resetRotation: resetRotation,
                topOverlayHeight: topOverlay,
                bottomOverlayHeight: bottomOverlay
            )
            executeCameraSpec(spec, animated: animated)
            result(nil)

        case "camera#fitBounds":
            let rawPoints = args["points"] as? [[String: Any]] ?? []
            var coords: [CLLocationCoordinate2D] = []
            coords.reserveCapacity(rawPoints.count)
            for pt in rawPoints {
                if let lat = (pt["lat"] as? NSNumber)?.doubleValue,
                   let lng = (pt["lng"] as? NSNumber)?.doubleValue {
                    coords.append(CLLocationCoordinate2D(latitude: lat, longitude: lng))
                }
            }
            guard !coords.isEmpty else {
                result(nil)
                return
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
            let spec = CameraSpec.fitBounds(
                points: coords,
                padding: insets,
                maxZoom: maxZoom,
                resetRotation: resetRotation
            )
            executeCameraSpec(spec, animated: animated)
            result(nil)

        case "camera#resetNorth":
            let animated = (args["animated"] as? Bool) ?? true
            if let ctx = mountedContext {
                let liveCenter = AppleMapCameraHelper.physicalCenterCoordinate(for: ctx.mapView)
                let liveZoom = AppleMapCameraHelper.currentZoom(for: ctx.mapView)
                let spec = CameraSpec.move(
                    target: liveCenter,
                    zoom: liveZoom,
                    bearing: 0.0,
                    resetRotation: true,
                    topOverlayHeight: 0.0,
                    bottomOverlayHeight: 0.0
                )
                executeCameraSpec(spec, animated: animated)
            } else if let existing = pendingSpec?.cameraSpec {
                pendingSpec?.cameraSpec = existing.withResetNorth()
            }
            result(nil)

        case "camera#pointToLatLng":
            guard let x = (args["x"] as? NSNumber)?.doubleValue,
                  let y = (args["y"] as? NSNumber)?.doubleValue,
                  let ctx = mountedContext,
                  ctx.mapView.bounds.width > 1.0,
                  ctx.mapView.bounds.height > 1.0 else {
                result(nil)
                return
            }
            let coord = ctx.mapView.convert(CGPoint(x: x, y: y), toCoordinateFrom: ctx.mapView)
            result(["lat": coord.latitude, "lng": coord.longitude])

        case "markers#sync":
            let add = args["add"] as? [[String: Any]] ?? []
            let update = args["update"] as? [[String: Any]] ?? []
            let removeIds = args["removeIds"] as? [String] ?? []
            let icons = args["icons"] as? [String: FlutterStandardTypedData]
            let evictIconKeys = args["evictIconKeys"] as? [String] ?? []
            if let ctx = mountedContext {
                ctx.markerManager.sync(
                    add: add,
                    update: update,
                    removeIds: removeIds,
                    icons: icons,
                    evictIconKeys: evictIconKeys
                )
            } else {
                if let icons = icons {
                    for (k, v) in icons {
                        pendingSpec?.icons[k] = v
                    }
                }
                pendingSpec?.markers.sync(add: add, update: update, removeIds: removeIds)
                for key in evictIconKeys {
                    pendingSpec?.icons.removeValue(forKey: key)
                }
            }
            result(nil)

        case "polylines#sync":
            let add = args["add"] as? [[String: Any]] ?? []
            let update = args["update"] as? [[String: Any]] ?? []
            let removeIds = args["removeIds"] as? [String] ?? []
            if let ctx = mountedContext {
                ctx.overlayManager.syncPolylines(add: add, update: update, removeIds: removeIds)
            } else {
                pendingSpec?.polylines.sync(add: add, update: update, removeIds: removeIds)
            }
            result(nil)

        case "circles#sync":
            let add = args["add"] as? [[String: Any]] ?? []
            let update = args["update"] as? [[String: Any]] ?? []
            let removeIds = args["removeIds"] as? [String] ?? []
            if let ctx = mountedContext {
                ctx.overlayManager.syncCircles(add: add, update: update, removeIds: removeIds)
            } else {
                pendingSpec?.circles.sync(add: add, update: update, removeIds: removeIds)
            }
            result(nil)

        case "polygons#sync":
            let add = args["add"] as? [[String: Any]] ?? []
            let update = args["update"] as? [[String: Any]] ?? []
            let removeIds = args["removeIds"] as? [String] ?? []
            if let ctx = mountedContext {
                ctx.overlayManager.syncPolygons(add: add, update: update, removeIds: removeIds)
            } else {
                pendingSpec?.polygons.sync(add: add, update: update, removeIds: removeIds)
            }
            result(nil)

        case "map#setOptions":
            let configChanged = updateStoredOptions(from: args)
            if let ctx = mountedContext {
                syncStoredOptions(
                    to: ctx.mapView,
                    forceSyncConfiguration: configChanged,
                    preserveCameraOnMarginChange: true
                )
            }
            result(nil)

        case "navigation#syncFrame":
            let seq = (args["frameSeq"] as? NSNumber)?.intValue ?? 0
            guard seq > lastAppliedFrameSeq else { result(nil); return }
            lastAppliedFrameSeq = seq
            let followToken = (args["followToken"] as? NSNumber)?.intValue ?? 0
            let allowFollow = (args["camera"] != nil) && (followToken > releasedFollowToken)
            if allowFollow { cameraOwnership = .navigationFollowing(followToken: followToken) }
            if let ctx = mountedContext {
                ctx.navigationController.syncFrame(args, allowCameraFollow: allowFollow, overlayManager: ctx.overlayManager)
                syncEffectiveUserLocationVisibility(on: ctx.mapView)
            } else {
                pendingSpec?.navFrame = (args: args, allowFollow: allowFollow)
            }
            result(nil)

        case "navigation#clear":
            lastAppliedFrameSeq = max(lastAppliedFrameSeq, (args["clearSeq"] as? NSNumber)?.intValue ?? 0)
            pendingSpec?.navFrame = nil
            if case let .navigationFollowing(token) = cameraOwnership {
                releasedFollowToken = max(releasedFollowToken, token)
                cameraOwnership = .userControlled
            }
            if let ctx = mountedContext {
                ctx.navigationController.clearSession(
                    resetPitchToZero: (args["resetPitchToZero"] as? Bool) ?? true,
                    polylineId: args["polylineId"] as? String, overlayManager: ctx.overlayManager
                )
                syncEffectiveUserLocationVisibility(on: ctx.mapView)
            }
            result(nil)

        case "map#dispose":
            disposeResources()
            result(nil)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    @discardableResult
    private func updateStoredOptions(from args: [String: Any]) -> Bool {
        if let isDark = args["isDark"] as? Bool {
            currentIsDark = isDark
        }
        if let myLocationEnabled = args["myLocationEnabled"] as? Bool {
            currentMyLocationEnabled = myLocationEnabled
        }
        if let bottomInset = (args["attributionBottomInset"] as? NSNumber)?.doubleValue {
            currentAttributionBottomInset = bottomInset
        }
        if let topClearance = (args["attributionTopSafeClearance"] as? NSNumber)?.doubleValue {
            currentAttributionTopSafeClearance = topClearance >= 0.0 ? topClearance : nil
        }

        var configChanged = false
        if let showTraffic = args["showTraffic"] as? Bool, showTraffic != currentShowTraffic {
            currentShowTraffic = showTraffic
            configChanged = true
        }
        if let mapStyle = args["mapStyle"] as? String, mapStyle != currentMapStyle {
            currentMapStyle = mapStyle
            configChanged = true
        }
        return configChanged
    }

    private func syncEffectiveUserLocationVisibility(on mapView: MKMapView) {
        guard let myLocationEnabled = currentMyLocationEnabled else { return }
        let isNavPuckVisible = mountedContext?.navigationController.isPuckVisible ?? false
        let effectiveShowsUserLocation = myLocationEnabled && !isNavPuckVisible
        if mapView.showsUserLocation != effectiveShowsUserLocation {
            mapView.showsUserLocation = effectiveShowsUserLocation
        }
    }

    private func syncStoredOptions(
        to mapView: MKMapView,
        forceSyncConfiguration: Bool,
        preserveCameraOnMarginChange: Bool
    ) {
        if let isDark = currentIsDark {
            let targetStyle: UIUserInterfaceStyle = isDark ? .dark : .light
            if mapView.overrideUserInterfaceStyle != targetStyle {
                mapView.overrideUserInterfaceStyle = targetStyle
            }
        }
        syncEffectiveUserLocationVisibility(on: mapView)
        if forceSyncConfiguration {
            syncMapConfiguration(on: mapView)
        }

        // 优先使用容器自身 safeAreaInsets（全屏时自动继承窗口安全区，内嵌卡片式地图时不会误叠窗口底边距）
        let safeTop = max(0.0, containerView.safeAreaInsets.top)
        let safeBottom = max(0.0, containerView.safeAreaInsets.bottom)
        let requestedBottom = max(0.0, CGFloat(currentAttributionBottomInset ?? 0.0))
        let maxSafeBottom: CGFloat
        if mapView.bounds.height > 1.0 {
            if let topClearance = currentAttributionTopSafeClearance {
                let effectiveTop = max(safeTop, CGFloat(topClearance))
                let attributionBandHeight: CGFloat = 34.0
                maxSafeBottom = max(safeBottom, mapView.bounds.height - effectiveTop - attributionBandHeight)
            } else {
                maxSafeBottom = max(safeBottom, mapView.bounds.height - safeTop - 96.0)
            }
        } else {
            maxSafeBottom = requestedBottom
        }
        let effectiveBottom = min(max(requestedBottom, safeBottom), maxSafeBottom)
        let targetMargins = UIEdgeInsets(top: 0, left: 0, bottom: effectiveBottom, right: 0)
        if mapView.layoutMargins != targetMargins {
            if preserveCameraOnMarginChange,
               mapView.bounds.width > 1.0,
               mapView.bounds.height > 1.0 {
                let is3DCamera: Bool = {
                    if case .navigationFollowing = cameraOwnership { return true }
                    return mapView.camera.pitch > 0.1
                }()
                if is3DCamera {
                    performProgrammaticMove {
                        AppleMapCameraHelper.preserve3DCameraAcrossLayoutChange(on: mapView) {
                            mapView.layoutMargins = targetMargins; mapView.layoutIfNeeded()
                        }
                    }
                    return
                }
                let preCenter = AppleMapCameraHelper.physicalCenterCoordinate(for: mapView)
                let preZoom = AppleMapCameraHelper.currentZoom(for: mapView)
                let preHeading = mapView.camera.heading
                let pendingAnimSpec = activeProgrammaticSpec()
                performProgrammaticMove {
                    mapView.layoutMargins = targetMargins
                    mapView.layoutIfNeeded()
                    if !hasActiveUserMapGesture() {
                        if let activeSpec = pendingAnimSpec {
                            // 编程动画在途遭遇 layoutMargins 变更（如抽屉停稳与构图跨帧并发）：
                            // 按新 layoutMargins 立即重定向目标，杜绝 MapKit 内部额外半距偏移。
                            apiTransitionSeq &+= 1
                            activeSpec.apply(to: mapView, animated: true)
                            if apiTransitionDepth == 0 {
                                inFlightProgrammaticSpec = nil
                                if case let .animatingApi(spec, corrections) = cameraOwnership {
                                    let refreshed = AppliedCameraSnapshot.capture(from: mapView)
                                    cameraOwnership = .guarding(
                                        spec: spec,
                                        applied: refreshed,
                                        corrections: corrections
                                    )
                                }
                            }
                        } else if apiTransitionDepth == 0 {
                            switch cameraOwnership {
                            case let .guarding(spec, _, corrections):
                                spec.apply(to: mapView, animated: false)
                                let refreshed = AppliedCameraSnapshot.capture(from: mapView)
                                cameraOwnership = .guarding(
                                    spec: spec,
                                    applied: refreshed,
                                    corrections: corrections
                                )
                            case .userControlled:
                                AppleMapCameraHelper.moveCamera(
                                    on: mapView,
                                    target: preCenter,
                                    zoom: preZoom,
                                    bearing: preHeading,
                                    resetRotation: abs(preHeading) < 0.01,
                                    animated: false,
                                    topOverlayHeight: 0.0,
                                    bottomOverlayHeight: 0.0
                                )
                            case .animatingApi, .navigationFollowing:
                                break
                            }
                        }
                    }
                }
            } else {
                mapView.layoutMargins = targetMargins
            }
        }
    }

    private func syncMapConfiguration(on mapView: MKMapView) {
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
        pendingSpec = nil
        inFlightProgrammaticSpec = nil
        containerView.onValidLayout = nil
        channel.setMethodCallHandler(nil)

        if !pendingReadyResults.isEmpty {
            let callbacks = pendingReadyResults
            pendingReadyResults.removeAll()
            for cb in callbacks {
                cb(nil)
            }
        }

        if let ctx = mountedContext {
            mountedContext = nil
            ctx.navigationController.dispose()
            if let tap = tapGesture {
                ctx.mapView.removeGestureRecognizer(tap)
                tapGesture = nil
            }
            ctx.mapView.delegate = nil
            ctx.mapView.showsUserLocation = false
            ctx.mapView.removeAnnotations(ctx.mapView.annotations)
            ctx.mapView.removeOverlays(ctx.mapView.overlays)
            ctx.markerManager.clearInstanceResources()
            ctx.overlayManager.clearInstanceResources()
        }
    }

    // MARK: - 手势与点击回调

    @objc private func handleMapTap(_ recognizer: UITapGestureRecognizer) {
        guard !isDisposed,
              recognizer.state == .ended,
              let ctx = mountedContext else {
            return
        }
        let point = recognizer.location(in: ctx.mapView)
        let coord = ctx.mapView.convert(point, toCoordinateFrom: ctx.mapView)
        channel.invokeMethod("event#onTap", arguments: [
            "lat": coord.latitude,
            "lng": coord.longitude
        ])
    }

    private func releaseNavigationFollowOnUserGesture() {
        inFlightProgrammaticSpec = nil
        if case let .navigationFollowing(token) = cameraOwnership {
            cameraOwnership = .userControlled
            releasedFollowToken = max(releasedFollowToken, token)
            mountedContext?.navigationController.stopCameraInterpolation()
            channel.invokeMethod("event#onUserCameraTakeover", arguments: ["releasedFollowToken": token])
        } else {
            cameraOwnership = .userControlled
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // 任何真实用户触摸均立即移交相机控制权，绝不与用户抢镜头
        releaseNavigationFollowOnUserGesture()

        let mapView = mountedContext?.mapView
        var currentView: UIView? = touch.view
        while let v = currentView {
            if (v is MKAnnotationView && !(v is CnNavPuckAnnotationView)) || v is UIControl {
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
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    private func hasActiveUserMapGesture() -> Bool {
        guard let mapView = mountedContext?.mapView else { return false }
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
        let recentlyTouched = lastUserTouchTimestamp > 0 &&
            (CACurrentMediaTime() - lastUserTouchTimestamp) < 0.35
        let isUserInitiated = mountedContext != nil &&
            (hasActiveUserMapGesture() || (!isInvokingProgrammaticAPI && recentlyTouched))

        if isUserInitiated {
            releaseNavigationFollowOnUserGesture()
            apiTransitionDepth = 0
            systemTransitionDepth = 0
            lastCameraMoveHasGesture = true
        } else if isInvokingProgrammaticAPI {
            apiTransitionSeq &+= 1
            apiTransitionDepth += 1
            lastCameraMoveHasGesture = false
        } else if case .animatingApi = cameraOwnership, apiTransitionDepth == 0 {
            // 兼容 CoreAnimation 事务尾延迟触发的编程动画起点通知
            apiTransitionSeq &+= 1
            apiTransitionDepth += 1
            lastCameraMoveHasGesture = false
        } else {
            systemTransitionDepth += 1
            lastCameraMoveHasGesture = false
        }
    }

    func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
        guard !isDisposed, let ctx = mountedContext else { return }
        ctx.navigationController.refreshPuckScreenRotation()
        ctx.overlayManager.syncCamera3DZoomScale(for: mapView)
        if hasActiveUserMapGesture() {
            releaseNavigationFollowOnUserGesture()
            apiTransitionDepth = 0
            systemTransitionDepth = 0
            lastCameraMoveHasGesture = true
        }
        if !lastCameraMoveHasGesture, case .navigationFollowing = cameraOwnership {
            return
        }

        // 守卫态下若发生纯系统自发区域跳变，抑制中间脏帧向 Dart 泄漏
        if !lastCameraMoveHasGesture,
           apiTransitionDepth == 0,
           systemTransitionDepth > 0,
           case let .guarding(_, applied, _) = cameraOwnership,
           applied.hasSignificantDrift(on: mapView) {
            return
        }

        emitCameraMoveThrottled(for: mapView)
    }

    func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
        guard !isDisposed, mountedContext != nil else { return }
        trailingMoveWorkItem?.cancel()
        trailingMoveWorkItem = nil

        let wasApiTransition = apiTransitionDepth > 0
        let wasSystemTransition = !wasApiTransition && systemTransitionDepth > 0
        let effectiveHasGesture = !wasApiTransition && !wasSystemTransition && lastCameraMoveHasGesture

        if apiTransitionDepth > 0 {
            apiTransitionDepth -= 1
        } else if systemTransitionDepth > 0 {
            systemTransitionDepth -= 1
        }
        if apiTransitionDepth == 0 && systemTransitionDepth == 0 {
            lastCameraMoveHasGesture = false
        }

        if effectiveHasGesture {
            releaseNavigationFollowOnUserGesture()
        } else if wasApiTransition && apiTransitionDepth == 0 {
            inFlightProgrammaticSpec = nil
            // 编程接口动画正常落停：校验未被系统世界级重置劫持后，以动画终态刷新守卫快照
            if case let .animatingApi(spec, corrections) = cameraOwnership {
                if spec.isGrosslyViolated(by: mapView), corrections < Self.maxGuardCorrections {
                    debugLog("[CameraGuard] API animation hijacked by system reset (liveZoom=\(AppleMapCameraHelper.currentZoom(for: mapView))), re-applying spec (#\(corrections + 1))")
                    recoverGuardedSpec(
                        on: mapView,
                        spec: spec,
                        nextCorrections: corrections + 1,
                        emitIfSilent: true
                    )
                    return
                }
                let landed = AppliedCameraSnapshot.capture(from: mapView)
                cameraOwnership = .guarding(spec: spec, applied: landed, corrections: corrections)
                debugLog("[CameraGuard] API transition settled at zoom=\(landed.zoom)")
            }
        } else if wasSystemTransition && !effectiveHasGesture {
            // 纯系统自发区域变更：若偏离已落盘快照，静默拦截并重放权威 spec，不向业务层泄漏脏帧
            switch cameraOwnership {
            case let .guarding(spec, applied, corrections):
                if applied.hasSignificantDrift(on: mapView), corrections < Self.maxGuardCorrections {
                    debugLog("[CameraGuard] Intercepted unsolicited system drift (liveZoom=\(AppleMapCameraHelper.currentZoom(for: mapView)), expected=\(applied.zoom)), restoring (#\(corrections + 1))")
                    recoverGuardedSpec(
                        on: mapView,
                        spec: spec,
                        nextCorrections: corrections + 1,
                        emitIfSilent: false
                    )
                    return
                }
            case let .animatingApi(spec, corrections):
                if spec.isGrosslyViolated(by: mapView), corrections < Self.maxGuardCorrections {
                    debugLog("[CameraGuard] Intercepted system override during pending API transition, restoring (#\(corrections + 1))")
                    recoverGuardedSpec(
                        on: mapView,
                        spec: spec,
                        nextCorrections: corrections + 1,
                        emitIfSilent: true
                    )
                    return
                }
            case .userControlled, .navigationFollowing:
                break
            }
        }

        if !effectiveHasGesture, case .navigationFollowing = cameraOwnership {
            return
        }

        let payload = currentCameraPayload(for: mapView, hasGesture: effectiveHasGesture)
        channel.invokeMethod("event#onCameraMove", arguments: payload)
        channel.invokeMethod("event#onCameraMoveEnd", arguments: payload)
    }

    func mapViewDidFinishRenderingMap(_ mapView: MKMapView, fullyRendered: Bool) {
        guard !hasLoggedFirstRender else { return }
        hasLoggedFirstRender = true
        debugLog("[Lifecycle] First tile render completed (fullyRendered=\(fullyRendered), zoom=\(AppleMapCameraHelper.currentZoom(for: mapView)))")
    }

    private func recoverGuardedSpec(
        on mapView: MKMapView,
        spec: CameraSpec,
        nextCorrections: Int,
        emitIfSilent: Bool
    ) {
        let preSeq = apiTransitionSeq
        performProgrammaticMove {
            spec.apply(to: mapView, animated: false)
        }
        let restored = AppliedCameraSnapshot.capture(from: mapView)
        cameraOwnership = .guarding(spec: spec, applied: restored, corrections: nextCorrections)

        if emitIfSilent, apiTransitionSeq == preSeq, !restored.hasSignificantDrift(on: mapView) {
            emitSettledProgrammaticPayload(for: mapView)
        }

        // 若在 delegate 回调栈内重入调用被 MapKit 延后或吞掉，下一主线程周期做一次干净栈兜底校验
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  !self.isDisposed,
                  let ctx = self.mountedContext,
                  ctx.mapView === mapView,
                  case let .guarding(activeSpec, activeApplied, activeCorrections) = self.cameraOwnership,
                  activeApplied.hasSignificantDrift(on: mapView) else {
                return
            }
            let innerPreSeq = self.apiTransitionSeq
            self.performProgrammaticMove {
                activeSpec.apply(to: mapView, animated: false)
            }
            let settled = AppliedCameraSnapshot.capture(from: mapView)
            self.cameraOwnership = .guarding(
                spec: activeSpec,
                applied: settled,
                corrections: activeCorrections
            )
            if emitIfSilent, self.apiTransitionSeq == innerPreSeq {
                self.emitSettledProgrammaticPayload(for: mapView)
            }
        }
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        if annotation is MKUserLocation { return nil }
        if let puck = annotation as? CnNavPuckAnnotation {
            return mountedContext?.navigationController.view(for: puck, on: mapView)
        }
        return mountedContext?.markerManager.annotationView(for: mapView, annotation: annotation)
    }

    func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
        guard !isDisposed, mountedContext != nil else { return }
        releaseNavigationFollowOnUserGesture()

        if let cluster = view.annotation as? MKClusterAnnotation {
            mapView.deselectAnnotation(cluster, animated: false)
            let coordinates = cluster.memberAnnotations.map(\.coordinate)
            guard !coordinates.isEmpty else { return }
            let memberIds = cluster.memberAnnotations.compactMap {
                ($0 as? CnMapPointAnnotation)?.markerId
            }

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
        mapView.deselectAnnotation(model, animated: false)
        channel.invokeMethod("event#onMarkerTap", arguments: [
            "markerId": model.markerId
        ])
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        guard let ctx = mountedContext else {
            return MKOverlayRenderer(overlay: overlay)
        }
        return ctx.overlayManager.renderer(for: overlay)
    }

    private func emitCameraMoveThrottled(for mapView: MKMapView) {
        let effectiveHasGesture = (apiTransitionDepth == 0) &&
            (systemTransitionDepth == 0) &&
            lastCameraMoveHasGesture
        let now = CACurrentMediaTime()
        let elapsed = now - lastMoveEmitTimestamp
        if elapsed >= minMoveEmitInterval {
            trailingMoveWorkItem?.cancel()
            trailingMoveWorkItem = nil
            lastMoveEmitTimestamp = now
            let payload = currentCameraPayload(for: mapView, hasGesture: effectiveHasGesture)
            channel.invokeMethod("event#onCameraMove", arguments: payload)
        } else if trailingMoveWorkItem == nil {
            let delay = minMoveEmitInterval - elapsed
            let item = DispatchWorkItem { [weak self] in
                guard let self = self,
                      !self.isDisposed,
                      let ctx = self.mountedContext else {
                    return
                }
                self.trailingMoveWorkItem = nil
                self.lastMoveEmitTimestamp = CACurrentMediaTime()
                let hasGest = (self.apiTransitionDepth == 0) &&
                    (self.systemTransitionDepth == 0) &&
                    self.lastCameraMoveHasGesture
                let payload = self.currentCameraPayload(for: ctx.mapView, hasGesture: hasGest)
                self.channel.invokeMethod("event#onCameraMove", arguments: payload)
            }
            trailingMoveWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func currentCameraPayload(for mapView: MKMapView, hasGesture: Bool) -> [String: Any] {
        let center = AppleMapCameraHelper.physicalCenterCoordinate(for: mapView)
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

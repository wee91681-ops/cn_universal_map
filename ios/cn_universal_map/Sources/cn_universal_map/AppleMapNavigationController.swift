import CoreLocation
import MapKit
import QuartzCore
import UIKit

/// 打破 `RunLoop -> CADisplayLink -> AppleMapNavigationController -> MKMapView` 强引用环的轻量弱代理。
private final class WeakDisplayLinkProxy: NSObject {
    weak var target: AppleMapNavigationController?
    init(target: AppleMapNavigationController) {
        self.target = target
        super.init()
    }
    @objc func onTick(_ link: CADisplayLink) { target?.handleDisplayLinkTick(link) }
}

/// 独立高频导航车标标注（不参与常规 `markers#sync` 全量 Diff 与聚合）。
final class CnNavPuckAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D
    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        super.init()
    }
}

/// 独立导航车标视图：强制 `isUserInteractionEnabled = false` 与 `.max` 层级，手势直达 `MKMapView`。
final class CnNavPuckAnnotationView: MKAnnotationView {
    static let reuseId = "cn_universal_map_nav_puck"
    private static let cachedImage: UIImage = renderPuckImage()
    private var unwrappedAngleRad: CGFloat = 0.0

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        configure()
    }

    required init?(coder aDecoder: NSCoder) {
        super.init(coder: aDecoder)
        configure()
    }

    private func configure() {
        isUserInteractionEnabled = false
        canShowCallout = false
        displayPriority = .required
        collisionMode = .none
        zPriority = .max
        image = Self.cachedImage
        centerOffset = .zero
    }

    func updateScreenHeading(puckHeadingDeg: Double, mapHeadingDeg: Double) {
        let targetRad = CGFloat((puckHeadingDeg - mapHeadingDeg) * .pi / 180.0)
        var delta = (targetRad - unwrappedAngleRad).truncatingRemainder(dividingBy: 2.0 * .pi)
        if delta > .pi { delta -= 2.0 * .pi }
        if delta < -.pi { delta += 2.0 * .pi }
        unwrappedAngleRad += delta
        transform = CGAffineTransform(rotationAngle: unwrappedAngleRad)
    }

    private static func renderPuckImage() -> UIImage {
        let size = CGSize(width: 40.0, height: 40.0)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let cg = ctx.cgContext
            let c = CGPoint(x: 20.0, y: 20.0)
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 4.0, color: UIColor.black.withAlphaComponent(0.24).cgColor)
            cg.setFillColor(UIColor.white.cgColor)
            cg.fillEllipse(in: CGRect(x: 4.0, y: 4.0, width: 32.0, height: 32.0))
            cg.restoreGState()

            let arrow = UIBezierPath()
            arrow.move(to: CGPoint(x: c.x, y: c.y - 10.5))
            arrow.addLine(to: CGPoint(x: c.x + 8.0, y: c.y + 8.5))
            arrow.addLine(to: CGPoint(x: c.x, y: c.y + 4.5))
            arrow.addLine(to: CGPoint(x: c.x - 8.0, y: c.y + 8.5))
            arrow.close()
            cg.setFillColor(uiColor(fromArgb: 0xFF1677FF).cgColor)
            cg.addPath(arrow.cgPath)
            cg.fillPath()
        }
    }
}

/// iOS 导航跟车 3D 相机与车标按需 60fps 原子同拍控制器。
final class AppleMapNavigationController {
    private struct CameraInterpolation {
        let start, end: CLLocationCoordinate2D
        let startDist, endDist: CLLocationDistance
        let startPitch, endPitch: CGFloat
        let startHeading, headingDelta: Double
        let startTime, duration: CFTimeInterval
    }

    private struct PuckInterpolation {
        let start, end: CLLocationCoordinate2D
        let startHeading, headingDelta, endHeading: Double
        let startTime, duration: CFTimeInterval
    }

    private weak var mapView: MKMapView?
    private let programmaticMoveExecutor: ((() -> Void) -> Void)
    private var displayLink: CADisplayLink?
    private var backgroundObserver: NSObjectProtocol?
    private var isDisposed = false

    private let puckAnnotation = CnNavPuckAnnotation(coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0))
    private weak var activePuckView: CnNavPuckAnnotationView?
    private var isPuckMounted = false
    var isPuckVisible: Bool { isPuckMounted }
    private var currentPuckHeading: Double = 0.0
    private var cameraInterp: CameraInterpolation?
    private var puckInterp: PuckInterpolation?

    init(mapView: MKMapView, programmaticMoveExecutor: @escaping (() -> Void) -> Void) {
        self.mapView = mapView
        self.programmaticMoveExecutor = programmaticMoveExecutor

        let proxy = WeakDisplayLinkProxy(target: self)
        let link = CADisplayLink(target: proxy, selector: #selector(WeakDisplayLinkProxy.onTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.displayLink = link

        self.backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.pauseOnBackground()
        }
    }

    deinit {
        if let observer = backgroundObserver { NotificationCenter.default.removeObserver(observer) }
        displayLink?.invalidate()
    }

    func dispose() {
        guard !isDisposed else { return }
        isDisposed = true
        cameraInterp = nil; puckInterp = nil
        if let observer = backgroundObserver {
            NotificationCenter.default.removeObserver(observer)
            backgroundObserver = nil
        }
        displayLink?.invalidate(); displayLink = nil
        if isPuckMounted, let mapView = mapView {
            mapView.removeAnnotation(puckAnnotation)
            isPuckMounted = false
        }
        activePuckView = nil
    }

    func view(for annotation: CnNavPuckAnnotation, on mapView: MKMapView) -> MKAnnotationView {
        let view = (mapView.dequeueReusableAnnotationView(withIdentifier: CnNavPuckAnnotationView.reuseId) as? CnNavPuckAnnotationView)
            ?? CnNavPuckAnnotationView(annotation: annotation, reuseIdentifier: CnNavPuckAnnotationView.reuseId)
        view.annotation = annotation
        activePuckView = view
        view.updateScreenHeading(puckHeadingDeg: currentPuckHeading, mapHeadingDeg: mapView.camera.heading)
        return view
    }

    func syncFrame(_ args: [String: Any], allowCameraFollow: Bool, overlayManager: AppleMapOverlayManager) {
        if let prog = args["polylineProgress"] as? [String: Any],
           let polyId = prog["polylineId"] as? String,
           let segIdx = (prog["passedSegmentIndex"] as? NSNumber)?.intValue,
           let sLat = (prog["splitLat"] as? NSNumber)?.doubleValue,
           let sLng = (prog["splitLng"] as? NSNumber)?.doubleValue {
            let color = (prog["passedColor"] as? NSNumber)?.uint32Value ?? 0xFFB8C0CC
            overlayManager.updatePolylineProgress(
                polylineId: polyId, passedSegmentIndex: segIdx,
                splitCoordinate: CLLocationCoordinate2D(latitude: sLat, longitude: sLng),
                passedColorArgb: color
            )
        }
        if let puck = args["puck"] as? [String: Any] { applyPuckPayload(puck) }
        if allowCameraFollow, let cam = args["camera"] as? [String: Any] { applyCameraPayload(cam) }
    }

    private func applyPuckPayload(_ dict: [String: Any]) {
        guard !isDisposed, let mapView = mapView,
              let lat = (dict["lat"] as? NSNumber)?.doubleValue,
              let lng = (dict["lng"] as? NSNumber)?.doubleValue else { return }
        let visible = (dict["visible"] as? Bool) ?? true
        if !visible {
            puckInterp = nil
            if isPuckMounted { mapView.removeAnnotation(puckAnnotation); isPuckMounted = false }
            updateDisplayLinkRunningState()
            return
        }

        let heading = (dict["heading"] as? NSNumber)?.doubleValue ?? currentPuckHeading
        let durationMs = (dict["durationMs"] as? NSNumber)?.intValue ?? 0
        let targetCoord = CLLocationCoordinate2D(latitude: lat, longitude: lng)

        if !isPuckMounted || durationMs <= 0 {
            puckInterp = nil
            puckAnnotation.coordinate = targetCoord
            currentPuckHeading = heading
            if !isPuckMounted { mapView.addAnnotation(puckAnnotation); isPuckMounted = true }
            refreshPuckScreenRotation()
            updateDisplayLinkRunningState()
            return
        }

        puckInterp = PuckInterpolation(
            start: puckAnnotation.coordinate, end: targetCoord,
            startHeading: currentPuckHeading,
            headingDelta: Self.shortestAngleDelta(from: currentPuckHeading, to: heading),
            endHeading: heading, startTime: CACurrentMediaTime(),
            duration: Double(durationMs) / 1000.0
        )
        updateDisplayLinkRunningState()
    }

    private func applyCameraPayload(_ dict: [String: Any]) {
        guard !isDisposed, let mapView = mapView,
              mapView.bounds.width > 1.0, mapView.bounds.height > 1.0,
              let lat = (dict["lat"] as? NSNumber)?.doubleValue,
              let lng = (dict["lng"] as? NSNumber)?.doubleValue else { return }

        let durationMs = (dict["durationMs"] as? NSNumber)?.intValue ?? 0
        let targetCam = AppleMapCameraHelper.computeNavigationCamera(
            on: mapView,
            target: CLLocationCoordinate2D(latitude: lat, longitude: lng),
            zoom: (dict["zoom"] as? NSNumber)?.doubleValue ?? 17.0,
            bearing: (dict["bearing"] as? NSNumber)?.doubleValue ?? 0.0,
            tilt: (dict["tilt"] as? NSNumber)?.doubleValue ?? 50.0,
            lookAheadScreenRatio: (dict["lookAheadScreenRatio"] as? NSNumber)?.doubleValue ?? 0.20,
            lookAheadMetersOverride: (dict["lookAheadMetersOverride"] as? NSNumber)?.doubleValue,
            topObstructionPx: (dict["topObstructionPx"] as? NSNumber)?.doubleValue ?? 0.0,
            bottomObstructionPx: (dict["bottomObstructionPx"] as? NSNumber)?.doubleValue ?? 0.0
        )

        if durationMs <= 0 {
            cameraInterp = nil
            programmaticMoveExecutor { mapView.setCamera(targetCam, animated: false) }
            refreshPuckScreenRotation()
            updateDisplayLinkRunningState()
            return
        }

        let cur = mapView.camera
        let startDist = (cur.centerCoordinateDistance > 1.0 && cur.centerCoordinateDistance.isFinite)
            ? cur.centerCoordinateDistance : targetCam.centerCoordinateDistance
        cameraInterp = CameraInterpolation(
            start: cur.centerCoordinate, end: targetCam.centerCoordinate,
            startDist: startDist, endDist: targetCam.centerCoordinateDistance,
            startPitch: cur.pitch, endPitch: targetCam.pitch,
            startHeading: cur.heading,
            headingDelta: Self.shortestAngleDelta(from: cur.heading, to: targetCam.heading),
            startTime: CACurrentMediaTime(), duration: Double(durationMs) / 1000.0
        )
        updateDisplayLinkRunningState()
    }

    func stopCameraInterpolation() {
        cameraInterp = nil
        updateDisplayLinkRunningState()
    }

    func clearSession(resetPitchToZero: Bool, polylineId: String?, overlayManager: AppleMapOverlayManager) {
        cameraInterp = nil; puckInterp = nil; updateDisplayLinkRunningState()
        overlayManager.clearPolylineProgress(polylineId: polylineId)
        guard let mapView = mapView else { return }
        if isPuckMounted { mapView.removeAnnotation(puckAnnotation); isPuckMounted = false }
        if resetPitchToZero, mapView.camera.pitch > 0.1,
           let flatCam = mapView.camera.copy() as? MKMapCamera {
            flatCam.pitch = 0.0
            programmaticMoveExecutor {
                mapView.setCamera(flatCam, animated: true)
            }
        }
    }

    func refreshPuckScreenRotation() {
        guard isPuckMounted, let mapView = mapView else { return }
        let view = activePuckView ?? (mapView.view(for: puckAnnotation) as? CnNavPuckAnnotationView)
        activePuckView = view
        view?.updateScreenHeading(puckHeadingDeg: currentPuckHeading, mapHeadingDeg: mapView.camera.heading)
    }

    fileprivate func handleDisplayLinkTick(_ link: CADisplayLink) {
        guard !isDisposed, let mapView = mapView else {
            cameraInterp = nil; puckInterp = nil; link.isPaused = true
            return
        }
        let now = CACurrentMediaTime()

        if let p = puckInterp {
            let t = min(max((now - p.startTime) / max(p.duration, 1e-3), 0.0), 1.0)
            puckAnnotation.coordinate = Self.lerpCoord(p.start, p.end, t)
            currentPuckHeading = Self.normalizeDegrees(p.startHeading + p.headingDelta * t)
            if t >= 1.0 { currentPuckHeading = p.endHeading; puckInterp = nil }
        }
        if let c = cameraInterp {
            let t = min(max((now - c.startTime) / max(c.duration, 1e-3), 0.0), 1.0)
            let cam = MKMapCamera(
                lookingAtCenter: Self.lerpCoord(c.start, c.end, t),
                fromDistance: c.startDist + (c.endDist - c.startDist) * t,
                pitch: c.startPitch + (c.endPitch - c.startPitch) * CGFloat(t),
                heading: Self.normalizeDegrees(c.startHeading + c.headingDelta * t)
            )
            programmaticMoveExecutor { mapView.setCamera(cam, animated: false) }
            if t >= 1.0 { cameraInterp = nil }
        }
        refreshPuckScreenRotation()
        updateDisplayLinkRunningState()
    }

    private func pauseOnBackground() {
        cameraInterp = nil; puckInterp = nil; displayLink?.isPaused = true
    }

    private func updateDisplayLinkRunningState() {
        let shouldRun = !isDisposed && (cameraInterp != nil || puckInterp != nil)
        if displayLink?.isPaused != !shouldRun { displayLink?.isPaused = !shouldRun }
    }

    private static func lerpCoord(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ t: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t, longitude: a.longitude + (b.longitude - a.longitude) * t)
    }

    private static func shortestAngleDelta(from: Double, to: Double) -> Double {
        var d = (to - from).truncatingRemainder(dividingBy: 360.0)
        if d > 180.0 { d -= 360.0 } else if d < -180.0 { d += 360.0 }
        return d
    }

    private static func normalizeDegrees(_ deg: Double) -> Double {
        ((deg.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0)
    }
}

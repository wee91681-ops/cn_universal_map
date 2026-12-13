import CoreLocation
import MapKit
import UIKit

/// 带样式元数据的路线折线覆盖物。
final class CnMapPolylineOverlay: MKPolyline {
    var overlayId: String = ""
    var strokeColorArgb: UInt32 = 0xFF1677FF
    var lineWidthPt: CGFloat = 5.0
    var showDirectionArrows: Bool = false
    var dashPattern: [NSNumber]?
}

/// 带样式元数据的圆形电子围栏覆盖物。
final class CnMapCircleOverlay: MKCircle {
    var overlayId: String = ""
    var fillColorArgb: UInt32 = 0x331677FF
    var strokeColorArgb: UInt32 = 0xFF1677FF
    var strokeWidthPt: CGFloat = 2.0
}

/// 带样式元数据的多边形电子围栏覆盖物。
final class CnMapPolygonOverlay: MKPolygon {
    var overlayId: String = ""
    var fillColorArgb: UInt32 = 0x331677FF
    var strokeColorArgb: UInt32 = 0xFF1677FF
    var strokeWidthPt: CGFloat = 2.0
}

/// 不可变预计算线段结构（线程安全，专供后台瓦片渲染线程并发只读）。
private struct PrecomputedArrowSegment: Sendable {
    let start: MKMapPoint
    let dx: Double
    let dy: Double
    let length: Double
    let cumulativeStart: Double
    let angle: CGFloat
    let boundingRect: MKMapRect
}

/// 线程安全 120Hz 方向箭头折线渲染器。
///
/// 1. 在主线程 `init` 时一次性预计算不可变累计弧长与线段包围盒数组。
/// 2. 后台瓦片线程 `draw(_:zoomScale:in:)` 零 `UIKit` 调用，严格按屏幕像素步长 `48pt / zoomScale`
///    插值，并对当前 `mapRect` 执行包围盒快速剔除，支持 5000+ 点路线满帧渲染。
final class DirectionArrowPolylineRenderer: MKPolylineRenderer {
    private static let arrowStepScreenPt: Double = 48.0
    private static let arrowHalfSizeScreenPt: Double = 4.5
    private static let tilePaddingScreenPt: Double = 14.0

    private let showDirectionArrows: Bool
    private let segments: [PrecomputedArrowSegment]

    convenience init(polylineOverlay: CnMapPolylineOverlay) {
        self.init(overlay: polylineOverlay)
    }

    override init(overlay: MKOverlay) {
        let polylineOverlay = overlay as? CnMapPolylineOverlay
        self.showDirectionArrows = polylineOverlay?.showDirectionArrows ?? false

        if let polylineOverlay = polylineOverlay,
           polylineOverlay.showDirectionArrows,
           polylineOverlay.pointCount >= 2 {
            let count = polylineOverlay.pointCount
            let rawPoints = polylineOverlay.points()
            var built: [PrecomputedArrowSegment] = []
            built.reserveCapacity(count - 1)
            var cumulative: Double = 0.0

            for i in 0..<(count - 1) {
                let p0 = rawPoints[i]
                let p1 = rawPoints[i + 1]
                let dx = p1.x - p0.x
                let dy = p1.y - p0.y
                let len = hypot(dx, dy)
                if len <= 1e-6 { continue }
                let rect = MKMapRect(
                    x: min(p0.x, p1.x),
                    y: min(p0.y, p1.y),
                    width: max(abs(dx), 0.1),
                    height: max(abs(dy), 0.1)
                )
                built.append(
                    PrecomputedArrowSegment(
                        start: p0,
                        dx: dx,
                        dy: dy,
                        length: len,
                        cumulativeStart: cumulative,
                        angle: CGFloat(atan2(dy, dx)),
                        boundingRect: rect
                    )
                )
                cumulative += len
            }
            self.segments = built
        } else {
            self.segments = []
        }

        super.init(overlay: overlay)
        if let polylineOverlay = polylineOverlay {
            strokeColor = uiColor(fromArgb: polylineOverlay.strokeColorArgb)
            lineWidth = polylineOverlay.lineWidthPt
            lineCap = .round
            lineJoin = .round
            if let dash = polylineOverlay.dashPattern, dash.count >= 2 {
                lineDashPattern = dash
            }
        }
    }

    override func draw(
        _ mapRect: MKMapRect,
        zoomScale: MKZoomScale,
        in context: CGContext
    ) {
        super.draw(mapRect, zoomScale: zoomScale, in: context)

        guard showDirectionArrows, !segments.isEmpty, zoomScale > 0 else { return }

        let invScale = 1.0 / Double(zoomScale)
        let stepMapPoints = Self.arrowStepScreenPt * invScale
        guard stepMapPoints > 1e-3 else { return }

        let padMapPoints = Self.tilePaddingScreenPt * invScale
        let expandedRect = mapRect.insetBy(dx: -padMapPoints, dy: -padMapPoints)
        let halfSize = CGFloat(Self.arrowHalfSizeScreenPt * invScale)
        let strokeW = CGFloat(1.8 * invScale)

        context.saveGState()
        context.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.92)
        context.setLineWidth(strokeW)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        for seg in segments {
            guard seg.boundingRect.intersects(expandedRect) else { continue }

            let segEnd = seg.cumulativeStart + seg.length
            let firstIdx = ceil((seg.cumulativeStart - stepMapPoints * 0.5) / stepMapPoints)
            var distance = max(firstIdx, 0.0) * stepMapPoints + stepMapPoints * 0.5
            while distance < seg.cumulativeStart {
                distance += stepMapPoints
            }

            while distance <= segEnd {
                let t = (distance - seg.cumulativeStart) / seg.length
                let mp = MKMapPoint(
                    x: seg.start.x + seg.dx * t,
                    y: seg.start.y + seg.dy * t
                )
                if expandedRect.contains(mp) {
                    let pt = point(for: mp)
                    context.saveGState()
                    context.translateBy(x: pt.x, y: pt.y)
                    context.rotate(by: seg.angle)
                    context.move(to: CGPoint(x: -halfSize * 0.7, y: -halfSize))
                    context.addLine(to: CGPoint(x: halfSize * 0.7, y: 0))
                    context.addLine(to: CGPoint(x: -halfSize * 0.7, y: halfSize))
                    context.strokePath()
                    context.restoreGState()
                }
                distance += stepMapPoints
            }
        }

        context.restoreGState()
    }
}

/// 覆盖物增量管理器（路线折线、圆形围栏、多边形围栏）。
final class AppleMapOverlayManager {
    private weak var mapView: MKMapView?
    private var polylinesById: [String: CnMapPolylineOverlay] = [:]
    private var circlesById: [String: CnMapCircleOverlay] = [:]
    private var polygonsById: [String: CnMapPolygonOverlay] = [:]

    init(mapView: MKMapView) {
        self.mapView = mapView
    }

    func applyInitial(
        polylines: [[String: Any]]?,
        circles: [[String: Any]]?,
        polygons: [[String: Any]]?
    ) {
        if let polylines = polylines, !polylines.isEmpty {
            syncPolylines(add: polylines, update: [], removeIds: [])
        }
        if let circles = circles, !circles.isEmpty {
            syncCircles(add: circles, update: [], removeIds: [])
        }
        if let polygons = polygons, !polygons.isEmpty {
            syncPolygons(add: polygons, update: [], removeIds: [])
        }
    }

    func syncPolylines(add: [[String: Any]], update: [[String: Any]], removeIds: [String]) {
        guard let mapView = mapView else { return }
        var toRemove: [MKOverlay] = []
        for id in removeIds {
            if let old = polylinesById.removeValue(forKey: id) {
                toRemove.append(old)
            }
        }
        for item in update {
            if let id = item["id"] as? String, let old = polylinesById.removeValue(forKey: id) {
                toRemove.append(old)
            }
        }
        if !toRemove.isEmpty {
            mapView.removeOverlays(toRemove)
        }

        var toAdd: [MKOverlay] = []
        for item in add + update {
            guard let overlay = makePolyline(item) else { continue }
            polylinesById[overlay.overlayId] = overlay
            toAdd.append(overlay)
        }
        if !toAdd.isEmpty {
            mapView.addOverlays(toAdd, level: .aboveRoads)
        }
    }

    func syncCircles(add: [[String: Any]], update: [[String: Any]], removeIds: [String]) {
        guard let mapView = mapView else { return }
        var toRemove: [MKOverlay] = []
        for id in removeIds {
            if let old = circlesById.removeValue(forKey: id) {
                toRemove.append(old)
            }
        }
        for item in update {
            if let id = item["id"] as? String, let old = circlesById.removeValue(forKey: id) {
                toRemove.append(old)
            }
        }
        if !toRemove.isEmpty {
            mapView.removeOverlays(toRemove)
        }

        var toAdd: [MKOverlay] = []
        for item in add + update {
            guard let overlay = makeCircle(item) else { continue }
            circlesById[overlay.overlayId] = overlay
            toAdd.append(overlay)
        }
        if !toAdd.isEmpty {
            mapView.addOverlays(toAdd, level: .aboveRoads)
        }
    }

    func syncPolygons(add: [[String: Any]], update: [[String: Any]], removeIds: [String]) {
        guard let mapView = mapView else { return }
        var toRemove: [MKOverlay] = []
        for id in removeIds {
            if let old = polygonsById.removeValue(forKey: id) {
                toRemove.append(old)
            }
        }
        for item in update {
            if let id = item["id"] as? String, let old = polygonsById.removeValue(forKey: id) {
                toRemove.append(old)
            }
        }
        if !toRemove.isEmpty {
            mapView.removeOverlays(toRemove)
        }

        var toAdd: [MKOverlay] = []
        for item in add + update {
            guard let overlay = makePolygon(item) else { continue }
            polygonsById[overlay.overlayId] = overlay
            toAdd.append(overlay)
        }
        if !toAdd.isEmpty {
            mapView.addOverlays(toAdd, level: .aboveRoads)
        }
    }

    func renderer(for overlay: MKOverlay) -> MKOverlayRenderer {
        if let polyline = overlay as? CnMapPolylineOverlay {
            return DirectionArrowPolylineRenderer(polylineOverlay: polyline)
        }
        if let circle = overlay as? CnMapCircleOverlay {
            let renderer = MKCircleRenderer(circle: circle)
            renderer.fillColor = uiColor(fromArgb: circle.fillColorArgb)
            renderer.strokeColor = uiColor(fromArgb: circle.strokeColorArgb)
            renderer.lineWidth = circle.strokeWidthPt
            return renderer
        }
        if let polygon = overlay as? CnMapPolygonOverlay {
            let renderer = MKPolygonRenderer(polygon: polygon)
            renderer.fillColor = uiColor(fromArgb: polygon.fillColorArgb)
            renderer.strokeColor = uiColor(fromArgb: polygon.strokeColorArgb)
            renderer.lineWidth = polygon.strokeWidthPt
            return renderer
        }
        return MKOverlayRenderer(overlay: overlay)
    }

    func clearInstanceResources() {
        polylinesById.removeAll()
        circlesById.removeAll()
        polygonsById.removeAll()
    }

    private func makePolyline(_ dict: [String: Any]) -> CnMapPolylineOverlay? {
        guard let id = dict["id"] as? String,
              let rawPoints = dict["points"] as? [[String: Any]] else {
            return nil
        }
        let coords = parseCoordinates(rawPoints)
        guard coords.count >= 2 else { return nil }
        let overlay = CnMapPolylineOverlay(coordinates: coords, count: coords.count)
        overlay.overlayId = id
        overlay.strokeColorArgb = (dict["color"] as? NSNumber)?.uint32Value ?? 0xFF1677FF
        overlay.lineWidthPt = CGFloat((dict["width"] as? NSNumber)?.doubleValue ?? 5.0)
        overlay.showDirectionArrows = (dict["showDirectionArrows"] as? Bool) ?? false
        if let dash = dict["dashPattern"] as? [NSNumber] {
            overlay.dashPattern = dash
        }
        return overlay
    }

    private func makeCircle(_ dict: [String: Any]) -> CnMapCircleOverlay? {
        guard let id = dict["id"] as? String,
              let lat = (dict["lat"] as? NSNumber)?.doubleValue,
              let lng = (dict["lng"] as? NSNumber)?.doubleValue,
              let radius = (dict["radiusMeters"] as? NSNumber)?.doubleValue,
              radius > 0 else {
            return nil
        }
        let overlay = CnMapCircleOverlay(
            center: CLLocationCoordinate2D(latitude: lat, longitude: lng),
            radius: radius
        )
        overlay.overlayId = id
        overlay.fillColorArgb = (dict["fillColor"] as? NSNumber)?.uint32Value ?? 0x331677FF
        overlay.strokeColorArgb = (dict["strokeColor"] as? NSNumber)?.uint32Value ?? 0xFF1677FF
        overlay.strokeWidthPt = CGFloat((dict["strokeWidth"] as? NSNumber)?.doubleValue ?? 2.0)
        return overlay
    }

    private func makePolygon(_ dict: [String: Any]) -> CnMapPolygonOverlay? {
        guard let id = dict["id"] as? String,
              let rawPoints = dict["points"] as? [[String: Any]] else {
            return nil
        }
        let coords = parseCoordinates(rawPoints)
        guard coords.count >= 3 else { return nil }
        let overlay = CnMapPolygonOverlay(coordinates: coords, count: coords.count)
        overlay.overlayId = id
        overlay.fillColorArgb = (dict["fillColor"] as? NSNumber)?.uint32Value ?? 0x331677FF
        overlay.strokeColorArgb = (dict["strokeColor"] as? NSNumber)?.uint32Value ?? 0xFF1677FF
        overlay.strokeWidthPt = CGFloat((dict["strokeWidth"] as? NSNumber)?.doubleValue ?? 2.0)
        return overlay
    }

    private func parseCoordinates(_ rawPoints: [[String: Any]]) -> [CLLocationCoordinate2D] {
        var coords: [CLLocationCoordinate2D] = []
        coords.reserveCapacity(rawPoints.count)
        for pt in rawPoints {
            if let lat = (pt["lat"] as? NSNumber)?.doubleValue,
               let lng = (pt["lng"] as? NSNumber)?.doubleValue {
                coords.append(CLLocationCoordinate2D(latitude: lat, longitude: lng))
            }
        }
        return coords
    }
}

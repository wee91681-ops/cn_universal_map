import CoreLocation
import MapKit
import UIKit
import os.lock

/// iOS 15.0+ 安全的堆分配 `os_unfair_lock` 封装（严禁按值移动底层锁结构）。
private final class UnfairLock: @unchecked Sendable {
    private let pointer: UnsafeMutablePointer<os_unfair_lock>

    init() {
        pointer = .allocate(capacity: 1)
        pointer.initialize(to: os_unfair_lock())
    }

    deinit {
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }

    @inline(__always)
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(pointer)
        defer { os_unfair_lock_unlock(pointer) }
        return try body()
    }
}

/// 带样式元数据的路线折线覆盖物。
final class CnMapPolylineOverlay: MKPolyline {
    var overlayId: String = ""
    var strokeColorArgb: UInt32 = 0xFF1677FF
    var lineWidthPt: CGFloat = 5.0
    var borderColorArgb: UInt32?
    var borderWidthPt: CGFloat = 0.0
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

/// 路线折线已走进度不可变快照（主线程写入、后台瓦片线程并发只读）。
struct PolylineProgressSnapshot: Sendable {
    let passedSegmentIndex: Int
    let splitMapPoint: MKMapPoint
    let passedColorArgb: UInt32
}

/// 不可变预计算线段结构（保留 `rawSegmentIndex` 锚定原始输入 `points` 下标，线程安全）。
private struct PrecomputedArrowSegment: Sendable {
    let rawSegmentIndex: Int
    let start: MKMapPoint
    let end: MKMapPoint
    let dx: Double
    let dy: Double
    let length: Double
    let cumulativeStart: Double
    let angle: CGFloat
    let boundingRect: MKMapRect
}

/// 线程安全 120Hz 双段进度 + 方向箭头折线渲染器。
///
/// 1. 对所有 `pointCount >= 2` 的折线预计算带 `rawSegmentIndex` 的不可变线段表，彻底放弃 `super.draw` 保障无锁并发安全。
/// 2. 后台瓦片线程 `draw(_:zoomScale:in:)` 零 `UIKit` 调用，在瓦片外扩裁剪框内将连续可见段合并为同一连续 `CGPath`
///    分两段（已走灰段 + 未走主色段）描边，且仅在未走段且 `showDirectionArrows == true` 时绘制 48pt 白色方向箭头。
final class DirectionArrowPolylineRenderer: MKPolylineRenderer {
    private static let arrowStepScreenPt: Double = 48.0
    private static let arrowHalfSizeScreenPt: Double = 4.5
    private static let tilePaddingScreenPt: Double = 14.0

    private let strokeColorArgb: UInt32
    private let lineWidthScreenPt: CGFloat
    private let borderColorArgb: UInt32?
    private let borderWidthScreenPt: CGFloat
    private let dashLengthsScreenPt: [CGFloat]?
    private let showDirectionArrows: Bool
    private let segments: [PrecomputedArrowSegment]

    private let progressLock = UnfairLock()
    private var progressSnapshot: PolylineProgressSnapshot?
    /// 3D 倾斜导航下全屏统一采用的相机参考缩放比，消除近/远瓦片 LOD 交界处线宽与箭头突变
    private var fixed3DZoomScale: MKZoomScale?

    convenience init(
        polylineOverlay: CnMapPolylineOverlay,
        initialProgress: PolylineProgressSnapshot? = nil,
        initialFixed3DZoomScale: MKZoomScale? = nil
    ) {
        self.init(overlay: polylineOverlay)
        if initialProgress != nil || initialFixed3DZoomScale != nil {
            progressLock.withLock {
                self.progressSnapshot = initialProgress
                self.fixed3DZoomScale = initialFixed3DZoomScale
            }
        }
    }

    func updateFixed3DZoomScale(_ next: MKZoomScale?) {
        let shouldRedraw: Bool = progressLock.withLock {
            let prev = self.fixed3DZoomScale
            switch (prev, next) {
            case (nil, nil):
                return false
            case (let p?, let n?):
                let ratio = abs(n - p) / max(p, 1e-6)
                if ratio < 0.08 { return false }
                self.fixed3DZoomScale = n
                return true
            default:
                self.fixed3DZoomScale = next
                return true
            }
        }
        if shouldRedraw {
            setNeedsDisplay()
        }
    }

    override init(overlay: MKOverlay) {
        let polylineOverlay = overlay as? CnMapPolylineOverlay
        self.strokeColorArgb = polylineOverlay?.strokeColorArgb ?? 0xFF1677FF
        self.lineWidthScreenPt = polylineOverlay?.lineWidthPt ?? 5.0
        self.borderColorArgb = polylineOverlay?.borderColorArgb
        self.borderWidthScreenPt = max(0.0, polylineOverlay?.borderWidthPt ?? 0.0)
        self.showDirectionArrows = polylineOverlay?.showDirectionArrows ?? false
        if let dash = polylineOverlay?.dashPattern, dash.count >= 2 {
            self.dashLengthsScreenPt = dash.map { CGFloat(truncating: $0) }
        } else {
            self.dashLengthsScreenPt = nil
        }

        if let polylineOverlay = polylineOverlay, polylineOverlay.pointCount >= 2 {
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
                        rawSegmentIndex: i,
                        start: p0,
                        end: p1,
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
    }

    /// 主线程更新已走进度并按 1.5x 3D 透视安全裕度外扩脏矩形局部刷新（杜绝 48pt 箭头翼尖残影）。
    func applyProgress(
        _ next: PolylineProgressSnapshot?,
        previous: PolylineProgressSnapshot?,
        on mapView: MKMapView
    ) {
        progressLock.withLock {
            self.progressSnapshot = next
        }

        guard let next = next, let prev = previous, !segments.isEmpty else {
            setNeedsDisplay()
            return
        }

        let minRaw = max(0, min(prev.passedSegmentIndex, next.passedSegmentIndex) - 1)
        let maxRaw = max(prev.passedSegmentIndex, next.passedSegmentIndex) + 1
        var dirtyRect = MKMapRect.null
        for seg in segments where seg.rawSegmentIndex >= minRaw && seg.rawSegmentIndex <= maxRaw {
            dirtyRect = dirtyRect.union(seg.boundingRect)
        }
        guard !dirtyRect.isNull else {
            setNeedsDisplay()
            return
        }

        let mapPointsPerPt = mapView.visibleMapRect.size.width / Double(max(mapView.bounds.width, 1.0))
        let padMapPoints = Double(max(lineWidthScreenPt, 14.0)) * mapPointsPerPt * 1.5
        setNeedsDisplay(dirtyRect.insetBy(dx: -padMapPoints, dy: -padMapPoints))
    }

    override func draw(
        _ mapRect: MKMapRect,
        zoomScale: MKZoomScale,
        in context: CGContext
    ) {
        guard !segments.isEmpty, zoomScale > 0 else { return }

        let (progress, locked3DScale) = progressLock.withLock {
            (self.progressSnapshot, self.fixed3DZoomScale)
        }
        let effectiveZoomScale: MKZoomScale = (locked3DScale != nil && locked3DScale! > 0)
            ? locked3DScale!
            : zoomScale
        let invScale = 1.0 / Double(effectiveZoomScale)
        let padScreenPt = max(Self.tilePaddingScreenPt, Double(lineWidthScreenPt) * 2.0)
        let padMapPoints = padScreenPt * invScale
        let expandedRect = mapRect.insetBy(dx: -padMapPoints, dy: -padMapPoints)

        let roadWidth = MKRoadWidthAtZoomScale(effectiveZoomScale)
        let rawLineWidth = lineWidthScreenPt / effectiveZoomScale
        let borderRatio = lineWidthScreenPt > 1e-6 ? (borderWidthScreenPt * 2.0 / lineWidthScreenPt) : 0.0
        // 中高缩放层级（导航/街道级）在 [0.03125, 0.0625] 区间平滑过渡至系统路宽钳制；
        // 按含边框总宽执行 [0.45x, 0.85x] 路宽钳制，避免外边框叠加后在支路上压过路面
        let scaledLineWidth: CGFloat
        if effectiveZoomScale > 0.03125 && roadWidth > 0.1 {
            let rawTotalWidth = rawLineWidth * (1.0 + borderRatio)
            let minTotalW = roadWidth * 0.45
            let maxTotalW = roadWidth * 0.85
            let clampedTotalW = min(max(rawTotalWidth, minTotalW), maxTotalW)
            let clampedW = clampedTotalW / (1.0 + borderRatio)
            let tRaw = min(max((effectiveZoomScale - 0.03125) / 0.03125, 0.0), 1.0)
            let blend = tRaw * tRaw * (3.0 - 2.0 * tRaw)
            scaledLineWidth = rawLineWidth + (clampedW - rawLineWidth) * blend
        } else {
            scaledLineWidth = rawLineWidth
        }
        let widthRatio = rawLineWidth > 1e-6 ? (scaledLineWidth / rawLineWidth) : 1.0
        let effectiveLineWidthScreenPt = scaledLineWidth * effectiveZoomScale
        let scaledBorderWidth = scaledLineWidth + (borderWidthScreenPt * 2.0 / effectiveZoomScale) * widthRatio
        let scaledDash = dashLengthsScreenPt?.map { max(1.0, $0) / effectiveZoomScale }

        guard let prog = progress else {
            let fullPath = CGMutablePath()
            var lastEnd: MKMapPoint?
            for seg in segments where seg.boundingRect.intersects(expandedRect) {
                appendContiguousSegment(from: seg.start, to: seg.end, to: fullPath, lastEnd: &lastEnd)
            }
            if !fullPath.isEmpty {
                if let borderArgb = borderColorArgb, borderWidthScreenPt > 0.01 {
                    strokeCgPath(
                        fullPath,
                        argb: borderArgb,
                        lineWidth: scaledBorderWidth,
                        dashLengths: scaledDash,
                        in: context
                    )
                }
                strokeCgPath(
                    fullPath,
                    argb: strokeColorArgb,
                    lineWidth: scaledLineWidth,
                    dashLengths: scaledDash,
                    in: context
                )
            }
            if showDirectionArrows {
                drawDirectionArrows(
                    in: context,
                    expandedRect: expandedRect,
                    invScale: invScale,
                    effectiveLineWidthScreenPt: effectiveLineWidthScreenPt,
                    minRawSegmentIndex: 0,
                    splitSegmentRawIndex: nil,
                    splitCumulativeDistance: 0.0
                )
            }
            return
        }

        let splitRawIdx = max(0, prog.passedSegmentIndex)
        let passedVisible = ((prog.passedColorArgb >> 24) & 0xFF) > 0
        let passedPath = CGMutablePath()
        let remPath = CGMutablePath()
        var lastPassedEnd: MKMapPoint?
        var lastRemEnd: MKMapPoint?
        var splitCumulativeDist: Double = 0.0

        for seg in segments {
            if seg.rawSegmentIndex < splitRawIdx {
                if passedVisible && seg.boundingRect.intersects(expandedRect) {
                    appendContiguousSegment(from: seg.start, to: seg.end, to: passedPath, lastEnd: &lastPassedEnd)
                }
            } else if seg.rawSegmentIndex == splitRawIdx {
                let proj = ((prog.splitMapPoint.x - seg.start.x) * seg.dx +
                    (prog.splitMapPoint.y - seg.start.y) * seg.dy) / (seg.length * seg.length)
                let tSplit = min(max(proj, 0.0), 1.0)
                let splitMp = MKMapPoint(
                    x: seg.start.x + seg.dx * tSplit,
                    y: seg.start.y + seg.dy * tSplit
                )
                splitCumulativeDist = seg.cumulativeStart + seg.length * tSplit

                if seg.boundingRect.intersects(expandedRect) {
                    if passedVisible && tSplit > 1e-5 {
                        appendContiguousSegment(from: seg.start, to: splitMp, to: passedPath, lastEnd: &lastPassedEnd)
                    }
                    if tSplit < 1.0 - 1e-5 {
                        appendContiguousSegment(from: splitMp, to: seg.end, to: remPath, lastEnd: &lastRemEnd)
                    }
                }
            } else {
                if seg.boundingRect.intersects(expandedRect) {
                    appendContiguousSegment(from: seg.start, to: seg.end, to: remPath, lastEnd: &lastRemEnd)
                }
            }
        }

        if passedVisible && !passedPath.isEmpty {
            strokeCgPath(
                passedPath,
                argb: prog.passedColorArgb,
                lineWidth: scaledLineWidth,
                dashLengths: scaledDash,
                in: context
            )
        }
        if !remPath.isEmpty {
            if let borderArgb = borderColorArgb, borderWidthScreenPt > 0.01 {
                strokeCgPath(
                    remPath,
                    argb: borderArgb,
                    lineWidth: scaledBorderWidth,
                    dashLengths: scaledDash,
                    in: context
                )
            }
            strokeCgPath(
                remPath,
                argb: strokeColorArgb,
                lineWidth: scaledLineWidth,
                dashLengths: scaledDash,
                in: context
            )
        }
        if showDirectionArrows {
            drawDirectionArrows(
                in: context,
                expandedRect: expandedRect,
                invScale: invScale,
                effectiveLineWidthScreenPt: effectiveLineWidthScreenPt,
                minRawSegmentIndex: splitRawIdx,
                splitSegmentRawIndex: splitRawIdx,
                splitCumulativeDistance: splitCumulativeDist
            )
        }
    }

    @inline(__always)
    private func appendContiguousSegment(
        from mp0: MKMapPoint,
        to mp1: MKMapPoint,
        to path: CGMutablePath,
        lastEnd: inout MKMapPoint?
    ) {
        let pt0 = point(for: mp0)
        let pt1 = point(for: mp1)
        if let last = lastEnd,
           abs(last.x - mp0.x) <= 1e-3 && abs(last.y - mp0.y) <= 1e-3 {
            path.addLine(to: pt1)
        } else {
            path.move(to: pt0)
            path.addLine(to: pt1)
        }
        lastEnd = mp1
    }

    private func strokeCgPath(
        _ cgPath: CGPath,
        argb: UInt32,
        lineWidth: CGFloat,
        dashLengths: [CGFloat]?,
        in context: CGContext
    ) {
        let a = CGFloat((argb >> 24) & 0xFF) / 255.0
        let r = CGFloat((argb >> 16) & 0xFF) / 255.0
        let g = CGFloat((argb >> 8) & 0xFF) / 255.0
        let b = CGFloat(argb & 0xFF) / 255.0

        context.saveGState()
        context.setStrokeColor(red: r, green: g, blue: b, alpha: a)
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        if let dash = dashLengths, dash.count >= 2 {
            context.setLineDash(phase: 0, lengths: dash)
        }
        context.addPath(cgPath)
        context.strokePath()
        context.restoreGState()
    }

    private func drawDirectionArrows(
        in context: CGContext,
        expandedRect: MKMapRect,
        invScale: Double,
        effectiveLineWidthScreenPt: CGFloat,
        minRawSegmentIndex: Int,
        splitSegmentRawIndex: Int?,
        splitCumulativeDistance: Double
    ) {
        let stepMapPoints = Self.arrowStepScreenPt * invScale
        guard stepMapPoints > 1e-3 else { return }

        let adaptiveHalfPt = min(max(Double(effectiveLineWidthScreenPt) * 0.34, 2.0), Self.arrowHalfSizeScreenPt)
        let adaptiveStrokePt = min(max(Double(effectiveLineWidthScreenPt) * 0.18, 1.2), 2.1)
        let halfSize = CGFloat(adaptiveHalfPt * invScale)
        let strokeW = CGFloat(adaptiveStrokePt * invScale)

        context.saveGState()
        context.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.92)
        context.setLineWidth(strokeW)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        for seg in segments where seg.rawSegmentIndex >= minRawSegmentIndex {
            guard seg.boundingRect.intersects(expandedRect) else { continue }

            let minDist = (splitSegmentRawIndex == seg.rawSegmentIndex)
                ? max(seg.cumulativeStart, splitCumulativeDistance)
                : seg.cumulativeStart
            let segEnd = seg.cumulativeStart + seg.length
            guard minDist <= segEnd else { continue }

            let firstIdx = ceil((minDist - stepMapPoints * 0.5) / stepMapPoints)
            var distance = max(firstIdx, 0.0) * stepMapPoints + stepMapPoints * 0.5
            while distance < minDist {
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

/// 覆盖物增量管理器（路线折线、圆形围栏、多边形围栏及高频路线进度局部刷新）。
final class AppleMapOverlayManager {
    private weak var mapView: MKMapView?
    private var polylinesById: [String: CnMapPolylineOverlay] = [:]
    private var polylineProgressById: [String: PolylineProgressSnapshot] = [:]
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
            polylineProgressById.removeValue(forKey: id)
            if let old = polylinesById.removeValue(forKey: id) {
                toRemove.append(old)
            }
        }
        for item in update {
            if let id = item["id"] as? String {
                // 同 ID 折线替换（如偏航重算更新新几何体）自动重置旧进度快照，杜绝跨路线旧下标越界错位
                polylineProgressById.removeValue(forKey: id)
                if let old = polylinesById.removeValue(forKey: id) {
                    toRemove.append(old)
                }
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

    func updatePolylineProgress(
        polylineId: String,
        passedSegmentIndex: Int,
        splitCoordinate: CLLocationCoordinate2D,
        passedColorArgb: UInt32
    ) {
        let next = PolylineProgressSnapshot(
            passedSegmentIndex: max(0, passedSegmentIndex),
            splitMapPoint: MKMapPoint(splitCoordinate),
            passedColorArgb: passedColorArgb
        )
        let prev = polylineProgressById.updateValue(next, forKey: polylineId)
        guard let mapView = mapView,
              let overlay = polylinesById[polylineId],
              let renderer = mapView.renderer(for: overlay) as? DirectionArrowPolylineRenderer else {
            return
        }
        renderer.applyProgress(next, previous: prev, on: mapView)
    }

    func clearPolylineProgress(polylineId: String?) {
        guard let mapView = mapView else {
            if let id = polylineId {
                polylineProgressById.removeValue(forKey: id)
            } else {
                polylineProgressById.removeAll()
            }
            return
        }

        if let id = polylineId {
            let prev = polylineProgressById.removeValue(forKey: id)
            if prev != nil,
               let overlay = polylinesById[id],
               let renderer = mapView.renderer(for: overlay) as? DirectionArrowPolylineRenderer {
                renderer.applyProgress(nil, previous: prev, on: mapView)
            }
        } else {
            let activeIds = Array(polylineProgressById.keys)
            polylineProgressById.removeAll()
            for id in activeIds {
                if let overlay = polylinesById[id],
                   let renderer = mapView.renderer(for: overlay) as? DirectionArrowPolylineRenderer {
                    renderer.applyProgress(nil, previous: nil, on: mapView)
                }
            }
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

    private var currentFixed3DZoomScale: MKZoomScale?

    func syncCamera3DZoomScale(for mapView: MKMapView) {
        let nextScale: MKZoomScale?
        if mapView.camera.pitch > 5.0,
           mapView.bounds.width > 1.0,
           mapView.bounds.height > 1.0 {
            // 使用与航向无关的水平中线反投缩放级换算 MKZoomScale，避免 3D 转弯 45° 时轴对齐 visibleMapRect 膨胀导致线宽跳变与全线重绘
            let zoom = AppleMapCameraHelper.currentZoom(for: mapView)
            let worldPx = 256.0 * pow(2.0, zoom)
            nextScale = MKZoomScale(worldPx / MKMapSize.world.width)
        } else {
            nextScale = nil
        }
        currentFixed3DZoomScale = nextScale
        guard !polylinesById.isEmpty else { return }
        for overlay in polylinesById.values {
            if let renderer = mapView.renderer(for: overlay) as? DirectionArrowPolylineRenderer {
                renderer.updateFixed3DZoomScale(nextScale)
            }
        }
    }

    func renderer(for overlay: MKOverlay) -> MKOverlayRenderer {
        if let polyline = overlay as? CnMapPolylineOverlay {
            return DirectionArrowPolylineRenderer(
                polylineOverlay: polyline,
                initialProgress: polylineProgressById[polyline.overlayId],
                initialFixed3DZoomScale: currentFixed3DZoomScale
            )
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
        polylineProgressById.removeAll()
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
        if let borderColorNum = dict["borderColor"] as? NSNumber {
            overlay.borderColorArgb = borderColorNum.uint32Value
        }
        overlay.borderWidthPt = CGFloat((dict["borderWidth"] as? NSNumber)?.doubleValue ?? 0.0)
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

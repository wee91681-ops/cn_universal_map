import CoreLocation
import MapKit
import UIKit

/// Apple MapKit 相机换算、物理视口中心逆投影与抽屉安全区纯数学偏移助手。
///
/// 核心设计：
/// 1. 使用屏幕左右中点 `MKMapPoint` 欧氏距离反推 `zoom`（对任意旋转角与 `layoutMargins` 严格不变）。
/// 2. 彻底解耦 `mapView.layoutMargins`（仅用于合规托起法律水印）对 `setVisibleMapRect` / `setCamera` / `centerCoordinate`
///    的视口压缩与中心上移污染：所有相机读写均精确换算回物理全屏视口 `mapView.bounds`，与 Android 瓦片引擎 100% 像素级一致。
/// 3. `fitBounds` 自动扣除当前生效的 `layoutMargins`，并在调用前按 `maxZoom` 钳制最小包围盒尺寸，杜绝双重底边距叠加。
enum AppleMapCameraHelper {
    private static let minZoom: Double = 2.0
    private static let maxZoomLimit: Double = 20.0
    private static let tileSizePt: Double = 256.0
    private static let defaultFovHalfTan: Double = tan(15.0 * .pi / 180.0)

    /// 返回 `mapView` 物理几何中心 `(bounds.midX, bounds.midY)` 对应的地理坐标（完全不受 `layoutMargins` 影响）。
    static func physicalCenterCoordinate(for mapView: MKMapView) -> CLLocationCoordinate2D {
        guard mapView.bounds.width > 1.0, mapView.bounds.height > 1.0 else {
            return mapView.centerCoordinate
        }
        return mapView.convert(
            CGPoint(x: mapView.bounds.midX, y: mapView.bounds.midY),
            toCoordinateFrom: mapView
        )
    }

    /// 旋转与 `layoutMargins` 均不变的当前 Web Mercator 缩放级别反推。
    static func currentZoom(for mapView: MKMapView) -> Double {
        let width = Double(mapView.bounds.width)
        guard width > 1.0, mapView.bounds.height > 1.0 else {
            return 15.0
        }
        let midY = mapView.bounds.midY
        let leftCoord = mapView.convert(CGPoint(x: 0, y: midY), toCoordinateFrom: mapView)
        let rightCoord = mapView.convert(CGPoint(x: mapView.bounds.width, y: midY), toCoordinateFrom: mapView)
        let pLeft = MKMapPoint(leftCoord)
        let pRight = MKMapPoint(rightCoord)
        let mapPointSpan = hypot(pRight.x - pLeft.x, pRight.y - pLeft.y)
        guard mapPointSpan > 0.0 else {
            return 15.0
        }
        let rawZoom = log2((MKMapSize.world.width * width) / (tileSizePt * mapPointSpan))
        return clampZoom(rawZoom)
    }

    /// 计算 MapKit 扣除 `layoutMargins` 后的内部焦点框（若边距异常过大则安全回退至 `bounds`）。
    private static func effectiveMarginInsetBounds(for mapView: MKMapView) -> CGRect {
        let bounds = mapView.bounds
        let inset = bounds.inset(by: mapView.layoutMargins)
        if inset.width > 32.0 && inset.height > 32.0 {
            return inset
        }
        return bounds
    }

    /// 移动相机至目标 GCJ-02 坐标，支持指定初始/目标朝向、上下遮挡区视觉居中及 `layoutMargins` 逆投影抵消。
    static func moveCamera(
        on mapView: MKMapView,
        target: CLLocationCoordinate2D,
        zoom: Double?,
        bearing: Double? = nil,
        resetRotation: Bool,
        animated: Bool,
        topOverlayHeight: Double,
        bottomOverlayHeight: Double
    ) {
        let bounds = mapView.bounds
        guard bounds.width > 1.0, bounds.height > 1.0 else { return }

        let liveZoom = currentZoom(for: mapView)
        let targetZoom = clampZoom(zoom ?? liveZoom)
        let rawHeading: CLLocationDirection = bearing ?? (resetRotation ? 0.0 : mapView.camera.heading)
        let normalizedHeading = ((rawHeading.truncatingRemainder(dividingBy: 360.0)) + 360.0)
            .truncatingRemainder(dividingBy: 360.0)

        let mapPointsPerPt = MKMapSize.world.width / (tileSizePt * pow(2.0, targetZoom))
        // shiftedCoord 是期望落在物理视口正中心 (bounds.midX, bounds.midY) 的坐标
        let shiftedCoord = visualShiftedCoordinate(
            target: target,
            targetZoom: targetZoom,
            heading: normalizedHeading,
            topOverlayHeight: topOverlayHeight,
            bottomOverlayHeight: bottomOverlayHeight
        )
        let shiftedPoint = MKMapPoint(shiftedCoord)

        // 逆投影抵消 mapView.layoutMargins 对 MapKit 内部相机中心与视口高度的偏移：
        // MapKit 会将 setVisibleMapRect / setCamera 的目标对齐到 insetBounds 中心并按 insetBounds 尺寸缩放
        let insetBounds = effectiveMarginInsetBounds(for: mapView)
        let deltaScreenX = Double(insetBounds.midX - bounds.midX)
        let deltaScreenY = Double(insetBounds.midY - bounds.midY)

        let focalMapPoint: MKMapPoint
        if abs(deltaScreenX) > 0.25 || abs(deltaScreenY) > 0.25 {
            let rad = normalizedHeading * .pi / 180.0
            let cosH = cos(rad)
            let sinH = sin(rad)
            let offsetMapX = (deltaScreenX * cosH - deltaScreenY * sinH) * mapPointsPerPt
            let offsetMapY = (deltaScreenX * sinH + deltaScreenY * cosH) * mapPointsPerPt
            focalMapPoint = MKMapPoint(
                x: min(max(shiftedPoint.x + offsetMapX, 0.0), MKMapSize.world.width),
                y: min(max(shiftedPoint.y + offsetMapY, 0.0), MKMapSize.world.height)
            )
        } else {
            focalMapPoint = shiftedPoint
        }
        let focalCoord = focalMapPoint.coordinate

        // 正北朝向且当前无旋转时直接使用与 insetBounds 等比例的 MKMapRect 精确定位（零缩放失真、零中心上移）
        if abs(normalizedHeading) < 0.01 && abs(mapView.camera.heading) < 0.01 {
            let rectWidth = Double(insetBounds.width) * mapPointsPerPt
            let rectHeight = Double(insetBounds.height) * mapPointsPerPt
            let rect = MKMapRect(
                x: focalMapPoint.x - rectWidth * 0.5,
                y: focalMapPoint.y - rectHeight * 0.5,
                width: rectWidth,
                height: rectHeight
            )
            mapView.setVisibleMapRect(rect, animated: animated)
            return
        }

        // 存在旋转角或需从旋转态一次性设置朝向：按 insetBounds 高度换算相机距离，构造原子 MKMapCamera
        let distance = computeCameraDistance(
            on: mapView,
            insetBounds: insetBounds,
            latitude: focalCoord.latitude,
            liveZoom: liveZoom,
            targetZoom: targetZoom,
            mapPointsPerPt: mapPointsPerPt
        )
        let camera = MKMapCamera(
            lookingAtCenter: focalCoord,
            fromDistance: distance,
            pitch: 0.0,
            heading: normalizedHeading
        )
        mapView.setCamera(camera, animated: animated)
    }

    /// 框选多点：自动扣除已生效的 `mapView.layoutMargins` 防止双重边距叠加，并施加 `maxZoom` 钳制。
    static func fitBounds(
        on mapView: MKMapView,
        points: [CLLocationCoordinate2D],
        padding: UIEdgeInsets,
        maxZoom: Double,
        resetRotation: Bool,
        animated: Bool
    ) {
        let bounds = mapView.bounds
        guard bounds.width > 1.0, bounds.height > 1.0, !points.isEmpty else { return }

        if points.count == 1 {
            moveCamera(
                on: mapView,
                target: points[0],
                zoom: min(15.0, maxZoom),
                resetRotation: resetRotation,
                animated: animated,
                topOverlayHeight: Double(padding.top),
                bottomOverlayHeight: Double(padding.bottom)
            )
            return
        }

        var rect = MKMapRect.null
        for coord in points {
            let pt = MKMapPoint(coord)
            let pointRect = MKMapRect(x: pt.x, y: pt.y, width: 0.1, height: 0.1)
            rect = rect.union(pointRect)
        }

        let margins = mapView.layoutMargins
        let residualPadding = UIEdgeInsets(
            top: max(0.0, padding.top - margins.top),
            left: max(0.0, padding.left - margins.left),
            bottom: max(0.0, padding.bottom - margins.bottom),
            right: max(0.0, padding.right - margins.right)
        )

        let clampedMaxZoom = clampZoom(maxZoom)
        let minMapPointsPerPt = MKMapSize.world.width / (tileSizePt * pow(2.0, clampedMaxZoom))
        let totalHorizontalPad = margins.left + residualPadding.left + margins.right + residualPadding.right
        let totalVerticalPad = margins.top + residualPadding.top + margins.bottom + residualPadding.bottom
        let effectiveWidth = max(32.0, Double(bounds.width - totalHorizontalPad))
        let effectiveHeight = max(32.0, Double(bounds.height - totalVerticalPad))

        let minRectWidth = effectiveWidth * minMapPointsPerPt
        let minRectHeight = effectiveHeight * minMapPointsPerPt

        if rect.size.width < minRectWidth {
            let expand = (minRectWidth - rect.size.width) * 0.5
            rect.origin.x -= expand
            rect.size.width = minRectWidth
        }
        if rect.size.height < minRectHeight {
            let expand = (minRectHeight - rect.size.height) * 0.5
            rect.origin.y -= expand
            rect.size.height = minRectHeight
        }

        if resetRotation && (abs(mapView.camera.heading) > 0.01 || mapView.camera.pitch > 0.1),
           let resetCam = mapView.camera.copy() as? MKMapCamera {
            resetCam.heading = 0.0
            resetCam.pitch = 0.0
            mapView.setCamera(resetCam, animated: false)
        }
        mapView.setVisibleMapRect(rect, edgePadding: residualPadding, animated: animated)
    }

    /// 恢复地图 0° 正北朝向（保持物理视口中心与缩放不变）。
    static func resetNorth(on mapView: MKMapView, animated: Bool) {
        let physicalCenter = physicalCenterCoordinate(for: mapView)
        let liveZoom = currentZoom(for: mapView)
        moveCamera(
            on: mapView,
            target: physicalCenter,
            zoom: liveZoom,
            bearing: 0.0,
            resetRotation: true,
            animated: animated,
            topOverlayHeight: 0.0,
            bottomOverlayHeight: 0.0
        )
    }

    private static func computeCameraDistance(
        on mapView: MKMapView,
        insetBounds: CGRect,
        latitude: CLLocationDegrees,
        liveZoom: Double,
        targetZoom: Double,
        mapPointsPerPt: Double
    ) -> CLLocationDistance {
        let currentDistance = mapView.camera.centerCoordinateDistance
        if currentDistance > 1.0 && currentDistance.isFinite {
            let scaled = currentDistance * pow(2.0, liveZoom - targetZoom)
            if scaled > 10.0 && scaled.isFinite {
                return scaled
            }
        }
        let pointsPerMeter = max(MKMapPointsPerMeterAtLatitude(latitude), 1e-6)
        let metersPerPt = mapPointsPerPt / pointsPerMeter
        let visibleHeightMeters = Double(insetBounds.height) * metersPerPt
        return max(visibleHeightMeters / (2.0 * defaultFovHalfTan), 50.0)
    }

    static func clampZoomValue(_ zoom: Double) -> Double {
        clampZoom(zoom)
    }

    /// 计算考虑上下遮挡区与旋转角后期望落在物理视口中心的地理坐标。
    static func visualShiftedCoordinate(
        target: CLLocationCoordinate2D,
        targetZoom: Double,
        heading: CLLocationDirection,
        topOverlayHeight: Double,
        bottomOverlayHeight: Double
    ) -> CLLocationCoordinate2D {
        let clampedZoom = clampZoom(targetZoom)
        let normalizedHeading = ((heading.truncatingRemainder(dividingBy: 360.0)) + 360.0)
            .truncatingRemainder(dividingBy: 360.0)
        let mapPointsPerPt = MKMapSize.world.width / (tileSizePt * pow(2.0, clampedZoom))
        let deltaS = (bottomOverlayHeight - topOverlayHeight) * 0.5
        let basePoint = MKMapPoint(target)
        guard abs(deltaS) > 0.5 else {
            return target
        }
        let rad = normalizedHeading * .pi / 180.0
        let shiftedX = basePoint.x - deltaS * sin(rad) * mapPointsPerPt
        let shiftedY = basePoint.y + deltaS * cos(rad) * mapPointsPerPt
        let clampedPoint = MKMapPoint(
            x: min(max(shiftedX, 0.0), MKMapSize.world.width),
            y: min(max(shiftedY, 0.0), MKMapSize.world.height)
        )
        return clampedPoint.coordinate
    }

    /// 计算 3D/2D 导航跟车目标 `MKMapCamera`（与 2D `moveCamera` 分轨，从零按纬度计算 `fromDistance`）。
    ///
    /// - `MKMapCamera(lookingAtCenter:)` 天然对齐扣除 `mapView.layoutMargins` 后的 `insetBounds` 中心；
    /// - 仅对超出 `layoutMargins.bottom` 的残余底遮挡 `residualBottom` 与顶部 `topObstructionPx` 做净舞台修正，杜绝双重上移。
    static func computeNavigationCamera(
        on mapView: MKMapView,
        target: CLLocationCoordinate2D,
        zoom: Double,
        bearing: Double,
        tilt: Double,
        lookAheadScreenRatio: Double,
        lookAheadMetersOverride: Double?,
        topObstructionPx: Double,
        bottomObstructionPx: Double
    ) -> MKMapCamera {
        let clampedZoom = clampZoom(zoom)
        let normalizedHeading = ((bearing.truncatingRemainder(dividingBy: 360.0)) + 360.0)
            .truncatingRemainder(dividingBy: 360.0)
        let clampedPitch = CGFloat(min(max(tilt.isFinite ? tilt : 0.0, 0.0), 70.0))

        let insetBounds = effectiveMarginInsetBounds(for: mapView)
        let insetHeight = max(Double(insetBounds.height), 120.0)
        let mapPointsPerPt = MKMapSize.world.width / (tileSizePt * pow(2.0, clampedZoom))
        let pointsPerMeter = max(MKMapPointsPerMeterAtLatitude(target.latitude), 1e-6)
        let metersPerPt = mapPointsPerPt / pointsPerMeter
        let visibleHeightMeters = insetHeight * metersPerPt
        let fromDistance = max(visibleHeightMeters / (2.0 * defaultFovHalfTan), 50.0)

        let residualBottom = max(0.0, bottomObstructionPx - Double(mapView.layoutMargins.bottom))
        let effectiveHeight = max(120.0, insetHeight - topObstructionPx - residualBottom)

        let lookAheadPt: Double
        if let overrideMeters = lookAheadMetersOverride, overrideMeters.isFinite {
            lookAheadPt = overrideMeters / max(metersPerPt, 1e-6)
        } else {
            lookAheadPt = effectiveHeight * lookAheadScreenRatio
        }

        let verticalShiftPt = (residualBottom - topObstructionPx) * 0.5
        let forwardShiftPt = lookAheadPt - verticalShiftPt

        let basePoint = MKMapPoint(target)
        let focalCoord: CLLocationCoordinate2D
        if abs(forwardShiftPt) > 0.25 {
            let rad = normalizedHeading * .pi / 180.0
            let shiftedX = basePoint.x + forwardShiftPt * sin(rad) * mapPointsPerPt
            let shiftedY = basePoint.y - forwardShiftPt * cos(rad) * mapPointsPerPt
            let clampedPoint = MKMapPoint(
                x: min(max(shiftedX, 0.0), MKMapSize.world.width),
                y: min(max(shiftedY, 0.0), MKMapSize.world.height)
            )
            focalCoord = clampedPoint.coordinate
        } else {
            focalCoord = target
        }

        return MKMapCamera(
            lookingAtCenter: focalCoord,
            fromDistance: fromDistance,
            pitch: clampedPitch,
            heading: normalizedHeading
        )
    }

    /// 在修改 `layoutMargins` 或视口尺寸期间原样保留 3D 相机的 `pitch`、`centerCoordinateDistance` 与 `heading`，
    /// 仅补偿新旧 `insetBounds` 中心点在地平面上的焦点偏移，杜绝 3D 俯仰角被拍扁回 2D。
    static func preserve3DCameraAcrossLayoutChange(
        on mapView: MKMapView,
        applyLayoutChange: () -> Void
    ) {
        guard mapView.bounds.width > 1.0,
              mapView.bounds.height > 1.0,
              let savedCam = mapView.camera.copy() as? MKMapCamera else {
            applyLayoutChange()
            return
        }
        let oldInset = effectiveMarginInsetBounds(for: mapView)
        applyLayoutChange()
        let newInset = effectiveMarginInsetBounds(for: mapView)

        let dxPt = Double(newInset.midX - oldInset.midX)
        let dyPt = Double(newInset.midY - oldInset.midY)
        if abs(dxPt) > 0.25 || abs(dyPt) > 0.25 {
            let visibleHeightMeters = max(savedCam.centerCoordinateDistance * 2.0 * defaultFovHalfTan, 10.0)
            let metersPerPt = visibleHeightMeters / max(Double(oldInset.height), 120.0)
            let pointsPerMeter = max(MKMapPointsPerMeterAtLatitude(savedCam.centerCoordinate.latitude), 1e-6)
            let mapPointsPerPt = metersPerPt * pointsPerMeter
            let rad = savedCam.heading * .pi / 180.0
            let cosH = cos(rad)
            let sinH = sin(rad)
            let offsetMapX = (dxPt * cosH - dyPt * sinH) * mapPointsPerPt
            let offsetMapY = (dxPt * sinH + dyPt * cosH) * mapPointsPerPt
            let basePt = MKMapPoint(savedCam.centerCoordinate)
            let nextPt = MKMapPoint(
                x: min(max(basePt.x + offsetMapX, 0.0), MKMapSize.world.width),
                y: min(max(basePt.y + offsetMapY, 0.0), MKMapSize.world.height)
            )
            savedCam.centerCoordinate = nextPt.coordinate
        }
        mapView.setCamera(savedCam, animated: false)
    }

    private static func clampZoom(_ zoom: Double) -> Double {
        guard zoom.isFinite else { return 15.0 }
        return min(max(zoom, minZoom), maxZoomLimit)
    }
}

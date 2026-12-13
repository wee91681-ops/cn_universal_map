import CoreLocation
import MapKit
import UIKit

/// Apple MapKit 相机换算与抽屉安全区纯数学偏移助手。
///
/// 核心设计：
/// 1. 使用屏幕左右中点 `MKMapPoint` 欧氏距离反推 `zoom`（对任意旋转角严格不变，避免 AABB 膨胀失真）。
/// 2. `moveCamera` 严禁篡改 `mapView.layoutMargins`，采用旋转感知 Web Mercator（`MKMapPoint`）纯数学偏移，
///    确保法律水印与 `pointToLatLng` 坐标系双端 100% 一致。
/// 3. `fitBounds` 在调用 `setVisibleMapRect` 前先按 `maxZoom` 钳制最小包围盒尺寸，避免近点贴脸放大后二次回弹。
enum AppleMapCameraHelper {
    private static let minZoom: Double = 2.0
    private static let maxZoomLimit: Double = 20.0
    private static let tileSizePt: Double = 256.0
    private static let defaultFovHalfTan: Double = tan(15.0 * .pi / 180.0)

    /// 旋转不变的当前 Web Mercator 缩放级别反推。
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

    /// 移动相机至目标 GCJ-02 坐标，支持指定初始/目标朝向与旋转感知上下遮挡区视觉居中。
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
        let shiftedCoord = visualShiftedCoordinate(
            target: target,
            targetZoom: targetZoom,
            heading: normalizedHeading,
            topOverlayHeight: topOverlayHeight,
            bottomOverlayHeight: bottomOverlayHeight
        )
        let shiftedPoint = MKMapPoint(shiftedCoord)

        // 正北朝向且当前无旋转时直接使用 MKMapRect 精确定位（100% 亚像素对齐 Web Mercator）
        if abs(normalizedHeading) < 0.01 && abs(mapView.camera.heading) < 0.01 {
            let rectWidth = Double(bounds.width) * mapPointsPerPt
            let rectHeight = Double(bounds.height) * mapPointsPerPt
            let rect = MKMapRect(
                x: shiftedPoint.x - rectWidth * 0.5,
                y: shiftedPoint.y - rectHeight * 0.5,
                width: rectWidth,
                height: rectHeight
            )
            mapView.setVisibleMapRect(rect, animated: animated)
            return
        }

        // 存在旋转角或需从旋转态一次性设置朝向：构造原子 MKMapCamera 避免双动画冲突
        let distance = computeCameraDistance(
            on: mapView,
            latitude: shiftedCoord.latitude,
            liveZoom: liveZoom,
            targetZoom: targetZoom,
            mapPointsPerPt: mapPointsPerPt
        )
        let camera = MKMapCamera(
            lookingAtCenter: shiftedCoord,
            fromDistance: distance,
            pitch: 0.0,
            heading: normalizedHeading
        )
        mapView.setCamera(camera, animated: animated)
    }

    /// 框选多点并在设置前对 `MKMapRect` 施加 `maxZoom` 最小包围盒钳制。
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

        let clampedMaxZoom = clampZoom(maxZoom)
        let minMapPointsPerPt = MKMapSize.world.width / (tileSizePt * pow(2.0, clampedMaxZoom))
        let effectiveWidth = max(32.0, Double(bounds.width - padding.left - padding.right))
        let effectiveHeight = max(32.0, Double(bounds.height - padding.top - padding.bottom))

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

        if resetRotation && abs(mapView.camera.heading) > 0.01,
           let resetCam = mapView.camera.copy() as? MKMapCamera {
            resetCam.heading = 0.0
            mapView.setCamera(resetCam, animated: false)
        }
        mapView.setVisibleMapRect(rect, edgePadding: padding, animated: animated)
    }

    /// 恢复地图 0° 正北朝向。
    static func resetNorth(on mapView: MKMapView, animated: Bool) {
        guard let camera = mapView.camera.copy() as? MKMapCamera else { return }
        camera.heading = 0.0
        mapView.setCamera(camera, animated: animated)
    }

    private static func computeCameraDistance(
        on mapView: MKMapView,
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
        let visibleHeightMeters = Double(mapView.bounds.height) * metersPerPt
        return max(visibleHeightMeters / (2.0 * defaultFovHalfTan), 50.0)
    }

    static func clampZoomValue(_ zoom: Double) -> Double {
        clampZoom(zoom)
    }

    /// 计算考虑上下遮挡区与旋转角后的视觉居中地理坐标。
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

    private static func clampZoom(_ zoom: Double) -> Double {
        guard zoom.isFinite else { return 15.0 }
        return min(max(zoom, minZoom), maxZoomLimit)
    }
}

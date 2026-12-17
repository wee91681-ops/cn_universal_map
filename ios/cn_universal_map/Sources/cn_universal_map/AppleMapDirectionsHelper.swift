import Foundation
import MapKit

/// iOS 原生 `MKDirections` 单点驾车/步行算路辅助器（中国大陆底层采用高德商用路网）。
///
/// 坐标契约：
/// - 入参经纬度为已由 Dart `CoordTransform.wgs84ToGcj02` 转换后的 GCJ-02 坐标；
/// - 返回 `points` 为 GCJ-02 `[[lat, lng], ...]`，由 Dart 侧统一转回 WGS-84 保持全栈单一坐标转换实现。
enum AppleMapDirectionsHelper {
    static func calculateDirections(
        originLat: Double,
        originLng: Double,
        destLat: Double,
        destLng: Double,
        mode: String,
        completion: @escaping ([String: Any]?) -> Void
    ) {
        let normalizedMode = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let transportType: MKDirectionsTransportType
        switch normalizedMode {
        case "driving", "auto", "automobile":
            transportType = .automobile
        case "walking", "walk", "pedestrian":
            transportType = .walking
        default:
            // 中国大陆县级市 MKDirections 不支持骑行/电动车，直接返回 nil 交由调用方回退后端腾讯电动车算路
            completion(nil)
            return
        }

        let sourceCoord = CLLocationCoordinate2D(latitude: originLat, longitude: originLng)
        let destCoord = CLLocationCoordinate2D(latitude: destLat, longitude: destLng)
        guard CLLocationCoordinate2DIsValid(sourceCoord),
              CLLocationCoordinate2DIsValid(destCoord) else {
            completion(nil)
            return
        }

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: sourceCoord))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: destCoord))
        request.transportType = transportType
        request.requestsAlternateRoutes = false

        let directions = MKDirections(request: request)
        directions.calculate { response, error in
            guard error == nil, let route = response?.routes.first else {
                completion(nil)
                return
            }

            let routeCoords = extractCoordinates(from: route.polyline)
            guard routeCoords.count >= 2 else {
                completion(nil)
                return
            }

            let rawPoints: [[Double]] = routeCoords.map { [$0.latitude, $0.longitude] }
            let rawSteps = buildSteps(
                from: route.steps,
                routeCoords: routeCoords,
                totalDistance: route.distance,
                totalDuration: route.expectedTravelTime
            )

            completion([
                "distance": route.distance,
                "duration": route.expectedTravelTime,
                "mode": normalizedMode == "walking" ? "walking" : "driving",
                "points": rawPoints,
                "steps": rawSteps,
            ])
        }
    }

    private static func extractCoordinates(from polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        let count = polyline.pointCount
        guard count > 0 else { return [] }
        var coords = [CLLocationCoordinate2D](
            repeating: CLLocationCoordinate2D(latitude: 0, longitude: 0),
            count: count
        )
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
        return coords
    }

    private static func buildSteps(
        from mkSteps: [MKRoute.Step],
        routeCoords: [CLLocationCoordinate2D],
        totalDistance: Double,
        totalDuration: Double
    ) -> [[String: Any]] {
        let maxIdx = routeCoords.count - 1
        var filtered: [MKRoute.Step] = []
        filtered.reserveCapacity(mkSteps.count)
        for (idx, step) in mkSteps.enumerated() {
            let trimmed = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            if idx == 0 && step.distance <= 0.1 && trimmed.isEmpty && mkSteps.count > 1 {
                continue
            }
            filtered.append(step)
        }
        if filtered.isEmpty {
            return [
                [
                    "instruction": "沿当前路线前往目的地",
                    "road": "",
                    "distance": max(0.0, totalDistance),
                    "duration": max(0.0, totalDuration),
                    "startPointIndex": 0,
                    "endPointIndex": maxIdx,
                    "maneuverType": "arrive",
                    "legIndex": 0,
                ]
            ]
        }

        let safeTotalDist = max(totalDistance, 1.0)
        var cursor = 0
        var result: [[String: Any]] = []
        result.reserveCapacity(filtered.count)

        for (i, step) in filtered.enumerated() {
            let isFirst = (i == 0)
            let isLast = (i == filtered.count - 1)
            let stepCoords = extractCoordinates(from: step.polyline)

            let startIdx: Int
            let endIdx: Int
            if isFirst {
                startIdx = 0
            } else if let firstCoord = stepCoords.first {
                startIdx = findNearestIndex(
                    for: firstCoord,
                    in: routeCoords,
                    from: cursor
                )
            } else {
                startIdx = cursor
            }

            if isLast {
                endIdx = maxIdx
            } else if let lastCoord = stepCoords.last {
                endIdx = max(
                    startIdx,
                    findNearestIndex(for: lastCoord, in: routeCoords, from: startIdx)
                )
            } else {
                endIdx = startIdx
            }
            cursor = endIdx

            let instruction = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            let stepDist = max(0.0, step.distance)
            let estimatedDuration = totalDuration > 0
                ? (totalDuration * (stepDist / safeTotalDist))
                : 0.0
            let maneuver = inferManeuverType(
                instruction: instruction,
                isFirst: isFirst,
                isLast: isLast
            )

            result.append([
                "instruction": instruction.isEmpty ? (isLast ? "到达目的地" : "继续直行") : instruction,
                "road": "",
                "distance": stepDist,
                "duration": max(0.0, estimatedDuration),
                "startPointIndex": startIdx,
                "endPointIndex": endIdx,
                "maneuverType": maneuver,
                "legIndex": 0,
            ])
        }

        return result
    }

    private static func findNearestIndex(
        for target: CLLocationCoordinate2D,
        in coords: [CLLocationCoordinate2D],
        from startIndex: Int
    ) -> Int {
        let clampedStart = min(max(0, startIndex), coords.count - 1)
        var bestIdx = clampedStart
        var bestDistSq = Double.greatestFiniteMagnitude
        for i in clampedStart..<coords.count {
            let dLat = coords[i].latitude - target.latitude
            let dLng = coords[i].longitude - target.longitude
            let distSq = dLat * dLat + dLng * dLng
            if distSq < bestDistSq {
                bestDistSq = distSq
                bestIdx = i
                if distSq < 1e-11 {
                    break
                }
            }
        }
        return bestIdx
    }

    private static func inferManeuverType(
        instruction: String,
        isFirst: Bool,
        isLast: Bool
    ) -> String {
        if isLast { return "arrive" }
        let lower = instruction.lowercased()
        if instruction.contains("到达") || lower.contains("arrive") {
            return "arrive"
        }
        if instruction.contains("掉头") || lower.contains("u-turn") || lower.contains("uturn") {
            return "uTurn"
        }
        if instruction.contains("环岛") || lower.contains("roundabout") {
            return "roundabout"
        }
        if instruction.contains("左前方") || instruction.contains("稍微向左") || instruction.contains("靠左") || lower.contains("slight left") || lower.contains("keep left") {
            return "slightLeft"
        }
        if instruction.contains("右前方") || instruction.contains("稍微向右") || instruction.contains("靠右") || lower.contains("slight right") || lower.contains("keep right") {
            return "slightRight"
        }
        if instruction.contains("左转") || lower.contains("turn left") || lower.contains("left onto") {
            return "turnLeft"
        }
        if instruction.contains("右转") || lower.contains("turn right") || lower.contains("right onto") {
            return "turnRight"
        }
        if isFirst && (instruction.contains("出发") || instruction.contains("向") || lower.contains("head")) {
            return "depart"
        }
        return "straight"
    }
}

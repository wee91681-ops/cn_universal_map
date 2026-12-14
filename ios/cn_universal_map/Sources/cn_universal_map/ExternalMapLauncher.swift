import CoreLocation
import Flutter
import MapKit
import UIKit

/// iOS 外部地图检测与跳转处理器（`cn_universal_map/external_nav`）。
///
/// 接收经 Dart `CoordTransform.wgs84ToGcj02` 统一处理后的安全坐标：
/// - 苹果地图：直接通过 `MKMapItem.openMaps(with:launchOptions:)` 唤起系统原生路线规划；
/// - 高德地图（`iosamap://`）：强制 `dev=0`；
/// - 百度地图（`baidumap://`）：强制 `coord_type=gcj02`；
/// - 腾讯地图（`qqmap://`）：强制附带非空 `referer`。
final class ExternalMapLauncher: NSObject, FlutterPlugin {
    static let channelName = "cn_universal_map/external_nav"

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger()
        )
        let instance = ExternalMapLauncher()
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "externalNav#getInstalledMaps":
            result(queryInstalledMaps())

        case "externalNav#launch":
            let args = call.arguments as? [String: Any] ?? [:]
            launchExternalMap(args, result: result)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func queryInstalledMaps() -> [String] {
        var installed: [String] = ["apple"]
        let schemes: [(id: String, probe: String)] = [
            ("amap", "iosamap://"),
            ("baidu", "baidumap://"),
            ("tencent", "qqmap://")
        ]
        for item in schemes {
            if let url = URL(string: item.probe), UIApplication.shared.canOpenURL(url) {
                installed.append(item.id)
            }
        }
        return installed
    }

    private func launchExternalMap(_ args: [String: Any], result: @escaping FlutterResult) {
        guard let provider = args["provider"] as? String,
              let destLat = (args["destLat"] as? NSNumber)?.doubleValue,
              let destLng = (args["destLng"] as? NSNumber)?.doubleValue else {
            result(false)
            return
        }

        let destName = (args["destName"] as? String) ?? "目的地"
        let mode = (args["mode"] as? String) ?? "driving"
        let referer = (args["referer"] as? String) ?? "cn_universal_map"

        if provider == "apple" {
            let destPlacemark = MKPlacemark(
                coordinate: CLLocationCoordinate2D(latitude: destLat, longitude: destLng)
            )
            let destItem = MKMapItem(placemark: destPlacemark)
            destItem.name = destName

            var items: [MKMapItem] = []
            if let oLat = (args["originLat"] as? NSNumber)?.doubleValue,
               let oLng = (args["originLng"] as? NSNumber)?.doubleValue {
                let originItem = MKMapItem(
                    placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: oLat, longitude: oLng))
                )
                originItem.name = (args["originName"] as? String) ?? "起点"
                items.append(originItem)
            } else {
                items.append(MKMapItem.forCurrentLocation())
            }
            items.append(destItem)

            let dirMode: String
            switch mode {
            case "walking":
                dirMode = MKLaunchOptionsDirectionsModeWalking
            case "transit":
                dirMode = MKLaunchOptionsDirectionsModeTransit
            default:
                dirMode = MKLaunchOptionsDirectionsModeDriving
            }
            let ok = MKMapItem.openMaps(
                with: items,
                launchOptions: [MKLaunchOptionsDirectionsModeKey: dirMode]
            )
            result(ok)
            return
        }

        let urlToOpen: URL?
        if let prebuilt = args["uri"] as? String, let parsed = URL(string: prebuilt) {
            urlToOpen = parsed
        } else {
            urlToOpen = buildFallbackUrl(
                provider: provider,
                destLat: destLat,
                destLng: destLng,
                destName: destName,
                mode: mode,
                referer: referer
            )
        }

        guard let targetUrl = urlToOpen else {
            result(false)
            return
        }

        UIApplication.shared.open(targetUrl, options: [:]) { success in
            result(success)
        }
    }

    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&=+#?/")
        return set
    }()

    private func buildFallbackUrl(
        provider: String,
        destLat: Double,
        destLng: Double,
        destName: String,
        mode: String,
        referer: String
    ) -> URL? {
        let encName = destName.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed) ?? "Destination"
        let encRef = referer.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed) ?? "cn_universal_map"

        switch provider {
        case "amap":
            let t = (mode == "transit") ? 1 : (mode == "walking" ? 2 : (mode == "cycling" ? 3 : 0))
            return URL(string: "iosamap://path?sourceApplication=\(encRef)&dlat=\(destLat)&dlon=\(destLng)&dname=\(encName)&dev=0&t=\(t)")
        case "baidu":
            let bdMode = (mode == "cycling") ? "riding" : mode
            let rawDest = "latlng:\(destLat),\(destLng)|name:\(destName)"
            let encDest = rawDest.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed) ?? ""
            return URL(string: "baidumap://map/direction?destination=\(encDest)&coord_type=gcj02&mode=\(bdMode)&src=\(encRef)")
        case "tencent":
            let qqType = (mode == "walking") ? "walk" : (mode == "cycling" ? "bike" : (mode == "transit" ? "bus" : "drive"))
            return URL(string: "qqmap://map/routeplan?type=\(qqType)&to=\(encName)&tocoord=\(destLat),\(destLng)&referer=\(encRef)")
        default:
            return nil
        }
    }
}

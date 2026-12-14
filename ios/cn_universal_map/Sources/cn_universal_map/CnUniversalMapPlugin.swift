import Flutter
import UIKit

public final class CnUniversalMapPlugin: NSObject, FlutterPlugin {
    public static func register(with registrar: FlutterPluginRegistrar) {
        let factory = AppleMapViewFactory(registrar: registrar)
        registrar.register(factory, withId: "cn_universal_map/apple_map_view")
        AppleNavTtsHandler.register(with: registrar)
        ExternalMapLauncher.register(with: registrar)
    }
}

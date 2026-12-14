import Flutter
import MapKit
import UIKit

/// 自定义地图标点模型（支持增量属性更新）。
final class CnMapPointAnnotation: NSObject, MKAnnotation {
    let markerId: String
    @objc dynamic var coordinate: CLLocationCoordinate2D
    var title: String?
    var subtitle: String?

    var colorArgb: UInt32
    var markerType: String
    var iconPath: String?
    var iconCacheKey: String?
    var width: CGFloat
    var height: CGFloat
    var anchorX: CGFloat
    var anchorY: CGFloat
    var rotation: CGFloat
    var zIndex: Int
    var clusterGroupId: String?

    init(
        markerId: String,
        coordinate: CLLocationCoordinate2D,
        title: String?,
        subtitle: String?,
        colorArgb: UInt32,
        markerType: String,
        iconPath: String?,
        iconCacheKey: String?,
        width: CGFloat,
        height: CGFloat,
        anchorX: CGFloat,
        anchorY: CGFloat,
        rotation: CGFloat,
        zIndex: Int,
        clusterGroupId: String?
    ) {
        self.markerId = markerId
        self.coordinate = coordinate
        self.title = title
        self.subtitle = subtitle
        self.colorArgb = colorArgb
        self.markerType = markerType
        self.iconPath = iconPath
        self.iconCacheKey = iconCacheKey
        self.width = width
        self.height = height
        self.anchorX = anchorX
        self.anchorY = anchorY
        self.rotation = rotation
        self.zIndex = zIndex
        self.clusterGroupId = clusterGroupId
        super.init()
    }
}

/// 支持旋转锚点修正的自定义标注视图。
///
/// 保持 `MKAnnotationView.transform == .identity`，仅旋转内部 `iconImageView` 并对
/// `centerOffset` 施加二维旋转矩阵，确保非中心锚点（如水滴针尖 `(0.5, 1.0)`）在任意角度
/// 下始终钉死在地理坐标点上。
final class CnMapAnnotationView: MKAnnotationView {
    static let reuseIdentifier = "cn_universal_map.annotation_view"

    private let iconImageView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        iv.isUserInteractionEnabled = false
        return iv
    }()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        canShowCallout = false
        backgroundColor = .clear
        addSubview(iconImageView)
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(with model: CnMapPointAnnotation, image: UIImage) {
        frame = CGRect(x: 0, y: 0, width: model.width, height: model.height)
        iconImageView.transform = .identity
        iconImageView.frame = bounds
        iconImageView.image = image

        let baseDx = (0.5 - model.anchorX) * model.width
        let baseDy = (0.5 - model.anchorY) * model.height

        if abs(model.rotation) > 0.01 {
            let rad = model.rotation * .pi / 180.0
            let cosA = cos(rad)
            let sinA = sin(rad)
            centerOffset = CGPoint(
                x: baseDx * cosA - baseDy * sinA,
                y: baseDx * sinA + baseDy * cosA
            )
            iconImageView.transform = CGAffineTransform(rotationAngle: rad)
        } else {
            centerOffset = CGPoint(x: baseDx, y: baseDy)
        }

        clusteringIdentifier = model.clusterGroupId
        displayPriority = .required
        let clampedZ = max(0.0, min(1000.0, Float(model.zIndex) + 500.0))
        zPriority = MKAnnotationViewZPriority(rawValue: clampedZ)
    }
}

/// 自定义简洁数字聚合徽章视图（替代系统红针及冗长成员副标题，视觉统一且不遮挡路网）。
private final class CnMapClusterAnnotationView: MKAnnotationView {
    static let reuseIdentifier = "cn_universal_map_cluster"

    private let badgeView = UIView()
    private let countLabel = UILabel()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        canShowCallout = false
        displayPriority = .required
        collisionMode = .circle
        zPriority = .max
        backgroundColor = .clear

        badgeView.backgroundColor = UIColor(red: 1.0, green: 0.42, blue: 0.0, alpha: 1.0)
        badgeView.layer.borderColor = UIColor.white.cgColor
        badgeView.layer.borderWidth = 2.0
        badgeView.layer.shadowColor = UIColor.black.cgColor
        badgeView.layer.shadowOpacity = 0.24
        badgeView.layer.shadowRadius = 4.0
        badgeView.layer.shadowOffset = CGSize(width: 0, height: 2)
        badgeView.isUserInteractionEnabled = false

        countLabel.textColor = .white
        countLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 13.5, weight: .bold)
        countLabel.textAlignment = .center
        countLabel.isUserInteractionEnabled = false

        badgeView.addSubview(countLabel)
        addSubview(badgeView)
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(count: Int) {
        let text = count > 99 ? "99+" : "\(count)"
        countLabel.text = text
        let visualDiameter: CGFloat = count >= 100 ? 40.0 : (count >= 10 ? 36.0 : 32.0)
        // 外层保底 44×44pt 点击热区（Apple HIG），视觉圆球居中绘制
        let hitSize: CGFloat = max(44.0, visualDiameter)
        frame = CGRect(x: 0, y: 0, width: hitSize, height: hitSize)
        let inset = (hitSize - visualDiameter) * 0.5
        badgeView.frame = CGRect(x: inset, y: inset, width: visualDiameter, height: visualDiameter)
        badgeView.layer.cornerRadius = visualDiameter * 0.5
        badgeView.layer.shadowPath = UIBezierPath(ovalIn: badgeView.bounds).cgPath
        countLabel.frame = badgeView.bounds
        centerOffset = .zero
    }
}

/// 标点管理器：负责增量增删改、`cacheKey` 共享图像缓存与 Flutter `3.0x/2.0x` Retina 高分屏解码。
final class AppleMapMarkerManager {
    /// 全局共享 Flutter Asset 与默认矢量针图标缓存（由 NSCache 自动管理内存压力，单地图销毁时不清空）。
    private static let sharedAssetCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 160
        return cache
    }()

    private static let maxBytesIconCacheCount = 256

    private weak var mapView: MKMapView?
    private let registrar: FlutterPluginRegistrar
    private var annotationsById: [String: CnMapPointAnnotation] = [:]
    /// 当前地图实例专属的动态字节图标缓存（按 `iconCacheKey` 复用，带 LRU 上限防长会话内存增长）。
    private var bytesIconCache: [String: UIImage] = [:]
    private var bytesIconOrder: [String] = []

    init(mapView: MKMapView, registrar: FlutterPluginRegistrar) {
        self.mapView = mapView
        self.registrar = registrar
    }

    func registerIcons(_ icons: [String: FlutterStandardTypedData]?) {
        guard let icons = icons, !icons.isEmpty else { return }
        let scale = max(mapView?.traitCollection.displayScale ?? 3.0, 1.0)
        for (cacheKey, typedData) in icons {
            if bytesIconCache[cacheKey] != nil {
                touchBytesIconKey(cacheKey)
                continue
            }
            if let image = UIImage(data: typedData.data, scale: scale) {
                bytesIconCache[cacheKey] = image
                touchBytesIconKey(cacheKey)
            }
        }
    }

    private func touchBytesIconKey(_ key: String) {
        if let idx = bytesIconOrder.firstIndex(of: key) {
            bytesIconOrder.remove(at: idx)
        }
        bytesIconOrder.append(key)
    }

    private func evictBytesIcons(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        let activeKeys = Set(annotationsById.values.compactMap(\.iconCacheKey))
        for key in keys where !activeKeys.contains(key) {
            bytesIconCache.removeValue(forKey: key)
            if let idx = bytesIconOrder.firstIndex(of: key) {
                bytesIconOrder.remove(at: idx)
            }
        }
    }

    private func trimBytesIconCacheIfNeeded() {
        guard bytesIconCache.count > Self.maxBytesIconCacheCount else { return }
        let activeKeys = Set(annotationsById.values.compactMap(\.iconCacheKey))
        var idx = 0
        while bytesIconCache.count > Self.maxBytesIconCacheCount && idx < bytesIconOrder.count {
            let candidate = bytesIconOrder[idx]
            if activeKeys.contains(candidate) {
                idx += 1
            } else {
                bytesIconOrder.remove(at: idx)
                bytesIconCache.removeValue(forKey: candidate)
            }
        }
    }

    func applyInitial(markers: [[String: Any]]?, icons: [String: FlutterStandardTypedData]?) {
        registerIcons(icons)
        guard let markers = markers, !markers.isEmpty else {
            trimBytesIconCacheIfNeeded()
            return
        }
        sync(add: markers, update: [], removeIds: [], icons: nil)
    }

    func sync(
        add: [[String: Any]],
        update: [[String: Any]],
        removeIds: [String],
        icons: [String: FlutterStandardTypedData]?,
        evictIconKeys: [String] = []
    ) {
        registerIcons(icons)
        guard let mapView = mapView else { return }

        if !removeIds.isEmpty {
            var toRemove: [MKAnnotation] = []
            for id in removeIds {
                if let existing = annotationsById.removeValue(forKey: id) {
                    toRemove.append(existing)
                }
            }
            if !toRemove.isEmpty {
                mapView.removeAnnotations(toRemove)
            }
        }

        if !add.isEmpty {
            var toAdd: [MKAnnotation] = []
            for item in add {
                guard let model = parseAnnotation(item) else { continue }
                if let old = annotationsById.removeValue(forKey: model.markerId) {
                    mapView.removeAnnotation(old)
                }
                annotationsById[model.markerId] = model
                toAdd.append(model)
            }
            if !toAdd.isEmpty {
                mapView.addAnnotations(toAdd)
            }
        }

        for item in update {
            guard let model = parseAnnotation(item) else { continue }
            if let existing = annotationsById[model.markerId] {
                let clusterChanged = existing.clusterGroupId != model.clusterGroupId
                existing.coordinate = model.coordinate
                existing.title = model.title
                existing.subtitle = model.subtitle
                existing.colorArgb = model.colorArgb
                existing.markerType = model.markerType
                existing.iconPath = model.iconPath
                existing.iconCacheKey = model.iconCacheKey
                existing.width = model.width
                existing.height = model.height
                existing.anchorX = model.anchorX
                existing.anchorY = model.anchorY
                existing.rotation = model.rotation
                existing.zIndex = model.zIndex
                existing.clusterGroupId = model.clusterGroupId

                if clusterChanged {
                    mapView.removeAnnotation(existing)
                    mapView.addAnnotation(existing)
                } else if let view = mapView.view(for: existing) as? CnMapAnnotationView {
                    let img = resolveImage(for: existing)
                    view.configure(with: existing, image: img)
                }
            } else {
                annotationsById[model.markerId] = model
                mapView.addAnnotation(model)
            }
        }

        if !evictIconKeys.isEmpty {
            evictBytesIcons(evictIconKeys)
        }
        trimBytesIconCacheIfNeeded()
    }

    func annotationView(
        for mapView: MKMapView,
        annotation: MKAnnotation
    ) -> MKAnnotationView? {
        if let cluster = annotation as? MKClusterAnnotation {
            let view = (mapView.dequeueReusableAnnotationView(
                withIdentifier: CnMapClusterAnnotationView.reuseIdentifier
            ) as? CnMapClusterAnnotationView) ?? CnMapClusterAnnotationView(
                annotation: cluster,
                reuseIdentifier: CnMapClusterAnnotationView.reuseIdentifier
            )
            view.annotation = cluster
            view.configure(count: cluster.memberAnnotations.count)
            return view
        }
        guard let model = annotation as? CnMapPointAnnotation else { return nil }
        let view = (mapView.dequeueReusableAnnotationView(
            withIdentifier: CnMapAnnotationView.reuseIdentifier
        ) as? CnMapAnnotationView) ?? CnMapAnnotationView(
            annotation: model,
            reuseIdentifier: CnMapAnnotationView.reuseIdentifier
        )
        view.annotation = model
        view.configure(with: model, image: resolveImage(for: model))
        return view
    }

    func clearInstanceResources() {
        annotationsById.removeAll()
        bytesIconCache.removeAll()
        bytesIconOrder.removeAll()
    }

    private func parseAnnotation(_ dict: [String: Any]) -> CnMapPointAnnotation? {
        guard let id = dict["id"] as? String,
              let lat = (dict["lat"] as? NSNumber)?.doubleValue,
              let lng = (dict["lng"] as? NSNumber)?.doubleValue else {
            return nil
        }
        let colorVal = (dict["color"] as? NSNumber)?.uint32Value ?? 0xFFFF3B30
        return CnMapPointAnnotation(
            markerId: id,
            coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lng),
            title: dict["title"] as? String,
            subtitle: dict["snippet"] as? String,
            colorArgb: colorVal,
            markerType: (dict["type"] as? String) ?? "pin",
            iconPath: dict["iconPath"] as? String,
            iconCacheKey: dict["iconCacheKey"] as? String,
            width: CGFloat((dict["width"] as? NSNumber)?.doubleValue ?? 36.0),
            height: CGFloat((dict["height"] as? NSNumber)?.doubleValue ?? 45.0),
            anchorX: CGFloat((dict["anchorX"] as? NSNumber)?.doubleValue ?? 0.5),
            anchorY: CGFloat((dict["anchorY"] as? NSNumber)?.doubleValue ?? 1.0),
            rotation: CGFloat((dict["rotation"] as? NSNumber)?.doubleValue ?? 0.0),
            zIndex: (dict["zIndex"] as? NSNumber)?.intValue ?? 0,
            clusterGroupId: dict["clusterGroupId"] as? String
        )
    }

    private func resolveImage(for model: CnMapPointAnnotation) -> UIImage {
        if let cacheKey = model.iconCacheKey, let bytesImg = bytesIconCache[cacheKey] {
            return bytesImg
        }
        if let assetPath = model.iconPath, let assetImg = loadAssetImage(assetPath) {
            return assetImg
        }
        return cachedDefaultPinImage(
            colorArgb: model.colorArgb,
            markerType: model.markerType,
            size: CGSize(width: model.width, height: model.height)
        )
    }

    /// 加载 Flutter 资源图片：自动支持 `packages/<pkg>/...` 前缀与 `3.0x/` -> `2.0x/` -> `1.0x` 多倍图回退。
    private func loadAssetImage(_ rawAssetPath: String) -> UIImage? {
        let displayScale = max(mapView?.traitCollection.displayScale ?? 3.0, 1.0)
        let cacheKey = "\(rawAssetPath)@\(Int(round(displayScale)))x" as NSString
        if let cached = Self.sharedAssetCache.object(forKey: cacheKey) {
            return cached
        }

        let (packageName, normalizedAsset) = splitPackagePrefix(rawAssetPath)
        let candidates = buildResolutionCandidates(for: normalizedAsset, displayScale: displayScale)

        for (candidateAsset, candidateScale) in candidates {
            let assetKey: String
            if let pkg = packageName {
                assetKey = registrar.lookupKey(forAsset: candidateAsset, fromPackage: pkg)
            } else {
                assetKey = registrar.lookupKey(forAsset: candidateAsset)
            }
            if let filePath = Bundle.main.path(forResource: assetKey, ofType: nil),
               let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)),
               let image = UIImage(data: data, scale: candidateScale) {
                Self.sharedAssetCache.setObject(image, forKey: cacheKey)
                return image
            }
        }
        return nil
    }

    private func splitPackagePrefix(_ path: String) -> (packageName: String?, assetPath: String) {
        let prefix = "packages/"
        guard path.hasPrefix(prefix) else {
            return (nil, path)
        }
        let remainder = String(path.dropFirst(prefix.count))
        guard let slashIdx = remainder.firstIndex(of: "/") else {
            return (nil, path)
        }
        let pkg = String(remainder[..<slashIdx])
        let subPath = String(remainder[remainder.index(after: slashIdx)...])
        guard !pkg.isEmpty, !subPath.isEmpty else {
            return (nil, path)
        }
        return (pkg, subPath)
    }

    private func buildResolutionCandidates(
        for assetPath: String,
        displayScale: CGFloat
    ) -> [(path: String, scale: CGFloat)] {
        let nsPath = assetPath as NSString
        let dir = nsPath.deletingLastPathComponent
        let fileName = nsPath.lastPathComponent

        func variantPath(_ folder: String) -> String {
            if dir.isEmpty {
                return "\(folder)/\(fileName)"
            }
            return "\(dir)/\(folder)/\(fileName)"
        }

        if displayScale >= 2.5 {
            return [
                (variantPath("3.0x"), 3.0),
                (variantPath("2.0x"), 2.0),
                (assetPath, displayScale)
            ]
        } else if displayScale >= 1.5 {
            return [
                (variantPath("2.0x"), 2.0),
                (variantPath("3.0x"), 3.0),
                (assetPath, displayScale)
            ]
        }
        return [(assetPath, 1.0)]
    }

    private func cachedDefaultPinImage(
        colorArgb: UInt32,
        markerType: String,
        size: CGSize
    ) -> UIImage {
        let renderW = max(Int(round(size.width)), 24)
        let renderH = max(Int(round(size.height)), 24)
        let key = "__default_\(colorArgb)_\(markerType)_\(renderW)x\(renderH)" as NSString
        if let cached = Self.sharedAssetCache.object(forKey: key) {
            return cached
        }

        let color = uiColor(fromArgb: colorArgb)
        let renderSize = CGSize(width: CGFloat(renderW), height: CGFloat(renderH))
        let renderer = UIGraphicsImageRenderer(size: renderSize)
        let image = renderer.image { ctx in
            let cg = ctx.cgContext
            let cx = renderSize.width * 0.5
            let radius = min(renderSize.width, renderSize.height) * 0.34
            let cy = radius + 2.0

            let path = UIBezierPath()
            path.move(to: CGPoint(x: cx, y: renderSize.height - 2.0))
            path.addQuadCurve(
                to: CGPoint(x: cx - radius, y: cy),
                controlPoint: CGPoint(x: cx - radius, y: cy + radius * 1.1)
            )
            path.addArc(
                withCenter: CGPoint(x: cx, y: cy),
                radius: radius,
                startAngle: .pi,
                endAngle: 0,
                clockwise: true
            )
            path.addQuadCurve(
                to: CGPoint(x: cx, y: renderSize.height - 2.0),
                controlPoint: CGPoint(x: cx + radius, y: cy + radius * 1.1)
            )
            path.close()

            cg.setFillColor(color.cgColor)
            cg.addPath(path.cgPath)
            cg.fillPath()

            cg.setStrokeColor(UIColor.white.cgColor)
            cg.setLineWidth(2.0)
            cg.addPath(path.cgPath)
            cg.strokePath()

            cg.setFillColor(UIColor.white.cgColor)
            switch markerType {
            case "flag":
                let poleRect = CGRect(x: cx - radius * 0.32, y: cy - radius * 0.44, width: 1.8, height: radius * 0.90)
                cg.fill(poleRect)
                let flagPath = UIBezierPath()
                flagPath.move(to: CGPoint(x: poleRect.maxX, y: poleRect.minY))
                flagPath.addLine(to: CGPoint(x: cx + radius * 0.42, y: poleRect.minY + radius * 0.24))
                flagPath.addLine(to: CGPoint(x: poleRect.maxX, y: poleRect.minY + radius * 0.48))
                flagPath.close()
                cg.addPath(flagPath.cgPath)
                cg.fillPath()
            case "person":
                let headR = radius * 0.22
                cg.fillEllipse(in: CGRect(x: cx - headR, y: cy - radius * 0.42, width: headR * 2, height: headR * 2))
                let bodyRect = CGRect(x: cx - radius * 0.34, y: cy + 0.5, width: radius * 0.68, height: radius * 0.36)
                let bodyPath = UIBezierPath(roundedRect: bodyRect, cornerRadius: radius * 0.18)
                cg.addPath(bodyPath.cgPath)
                cg.fillPath()
            default:
                let innerDot = CGRect(
                    x: cx - radius * 0.36,
                    y: cy - radius * 0.36,
                    width: radius * 0.72,
                    height: radius * 0.72
                )
                cg.fillEllipse(in: innerDot)
            }
        }
        Self.sharedAssetCache.setObject(image, forKey: key)
        return image
    }
}

func uiColor(fromArgb argb: UInt32) -> UIColor {
    let a = CGFloat((argb >> 24) & 0xFF) / 255.0
    let r = CGFloat((argb >> 16) & 0xFF) / 255.0
    let g = CGFloat((argb >> 8) & 0xFF) / 255.0
    let b = CGFloat(argb & 0xFF) / 255.0
    return UIColor(red: r, green: g, blue: b, alpha: a)
}

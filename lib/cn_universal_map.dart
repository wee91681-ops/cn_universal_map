/// `cn_universal_map` 跨端国内统一地图 Flutter 插件公开出口。
library;

export 'src/adapters/apple_map_adapter.dart'
    show AppleMapAdapter, AppleMapChannelFactory, AppleMapViewBuilder;
export 'src/adapters/cached_tile_provider.dart'
    show CachedTileProvider, NonDisposingTileProviderProxy;
export 'src/adapters/edge_back_gesture_recognizer.dart'
    show EdgeBackFriendlyEagerGestureRecognizer;
export 'src/adapters/map_sdk_adapter.dart' show MapSDKAdapter, MapSDKFactory;
export 'src/adapters/tile_map_adapter.dart' show TileMapAdapter;
export 'src/cn_universal_map_facade.dart' show CnUniversalMap;
export 'src/config/map_plugin_config.dart'
    show
        AndroidMapSurfaceMode,
        MapApiKeys,
        MapEnginePreference,
        MapLogCallback,
        MapLogLevel,
        MapPluginConfig,
        TileCoordSystem,
        TileSourceConfig;
export 'src/controller/map_controller_backend.dart'
    show MapControllerBackend, NavigationControllerBackend;
export 'src/controller/universal_map_controller.dart'
    show UniversalMapController;
export 'src/coord/coord_transform.dart' show CoordTransform;
export 'src/navigation/external_map_launcher.dart'
    show ExternalMapLauncher, ExternalMapProvider, ExternalNavTravelMode;
export 'src/navigation/nav_geometry.dart' show NavGeoMath;
export 'src/navigation/nav_tts_service.dart'
    show NavTtsService, NavTtsSpeakResult;
export 'src/types/map_capabilities.dart'
    show MapBottomSafeMetrics, MapCapabilities, MapFloatingControlLayout;
export 'src/types/navigation_render_types.dart'
    show
        NavMapRenderer,
        NavigationCameraTarget,
        NavigationFrameUpdate,
        NavigationPuckState,
        PolylineProgressUpdate;
export 'src/types/map_types.dart'
    show
        CameraCallback,
        CameraPosition,
        ClusterTapCallback,
        LatLng,
        MapCircle,
        MapIcon,
        MapMarker,
        MapPolygon,
        MapPolyline,
        MapStyle,
        MarkerType,
        TapCallback;
export 'src/utils/map_camera_framing_solver.dart'
    show
        MapCameraFramingSolver,
        MapDualLayerFocusState,
        MapDualLayerFramingResult,
        MapDualLayerScene,
        MapFramingMarker,
        MapFramingPolyline,
        MapFramingSolution,
        MapRouteFocusEvaluation;
export 'src/utils/map_viewport_bounds.dart' show MapViewportBounds;
export 'src/utils/map_viewport_culler.dart' show MapViewportCuller;
export 'src/utils/marker_icon_generator.dart'
    show MarkerBubbleStyle, MarkerIconGenerator;
export 'src/widgets/universal_map_view.dart' show UniversalMapView;

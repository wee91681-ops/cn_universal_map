/// `cn_universal_map` 零后端依赖纯函数导航内核与原生语音/外部导航出口。
library;

export 'src/navigation/external_map_launcher.dart'
    show ExternalMapLauncher, ExternalMapProvider, ExternalNavTravelMode;
export 'src/navigation/nav_deviation_detector.dart'
    show NavDeviationDetector, NavDeviationEvaluation;
export 'src/navigation/nav_engine.dart' show NavEngine;
export 'src/navigation/nav_geometry.dart'
    show
        NavGeoMath,
        PrecomputedRouteGeometry,
        PrecomputedRouteSegment,
        RouteSnapMatch;
export 'src/navigation/nav_models.dart'
    show
        NavDeviationWindow,
        NavLeg,
        NavLocation,
        NavManeuverType,
        NavRerouteProvider,
        NavRerouteRequest,
        NavRoute,
        NavRouteParser,
        NavState,
        NavStatus,
        NavStep,
        NavStepResult,
        NavVoiceEvent,
        NavVoiceMilestone,
        NavVoicePriority,
        OffRouteReason;
export 'src/navigation/nav_route_adapter.dart'
    show
        EncodedPolylineDecoder,
        SimplePolylineRouteParser,
        ValhallaRouteParser;
export 'src/navigation/nav_session_controller.dart'
    show NavSessionController, NavSessionState, NavVoiceConsumer;
export 'src/navigation/nav_tts_service.dart'
    show
        NavTtsService,
        NavTtsSpeakResult,
        NavTtsUtteranceEvent,
        NavTtsUtteranceEventType;
export 'src/navigation/nav_voice_controller.dart'
    show
        NavDepartureVoicePolicy,
        NavVoiceController,
        NavVoiceRequest;
export 'src/types/navigation_render_types.dart'
    show
        NavMapRenderer,
        NavigationCameraTarget,
        NavigationFrameUpdate,
        NavigationPuckState,
        PolylineProgressUpdate;

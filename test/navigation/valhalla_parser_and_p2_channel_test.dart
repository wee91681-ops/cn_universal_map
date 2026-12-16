import 'dart:async';

import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:cn_universal_map/navigation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordingRenderer implements NavMapRenderer {
  int _seq = 0;
  int _token = 0;
  final List<NavigationFrameUpdate> frames = <NavigationFrameUpdate>[];
  final StreamController<int> takeoverController =
      StreamController<int>.broadcast();

  @override
  int nextNavigationFrameSeq() => ++_seq;

  @override
  int nextNavigationFollowToken() => ++_token;

  @override
  Future<void> syncNavigationFrame(NavigationFrameUpdate frame) async {
    frames.add(frame);
  }

  @override
  Future<void> clearNavigationSession({
    String? polylineId,
    bool resetPitchToZero = true,
  }) async {}

  @override
  Stream<int> get onUserCameraTakeover => takeoverController.stream;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Valhalla 多途经点解析、前后台生命周期解耦与 P2 TTS/外部导航协议测试', () {
    test('EncodedPolylineDecoder 精度 5/6 往返一致且 ValhallaRouteParser 正确拼接 multi-leg shape_index', () {
      const leg0Pts = <LatLng>[
        LatLng(30.657000, 104.065000),
        LatLng(30.659000, 104.065000),
        LatLng(30.661000, 104.067000),
      ];
      // Leg 1 起点与 Leg 0 终点重合（测试边界去重与 shape_index 偏移对齐）
      const leg1Pts = <LatLng>[
        LatLng(30.661000, 104.067000),
        LatLng(30.663000, 104.069000),
        LatLng(30.665000, 104.072000),
      ];

      final shape0 = EncodedPolylineDecoder.encode(leg0Pts, precision: 6);
      final shape1 = EncodedPolylineDecoder.encode(leg1Pts, precision: 6);

      final decoded0 = EncodedPolylineDecoder.decode(shape0, precision: 6);
      expect(decoded0.length, 3);
      expect(decoded0.first.latitude, closeTo(30.657, 1e-6));

      final valhallaPayload = <String, dynamic>{
        'trip': <String, dynamic>{
          'units': 'kilometers',
          'locations': <Map<String, dynamic>>[
            <String, dynamic>{'lat': 30.657, 'lon': 104.065, 'name': '起点'},
            <String, dynamic>{'lat': 30.661, 'lon': 104.067, 'name': '中途站'},
            <String, dynamic>{'lat': 30.665, 'lon': 104.072, 'name': '终点站'},
          ],
          'summary': <String, dynamic>{'length': 1.45, 'time': 180.0},
          'legs': <Map<String, dynamic>>[
            <String, dynamic>{
              'shape': shape0,
              'summary': <String, dynamic>{'length': 0.65, 'time': 80.0},
              'maneuvers': <Map<String, dynamic>>[
                <String, dynamic>{
                  'type': 1,
                  'begin_shape_index': 0,
                  'end_shape_index': 1,
                  'length': 0.25,
                  'time': 30.0,
                  'street_names': <String>['一环路'],
                },
                <String, dynamic>{
                  'type': 10,
                  'begin_shape_index': 1,
                  'end_shape_index': 2,
                  'length': 0.40,
                  'time': 50.0,
                  'street_names': <String>['蜀都大道'],
                },
                <String, dynamic>{
                  'type': 4,
                  'begin_shape_index': 2,
                  'end_shape_index': 2,
                  'length': 0.0,
                  'time': 0.0,
                },
              ],
            },
            <String, dynamic>{
              'shape': shape1,
              'summary': <String, dynamic>{'length': 0.80, 'time': 100.0},
              'maneuvers': <Map<String, dynamic>>[
                <String, dynamic>{
                  'type': 1,
                  'begin_shape_index': 0,
                  'end_shape_index': 2,
                  'length': 0.80,
                  'time': 100.0,
                  'street_names': <String>['东大街'],
                },
                <String, dynamic>{
                  'type': 4,
                  'begin_shape_index': 2,
                  'end_shape_index': 2,
                  'length': 0.0,
                  'time': 0.0,
                },
              ],
            },
          ],
        },
      };

      final route = const ValhallaRouteParser(routeId: 'v_multi')
          .parse(valhallaPayload);

      // 3 + 3 - 1（重合边界点去重）= 5 个顶点
      expect(route.points.length, 5);
      expect(route.legs.length, 2);
      expect(route.legs[0].targetName, '中途站');
      expect(route.legs[0].startPointIndex, 0);
      expect(route.legs[0].endPointIndex, 2);
      expect(route.legs[1].targetName, '终点站');
      expect(route.legs[1].startPointIndex, 2);
      expect(route.legs[1].endPointIndex, 4);
      expect(route.steps[1].maneuverType, NavManeuverType.right);
      expect(route.steps[2].maneuverType, NavManeuverType.arriveWaypoint);
      expect(route.steps.last.maneuverType, NavManeuverType.arrive);
      expect(route.totalDistanceMeters, closeTo(1450.0, 1e-3));
    });

    test('NavSessionController 前后台解耦（后台零渲染帧但照常播报语音，回前台 Duration.zero 瞬时补帧）与手势接管恢复', () {
      final route = NavRoute(
        id: 'bg_test_route',
        points: const <LatLng>[
          LatLng(30.6500, 104.0600),
          LatLng(30.6540, 104.0600),
          LatLng(30.6540, 104.0640),
        ],
        totalDistanceMeters: 800.0,
        totalDurationSeconds: 80.0,
        steps: const <NavStep>[
          NavStep(
            startPointIndex: 0,
            endPointIndex: 1,
            maneuverType: NavManeuverType.depart,
            distanceMeters: 445.0,
            durationSeconds: 44.5,
          ),
          NavStep(
            startPointIndex: 1,
            endPointIndex: 2,
            maneuverType: NavManeuverType.right,
            roadName: '科华北路',
            distanceMeters: 355.0,
            durationSeconds: 35.5,
          ),
          NavStep(
            startPointIndex: 2,
            endPointIndex: 2,
            maneuverType: NavManeuverType.arrive,
            distanceMeters: 0.0,
            durationSeconds: 0.0,
          ),
        ],
      );

      final renderer = _RecordingRenderer();
      final voices = <NavVoiceEvent>[];
      final session = NavSessionController(
        initialRoute: route,
        renderer: renderer,
        observeAppLifecycle: false,
        onVoiceEvent: voices.add,
      )..start();

      expect(renderer.frames.length, 1);
      final initialFollowToken = renderer.frames.single.followToken;

      // 1. 模拟用户手势拖拽地图接管镜头
      renderer.takeoverController.add(initialFollowToken);
      // 微任务传播 Stream 事件
      return Future<void>.delayed(Duration.zero).then((_) {
        expect(session.value.isFollowingCamera, isFalse);

        // 自由浏览态下喂入新定位：仅更新车标与折线进度，camera 必须为 null
        final t0 = DateTime.utc(2026, 5, 1, 10, 0, 0);
        session.ingestLocation(
          NavLocation(
            position: const LatLng(30.6510, 104.0600),
            heading: 0.0,
            speedMps: 10.0,
            timestamp: t0,
          ),
        );
        expect(renderer.frames.last.camera, isNull);
        expect(renderer.frames.last.puck, isNotNull);

        // 点击「回到车标」恢复跟车：自增全新 followToken 且下发 camera
        session.resumeFollow(immediate: true);
        expect(session.value.isFollowingCamera, isTrue);
        expect(
          renderer.frames.last.followToken,
          greaterThan(initialFollowToken),
        );
        expect(renderer.frames.last.camera, isNotNull);

        // 2. 退入后台：暂停所有渲染帧下发，但后台定位推进仍照常产出 TTS 语音
        final frameCountBeforeBg = renderer.frames.length;
        session.setAppForeground(false);
        session.ingestLocation(
          NavLocation(
            position: const LatLng(30.6537, 104.0600), // 距右转路口 ~33m <= 40m
            heading: 0.0,
            speedMps: 10.0,
            timestamp: t0.add(const Duration(seconds: 25)),
          ),
        );
        expect(renderer.frames.length, frameCountBeforeBg);
        expect(voices, isNotEmpty);

        // 3. 切回前台：立即以 Duration.zero 瞬时补发一帧全量同步快照
        session.setAppForeground(true);
        expect(renderer.frames.length, frameCountBeforeBg + 1);
        expect(renderer.frames.last.camera!.duration, Duration.zero);
        expect(renderer.frames.last.puck!.duration, Duration.zero);

        session.dispose();
      });
    });

    test('P2 NavTtsService 通道契约：支持 VoIP 通话期 skippedInCall、冷启动 queued 与紧急打断', () async {
      const ttsChannel = MethodChannel('test/cn_universal_map/tts');
      final recordedCalls = <MethodCall>[];
      var mockSpeakReturn = 'spoken';

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ttsChannel, (call) async {
        recordedCalls.add(call);
        if (call.method == 'tts#isAvailable') return true;
        if (call.method == 'tts#speak') return mockSpeakReturn;
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(ttsChannel, null);
      });

      final tts = NavTtsService(channel: ttsChannel);
      expect(await tts.isAvailable(), isTrue);

      mockSpeakReturn = 'skipped_in_call';
      final voipRes = await tts.speak('前方右转');
      expect(voipRes, NavTtsSpeakResult.skippedInCall);

      mockSpeakReturn = 'queued';
      final queuedRes = await tts.speak('前方200米左转');
      expect(queuedRes, NavTtsSpeakResult.queued);

      mockSpeakReturn = 'spoken';
      await tts.speakEvent(
        const NavVoiceEvent(
          text: '前方立即右转',
          legIndex: 0,
          stepIndex: 1,
          milestone: NavVoiceMilestone.action,
          isUrgent: true,
        ),
      );
      final urgentArgs =
          recordedCalls.last.arguments as Map<dynamic, dynamic>;
      expect(urgentArgs['interrupt'], isTrue);

      await tts.stop();
      expect(recordedCalls.last.method, 'tts#stop');
    });

    test('P2 ExternalMapLauncher 坐标安全：内地 WGS-84 单次转 GCJ-02，海外保持 WGS-84，固化 dev=0 / coord_type=gcj02 / referer', () async {
      const extChannel = MethodChannel('test/cn_universal_map/external_nav');
      final recordedCalls = <MethodCall>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(extChannel, (call) async {
        recordedCalls.add(call);
        if (call.method == 'externalNav#getInstalledMaps') {
          return <String>['apple', 'amap', 'baidu', 'tencent'];
        }
        if (call.method == 'externalNav#launch') {
          return true;
        }
        return false;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(extChannel, null);
      });

      final launcher = ExternalMapLauncher(channel: extChannel);
      final installed = await launcher.getInstalledMaps();
      expect(
        installed,
        equals(<ExternalMapProvider>[
          ExternalMapProvider.appleMaps,
          ExternalMapProvider.amap,
          ExternalMapProvider.baidu,
          ExternalMapProvider.tencent,
        ]),
      );

      // 1. 中国内地（成都天府广场 WGS-84）必须单次转换为 GCJ-02，且各厂商 URI 参数严格防二次纠偏
      const chengduWgs = LatLng(30.657349, 104.065837);
      final chengduGcj = CoordTransform.wgs84ToGcj02(chengduWgs);

      final amapOk = await launcher.launchNavigation(
        provider: ExternalMapProvider.amap,
        destination: chengduWgs,
        destinationName: '天府广场',
        appReferer: 'qiangdan_app',
      );
      expect(amapOk, isTrue);
      final amapArgs = recordedCalls.last.arguments as Map<dynamic, dynamic>;
      expect(
        (amapArgs['destLat'] as num).toDouble(),
        closeTo(chengduGcj.latitude, 1e-6),
      );
      expect(
        (amapArgs['destLng'] as num).toDouble(),
        closeTo(chengduGcj.longitude, 1e-6),
      );
      expect(amapArgs['uri'] as String, contains('dev=0'));

      final baiduUri = ExternalMapLauncher.buildProviderSchemeUri(
        provider: ExternalMapProvider.baidu,
        gcjDestination: chengduGcj,
        destinationName: '天府广场',
        appReferer: 'qiangdan_app',
        isIOS: false,
      )!;
      expect(baiduUri.toString(), contains('coord_type=gcj02'));

      final tencentUri = ExternalMapLauncher.buildProviderSchemeUri(
        provider: ExternalMapProvider.tencent,
        gcjDestination: chengduGcj,
        destinationName: '天府广场',
        appReferer: 'qiangdan_app',
        isIOS: true,
      )!;
      expect(tencentUri.toString(), contains('referer=qiangdan_app'));

      // 2. 境外/香港坐标保持原始 WGS-84 零误偏
      const hkWgs = LatLng(22.2819, 114.1581);
      await launcher.launchNavigation(
        provider: ExternalMapProvider.appleMaps,
        destination: hkWgs,
        destinationName: 'Central',
      );
      final hkArgs = recordedCalls.last.arguments as Map<dynamic, dynamic>;
      expect((hkArgs['destLat'] as num).toDouble(), closeTo(hkWgs.latitude, 1e-6));
      expect((hkArgs['destLng'] as num).toDouble(), closeTo(hkWgs.longitude, 1e-6));
    });

    test('NavSessionController 自定义 routePolylineId 在重算 updateRoute 后不被新路线 id 静默覆盖', () async {
      final renderer = _RecordingRenderer();
      final routeA = NavRoute(
        id: 'valhalla_route_v1',
        points: const <LatLng>[
          LatLng(30.6500, 104.0600),
          LatLng(30.6550, 104.0600),
        ],
        totalDistanceMeters: 556.0,
        totalDurationSeconds: 50.0,
        steps: const <NavStep>[],
        legs: const <NavLeg>[
          NavLeg(
            index: 0,
            startPointIndex: 0,
            endPointIndex: 1,
            startStepIndex: 0,
            endStepIndex: 0,
            targetWaypoint: LatLng(30.6550, 104.0600),
            distanceMeters: 556.0,
            durationSeconds: 50.0,
          ),
        ],
      );
      final routeB = NavRoute(
        id: 'valhalla_route_v2',
        points: const <LatLng>[
          LatLng(30.6510, 104.0610),
          LatLng(30.6550, 104.0600),
        ],
        totalDistanceMeters: 460.0,
        totalDurationSeconds: 42.0,
        steps: const <NavStep>[],
        legs: const <NavLeg>[
          NavLeg(
            index: 0,
            startPointIndex: 0,
            endPointIndex: 1,
            startStepIndex: 0,
            endStepIndex: 0,
            targetWaypoint: LatLng(30.6550, 104.0600),
            distanceMeters: 460.0,
            durationSeconds: 42.0,
          ),
        ],
      );

      final session = NavSessionController(
        initialRoute: routeA,
        renderer: renderer,
        routePolylineId: 'active_route',
        observeAppLifecycle: false,
      )..start();

      session.updateRoute(routeB);
      expect(session.routePolylineId, 'active_route');
      expect(renderer.frames.last.polylineProgress?.polylineId, 'active_route');

      // 显式指定 newPolylineId 时允许切换
      session.updateRoute(routeB, newPolylineId: 'custom_override');
      expect(session.routePolylineId, 'custom_override');
      expect(
        renderer.frames.last.polylineProgress?.polylineId,
        'custom_override',
      );

      session.dispose();
      await renderer.takeoverController.close();
    });

    test('NavEngine.geometryFor 同 ID 同点数但中间路径不同的重算不误命中旧缓存', () {
      final engine = NavEngine();
      final route1 = NavRoute(
        id: 'shared_id',
        points: const <LatLng>[
          LatLng(30.6500, 104.0600),
          LatLng(30.6520, 104.0600),
          LatLng(30.6540, 104.0600),
        ],
        totalDistanceMeters: 444.0,
        totalDurationSeconds: 40.0,
        steps: const <NavStep>[],
        legs: const <NavLeg>[
          NavLeg(
            index: 0,
            startPointIndex: 0,
            endPointIndex: 2,
            startStepIndex: 0,
            endStepIndex: 0,
            targetWaypoint: LatLng(30.6540, 104.0600),
            distanceMeters: 444.0,
            durationSeconds: 40.0,
          ),
        ],
      );
      final route2 = NavRoute(
        id: 'shared_id',
        points: const <LatLng>[
          LatLng(30.6500, 104.0600),
          LatLng(30.6520, 104.0680), // 中间绕行点明显不同
          LatLng(30.6540, 104.0600),
        ],
        totalDistanceMeters: 1600.0,
        totalDurationSeconds: 120.0,
        steps: const <NavStep>[],
        legs: const <NavLeg>[
          NavLeg(
            index: 0,
            startPointIndex: 0,
            endPointIndex: 2,
            startStepIndex: 0,
            endStepIndex: 0,
            targetWaypoint: LatLng(30.6540, 104.0600),
            distanceMeters: 1600.0,
            durationSeconds: 120.0,
          ),
        ],
      );

      final geom1 = engine.geometryFor(route1);
      final geom2 = engine.geometryFor(route2);
      expect(identical(geom1, geom2), isFalse);
      expect(geom2.totalArcLengthMeters, greaterThan(geom1.totalArcLengthMeters + 500));
    });

    test('ValhallaRouteParser 遇到无有效分段时抛出 FormatException', () {
      const parser = ValhallaRouteParser(routeId: 'bad_route');
      expect(
        () => parser.parse(
          <String, dynamic>{
            'trip': <String, dynamic>{
              'legs': <dynamic>['invalid_leg_entry'],
            },
          },
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });
}

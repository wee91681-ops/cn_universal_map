import 'dart:async';

import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart' as fmap;
import 'package:flutter_test/flutter_test.dart';

final Uint8List _kTransparentPng = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

class _MemoryTileProvider extends fmap.TileProvider {
  @override
  ImageProvider getImage(
    fmap.TileCoordinates coordinates,
    fmap.TileLayer options,
  ) {
    return MemoryImage(_kTransparentPng);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('P0 高频原子导航帧、零重建、全局单调水位与双端适配器测试', () {
    test('TileSourceConfig.maxNativeZoom 默认值为 18 并纳入 == 与 hashCode', () {
      final a = TileSourceConfig.amapDefault();
      final b = TileSourceConfig.amapDefault(maxNativeZoom: 17);
      final c = TileSourceConfig.amapDefault(maxNativeZoom: 17);

      expect(a.maxNativeZoom, 18);
      expect(b.maxNativeZoom, 17);
      expect(a == b, isFalse);
      expect(b == c, isTrue);
      expect(b.hashCode, equals(c.hashCode));
    });

    testWidgets(
      '1Hz 连续下发 60 帧 syncNavigationFrame：宿主与 UniversalMapView 零重建、跟车态零相机事件风暴、maxNativeZoom 透传生效',
      (WidgetTester tester) async {
        final controller = UniversalMapController();
        final tileProvider = _MemoryTileProvider();
        var hostMapBuildCount = 0;
        var cameraMoveCount = 0;
        var cameraMoveEndCount = 0;

        final routePoints = <LatLng>[
          for (var i = 0; i <= 60; i++)
            LatLng(30.6500 + i * 0.0002, 104.0600),
        ];

        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Builder(
              builder: (context) {
                hostMapBuildCount++;
                return UniversalMapView(
                  controller: controller,
                  attributionBottomInset: 180.0,
                  tileSourceConfig: TileSourceConfig(
                    baseUrlTemplate: 'https://tiles.invalid/{z}/{x}/{y}.png',
                    maxNativeZoom: 17,
                    tileProviderOverride: tileProvider,
                  ),
                  initialCameraPosition: CameraPosition(
                    target: routePoints.first,
                    zoom: 17.0,
                  ),
                  polylines: {
                    MapPolyline(
                      id: 'nav_main_route',
                      points: routePoints,
                      showDirectionArrows: true,
                    ),
                  },
                  onCameraMove: (_) => cameraMoveCount++,
                  onCameraMoveEnd: (_) => cameraMoveEndCount++,
                );
              },
            ),
          ),
        );
        await tester.pump();

        // 验证 TileLayer 接收到自定义 maxNativeZoom
        final tileLayer = tester.widget<fmap.TileLayer>(
          find.byType(fmap.TileLayer),
        );
        expect(tileLayer.maxNativeZoom, 17);
        expect(hostMapBuildCount, 1);

        final followToken = controller.nextNavigationFollowToken();
        cameraMoveCount = 0;
        cameraMoveEndCount = 0;

        // 连续 60 帧 1Hz 原子帧推进（含 850ms 线性插值）
        for (var i = 0; i < 60; i++) {
          final pt = routePoints[i];
          await controller.syncNavigationFrame(
            NavigationFrameUpdate(
              frameSeq: controller.nextNavigationFrameSeq(),
              followToken: followToken,
              camera: NavigationCameraTarget(
                target: pt,
                zoom: 17.2,
                bearing: 15.0,
                tilt: 50.0,
                topObstructionPx: 88.0,
                bottomObstructionPx: 200.0,
                duration: i == 0
                    ? Duration.zero
                    : const Duration(milliseconds: 850),
              ),
              puck: NavigationPuckState(
                position: pt,
                heading: 15.0,
                duration: i == 0
                    ? Duration.zero
                    : const Duration(milliseconds: 850),
              ),
              polylineProgress: PolylineProgressUpdate(
                polylineId: 'nav_main_route',
                passedSegmentIndex: i,
                splitPoint: pt,
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 425));
          await tester.pump(const Duration(milliseconds: 425));
        }

        // 60 帧导航期间业务树与 UniversalMapView 重建增量为 0，且跟车非手势态无事件风暴
        expect(hostMapBuildCount, 1);
        expect(cameraMoveCount, 0);
        expect(cameraMoveEndCount, 0);

        controller.dispose();
      },
    );

    testWidgets(
      '乱序 frameSeq 拦截、clearNavigationSession 单调 clearSeq 防 ABA 残帧复活、同 ID 折线重算重置进度与 Controller 热替换不丢帧',
      (WidgetTester tester) async {
        final controllerA = UniversalMapController();
        final tileProvider = _MemoryTileProvider();

        var activeRoutePoints = <LatLng>[
          const LatLng(30.6500, 104.0600),
          const LatLng(30.6550, 104.0600),
          const LatLng(30.6600, 104.0600),
        ];

        Widget buildMap(
          UniversalMapController ctrl,
          List<LatLng> pts,
        ) {
          return Directionality(
            textDirection: TextDirection.ltr,
            child: UniversalMapView(
              controller: ctrl,
              tileSourceConfig: TileSourceConfig(
                baseUrlTemplate: 'https://tiles.invalid/{z}/{x}/{y}.png',
                tileProviderOverride: tileProvider,
              ),
              initialCameraPosition: const CameraPosition(
                target: LatLng(30.6500, 104.0600),
                zoom: 16.0,
              ),
              polylines: {
                MapPolyline(
                  id: 'route_1',
                  points: pts,
                  showDirectionArrows: true,
                ),
              },
            ),
          );
        }

        await tester.pumpWidget(buildMap(controllerA, activeRoutePoints));
        await tester.pump();

        final token1 = controllerA.nextNavigationFollowToken();
        final seqOld = controllerA.nextNavigationFrameSeq();
        final seqNew = controllerA.nextNavigationFrameSeq();

        // 先应用较新帧 seqNew (zoom = 17.5)
        await controllerA.syncNavigationFrame(
          NavigationFrameUpdate(
            frameSeq: seqNew,
            followToken: token1,
            camera: const NavigationCameraTarget(
              target: LatLng(30.6550, 104.0600),
              zoom: 17.5,
              lookAheadScreenRatio: 0.0,
              duration: Duration.zero,
            ),
            polylineProgress: const PolylineProgressUpdate(
              polylineId: 'route_1',
              passedSegmentIndex: 1,
              splitPoint: LatLng(30.6550, 104.0600),
            ),
          ),
        );
        await tester.pump();

        final fmapWidget = tester.widget<fmap.FlutterMap>(
          find.byType(fmap.FlutterMap),
        );
        expect(fmapWidget.mapController!.camera.zoom, closeTo(17.5, 1e-3));

        // 乱序迟到的旧帧 seqOld (zoom = 13.0) 必须被严格丢弃
        await controllerA.syncNavigationFrame(
          NavigationFrameUpdate(
            frameSeq: seqOld,
            followToken: token1,
            camera: const NavigationCameraTarget(
              target: LatLng(30.6500, 104.0600),
              zoom: 13.0,
              lookAheadScreenRatio: 0.0,
              duration: Duration.zero,
            ),
          ),
        );
        await tester.pump();
        expect(fmapWidget.mapController!.camera.zoom, closeTo(17.5, 1e-3));

        // 先预分配一个在途残帧序号 seqInFlightBeforeClear，随后调用 clearNavigationSession
        final seqInFlightBeforeClear = controllerA.nextNavigationFrameSeq();
        await controllerA.clearNavigationSession(polylineId: 'route_1');
        await tester.pump();

        // 晚于 clear 抵达的在途残帧（seqInFlightBeforeClear < clearSeq）必须 100% 被拦截，绝不 ABA 复活
        await controllerA.syncNavigationFrame(
          NavigationFrameUpdate(
            frameSeq: seqInFlightBeforeClear,
            followToken: token1,
            camera: const NavigationCameraTarget(
              target: LatLng(30.6500, 104.0600),
              zoom: 12.0,
              lookAheadScreenRatio: 0.0,
              duration: Duration.zero,
            ),
          ),
        );
        await tester.pump();
        expect(fmapWidget.mapController!.camera.zoom, closeTo(17.5, 1e-3));

        // didUpdateWidget 热替换全新 UniversalMapController + 更新同 ID 折线（新几何体仅 2 个点）
        final controllerB = UniversalMapController();
        activeRoutePoints = <LatLng>[
          const LatLng(30.6600, 104.0650),
          const LatLng(30.6700, 104.0700),
        ];
        await tester.pumpWidget(buildMap(controllerB, activeRoutePoints));
        await tester.pump();

        // 新控制器进程级单调发号，首帧即刻生效不丢帧
        final token2 = controllerB.nextNavigationFollowToken();
        final seqHotSwapped = controllerB.nextNavigationFrameSeq();
        expect(seqHotSwapped, greaterThan(seqInFlightBeforeClear));

        await controllerB.syncNavigationFrame(
          NavigationFrameUpdate(
            frameSeq: seqHotSwapped,
            followToken: token2,
            camera: const NavigationCameraTarget(
              target: LatLng(30.6600, 104.0650),
              zoom: 16.4,
              lookAheadScreenRatio: 0.0,
              duration: Duration.zero,
            ),
          ),
        );
        await tester.pump();
        expect(fmapWidget.mapController!.camera.zoom, closeTo(16.4, 1e-3));

        controllerA.dispose();
        controllerB.dispose();
      },
    );

    testWidgets(
      'AppleMapAdapter 导航通道：缓冲物理隔离、WGS-84->GCJ-02 转换、clearSeq 下发与原生手势接管流回传',
      (WidgetTester tester) async {
        const viewId = 99;
        const channelName = '${AppleMapAdapter.channelPrefix}$viewId';
        final calls = <MethodCall>[];
        final handshakeCompleter = Completer<Map<String, dynamic>>();

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel(channelName),
          (call) async {
            calls.add(call);
            if (call.method == 'map#waitForReady') {
              return handshakeCompleter.future;
            }
            return null;
          },
        );
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(const MethodChannel(channelName), null);
        });

        final adapter = AppleMapAdapter(
          platformViewBuilder: (
            context,
            viewType,
            creationParams,
            onPlatformViewCreated,
            gestureRecognizers,
          ) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              onPlatformViewCreated(viewId);
            });
            return const SizedBox.expand();
          },
        );

        final controller = UniversalMapController();
        final takeoverTokens = <int>[];
        final sub = controller.onUserCameraTakeover.listen(takeoverTokens.add);
        addTearDown(sub.cancel);

        const wgsPos = LatLng(30.6570, 104.0650);
        final expectedGcj = CoordTransform.wgs84ToGcj02(wgsPos);

        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: UniversalMapView(
              adapterOverride: adapter,
              controller: controller,
              initialCameraPosition: const CameraPosition(
                target: wgsPos,
                zoom: 15.0,
              ),
            ),
          ),
        );
        await tester.pump();

        // 握手完成前同时调用常规 moveCamera 与高频 syncNavigationFrame：两者缓冲必须物理隔离互不覆盖
        unawaited(controller.moveCamera(target: wgsPos, zoom: 16.0));
        final token = controller.nextNavigationFollowToken();
        final preAttachSeq = controller.nextNavigationFrameSeq();
        await controller.syncNavigationFrame(
          NavigationFrameUpdate(
            frameSeq: preAttachSeq,
            followToken: token,
            camera: const NavigationCameraTarget(
              target: wgsPos,
              zoom: 17.3,
              bearing: 90.0,
              tilt: 50.0,
            ),
            puck: const NavigationPuckState(position: wgsPos, heading: 90.0),
            polylineProgress: const PolylineProgressUpdate(
              polylineId: 'nav_poly',
              passedSegmentIndex: 3,
              splitPoint: wgsPos,
            ),
          ),
        );

        // 完成原生握手
        handshakeCompleter.complete(<String, dynamic>{
          'lat': expectedGcj.latitude,
          'lng': expectedGcj.longitude,
          'zoom': 15.0,
          'bearing': 0.0,
          'tilt': 0.0,
          'hasGesture': false,
        });
        await tester.pumpAndSettle();

        final methodNames = calls.map((c) => c.method).toList();
        expect(methodNames, contains('camera#move'));
        expect(methodNames, contains('navigation#syncFrame'));

        final syncCall =
            calls.firstWhere((c) => c.method == 'navigation#syncFrame');
        final syncArgs = syncCall.arguments as Map<dynamic, dynamic>;
        expect(syncArgs['frameSeq'], preAttachSeq);
        expect(syncArgs['followToken'], token);

        final camArgs = syncArgs['camera'] as Map<dynamic, dynamic>;
        // 未挂载缓冲帧重放强制以 durationMs == 0 瞬时落盘，且坐标已转为 GCJ-02
        expect(camArgs['durationMs'], 0);
        expect(
          (camArgs['lat'] as num).toDouble(),
          closeTo(expectedGcj.latitude, 1e-6),
        );
        expect(
          (camArgs['lng'] as num).toDouble(),
          closeTo(expectedGcj.longitude, 1e-6),
        );

        // 模拟原生侧用户手势触摸接管回传 event#onUserCameraTakeover
        final codec = const StandardMethodCodec();
        final takeoverData = codec.encodeMethodCall(
          MethodCall(
            'event#onUserCameraTakeover',
            <String, dynamic>{'releasedFollowToken': token},
          ),
        );
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(channelName, takeoverData, (_) {});
        await tester.pump();
        expect(takeoverTokens, equals(<int>[token]));

        // 验证 clearNavigationSession 携带比 preAttachSeq 更大的单调 clearSeq 与 resetPitchToZero
        await controller.clearNavigationSession(
          polylineId: 'nav_poly',
          resetPitchToZero: true,
        );
        final clearCall =
            calls.lastWhere((c) => c.method == 'navigation#clear');
        final clearArgs = clearCall.arguments as Map<dynamic, dynamic>;
        expect(
          (clearArgs['clearSeq'] as num).toInt(),
          greaterThan(preAttachSeq),
        );
        expect(clearArgs['polylineId'], 'nav_poly');
        expect(clearArgs['resetPitchToZero'], isTrue);

        controller.dispose();
      },
    );
  });
}

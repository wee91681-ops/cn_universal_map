import 'dart:async';

import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppleMapAdapter MethodChannel 协议与增量 Diff 测试', () {
    const viewId = 42;
    const channelName = '${AppleMapAdapter.channelPrefix}$viewId';
    late List<MethodCall> outgoingCalls;
    late Map<String, dynamic> capturedCreationParams;
    Future<Map<String, dynamic>?> Function()? waitForReadyOverride;

    setUp(() {
      outgoingCalls = <MethodCall>[];
      capturedCreationParams = <String, dynamic>{};
      waitForReadyOverride = null;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel(channelName),
              (MethodCall call) async {
        outgoingCalls.add(call);
        if (call.method == 'map#waitForReady') {
          if (waitForReadyOverride != null) {
            return waitForReadyOverride!();
          }
          final gcj =
              CoordTransform.wgs84ToGcj02(const LatLng(30.9768, 104.2824));
          return <String, dynamic>{
            'lat': gcj.latitude,
            'lng': gcj.longitude,
            'zoom': 15.0,
            'bearing': 0.0,
            'tilt': 0.0,
            'hasGesture': false,
          };
        }
        if (call.method == 'camera#pointToLatLng') {
          final gcj =
              CoordTransform.wgs84ToGcj02(const LatLng(30.9768, 104.2824));
          return <String, double>{
            'lat': gcj.latitude,
            'lng': gcj.longitude,
          };
        }
        return null;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel(channelName), null);
    });

    AppleMapAdapter createTestableAdapter() {
      return AppleMapAdapter(
        platformViewBuilder: (
          context,
          viewType,
          creationParams,
          onPlatformViewCreated,
          gestureRecognizers,
        ) {
          capturedCreationParams = creationParams;
          return _MockPlatformViewHost(
            viewId: viewId,
            onCreated: onPlatformViewCreated,
          );
        },
      );
    }

    testWidgets(
      '创建参数完成 WGS-84->GCJ-02 转换、onTap 闭包变更不触发通道同步、bytes 图标按 cacheKey 全局仅传一次',
      (WidgetTester tester) async {
        final adapter = createTestableAdapter();
        final controller = UniversalMapController();
        final fakePng = Uint8List.fromList(<int>[137, 80, 78, 71, 1, 2, 3, 4]);
        var tapCount = 0;

        const wgsStart = LatLng(30.9768, 104.2824);
        final expectedGcj = CoordTransform.wgs84ToGcj02(wgsStart);

        Widget buildHost({
          required Set<MapMarker> markers,
          required Set<MapPolyline> polylines,
          bool isDark = false,
          CameraCallback? onCameraMoveEnd,
        }) {
          return Directionality(
            textDirection: TextDirection.ltr,
            child: UniversalMapView(
              adapterOverride: adapter,
              controller: controller,
              initialCameraPosition: const CameraPosition(
                target: wgsStart,
                zoom: 15.0,
              ),
              markers: markers,
              polylines: polylines,
              isDark: isDark,
              onCameraMoveEnd: onCameraMoveEnd,
            ),
          );
        }

        final sharedRoute = <LatLng>[
          const LatLng(30.9768, 104.2824),
          const LatLng(30.9800, 104.2900),
        ];

        CameraPosition? receivedEnd;

        await tester.pumpWidget(
          buildHost(
            markers: {
              MapMarker(
                id: 'm1',
                position: wgsStart,
                icon: MapIcon.bytes(fakePng, cacheKey: 'price_50'),
                onTap: () => tapCount += 1,
              ),
            },
            polylines: {
              MapPolyline(
                id: 'r1',
                points: sharedRoute,
                showDirectionArrows: true,
              ),
            },
            onCameraMoveEnd: (pos) => receivedEnd = pos,
          ),
        );
        await tester.pump();

        // 1. 核验 creationParams 已完成 WGS-84 -> GCJ-02 纠偏，且含首次上传的图标字节
        final initialTarget =
            capturedCreationParams['initialTarget'] as Map<String, dynamic>;
        expect(initialTarget['lat'], closeTo(expectedGcj.latitude, 1e-6));
        expect(initialTarget['lng'], closeTo(expectedGcj.longitude, 1e-6));
        final initialIcons =
            capturedCreationParams['icons'] as Map<String, Uint8List>;
        expect(initialIcons.containsKey('price_50'), isTrue);

        outgoingCalls.clear();

        // 2. 重建时更换全新 onTap 闭包，但渲染属性和 sharedRoute 引用完全不变 -> 严禁触发任何通道同步！
        await tester.pumpWidget(
          buildHost(
            markers: {
              MapMarker(
                id: 'm1',
                position: wgsStart,
                icon: MapIcon.bytes(fakePng, cacheKey: 'price_50'),
                onTap: () => tapCount += 10, // 新闭包！
              ),
            },
            polylines: {
              MapPolyline(
                id: 'r1',
                points: sharedRoute,
                showDirectionArrows: true,
              ),
            },
            onCameraMoveEnd: (pos) => receivedEnd = pos,
          ),
        );
        await tester.pump();

        expect(outgoingCalls, isEmpty);

        // 3. 模拟原生触发 event#onMarkerTap -> 必须命中最新闭包（+10 而非 +1）
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const codec = StandardMethodCodec();
        await messenger.handlePlatformMessage(
          channelName,
          codec.encodeMethodCall(
            const MethodCall('event#onMarkerTap', {'markerId': 'm1'}),
          ),
          (_) {},
        );
        expect(tapCount, equals(10));

        // 4. 新增使用相同 cacheKey ('price_50') 的 m2，并切换 isDark=true
        await tester.pumpWidget(
          buildHost(
            markers: {
              MapMarker(
                id: 'm1',
                position: wgsStart,
                icon: MapIcon.bytes(fakePng, cacheKey: 'price_50'),
                onTap: () => tapCount += 10,
              ),
              MapMarker(
                id: 'm2',
                position: const LatLng(30.9810, 104.2850),
                icon: MapIcon.bytes(fakePng, cacheKey: 'price_50'),
              ),
            },
            polylines: {
              MapPolyline(
                id: 'r1',
                points: sharedRoute,
                showDirectionArrows: true,
              ),
            },
            isDark: true,
            onCameraMoveEnd: (pos) => receivedEnd = pos,
          ),
        );
        await tester.pump();

        final optionsCall = outgoingCalls
            .firstWhere((c) => c.method == 'map#setOptions');
        expect((optionsCall.arguments as Map)['isDark'], isTrue);

        final markerSyncCall =
            outgoingCalls.firstWhere((c) => c.method == 'markers#sync');
        final syncArgs = markerSyncCall.arguments as Map;
        expect((syncArgs['add'] as List).length, equals(1));
        expect(((syncArgs['add'] as List).first as Map)['id'], equals('m2'));
        expect((syncArgs['update'] as List), isEmpty);
        expect((syncArgs['removeIds'] as List), isEmpty);
        // 同一 cacheKey 已上传过，绝不重复传输 bytes
        expect(syncArgs.containsKey('icons'), isFalse);

        // 5. 模拟原生回调 event#onCameraMoveEnd（GCJ-02 + hasGesture=true），验证还原回 WGS-84
        await messenger.handlePlatformMessage(
          channelName,
          codec.encodeMethodCall(
            MethodCall('event#onCameraMoveEnd', {
              'lat': expectedGcj.latitude,
              'lng': expectedGcj.longitude,
              'zoom': 16.2,
              'bearing': 12.5,
              'hasGesture': true,
            }),
          ),
          (_) {},
        );
        expect(receivedEnd, isNotNull);
        expect(receivedEnd!.hasGesture, isTrue);
        expect(receivedEnd!.target.latitude, closeTo(wgsStart.latitude, 1e-6));
        expect(
          receivedEnd!.target.longitude,
          closeTo(wgsStart.longitude, 1e-6),
        );
        expect(receivedEnd!.zoom, closeTo(16.2, 1e-6));

        // 6. 验证 pointToLatLng 还原为 WGS-84
        final picked = await controller.pointToLatLng(const Offset(100, 150));
        expect(picked, isNotNull);
        expect(picked!.latitude, closeTo(wgsStart.latitude, 1e-6));
        expect(picked.longitude, closeTo(wgsStart.longitude, 1e-6));

        // 7. 卸载视图触发 map#dispose
        outgoingCalls.clear();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(outgoingCalls.any((c) => c.method == 'map#dispose'), isTrue);

        controller.dispose();
      },
    );

    testWidgets(
      'initialBearing 下发与 polylines / circles / polygons 单帧原子增量同步顺序验证',
      (WidgetTester tester) async {
        final adapter = createTestableAdapter();
        const center = LatLng(30.6586, 104.0648);

        Widget buildScene({
          required Set<MapPolyline> polylines,
          required Set<MapCircle> circles,
          required Set<MapPolygon> polygons,
        }) {
          return Directionality(
            textDirection: TextDirection.ltr,
            child: UniversalMapView(
              adapterOverride: adapter,
              initialCameraPosition: const CameraPosition(
                target: center,
                zoom: 14.0,
                bearing: 45.0,
              ),
              polylines: polylines,
              circles: circles,
              polygons: polygons,
            ),
          );
        }

        await tester.pumpWidget(
          buildScene(
            polylines: const {
              MapPolyline(
                id: 'line_1',
                points: [LatLng(30.65, 104.05), LatLng(30.66, 104.06)],
                width: 4.0,
              ),
            },
            circles: const {
              MapCircle(id: 'circle_1', center: center, radiusMeters: 500),
            },
            polygons: const {
              MapPolygon(
                id: 'poly_1',
                points: [
                  LatLng(30.65, 104.05),
                  LatLng(30.66, 104.06),
                  LatLng(30.65, 104.07),
                ],
              ),
            },
          ),
        );
        await tester.pump();

        expect(capturedCreationParams['initialBearing'], equals(45.0));
        expect((capturedCreationParams['polylines'] as List).length, equals(1));
        expect((capturedCreationParams['circles'] as List).length, equals(1));
        expect((capturedCreationParams['polygons'] as List).length, equals(1));

        outgoingCalls.clear();

        // 同帧内同时修改折线宽度、删除圆形围栏、新增第二个多边形 -> 必须按确定性顺序原子投递
        await tester.pumpWidget(
          buildScene(
            polylines: const {
              MapPolyline(
                id: 'line_1',
                points: [LatLng(30.65, 104.05), LatLng(30.66, 104.06)],
                width: 7.0,
              ),
            },
            circles: const {},
            polygons: const {
              MapPolygon(
                id: 'poly_1',
                points: [
                  LatLng(30.65, 104.05),
                  LatLng(30.66, 104.06),
                  LatLng(30.65, 104.07),
                ],
              ),
              MapPolygon(
                id: 'poly_2',
                points: [
                  LatLng(30.67, 104.05),
                  LatLng(30.68, 104.06),
                  LatLng(30.67, 104.07),
                ],
              ),
            },
          ),
        );
        await tester.pump();

        expect(
          outgoingCalls.map((c) => c.method).toList(),
          equals(['polylines#sync', 'circles#sync', 'polygons#sync']),
        );

        final lineArgs = outgoingCalls[0].arguments as Map;
        expect((lineArgs['update'] as List).length, equals(1));

        final circleArgs = outgoingCalls[1].arguments as Map;
        expect(circleArgs['removeIds'], equals(['circle_1']));

        final polyArgs = outgoingCalls[2].arguments as Map;
        expect((polyArgs['add'] as List).length, equals(1));
        expect(((polyArgs['add'] as List).first as Map)['id'], equals('poly_2'));
      },
    );

    testWidgets(
      'event#onClusterTap 回调正确透传聚合内成员 markerIds',
      (WidgetTester tester) async {
        final adapter = createTestableAdapter();
        List<String>? receivedClusterIds;

        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: UniversalMapView(
              adapterOverride: adapter,
              initialCameraPosition: const CameraPosition(
                target: LatLng(30.6586, 104.0648),
                zoom: 16.5,
              ),
              onClusterTap: (ids) => receivedClusterIds = ids,
            ),
          ),
        );
        await tester.pump();

        const codec = StandardMethodCodec();
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        await messenger.handlePlatformMessage(
          channelName,
          codec.encodeMethodCall(
            const MethodCall('event#onClusterTap', {
              'markerIds': ['hall_bubble_101', 'hall_bubble_102'],
            }),
          ),
          (_) {},
        );

        expect(
          receivedClusterIds,
          equals(['hall_bubble_101', 'hall_bubble_102']),
        );
      },
    );

    testWidgets(
      'map#waitForReady 握手完成前抑制早期事件并缓冲 options/图层/相机指令，就绪瞬间 5 路原子补齐并精确触发一次 onMapReady',
      (WidgetTester tester) async {
        final adapter = createTestableAdapter();
        final controller = UniversalMapController();
        final readyCompleter = Completer<Map<String, dynamic>?>();
        waitForReadyOverride = () => readyCompleter.future;

        var readyCount = 0;
        CameraPosition? receivedEnd;
        const wgsInitial = LatLng(30.9768, 104.2824);
        const wgsMoved = LatLng(30.6586, 104.0648);

        Widget buildHost({
          bool isDark = false,
          double attributionBottomInset = 120.0,
          Set<MapMarker> markers = const {},
        }) {
          return Directionality(
            textDirection: TextDirection.ltr,
            child: UniversalMapView(
              adapterOverride: adapter,
              controller: controller,
              initialCameraPosition: const CameraPosition(
                target: wgsInitial,
                zoom: 14.5,
              ),
              isDark: isDark,
              attributionBottomInset: attributionBottomInset,
              markers: markers,
              onMapReady: () => readyCount += 1,
              onCameraMoveEnd: (pos) => receivedEnd = pos,
            ),
          );
        }

        await tester.pumpWidget(buildHost());
        await tester.pump();

        // 1. 已发起 map#waitForReady，但原生尚未完成首次有效布局 -> onMapReady 绝不提前触发
        expect(
          outgoingCalls.map((c) => c.method).toList(),
          equals(['map#waitForReady']),
        );
        expect(readyCount, equals(0));
        expect(controller.isAttached, isFalse);

        // 2. 握手完成前若原生异常发来早期相机事件（如退化视口 zoom=3.5），必须被适配器严格拦截
        const codec = StandardMethodCodec();
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        await messenger.handlePlatformMessage(
          channelName,
          codec.encodeMethodCall(
            const MethodCall('event#onCameraMoveEnd', {
              'lat': 35.0,
              'lng': 105.0,
              'zoom': 3.5,
              'hasGesture': false,
            }),
          ),
          (_) {},
        );
        expect(receivedEnd, isNull);

        // 3. 握手等待期间发生 options 更新（isDark + attributionBottomInset）、新增标点与 controller.moveCamera
        outgoingCalls.clear();
        final moveFuture = controller.moveCamera(
          target: wgsMoved,
          zoom: 15.0,
          animated: false,
        );
        await tester.pumpWidget(
          buildHost(
            isDark: true,
            attributionBottomInset: 240.0,
            markers: const {
              MapMarker(id: 'pending_m1', position: wgsMoved),
            },
          ),
        );
        await tester.pump();

        // 等待期间严禁越过握手提前发送同步指令
        expect(outgoingCalls, isEmpty);
        expect(readyCount, equals(0));

        // 4. 原生完成真实尺寸挂载并兑现握手
        final gcjInitial = CoordTransform.wgs84ToGcj02(wgsInitial);
        readyCompleter.complete(<String, dynamic>{
          'lat': gcjInitial.latitude,
          'lng': gcjInitial.longitude,
          'zoom': 14.5,
          'bearing': 0.0,
          'tilt': 0.0,
          'hasGesture': false,
        });
        await tester.pumpAndSettle();
        await moveFuture;

        // 5. 验证 options + 图层 + 排队相机指令按确定性顺序全量送达，且 onMapReady 精确触发 1 次
        expect(readyCount, equals(1));
        expect(controller.isAttached, isTrue);
        expect(
          outgoingCalls.map((c) => c.method).toList(),
          equals(['map#setOptions', 'markers#sync', 'camera#move']),
        );

        final optArgs = outgoingCalls[0].arguments as Map;
        expect(optArgs['isDark'], isTrue);
        expect(optArgs['attributionBottomInset'], equals(240.0));

        final markerArgs = outgoingCalls[1].arguments as Map;
        expect((markerArgs['add'] as List).length, equals(1));

        final moveArgs = outgoingCalls[2].arguments as Map;
        final expectedMovedGcj = CoordTransform.wgs84ToGcj02(wgsMoved);
        expect(moveArgs['lat'], closeTo(expectedMovedGcj.latitude, 1e-6));
        expect(moveArgs['lng'], closeTo(expectedMovedGcj.longitude, 1e-6));
        expect(moveArgs['animated'], isFalse);

        controller.dispose();
      },
    );

    testWidgets(
      '原生尚未完成首次布局前提前卸载视图（握手返回 null），不误触发 onMapReady 且安全释放资源',
      (WidgetTester tester) async {
        final adapter = createTestableAdapter();
        final readyCompleter = Completer<Map<String, dynamic>?>();
        waitForReadyOverride = () => readyCompleter.future;

        var readyCount = 0;
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: UniversalMapView(
              adapterOverride: adapter,
              initialCameraPosition: const CameraPosition(
                target: LatLng(30.9768, 104.2824),
                zoom: 15.0,
              ),
              onMapReady: () => readyCount += 1,
            ),
          ),
        );
        await tester.pump();
        expect(readyCount, equals(0));

        // 页面快进快出立即卸载，原生 dispose 兑现 null
        await tester.pumpWidget(const SizedBox.shrink());
        readyCompleter.complete(null);
        await tester.pumpAndSettle();

        expect(readyCount, equals(0));
        expect(outgoingCalls.any((c) => c.method == 'map#dispose'), isTrue);
      },
    );
  });
}

class _MockPlatformViewHost extends StatefulWidget {
  final int viewId;
  final PlatformViewCreatedCallback onCreated;

  const _MockPlatformViewHost({
    required this.viewId,
    required this.onCreated,
  });

  @override
  State<_MockPlatformViewHost> createState() => _MockPlatformViewHostState();
}

class _MockPlatformViewHostState extends State<_MockPlatformViewHost> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.onCreated(widget.viewId);
    });
  }

  @override
  Widget build(BuildContext context) {
    return const SizedBox.expand();
  }
}

import 'dart:async';
import 'dart:typed_data';

import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_map/flutter_map.dart' as fmap;
import 'package:flutter_test/flutter_test.dart';

/// 1x1 透明 PNG，避免 Widget 测试发起真实网络瓦片请求。
final Uint8List _transparentPng = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

class _MemoryTestTileProvider extends fmap.TileProvider {
  int disposeCallCount = 0;

  @override
  ImageProvider getImage(
    fmap.TileCoordinates coordinates,
    fmap.TileLayer options,
  ) {
    return MemoryImage(_transparentPng);
  }

  @override
  void dispose() {
    disposeCallCount++;
    super.dispose();
  }
}

class _HangingCacheManager implements BaseCacheManager {
  @override
  Future<Never> getSingleFile(
    String url, {
    String? key,
    Map<String, String>? headers,
  }) =>
      Completer<Never>().future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  tearDown(CnUniversalMap.resetForTesting);

  group('MapMarker 锚点转换、隐私门面、动态气泡与 TileMapAdapter 集成测试', () {
    test('anchorToFlutterMapAlignment 符号严格对齐底部针尖与中心点', () {
      expect(
        MapMarker.anchorToFlutterMapAlignment(const Offset(0.5, 1.0)),
        equals(Alignment.topCenter),
      );
      expect(
        MapMarker.anchorToFlutterMapAlignment(const Offset(0.5, 0.5)),
        equals(Alignment.center),
      );
      expect(
        MapMarker.anchorToFlutterMapAlignment(const Offset(0.0, 0.0)),
        equals(Alignment.bottomRight),
      );
    });

    test('MapSDKFactory 在测试环境自动走纯 Dart TileMapAdapter，且支持 tileOnly 降级', () {
      final inTestAdapter = MapSDKFactory.create(
        platformOverride: TargetPlatform.iOS,
      );
      expect(inTestAdapter, isA<TileMapAdapter>());

      final iosProdAdapter = MapSDKFactory.create(
        platformOverride: TargetPlatform.iOS,
        isTestOverride: false,
      );
      expect(iosProdAdapter, isA<AppleMapAdapter>());

      final iosFallbackAdapter = MapSDKFactory.create(
        enginePreference: MapEnginePreference.tileOnly,
        platformOverride: TargetPlatform.iOS,
        isTestOverride: false,
      );
      expect(iosFallbackAdapter, isA<TileMapAdapter>());
    });

    test('CnUniversalMap 全局隐私合规门面状态流转正确', () async {
      expect(CnUniversalMap.isPrivacyAgreed, isFalse);
      await CnUniversalMap.setPrivacyAgreed(isShow: true, isAgreed: false);
      expect(CnUniversalMap.isPrivacyShown, isTrue);
      expect(CnUniversalMap.isPrivacyAgreed, isFalse);

      await CnUniversalMap.setPrivacyAgreed(isShow: true, isAgreed: true);
      expect(CnUniversalMap.isPrivacyAgreed, isTrue);
    });

    testWidgets('UniversalMapView 在无原生环境下渲染瓦片层、深色滤镜、箭头折线、围栏与内置蓝点',
        (WidgetTester tester) async {
      final controller = UniversalMapController();
      var readyCalled = false;
      final spyProvider = _MemoryTestTileProvider();

      final tileConfigWithoutSat = TileSourceConfig(
        baseUrlTemplate: 'https://tiles.example.com/{z}/{x}/{y}.png',
        annotationUrlTemplate: 'https://anno.example.com/{z}/{x}/{y}.png',
        coordSystem: TileCoordSystem.wgs84,
        tileProviderOverride: spyProvider,
      );

      final tileConfig = TileSourceConfig(
        baseUrlTemplate: 'https://tiles.example.com/{z}/{x}/{y}.png',
        annotationUrlTemplate: 'https://anno.example.com/{z}/{x}/{y}.png',
        satelliteUrlTemplate: 'https://sat.example.com/{z}/{x}/{y}.png',
        coordSystem: TileCoordSystem.wgs84,
        tileProviderOverride: spyProvider,
      );

      // 先挂载无卫星源配置，验证 onMapReady 首帧触发且 supportsSatellite 为 false
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 390,
            height: 844,
            child: UniversalMapView(
              controller: controller,
              tileSourceConfig: tileConfigWithoutSat,
              initialCameraPosition: const CameraPosition(
                target: LatLng(30.6586, 104.0648),
                zoom: 14.0,
              ),
              onMapReady: () => readyCalled = true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(readyCalled, isTrue);
      expect(controller.capabilities.supportsSatellite, isFalse);

      // 热更新为带卫星源与双图层（底图+注记）配置，验证 supportsSatellite 动态变为 true
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 390,
            height: 844,
            child: UniversalMapView(
              controller: controller,
              tileSourceConfig: tileConfig,
              initialCameraPosition: const CameraPosition(
                target: LatLng(30.6586, 104.0648),
                zoom: 14.0,
              ),
              isDark: true,
              myLocationEnabled: true,
              myLocationOverride: const LatLng(30.6586, 104.0648),
              markers: const {
                MapMarker(
                  id: 'start',
                  position: LatLng(30.6600, 104.0620),
                ),
              },
              polylines: const {
                MapPolyline(
                  id: 'route',
                  points: [
                    LatLng(30.6600, 104.0620),
                    LatLng(30.6550, 104.0700),
                  ],
                  showDirectionArrows: true,
                ),
              },
              circles: const {
                MapCircle(
                  id: 'c1',
                  center: LatLng(30.6586, 104.0648),
                  radiusMeters: 300,
                ),
              },
              polygons: const {
                MapPolygon(
                  id: 'p1',
                  points: [
                    LatLng(30.66, 104.06),
                    LatLng(30.66, 104.07),
                    LatLng(30.65, 104.07),
                  ],
                ),
              },
              onMapReady: () => readyCalled = true,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(readyCalled, isTrue);
      expect(controller.isAttached, isTrue);
      expect(controller.capabilities.engineName, equals('flutter_map_tile'));
      expect(controller.capabilities.supportsSatellite, isTrue);
      expect(find.byType(fmap.FlutterMap), findsOneWidget);
      // 底图 + 注记层双层深色滤镜
      expect(find.byType(ColorFiltered), findsNWidgets(2));

      CameraPosition? lastProgrammaticEnd;
      var moveEndCount = 0;

      // 响应式切换至卫星图层 + 浅色模式，并验证编程式移图补发 onCameraMoveEnd(hasGesture: false)
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 390,
            height: 844,
            child: UniversalMapView(
              controller: controller,
              tileSourceConfig: tileConfig,
              initialCameraPosition: const CameraPosition(
                target: LatLng(30.6586, 104.0648),
                zoom: 14.0,
              ),
              isDark: false,
              mapStyle: MapStyle.satellite,
              onCameraMoveEnd: (pos) {
                moveEndCount++;
                lastProgrammaticEnd = pos;
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(ColorFiltered), findsNothing);
      // 经历配置切换 + 标准/卫星图层切换后，外部注入的 spyProvider 绝不能被 TileLayer.dispose() 误关！
      expect(spyProvider.disposeCallCount, equals(0));

      await controller.moveCamera(
        target: const LatLng(30.6620, 104.0680),
        zoom: 15.0,
        topOverlayHeight: 80,
        bottomOverlayHeight: 300,
      );
      // 动画飞行途中（100ms < 260ms）尚未触发终态 onCameraMoveEnd
      await tester.pump(const Duration(milliseconds: 100));
      expect(moveEndCount, equals(0));
      // 动画自然走完（260ms）后精确派发 1 次 onCameraMoveEnd(hasGesture: false)
      await tester.pumpAndSettle();
      expect(moveEndCount, equals(1));
      expect(lastProgrammaticEnd, isNotNull);
      expect(lastProgrammaticEnd!.hasGesture, isFalse);

      await controller.resetNorth();
      await tester.pumpAndSettle();
      expect(moveEndCount, equals(2));

      controller.dispose();
    });

    testWidgets(
      'TileMapAdapter animated:false 瞬时落盘、新指令打断不发旧 MoveEnd、飞行途中卸载不触发 active Ticker 异常',
      (WidgetTester tester) async {
        final controller = UniversalMapController();
        final spyProvider = _MemoryTestTileProvider();
        final tileConfig = TileSourceConfig(
          baseUrlTemplate: 'https://tiles.example.com/{z}/{x}/{y}.png',
          coordSystem: TileCoordSystem.wgs84,
          tileProviderOverride: spyProvider,
        );

        final settledPositions = <CameraPosition>[];

        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: SizedBox(
              width: 390,
              height: 844,
              child: UniversalMapView(
                controller: controller,
                tileSourceConfig: tileConfig,
                initialCameraPosition: const CameraPosition(
                  target: LatLng(30.6500, 104.0600),
                  zoom: 14.0,
                ),
                onCameraMoveEnd: settledPositions.add,
              ),
            ),
          ),
        );
        await tester.pump();

        // 1. animated: false 必须瞬时落盘，无需等待 260ms
        await controller.moveCamera(
          target: const LatLng(30.6600, 104.0700),
          zoom: 15.0,
          animated: false,
        );
        await tester.pump();
        expect(settledPositions.length, equals(1));
        expect(settledPositions.last.target.latitude, closeTo(30.6600, 1e-4));
        expect(settledPositions.last.zoom, closeTo(15.0, 1e-4));

        // 2. 启动第一段 animated:true 飞往 A，100ms 中途被第二段飞往 B 打断 -> 绝不派发 A 的停稳事件
        settledPositions.clear();
        await controller.moveCamera(
          target: const LatLng(30.7000, 104.1000),
          zoom: 16.0,
          animated: true,
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(settledPositions, isEmpty);

        await controller.moveCamera(
          target: const LatLng(30.6200, 104.0300),
          zoom: 13.5,
          animated: true,
        );
        await tester.pumpAndSettle();
        expect(settledPositions.length, equals(1));
        expect(settledPositions.single.target.latitude, closeTo(30.6200, 1e-4));
        expect(settledPositions.single.zoom, closeTo(13.5, 1e-4));

        // 3. 动画飞行至半途（120ms）直接销毁组件 -> 必须先 stop 再释放 Ticker，零异常且零残留回调
        settledPositions.clear();
        await controller.moveCamera(
          target: const LatLng(30.8000, 104.2000),
          zoom: 15.5,
          animated: true,
        );
        await tester.pump(const Duration(milliseconds: 120));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        expect(settledPositions, isEmpty);

        controller.dispose();
      },
    );

    testWidgets('MarkerIconGenerator 生成有效 PNG 字节并命中 LRU 缓存',
        (WidgetTester tester) async {
      await tester.runAsync(() async {
        final generator = MarkerIconGenerator(maxEntries: 2);
        final first = await generator.createTextBubble(text: '¥88');
        expect(first.icon.isBytes, isTrue);
        expect(first.icon.bytes, isNotNull);
        expect(first.icon.bytes!.length, greaterThan(32));
        expect(first.logicalSize.width, greaterThan(20));

        final second = await generator.createTextBubble(text: '¥88');
        expect(identical(first.icon.bytes, second.icon.bytes), isTrue);
        expect(generator.cacheLength, equals(1));

        await generator.createTextBubble(text: '¥99');
        await generator.createTextBubble(text: '¥128');
        expect(generator.cacheLength, equals(2));
      });
    });

    testWidgets('MarkerIconGenerator padding 维度签名独立且并发请求单飞去重',
        (WidgetTester tester) async {
      await tester.runAsync(() async {
        final generator = MarkerIconGenerator(maxEntries: 8);
        const compact = MarkerBubbleStyle(
          padding: EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        );
        const spacious = MarkerBubbleStyle(
          padding: EdgeInsets.symmetric(horizontal: 20, vertical: 10),
        );

        final a = await generator.createTextBubble(text: '¥66', style: compact);
        final b =
            await generator.createTextBubble(text: '¥66', style: spacious);
        expect(a.icon.cacheKey, isNot(equals(b.icon.cacheKey)));
        expect(b.logicalSize.width, greaterThan(a.logicalSize.width));
        expect(b.logicalSize.height, greaterThan(a.logicalSize.height));

        final concurrent = await Future.wait([
          generator.createTextBubble(text: '并发', style: compact),
          generator.createTextBubble(text: '并发', style: compact),
          generator.createTextBubble(text: '并发', style: compact),
        ]);
        expect(
          identical(concurrent[0].icon.bytes, concurrent[1].icon.bytes),
          isTrue,
        );
        expect(
          identical(concurrent[1].icon.bytes, concurrent[2].icon.bytes),
          isTrue,
        );
      });
    });

    testWidgets('CachedTileProvider 取消加载时静默返回透明占位且驱逐 ImageCache',
        (WidgetTester tester) async {
      await tester.runAsync(() async {
        final tileProvider = CachedTileProvider(
          cacheManager: _HangingCacheManager(),
        );
        final cancelCompleter = Completer<void>();
        final imageProvider = tileProvider.getImageWithCancelLoadingSupport(
          const fmap.TileCoordinates(1, 2, 3),
          fmap.TileLayer(
            urlTemplate: 'https://tiles.example.com/{z}/{x}/{y}.png',
          ),
          cancelCompleter.future,
        );

        final resolved = Completer<ImageInfo>();
        Object? caughtError;
        final stream = imageProvider.resolve(ImageConfiguration.empty);
        late final ImageStreamListener listener;
        listener = ImageStreamListener(
          (ImageInfo info, bool _) {
            if (!resolved.isCompleted) resolved.complete(info);
          },
          onError: (Object error, StackTrace? _) {
            caughtError = error;
            if (!resolved.isCompleted) resolved.completeError(error);
          },
        );
        stream.addListener(listener);

        cancelCompleter.complete();
        final info = await resolved.future.timeout(const Duration(seconds: 5));
        stream.removeListener(listener);
        info.dispose();

        await Future<void>.delayed(Duration.zero);
        expect(caughtError, isNull);
        expect(
          PaintingBinding.instance.imageCache.containsKey(imageProvider),
          isFalse,
        );
      });
    });

    testWidgets(
      'TileMapAdapter 窗口尺寸变化触发 onCameraMoveEnd 且矮窗 fitBounds 钳制 padding 不丢失终点',
      (WidgetTester tester) async {
        final controller = UniversalMapController();
        final spyProvider = _MemoryTestTileProvider();
        final tileConfig = TileSourceConfig(
          baseUrlTemplate: 'https://tiles.example.com/{z}/{x}/{y}.png',
          coordSystem: TileCoordSystem.wgs84,
          tileProviderOverride: spyProvider,
        );

        final moveEvents = <CameraPosition>[];
        final moveEndEvents = <CameraPosition>[];

        Widget buildSized(double width, double height) {
          return Directionality(
            textDirection: TextDirection.ltr,
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                height: height,
                child: UniversalMapView(
                  controller: controller,
                  tileSourceConfig: tileConfig,
                  initialCameraPosition: const CameraPosition(
                    target: LatLng(30.6500, 104.0600),
                    zoom: 14.0,
                  ),
                  onCameraMove: moveEvents.add,
                  onCameraMoveEnd: moveEndEvents.add,
                ),
              ),
            ),
          );
        }

        await tester.pumpWidget(buildSized(390, 844));
        await tester.pump();
        moveEvents.clear();
        moveEndEvents.clear();

        // 1. 窗口尺寸缩小时必须收到非手势的 onCameraMove 与 onCameraMoveEnd
        await tester.pumpWidget(buildSized(180, 110));
        await tester.pump();
        expect(moveEvents, isNotEmpty);
        expect(moveEndEvents, isNotEmpty);
        expect(moveEndEvents.last.hasGesture, isFalse);

        // 2. 在矮窗口 (180x110) 传入超过视口高度的 padding (top=80, bottom=80)，
        // 钳制逻辑应避免异常退化为只看起点，中心应落在起终点之间
        moveEndEvents.clear();
        const start = LatLng(30.6000, 104.0000);
        const end = LatLng(30.7000, 104.1000);
        await controller.fitBounds(
          points: const [start, end],
          padding: const EdgeInsets.all(80),
          maxZoom: 16.0,
          animated: false,
        );
        await tester.pump();
        expect(moveEndEvents, isNotEmpty);
        final center = moveEndEvents.last.target;
        expect(center.latitude, greaterThan(30.62));
        expect(center.latitude, lessThan(30.68));
        expect(center.longitude, greaterThan(104.02));
        expect(center.longitude, lessThan(104.08));

        controller.dispose();
      },
    );

    testWidgets(
      '_ClusteredMarkerLayer 严格保留 zIndex 升序：非聚合高优先级选中标点始终绘制在聚合组普通标点之上',
      (WidgetTester tester) async {
        final controller = UniversalMapController();
        final spyProvider = _MemoryTestTileProvider();
        final tileConfig = TileSourceConfig(
          baseUrlTemplate: 'https://tiles.example.com/{z}/{x}/{y}.png',
          coordSystem: TileCoordSystem.wgs84,
          tileProviderOverride: spyProvider,
        );

        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: SizedBox(
              width: 390,
              height: 844,
              child: UniversalMapView(
                controller: controller,
                tileSourceConfig: tileConfig,
                initialCameraPosition: const CameraPosition(
                  target: LatLng(30.6500, 104.0600),
                  zoom: 15.0,
                ),
                markers: <MapMarker>{
                  const MapMarker(
                    id: 'selected_top',
                    position: LatLng(30.6500, 104.0600),
                    zIndex: 30,
                    clusterGroupId: null,
                    child: Text('SELECTED'),
                  ),
                  const MapMarker(
                    id: 'normal_clustered_1',
                    position: LatLng(30.6520, 104.0600),
                    zIndex: 10,
                    clusterGroupId: 'bubbles',
                    child: Text('NORMAL_1'),
                  ),
                  const MapMarker(
                    id: 'normal_clustered_2',
                    position: LatLng(30.6480, 104.0620),
                    zIndex: 10,
                    clusterGroupId: 'bubbles',
                    child: Text('NORMAL_2'),
                  ),
                  const MapMarker(
                    id: 'fresh_mid',
                    position: LatLng(30.6510, 104.0610),
                    zIndex: 20,
                    clusterGroupId: null,
                    child: Text('FRESH'),
                  ),
                },
              ),
            ),
          ),
        );
        await tester.pump();

        final layer = tester.widget<fmap.MarkerLayer>(
          find.byType(fmap.MarkerLayer),
        );
        expect(layer.markers.length, equals(4));

        // 校验 flutter_map MarkerLayer 绘制顺序（靠后者在最顶层）：
        // 普通聚合组标点 (zIndex=10) -> 新单标点 (zIndex=20) -> 选中标点 (zIndex=30)
        String labelOf(fmap.Marker m) {
          final gd = m.child as GestureDetector;
          final text = gd.child as Text;
          return text.data ?? '';
        }

        final labels = layer.markers.map(labelOf).toList();
        expect(labels.sublist(0, 2), containsAll(<String>['NORMAL_1', 'NORMAL_2']));
        expect(labels[2], equals('FRESH'));
        expect(labels[3], equals('SELECTED'));

        controller.dispose();
      },
    );
  });
}

import 'package:cn_universal_map/cn_universal_map.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  runApp(const CnUniversalMapExampleApp());
}

class CnUniversalMapExampleApp extends StatefulWidget {
  const CnUniversalMapExampleApp({super.key});

  @override
  State<CnUniversalMapExampleApp> createState() =>
      _CnUniversalMapExampleAppState();
}

class _CnUniversalMapExampleAppState extends State<CnUniversalMapExampleApp> {
  bool _isDark = false;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'cn_universal_map 验证台',
      themeMode: _isDark ? ThemeMode.dark : ThemeMode.light,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF1677FF),
        useMaterial3: true,
        brightness: Brightness.light,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: const Color(0xFF1677FF),
        useMaterial3: true,
        brightness: Brightness.dark,
      ),
      home: MapVerificationPage(
        isDark: _isDark,
        onToggleDark: () => setState(() => _isDark = !_isDark),
      ),
    );
  }
}

class MapVerificationPage extends StatefulWidget {
  final bool isDark;
  final VoidCallback onToggleDark;

  const MapVerificationPage({
    super.key,
    required this.isDark,
    required this.onToggleDark,
  });

  @override
  State<MapVerificationPage> createState() => _MapVerificationPageState();
}

class _MapVerificationPageState extends State<MapVerificationPage> {
  static const LatLng _chengduCenter = LatLng(30.6586, 104.0648);
  static const LatLng _pickupPoint = LatLng(30.6635, 104.0580);
  static const LatLng _dropoffPoint = LatLng(30.6512, 104.0765);

  static const double _minSheetExtent = 0.26;
  static const double _initialSheetExtent = 0.34;
  static const double _maxSheetExtent = 0.64;

  final UniversalMapController _controller = UniversalMapController();
  final DraggableScrollableController _sheetController =
      DraggableScrollableController();
  final MarkerIconGenerator _iconGenerator = MarkerIconGenerator();

  bool _showTraffic = false;
  bool _tileOnly = false;
  double _sheetExtent = _initialSheetExtent;
  MapStyle _mapStyle = MapStyle.standard;
  MapIcon? _priceBubbleIcon;
  Size _priceBubbleSize = const Size(68, 34);
  String _statusText = '等待地图就绪...';

  @override
  void initState() {
    super.initState();
    _prepareDynamicBubble();
  }

  Future<void> _prepareDynamicBubble() async {
    final generated = await _iconGenerator.createTextBubble(
      text: '¥68',
      style: const MarkerBubbleStyle(backgroundColor: Color(0xFFFF6A00)),
    );
    if (!mounted) return;
    setState(() {
      _priceBubbleIcon = generated.icon;
      _priceBubbleSize = generated.logicalSize;
    });
  }

  @override
  void dispose() {
    _sheetController.dispose();
    _controller.dispose();
    super.dispose();
  }

  Set<MapMarker> _buildMarkers() {
    return <MapMarker>{
      MapMarker(
        id: 'pickup',
        position: _pickupPoint,
        title: '起点',
        color: const Color(0xFF00B578),
        icon: _priceBubbleIcon,
        width: _priceBubbleIcon != null ? _priceBubbleSize.width : 36,
        height: _priceBubbleIcon != null ? _priceBubbleSize.height : 45,
        onTap: () => setState(() => _statusText = '点击标点：起点（¥68 气泡）'),
      ),
      MapMarker(
        id: 'dropoff',
        position: _dropoffPoint,
        title: '终点',
        color: const Color(0xFFFF3B30),
        type: MarkerType.flag,
        onTap: () => setState(() => _statusText = '点击标点：终点'),
      ),
    };
  }

  Set<MapPolyline> _buildPolylines() {
    return const <MapPolyline>{
      MapPolyline(
        id: 'demo_route',
        points: <LatLng>[
          _pickupPoint,
          LatLng(30.6610, 104.0630),
          LatLng(30.6560, 104.0700),
          _dropoffPoint,
        ],
        color: Color(0xFF1677FF),
        width: 5.0,
        showDirectionArrows: true,
      ),
    };
  }

  Set<MapCircle> _buildCircles() {
    return const <MapCircle>{
      MapCircle(
        id: 'service_fence',
        center: _chengduCenter,
        radiusMeters: 600,
      ),
    };
  }

  @override
  Widget build(BuildContext context) {
    final caps = _controller.capabilities;
    final cs = Theme.of(context).colorScheme;
    final padding = MediaQuery.paddingOf(context);
    final screenHeight = MediaQuery.sizeOf(context).height;

    final overlayStyle = SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      // Android：暗底配浅色图标，浅底配深色图标
      statusBarIconBrightness:
          widget.isDark ? Brightness.light : Brightness.dark,
      systemNavigationBarIconBrightness:
          widget.isDark ? Brightness.light : Brightness.dark,
      // iOS：语义为背景明暗（dark 背景自动渲染白色状态栏文字，light 背景渲染黑色文字）
      statusBarBrightness: widget.isDark ? Brightness.dark : Brightness.light,
    );

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: Scaffold(
        body: Stack(
        children: [
          Positioned.fill(
            child: UniversalMapView(
              controller: _controller,
              initialCameraPosition: const CameraPosition(
                target: _chengduCenter,
                zoom: 14.5,
              ),
              markers: _buildMarkers(),
              polylines: _buildPolylines(),
              circles: _buildCircles(),
              myLocationEnabled: true,
              myLocationOverride: _chengduCenter,
              isDark: widget.isDark,
              showTraffic: _showTraffic,
              mapStyle: _mapStyle,
              enginePreference: _tileOnly
                  ? MapEnginePreference.tileOnly
                  : MapEnginePreference.auto,
              onMapReady: () {
                if (!mounted) return;
                setState(() {
                  _statusText = '引擎就绪 · ${_controller.capabilities.engineName}';
                });
              },
              onCameraMoveEnd: (pos) {
                if (!mounted) return;
                setState(() {
                  _statusText =
                      '${pos.hasGesture ? "手势停稳" : "镜头到位"} · '
                      '${pos.target.latitude.toStringAsFixed(4)}, '
                      '${pos.target.longitude.toStringAsFixed(4)} '
                      'Z${pos.zoom.toStringAsFixed(1)}';
                });
              },
              onTap: (latLng) {
                if (!mounted) return;
                setState(() {
                  _statusText =
                      '点击坐标 · ${latLng.latitude.toStringAsFixed(5)}, '
                      '${latLng.longitude.toStringAsFixed(5)}';
                });
              },
            ),
          ),

          // 顶部开放式安全区状态胶囊（严避灵动岛/状态栏/横屏刘海，单行防截断）
          Positioned(
            top: padding.top + 10,
            left: 16 + padding.left,
            right: 72 + padding.right,
            child: Container(
              constraints: const BoxConstraints(minHeight: 44),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: cs.surface.withValues(alpha: 0.94),
                borderRadius: BorderRadius.circular(22),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.10),
                    blurRadius: 12,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: cs.primary,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _statusText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                  ),
                ],
              ),
            ),
          ),

          // 右上侧原生地图图层悬浮控件组（全部触控热区 >= 44x44dp，避让横屏右侧安全区）
          Positioned(
            top: padding.top + 10,
            right: 16 + padding.right,
            child: Column(
              children: [
                _FloatingMapButton(
                  icon: widget.isDark
                      ? Icons.light_mode_rounded
                      : Icons.dark_mode_rounded,
                  tooltip: '深浅色切换',
                  active: widget.isDark,
                  onTap: widget.onToggleDark,
                ),
                if (caps.supportsTraffic) ...[
                  const SizedBox(height: 10),
                  _FloatingMapButton(
                    icon: Icons.traffic_rounded,
                    tooltip: '实时路况',
                    active: _showTraffic,
                    onTap: () => setState(() => _showTraffic = !_showTraffic),
                  ),
                ],
                if (caps.supportsSatellite) ...[
                  const SizedBox(height: 10),
                  _FloatingMapButton(
                    icon: Icons.layers_rounded,
                    tooltip: '卫星图层',
                    active: _mapStyle == MapStyle.satellite,
                    onTap: () => setState(
                      () => _mapStyle = _mapStyle == MapStyle.standard
                          ? MapStyle.satellite
                          : MapStyle.standard,
                    ),
                  ),
                ],
              ],
            ),
          ),

          // 右下跟随抽屉顶边避让的回中按钮（由插件 computeFloatingControlLayout 统一计算版权安全区净空）
          Builder(
            builder: (context) {
              final controlLayout = _controller.computeFloatingControlLayout(
                bottomPanelHeight: screenHeight * _sheetExtent,
                stageHeight: screenHeight,
                topSafeClearance: padding.top + 64,
                controlHeight: 44.0,
              );
              return Positioned(
                right: 16 + padding.right,
                bottom: controlLayout.bottomOffset,
                child: IgnorePointer(
                  ignoring: !controlLayout.isVisible,
                  child: Opacity(
                    opacity: controlLayout.opacity,
                    child: _FloatingMapButton(
                      icon: Icons.my_location_rounded,
                      tooltip: '回中定位',
                      onTap: () {
                        _controller.moveCamera(
                          target: _chengduCenter,
                          zoom: 15.5,
                          topOverlayHeight: padding.top + 64,
                          bottomOverlayHeight: screenHeight * _sheetExtent,
                        );
                      },
                    ),
                  ),
                ),
              );
            },
          ),

          // 底部原生半屏抽屉（AlwaysScrollable + 独立手柄手势，双端 100% 可拖拽）
          NotificationListener<DraggableScrollableNotification>(
            onNotification: (notification) {
              if ((_sheetExtent - notification.extent).abs() > 0.005) {
                setState(() => _sheetExtent = notification.extent);
              }
              return false;
            },
            child: DraggableScrollableSheet(
              controller: _sheetController,
              initialChildSize: _initialSheetExtent,
              minChildSize: _minSheetExtent,
              maxChildSize: _maxSheetExtent,
              snap: true,
              snapSizes: const [
                _minSheetExtent,
                _initialSheetExtent,
                _maxSheetExtent,
              ],
              builder: (context, scrollController) {
                return Container(
                  decoration: BoxDecoration(
                    color: cs.surface,
                    borderRadius:
                        const BorderRadius.vertical(top: Radius.circular(22)),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.14),
                        blurRadius: 18,
                        offset: const Offset(0, -4),
                      ),
                    ],
                  ),
                  child: Column(
                    children: [
                      // 固定拖拽手柄（Android 内容不足一屏时仍可顺畅上下拖拽抽屉）
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onVerticalDragUpdate: (details) {
                          if (!_sheetController.isAttached ||
                              screenHeight <= 0) {
                            return;
                          }
                          final next = (_sheetController.size -
                                  details.delta.dy / screenHeight)
                              .clamp(_minSheetExtent, _maxSheetExtent);
                          _sheetController.jumpTo(next);
                        },
                        child: SizedBox(
                          width: double.infinity,
                          height: 28,
                          child: Center(
                            child: Container(
                              width: 38,
                              height: 4,
                              decoration: BoxDecoration(
                                color: cs.outlineVariant,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ),
                        ),
                      ),
                      Expanded(
                        child: ListView(
                          controller: scrollController,
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: EdgeInsets.fromLTRB(
                            16,
                            4,
                            16,
                            padding.bottom + 20,
                          ),
                          children: [
                            // 高频镜头动作三宫格（原生金刚区节奏，热区 >= 48dp）
                            Row(
                              children: [
                                Expanded(
                                  child: _QuickActionTile(
                                    icon: Icons.fit_screen_rounded,
                                    label: '全览路线',
                                    onTap: () {
                                      _controller.fitBounds(
                                        points: const [
                                          _pickupPoint,
                                          _dropoffPoint,
                                        ],
                                        padding: EdgeInsets.fromLTRB(
                                          44,
                                          padding.top + 72,
                                          44,
                                          screenHeight * _sheetExtent + 20,
                                        ),
                                        maxZoom: 16.0,
                                      );
                                    },
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: _QuickActionTile(
                                    icon: Icons.center_focus_strong_rounded,
                                    label: '抽屉居中',
                                    onTap: () {
                                      _controller.moveCamera(
                                        target: _pickupPoint,
                                        zoom: 15.5,
                                        topOverlayHeight: padding.top + 64,
                                        bottomOverlayHeight:
                                            screenHeight * _sheetExtent,
                                      );
                                    },
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: _QuickActionTile(
                                    icon: Icons.explore_rounded,
                                    label: '正北复位',
                                    onTap: () => _controller.resetNorth(),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 14),

                            // 低频引擎模式切换：紧凑原生分段选择胶囊（拒绝网页通栏设置列表）
                            SegmentedButton<bool>(
                              style: const ButtonStyle(
                                minimumSize:
                                    WidgetStatePropertyAll(Size(44, 46)),
                              ),
                              segments: const [
                                ButtonSegment<bool>(
                                  value: false,
                                  icon: Icon(Icons.bolt_rounded, size: 18),
                                  label: Text(
                                    '自动最优引擎',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                ButtonSegment<bool>(
                                  value: true,
                                  icon: Icon(Icons.grid_on_rounded, size: 18),
                                  label: Text(
                                    '瓦片降级兜底',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                              selected: <bool>{_tileOnly},
                              onSelectionChanged: (selection) {
                                setState(() => _tileOnly = selection.first);
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
      ),
    );
  }
}

class _FloatingMapButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final bool active;
  final VoidCallback onTap;

  const _FloatingMapButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.active = false,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: active ? cs.primaryContainer : cs.surface.withValues(alpha: 0.94),
      shape: const CircleBorder(),
      elevation: 2,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Tooltip(
          message: tooltip,
          child: SizedBox(
            width: 44,
            height: 44,
            child: Icon(
              icon,
              size: 21,
              color: active ? cs.onPrimaryContainer : cs.onSurface,
            ),
          ),
        ),
      ),
    );
  }
}

class _QuickActionTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _QuickActionTile({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 22, color: cs.primary),
                const SizedBox(height: 4),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelMedium,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

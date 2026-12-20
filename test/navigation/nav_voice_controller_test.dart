import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:cn_universal_map/navigation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('NavVoiceController 工业级语音仲裁器全矩阵验证', () {
    late MethodChannel channel;
    late List<MethodCall> calls;
    late String mockReturn;
    late DateTime now;
    late NavTtsService tts;
    late NavVoiceController controller;

    setUp(() {
      channel = MethodChannel(
        'test/cn_universal_map/tts_voice_ctrl_${DateTime.now().microsecondsSinceEpoch}',
      );
      calls = <MethodCall>[];
      mockReturn = 'spoken';
      now = DateTime(2026, 12, 20, 10, 0, 0);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'tts#speak') return mockReturn;
        return null;
      });

      tts = NavTtsService(channel: channel);
      controller = NavVoiceController(
        ttsService: tts,
        clock: () => now,
      );
    });

    tearDown(() {
      controller.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('P3(intro) 播报中收到 P2(200m preWarning) 应顺位排队而不腰斩', () async {
      await controller.enqueue(
        const NavVoiceRequest(
          utteranceId: 'session:1:start',
          text: '开始导航，请遵守交通规则',
          priority: NavVoicePriority.intro,
        ),
      );
      expect(calls.length, 1);
      expect((calls.last.arguments as Map)['interrupt'], isFalse);
      expect(controller.activeRequest?.utteranceId, 'session:1:start');

      // 200m 预告到达：不打断 intro，进入队列等待
      await controller.handleNavVoiceEvent(
        const NavVoiceEvent(
          text: '前方200米右转进入西安路',
          legIndex: 0,
          stepIndex: 1,
          milestone: NavVoiceMilestone.preWarning,
        ),
      );
      expect(calls.length, 1);
      expect(controller.queuedCount, 1);

      // 模拟原生回调 intro 播毕（2 秒后，未超 5 秒 TTL）
      now = now.add(const Duration(seconds: 2));
      tts.emitUtteranceEventForTesting(
        const NavTtsUtteranceEvent(
          utteranceId: 'session:1:start',
          type: NavTtsUtteranceEventType.done,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(calls.length, 2);
      final secondArgs = calls.last.arguments as Map;
      expect(secondArgs['text'], '前方200米右转进入西安路');
      expect(secondArgs['interrupt'], isFalse);
      expect(secondArgs['utteranceId'], 'nav:0:1:preWarning');
      expect(controller.queuedCount, 0);
    });

    test('P3(intro) 播报中收到 P1(action 动令) 立即打断并清空队列中旧 P2 预告', () async {
      await controller.enqueue(
        const NavVoiceRequest(
          utteranceId: 'session:1:start',
          text: '开始导航',
          priority: NavVoicePriority.intro,
        ),
      );
      await controller.handleNavVoiceEvent(
        const NavVoiceEvent(
          text: '前方200米右转',
          legIndex: 0,
          stepIndex: 1,
          milestone: NavVoiceMilestone.preWarning,
        ),
      );
      expect(controller.queuedCount, 1);

      // 临近路口动令到达：必须打断 intro 并清空积压预告
      await controller.handleNavVoiceEvent(
        const NavVoiceEvent(
          text: '前方右转进入西安路',
          legIndex: 0,
          stepIndex: 1,
          milestone: NavVoiceMilestone.action,
          isUrgent: true,
        ),
      );
      expect(calls.length, 2);
      final actionArgs = calls.last.arguments as Map;
      expect(actionArgs['text'], '前方右转进入西安路');
      expect(actionArgs['interrupt'], isTrue);
      expect(controller.queuedCount, 0);
    });

    test('P1(action) 播报中收到 P3(intro) 直接让位丢弃，绝不打断也不积压', () async {
      await controller.handleNavVoiceEvent(
        const NavVoiceEvent(
          text: '前方右转',
          legIndex: 0,
          stepIndex: 1,
          milestone: NavVoiceMilestone.action,
          isUrgent: true,
        ),
      );
      expect(calls.length, 1);

      await controller.enqueue(
        const NavVoiceRequest(
          utteranceId: 'session:late:start',
          text: '请遵守交通规则',
          priority: NavVoicePriority.intro,
        ),
      );
      expect(calls.length, 1);
      expect(controller.queuedCount, 0);
    });

    test('TTL 过期淘汰：排队中的 200m 预告超过 5 秒后自动丢弃，不播报过时路口', () async {
      await controller.enqueue(
        const NavVoiceRequest(
          utteranceId: 'session:1:start',
          text: '开始导航',
          priority: NavVoicePriority.intro,
        ),
      );
      await controller.handleNavVoiceEvent(
        const NavVoiceEvent(
          text: '前方200米左转',
          legIndex: 0,
          stepIndex: 1,
          milestone: NavVoiceMilestone.preWarning,
        ),
      );
      expect(controller.queuedCount, 1);

      // 6 秒后 intro 才播完 -> 超过 preWarning 5 秒 TTL，应自动淘汰
      now = now.add(const Duration(seconds: 6));
      tts.emitUtteranceEventForTesting(
        const NavTtsUtteranceEvent(
          utteranceId: 'session:1:start',
          type: NavTtsUtteranceEventType.done,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(calls.length, 1);
      expect(controller.activeRequest, isNull);
      expect(controller.queuedCount, 0);
    });

    test('幂等去重与 resetSession 重置 + clearAndStop 立即停止', () async {
      await controller.enqueue(
        const NavVoiceRequest(
          utteranceId: 'dup:1',
          text: '开始导航',
          priority: NavVoicePriority.intro,
        ),
      );
      tts.emitUtteranceEventForTesting(
        const NavTtsUtteranceEvent(
          utteranceId: 'dup:1',
          type: NavTtsUtteranceEventType.done,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      // 同 utteranceId 再次入队应被去重
      await controller.enqueue(
        const NavVoiceRequest(
          utteranceId: 'dup:1',
          text: '开始导航',
          priority: NavVoicePriority.intro,
        ),
      );
      expect(calls.length, 1);

      // resetSession 后允许重播
      controller.resetSession();
      await controller.enqueue(
        const NavVoiceRequest(
          utteranceId: 'dup:1',
          text: '开始导航',
          priority: NavVoicePriority.intro,
        ),
      );
      expect(calls.length, 2);

      // clearAndStop 清空状态并下发 tts#stop
      await controller.clearAndStop();
      expect(calls.last.method, 'tts#stop');
      expect(controller.activeRequest, isNull);
      expect(controller.queuedCount, 0);
    });

    test('evaluateDeparturePolicy：短首段与高速起步自动让位，长首段正常播开场白', () {
      NavRoute buildRoute(double firstStepMeters) {
        final dLat = firstStepMeters / 111320.0;
        final pts = <LatLng>[
          const LatLng(30.6500, 104.0600),
          LatLng(30.6500 + dLat, 104.0600),
          LatLng(30.6500 + dLat, 104.0650),
        ];
        return NavRoute(
          id: 'r_$firstStepMeters',
          points: pts,
          totalDistanceMeters: firstStepMeters + 500,
          totalDurationSeconds: 120,
          steps: <NavStep>[
            NavStep(
              startPointIndex: 0,
              endPointIndex: 1,
              legIndex: 0,
              maneuverType: NavManeuverType.depart,
              roadName: '起步路',
              distanceMeters: firstStepMeters,
              durationSeconds: 15,
            ),
            const NavStep(
              startPointIndex: 1,
              endPointIndex: 2,
              legIndex: 0,
              maneuverType: NavManeuverType.right,
              roadName: '西安路',
              distanceMeters: 500,
              durationSeconds: 90,
            ),
          ],
          legs: <NavLeg>[
            NavLeg(
              index: 0,
              startPointIndex: 0,
              endPointIndex: 2,
              startStepIndex: 0,
              endStepIndex: 1,
              targetWaypoint: pts.last,
              distanceMeters: firstStepMeters + 500,
              durationSeconds: 120,
            ),
          ],
        );
      }

      // 35m 路口超短首段：即使静止起步（speed=0）也必须让位给首转指令，避免开场白刚念一半被腰斩
      expect(
        NavVoiceController.evaluateDeparturePolicy(
          route: buildRoute(35),
          currentSpeedMps: 0,
        ),
        NavDepartureVoicePolicy.yieldToAction,
      );
      // 80m 低速起步（> 60m 让位阈值）：充裕，正常播报开场安全提示
      expect(
        NavVoiceController.evaluateDeparturePolicy(
          route: buildRoute(80),
          currentSpeedMps: 3.5,
        ),
        NavDepartureVoicePolicy.normal,
      );

      // 300m 长首段（中速起步）：正常播开场白
      expect(
        NavVoiceController.evaluateDeparturePolicy(
          route: buildRoute(300),
          currentSpeedMps: 5,
        ),
        NavDepartureVoicePolicy.normal,
      );

      // 110m 首段且 72km/h (20m/s) 高速行进中启动：actionThreshold=100m + 30m=130m -> 让位
      expect(
        NavVoiceController.evaluateDeparturePolicy(
          route: buildRoute(110),
          currentSpeedMps: 20,
        ),
        NavDepartureVoicePolicy.yieldToAction,
      );
    });

    test('P0(critical) 打断 P1(action) 并清空低优先级排队', () async {
      await controller.enqueue(
        const NavVoiceRequest(
          utteranceId: 'act:1',
          text: '前方40米右转',
          priority: NavVoicePriority.action,
        ),
      );
      await controller.enqueue(
        const NavVoiceRequest(
          utteranceId: 'guide:1',
          text: '前方200米左转',
          priority: NavVoicePriority.guidance,
        ),
      );
      expect(controller.queuedCount, 1);

      await controller.handleNavVoiceEvent(
        const NavVoiceEvent(
          text: '您已偏航，正在重新规划路线',
          legIndex: 0,
          stepIndex: 1,
          milestone: NavVoiceMilestone.offRoute,
          priority: NavVoicePriority.critical,
        ),
      );

      expect(calls.length, 2);
      expect(calls[1].arguments['text'], '您已偏航，正在重新规划路线');
      expect(calls[1].arguments['interrupt'], isTrue);
      expect(controller.queuedCount, 0);
    });

    test('同级 P1(action) 绝不互相硬掐，新 action 排队待当前句播毕后无缝接播', () async {
      final completedIds = <String>[];
      final sub = controller.utteranceCompleted.listen(completedIds.add);
      addTearDown(sub.cancel);

      await controller.handleNavVoiceEvent(
        const NavVoiceEvent(
          text: '前方右转进入大庆路',
          legIndex: 0,
          stepIndex: 1,
          milestone: NavVoiceMilestone.action,
          isUrgent: true,
        ),
      );
      expect(calls.length, 1);

      // 连续短路口触发第二条 action：不得 interrupt: true 硬掐第一条
      await controller.handleNavVoiceEvent(
        const NavVoiceEvent(
          text: '前方30米左转进入西安路',
          legIndex: 0,
          stepIndex: 2,
          milestone: NavVoiceMilestone.action,
          isUrgent: true,
        ),
      );
      expect(calls.length, 1);
      expect(controller.queuedCount, 1);

      // 第一条播完后自动无缝接播第二条
      now = now.add(const Duration(seconds: 2));
      tts.emitUtteranceEventForTesting(
        const NavTtsUtteranceEvent(
          utteranceId: 'nav:0:1:action',
          type: NavTtsUtteranceEventType.done,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(calls.length, 2);
      expect((calls[1].arguments as Map)['text'], '前方30米左转进入西安路');
      expect((calls[1].arguments as Map)['interrupt'], isFalse);
      expect(completedIds, contains('nav:0:1:action'));
    });

    test('原生返回 skipped_in_call 时立即释放活跃槽位不阻塞后续播报', () async {
      var callIndex = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'tts#speak') {
          callIndex++;
          return callIndex == 1 ? 'skipped_in_call' : 'spoken';
        }
        return null;
      });

      await controller.enqueue(
        const NavVoiceRequest(
          utteranceId: 'intro:call',
          text: '导航开始',
          priority: NavVoicePriority.intro,
        ),
      );
      // 活跃槽位应已释放，后续播报无需等待 watchdog 即可立即下发
      expect(controller.activeRequest, isNull);

      await controller.enqueue(
        const NavVoiceRequest(
          utteranceId: 'act:after_call',
          text: '前方右转',
          priority: NavVoicePriority.action,
        ),
      );
      expect(calls.length, 2);
      expect(calls[1].arguments['text'], '前方右转');
    });
  });
}

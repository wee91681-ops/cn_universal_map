import 'package:cn_universal_map/cn_universal_map.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';

/// 竞争手势识别器：用于验证竞技场内左边缘让位与非左边缘胜出行为。
class _CompetingArenaMember extends GestureArenaMember {
  bool accepted = false;
  bool rejected = false;

  @override
  void acceptGesture(int pointer) {
    accepted = true;
  }

  @override
  void rejectGesture(int pointer) {
    rejected = true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('EdgeBackFriendlyEagerGestureRecognizer 手势让位、双指缩放与零路由泄漏测试', () {
    test('首指落在左边缘 (dx <= 24pt) 主动让位给侧滑返回且立即释放指针路由（零泄漏）', () {
      var touchDownCount = 0;
      final recognizer = EdgeBackFriendlyEagerGestureRecognizer(
        edgeBackExclusionWidth: 24.0,
        onMapTouchDown: () => touchDownCount++,
      );
      final swipeBackCompetitor = _CompetingArenaMember();

      final arena = GestureBinding.instance.gestureArena;
      arena.add(1, swipeBackCompetitor);
      recognizer.addPointer(
        const PointerDownEvent(pointer: 1, position: Offset(16.0, 300.0)),
      );
      arena.close(1);
      // 模拟手势竞技场收尾清扫：唯一存活的侧滑返回竞争者自动获胜
      arena.sweep(1);

      expect(touchDownCount, equals(0));
      expect(recognizer.debugActivePointerCount, equals(0));
      expect(swipeBackCompetitor.accepted, isTrue);

      // 分发后续移动与抬起事件不应引发异常或残留计数
      GestureBinding.instance.pointerRouter.route(
        const PointerMoveEvent(pointer: 1, position: Offset(80.0, 300.0)),
      );
      GestureBinding.instance.pointerRouter.route(
        const PointerUpEvent(pointer: 1, position: Offset(120.0, 300.0)),
      );
      expect(recognizer.debugActivePointerCount, equals(0));

      recognizer.dispose();
    });

    test('首指落在地图区域 (dx > 24pt) 立即赢取竞技场，且在抬起后归零活跃触点', () {
      var touchDownCount = 0;
      final recognizer = EdgeBackFriendlyEagerGestureRecognizer(
        onMapTouchDown: () => touchDownCount++,
      );
      final parentTapCompetitor = _CompetingArenaMember();

      final arena = GestureBinding.instance.gestureArena;
      arena.add(2, parentTapCompetitor);
      recognizer.addPointer(
        const PointerDownEvent(pointer: 2, position: Offset(180.0, 320.0)),
      );
      arena.close(2);

      expect(touchDownCount, equals(1));
      expect(parentTapCompetitor.rejected, isTrue);
      expect(recognizer.debugActivePointerCount, equals(1));

      GestureBinding.instance.pointerRouter.route(
        const PointerUpEvent(pointer: 2, position: Offset(180.0, 320.0)),
      );
      expect(recognizer.debugActivePointerCount, equals(0));

      recognizer.dispose();
    });

    test('首指已在地图内按下时，第二指落在左边缘 (dx <= 24pt) 仍被放行以支持双指宽幅捏合缩放', () {
      final recognizer = EdgeBackFriendlyEagerGestureRecognizer();
      final arena = GestureBinding.instance.gestureArena;

      // 首指在地图中部按下
      recognizer.addPointer(
        const PointerDownEvent(pointer: 10, position: Offset(200.0, 400.0)),
      );
      arena.close(10);
      expect(recognizer.debugActivePointerCount, equals(1));

      // 第二指在左边缘 x=10 处按下准备双指缩放 -> 不应被拒绝！
      final edgeCompetitor = _CompetingArenaMember();
      arena.add(11, edgeCompetitor);
      recognizer.addPointer(
        const PointerDownEvent(pointer: 11, position: Offset(10.0, 420.0)),
      );
      arena.close(11);

      expect(recognizer.debugActivePointerCount, equals(2));
      expect(edgeCompetitor.rejected, isTrue);

      // 双指依次抬起/取消后活跃指针完全清零
      GestureBinding.instance.pointerRouter.route(
        const PointerCancelEvent(pointer: 10),
      );
      expect(recognizer.debugActivePointerCount, equals(1));
      GestureBinding.instance.pointerRouter.route(
        const PointerUpEvent(pointer: 11),
      );
      expect(recognizer.debugActivePointerCount, equals(0));

      recognizer.dispose();
    });
  });
}

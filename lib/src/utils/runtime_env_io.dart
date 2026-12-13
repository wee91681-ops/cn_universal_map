import 'dart:io' show Platform;

/// IO 平台检测当前是否处于 `flutter test` 无原生视图运行环境。
bool isFlutterTestEnvironment() {
  try {
    return Platform.environment.containsKey('FLUTTER_TEST');
  } catch (_) {
    return false;
  }
}

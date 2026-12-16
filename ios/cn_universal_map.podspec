Pod::Spec.new do |s|
  s.name             = 'cn_universal_map'
  s.version          = '0.6.15'
  s.summary          = 'Cross-platform unified China map plugin for Flutter (iOS MapKit + Android tiles).'
  s.description      = <<-DESC
Unified China map Flutter plugin providing native iOS MapKit vector rendering (120Hz, native dark mode, heading blue dot) with SwiftPM and CocoaPods dual packaging.
                       DESC
  s.homepage         = 'https://github.com/wee91681-ops/cn_universal_map'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'cn_universal_map' => 'wee91681-ops@users.noreply.github.com' }
  s.source           = { :path => '.' }
  # 与 SwiftPM 共享同一套 Swift 源码目录，零文件重复
  s.source_files     = 'cn_universal_map/Sources/cn_universal_map/**/*'
  s.dependency 'Flutter'
  s.platform         = :ios, '15.0'
  s.frameworks       = 'MapKit', 'AVFoundation'

  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386'
  }
  s.swift_version = '5.0'
end

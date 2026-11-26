#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
#
Pod::Spec.new do |s|
  s.name             = 'macos_permissions'
  s.version          = '0.1.0'
  s.summary          = 'Buzzing macOS privacy permissions (camera / microphone / screen recording).'
  s.description      = <<-DESC
Buzzing 自研的 macOS 隐私权限插件，替代已停止维护的 flutter_macos_permissions。
                       DESC
  s.homepage         = 'https://github.com/MrWait/buzzing'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Buzzing' => 'dev@buzzing.local' }

  s.source           = { :path => '.' }
  # 与 SwiftPM 共用同一份源码，避免出现「只支持 Pod」的问题
  s.source_files     = 'macos_permissions/Sources/macos_permissions/**/*'

  s.dependency 'FlutterMacOS'

  s.platform = :osx, '12.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.swift_version = '5.0'
end

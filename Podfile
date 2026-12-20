# Uncomment the next line to define a global platform for your project
platform :ios, '16.0'

target 'Gnoix' do
  # Comment the next line if you don't want to use dynamic frameworks
  use_frameworks!

  # 纯净宿主（仅自签 + 沙盒容器 + 通用插件宿主），不含任何业务插件依赖
  pod 'Kingfisher'
  pod 'ZIPFoundation'
end





# 契约层（公开 SDK，需要 Kingfisher 供图片解密处理器使用）
target 'GnoixPluginKit' do
  use_frameworks!
  pod 'Kingfisher'
end




post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '16.0'
      config.build_settings['CLANG_WARN_NON_MODULAR_INCLUDES_IN_FRAMEWORK_MODULES'] = 'NO'
      config.build_settings['CLANG_ALLOW_NON_MODULAR_INCLUDES_IN_FRAMEWORK_MODULES'] = 'YES'
      config.build_settings['DEFINES_MODULE'] = 'YES'
      config.build_settings['GCC_WARN_INHIBIT_ALL_WARNINGS'] = 'YES'
      config.build_settings['SWIFT_SUPPRESS_WARNINGS'] = 'YES'
      # Debug 默认开启的覆盖率插桩会给每个代码块加计数，显著拖慢 SwiftUI 首帧
      config.build_settings['ENABLE_CODE_COVERAGE'] = 'NO'
      config.build_settings['CLANG_COVERAGE_MAPPING'] = 'NO'
      
      # Debug 真机调试极速编译优化
      if config.name == 'Debug'
        config.build_settings['DEBUG_INFORMATION_FORMAT'] = 'dwarf'
        config.build_settings['ONLY_ACTIVE_ARCH'] = 'YES'
        config.build_settings['SWIFT_OPTIMIZATION_LEVEL'] = '-Onone'
        config.build_settings['SWIFT_COMPILATION_MODE'] = 'singlefile'
      end
    end
  end
  
  # Disable user script sandboxing to resolve rsync permission errors
  installer.generated_projects.each do |project|
    project.targets.each do |target|
      target.build_configurations.each do |config|
        config.build_settings['ENABLE_USER_SCRIPT_SANDBOXING'] = 'NO'
      end
    end
  end
  
  # Also disable sandboxing for the main project
  installer.target_installation_results.pod_target_installation_results.each do |pod_name, target_installation_result|
    target_installation_result.native_target.build_configurations.each do |config|
      config.build_settings['ENABLE_USER_SCRIPT_SANDBOXING'] = 'NO'
    end
  end

  # 把自定义 Framework 拷贝进 App：统一追加到脚本末尾，只注入一次。
  # 旧写法是插在每一行 install_framework 之前，既会重复几十次，又可能被后续 Pod 拷贝覆盖。
  frameworks_script = File.join(installer.sandbox.target_support_files_dir('Pods-Gnoix'), 'Pods-Gnoix-frameworks.sh')
  if File.exist?(frameworks_script)
    content = File.read(frameworks_script)
    custom_fws = %w[
      OpenSSL IDevice LiveContainerShared CydiaSubstrate
    ]

    # 清掉历史版本注入的重复行
    custom_fws.each do |fw|
      content = content.gsub(
        /^  install_framework "\$\{PODS_ROOT\}\/\.\.\/Frameworks\/#{Regexp.escape(fw)}\.framework"\n/,
        ''
      )
    end

    unless content.include?('GNOIX_CUSTOM_FRAMEWORKS')
      content << "\n# GNOIX_CUSTOM_FRAMEWORKS\n"
      custom_fws.each do |fw|
        content << %(install_framework "${PODS_ROOT}/../Frameworks/#{fw}.framework"\n)
      end
    end

    File.write(frameworks_script, content)
  end

  # 全部 Swift 代码都在 GnoixHostUI 这个 framework target 里，必须复用 Pods-Gnoix 的编译与链接参数。
  # CocoaPods 只会给 Podfile 中显式声明的 target 保留 baseConfigurationReference，
  # 未声明的 target 会被清空，因此这里在每次 pod install 时把参数同步成 build settings。
  installer.aggregate_targets.each do |aggregate_target|
    user_project = aggregate_target.user_project
    next unless user_project

    target = user_project.native_targets.find { |t| t.name == 'GnoixHostUI' }
    next unless target

    target.build_configurations.each do |config|
      variant = config.name.to_s.downcase.include?('release') ? 'release' : 'debug'
      path = File.join(installer.sandbox.target_support_files_dir('Pods-Gnoix'), "Pods-Gnoix.#{variant}.xcconfig")
      next unless File.exist?(path)

      parsed = {}
      File.readlines(path).each do |line|
        line = line.strip
        next if line.empty? || line.start_with?('#') || line.include?('[')
        next unless line.include?('=')
        key, value = line.split('=', 2)
        parsed[key.strip] = value.strip
      end

      split_value = lambda do |raw|
        tokens = []
        current = +''
        in_quotes = false
        raw.each_char do |ch|
          if ch == '"'
            in_quotes = !in_quotes
          elsif ch == ' ' && !in_quotes
            tokens << current unless current.empty?
            current = +''
          else
            current << ch
          end
        end
        tokens << current unless current.empty?
        tokens
      end

      merge_keys = %w[FRAMEWORK_SEARCH_PATHS HEADER_SEARCH_PATHS LIBRARY_SEARCH_PATHS]
      set_keys = %w[GCC_PREPROCESSOR_DEFINITIONS PODS_BUILD_DIR PODS_CONFIGURATION_BUILD_DIR PODS_ROOT PODS_XCFRAMEWORKS_BUILD_DIR]

      merge_keys.each do |key|
        next unless parsed.key?(key)
        existing = config.build_settings[key]
        existing = existing.is_a?(Array) ? existing : (existing ? [existing] : [])
        config.build_settings[key] = (existing + split_value.call(parsed[key])).uniq
      end

      set_keys.each do |key|
        config.build_settings[key] = split_value.call(parsed[key]) if parsed.key?(key)
      end

      config.build_settings['OTHER_SWIFT_FLAGS'] = parsed['OTHER_SWIFT_FLAGS'] if parsed.key?('OTHER_SWIFT_FLAGS')

      # OTHER_LDFLAGS 是 xcodeproj 的“数组型”构建项，Xcode 会把数组里重复的 token 去重，
      # 于是 `-framework A -framework B` 只剩一个 -framework。改成 -Wl,-framework,Name
      # 这种单一 token 就不会被合并。
      custom_ldflags = %w[
        $(inherited) -ObjC -limobiledevice -lapple_auth -lc++
        -lresolv -lsqlite3 -lswiftCoreGraphics -lxml2
        -Wl,-framework,CoreFoundation
        -Wl,-framework,OpenSSL
      ]
      if parsed.key?('OTHER_LDFLAGS')
        toks = split_value.call(parsed['OTHER_LDFLAGS'])
        index = 0
        while index < toks.length
          tok = toks[index]
          if ['-framework', '-weak_framework'].include?(tok) && index + 1 < toks.length
            custom_ldflags << "-Wl,#{tok},#{toks[index + 1]}"
            index += 2
          else
            custom_ldflags << tok unless tok == '$(inherited)'
            index += 1
          end
        end
      end
      config.build_settings['OTHER_LDFLAGS'] = custom_ldflags

      config.build_settings.delete('GNOIX_HOOK_TEST')
    end
    user_project.save
  end
end 

post_integrate do |installer|
  # 主 App 可执行文件必须保持为极简 ObjC 启动壳：
  # GnoixHostUI.framework 在宿主界面模式下才 dlopen；客态模式绝不能在 main() 之前被
  # Pods xcconfig 自动拖入 SwiftUI / UIKit / Kingfisher / ZIPFoundation 等宿主业务库，
  # 否则会提前初始化 Swift 运行时并启动后台线程，客态 dlopen 阶段易触发 dyld/libdispatch 竞态崩溃。
  user_project = installer.aggregate_targets.map(&:user_project).compact.uniq.first
  if user_project
    app_target = user_project.native_targets.find { |t| t.name == 'Gnoix' }
    if app_target
      app_target.build_configurations.each do |config|
        base_ref = config.base_configuration_reference
        if base_ref && base_ref.path.to_s.include?('Pods-Gnoix')
          config.base_configuration_reference = nil
        end
        # 不随主壳自动嵌入 Swift 标准库；SwiftUI/Kingfisher/ZIPFoundation 仅由 GnoixHostUI 与嵌入脚本管理
        config.build_settings['ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES'] = 'NO'
        # 只链接极简壳自身真正需要的系统框架，显式覆盖 Pods-Gnoix 的 -framework 注入
        config.build_settings['OTHER_LDFLAGS'] = [
          '$(inherited)',
          '-Wl,-framework,Foundation',
          '-Wl,-framework,Security'
        ]
        config.build_settings['LD_RUNPATH_SEARCH_PATHS'] = [
          '$(inherited)',
          '@executable_path/Frameworks'
        ]
        # 清空 base xcconfig 后仍保留 CocoaPods 嵌入脚本所需的构建变量
        config.build_settings['PODS_ROOT'] = '${SRCROOT}/Pods'
        config.build_settings['PODS_BUILD_DIR'] = '${BUILD_DIR}'
        config.build_settings['PODS_CONFIGURATION_BUILD_DIR'] = '${PODS_BUILD_DIR}/$(CONFIGURATION)$(EFFECTIVE_PLATFORM_NAME)'
        config.build_settings['PODS_PODFILE_DIR_PATH'] = '${SRCROOT}/.'
      end
      fw_phase = app_target.build_phases.find { |phase| phase.isa == 'PBXFrameworksBuildPhase' }
      if fw_phase
        fw_phase.files.to_a.each do |build_file|
          ref = build_file.file_ref
          ref_name = ref ? ref.display_name.to_s : ''
          if ref_name.include?('Pods_') || ref_name.include?('Pods-')
            fw_phase.files.delete(build_file)
          end
        end
      end
      user_project.save
    end
  end
end

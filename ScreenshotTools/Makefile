ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME ?= rootless
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ScreenshotTools
ScreenshotTools_FILES = Tweak.xm Overlay.m FrameConfig.c FrameDocument.m STFrame.m FrameSnapshot.c STRecord.m STEditor.m STLiveRecord.m STIcons.m STWatermark.m STBuiltinFrame.m STAlbumSaver.m STFreezeSelect.m STTextServices.m
ScreenshotTools_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-error
ScreenshotTools_LIBRARIES = z
# SB 内零 Vision：OCR/扫码走 stocrtool 守护进程；系统翻译宿主进程内先跑、守护兜底
# （真机 .ips 实证 SB 内 perform 中 ANE 模型 dealloc 崩溃、
# usesCPUOnly=YES 未阻止），tweak 不链接 Vision。
ScreenshotTools_FRAMEWORKS = Foundation UIKit CoreGraphics QuartzCore Photos CoreImage ImageIO LinkPresentation CydiaSubstrate AVFoundation CoreMedia CoreVideo Accelerate Metal ReplayKit

BUNDLE_NAME = ScreenshotToolsSettings
ScreenshotToolsSettings_FILES = Settings/Settings.m Settings/FrameLibrary.m Settings/FrameEditor.m Settings/FrameZip.c Settings/WatermarkZip.c STIcons.m STTextServices.m FrameConfig.c FrameDocument.m STFrame.m FrameSnapshot.c STBuiltinFrame.m STWatermark.m
ScreenshotToolsSettings_INSTALL_PATH = /Library/PreferenceBundles
ScreenshotToolsSettings_RESOURCE_DIRS = Settings/Resources
ScreenshotToolsSettings_CFLAGS = -fobjc-arc -fno-autolink
# Preferences is already loaded by the Settings host; the CI SDK lacks its link stub.
ScreenshotToolsSettings_LDFLAGS = -undefined dynamic_lookup
ScreenshotToolsSettings_FRAMEWORKS = Foundation UIKit CoreFoundation CoreGraphics QuartzCore CoreImage ImageIO UniformTypeIdentifiers PhotosUI Photos Accelerate
ScreenshotToolsSettings_LIBRARIES = archive z
ScreenshotToolsSettings_INSTALL = 1

# stocrtool 守护进程（Clippa clippad 模式）：Vision/系统翻译只在
# 这里跑，主进程串行处理（不 fork，fork 损坏 IOSurface 状态），
# 崩溃只死守护进程 KeepAlive 拉起，不进 SpringBoard。
# LaunchDaemon plist 随包发布（Program 为 rootless 占位路径），
# postinst 探测实际 jbroot 后重写 plist 的 Program 并拉起。
TOOL_NAME = stocrtool
stocrtool_FILES = STOCRTool.m
stocrtool_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-error
stocrtool_FRAMEWORKS = Foundation UIKit Vision ImageIO CoreGraphics CoreVideo CoreImage
stocrtool_INSTALL_PATH = /usr/bin
stocrtool_CODESIGN_FLAGS = -Sstocrtool-entitlements.plist
# 内嵌 Info.plist 给裸守护进程 bundle 身份：translationd 按
# audit token 查客户端身份，无 CFBundleIdentifier 时离线翻译
# 统一回 code=11（同机 Clippa clippad 有身份秒出）。
stocrtool_LDFLAGS = -Wl,-sectcreate,__TEXT,__info_plist,stocrtool-Info.plist

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk
include $(THEOS_MAKE_PATH)/tool.mk

before-package::
	chmod 0755 $(THEOS_STAGING_DIR)/DEBIAN/postinst 2>/dev/null || true
	chmod 0755 $(THEOS_STAGING_DIR)/DEBIAN/prerm 2>/dev/null || true
	chmod 0755 $(THEOS_STAGING_DIR)/usr/bin/stocrtool 2>/dev/null || true
	chmod 0755 $(THEOS_STAGING_DIR)/var/jb/usr/bin/stocrtool 2>/dev/null || true
	chmod 0644 $(THEOS_STAGING_DIR)/Library/LaunchDaemons/com.netskao.screenshottools.ocrd.plist 2>/dev/null || true
	chmod 0644 $(THEOS_STAGING_DIR)/var/jb/Library/LaunchDaemons/com.netskao.screenshottools.ocrd.plist 2>/dev/null || true
	@# 鱿鱼手势 Snapper3 动作先查安装、没装 toast 不发通知
	@# （真机实证）。文件检测伪装：占位 Snapper3.dylib（空文件）
	@# + filter 不匹配任何进程的 Snapper3.plist，substrate 永不
	@# 加载、不会双份注入；另放 Snapper3Preferences.bundle
	@# 占位（无 PreferenceLoader 入口，设置里不冒 Snapper 3 行）。
	@# 类检测伪装在 Overlay.m 运行时注册空壳类。真装 Snapper3
	@# 时 dpkg 文件冲突会拦下——主人定版不装 Snapper3。
	@for prefix in "" "/var/jb"; do \
	  base="$(THEOS_STAGING_DIR)$$prefix"; \
	  dyn="$$base/Library/MobileSubstrate/DynamicLibraries"; \
	  if [ -d "$$dyn" ]; then \
	    : > "$$dyn/Snapper3.dylib"; \
	    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' '<plist version="1.0"><dict><key>Filter</key><dict><key>Executables</key><array><string>ScreenshotToolsSnapperPresenceStubNeverRuns</string></array></dict></dict></plist>' > "$$dyn/Snapper3.plist"; \
	    bundle="$$base/Library/PreferenceBundles/Snapper3Preferences.bundle"; \
	    mkdir -p "$$bundle"; \
	    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.jontelang.snapper3preferences</string><key>CFBundleName</key><string>Snapper3Preferences</string><key>CFBundleExecutable</key><string>Snapper3Preferences</string><key>NSPrincipalClass</key><string>RootController</string></dict></plist>' > "$$bundle/Info.plist"; \
	    chmod 0755 "$$dyn/Snapper3.dylib"; \
	    chmod 0644 "$$dyn/Snapper3.plist" "$$bundle/Info.plist"; \
	    test -f "$$dyn/Snapper3.dylib" && test -s "$$dyn/Snapper3.plist" && test -s "$$bundle/Info.plist"; \
	  fi; \
	done
	@# 插件图标 B：推送工具只支持文本，
	@# 六种尺寸合一 icons.b64 入仓（[像素] 分节），打包时按节解码。
	@# 必须精确像素（listicon 29/58/87、icon 60/120/180）：
	@# iOS 按后缀+像素算逻辑尺寸，大图原样复制会显示过大。
	@# rootless 带 var/jb 前缀、roothide 无前缀。Sileo 插件图标
	@# 只认 control Icon 的 https 远程 PNG（file:// 本地图不读，
	@# 隐根随机 jbroot 也写不死，真机已证不显示），指向仓库
	@# ScreenshotTools/icon.png（B 版蓝底白相机白星 180px，
	@# 与 icons.b64 [180] 同稿）；包内这套是设置列表图标。
	@# PreferenceLoader 不替入口图标裁圆角，icons.b64 六种
	@# 尺寸已烘焙透明圆角（半径为边长 22.5%），勿换回方角图。
	@# 图标缺失必须挂打包，不能再静默出无图标包。
	@icon_dir=$$(mktemp -d); \
	for s in 29 58 87 60 120 180; do awk -v s="$$s" '$$0=="["s"]"{f=1;next} /^\[/{f=0} f' icons.b64 | base64 -d > $$icon_dir/$$s.png 2>/dev/null || awk -v s="$$s" '$$0=="["s"]"{f=1;next} /^\[/{f=0} f' icons.b64 | base64 -D > $$icon_dir/$$s.png; test -s $$icon_dir/$$s.png; done; \
	for prefix in "" "/var/jb"; do \
	  base="$(THEOS_STAGING_DIR)$$prefix"; \
	  if [ -d "$$base/Library/PreferenceBundles" ] || [ -d "$$base/Library/PreferenceLoader" ]; then \
	    bundle="$$base/Library/PreferenceBundles/ScreenshotToolsSettings.bundle"; \
	    loader="$$base/Library/PreferenceLoader/Preferences"; \
	    mkdir -p "$$bundle" "$$loader"; \
	    cp $$icon_dir/29.png "$$bundle/listicon.png"; \
	    cp $$icon_dir/58.png "$$bundle/listicon@2x.png"; \
	    cp $$icon_dir/87.png "$$bundle/listicon@3x.png"; \
	    cp $$icon_dir/60.png "$$bundle/icon.png"; \
	    cp $$icon_dir/120.png "$$bundle/icon@2x.png"; \
	    cp $$icon_dir/180.png "$$bundle/icon@3x.png"; \
	    cp $$icon_dir/60.png "$$loader/ScreenshotTools.png"; \
	    cp $$icon_dir/120.png "$$loader/ScreenshotTools@2x.png"; \
	    cp $$icon_dir/180.png "$$loader/ScreenshotTools@3x.png"; \
	    chmod 0644 "$$bundle"/listicon*.png "$$bundle"/icon*.png \
	      "$$loader"/ScreenshotTools*.png; \
	    test -s "$$bundle/icon@3x.png"; \
	  fi; \
	done; rm -f "$(THEOS_STAGING_DIR)/CydiaIcon.png" "$(THEOS_STAGING_DIR)/var/jb/CydiaIcon.png"; rm -rf $$icon_dir

	@# 服务注册教程默认图：推送工具只支持文本，两张长图以
	@# Settings/*.b64 入仓，打包时解码成设置包资源图（只存一份，
	@# 不再 base64 嵌进双架构二进制）。postinst/打开教程时把资源图
	@# 只补缺失到素材根「服务注册教程」夹，用户同名换图不被覆盖。
	@# 资源图缺失必须挂打包，不能出无教程图包。仓库里旧
	@# STBaiduTutorialImage.h/STBaiduOCRTutorialImage.h 已无引用，
	@# 推送工具删不掉远端文件，留着不参与编译。
	@# 两个前缀都没命中 PreferenceBundles 时必须挂打包：
	@# 旧逻辑静默跳过会出无教程图包、真机素材夹空了才发现。
	@# 解码后按精确字节数校验（与 check-package.py 同口径），
	@# b64 截断/解码半截同样挂打包。
	@wrote=0; \
	for prefix in "" "/var/jb"; do \
	  base="$(THEOS_STAGING_DIR)$$prefix"; \
	  if [ -d "$$base/Library/PreferenceBundles" ]; then \
	    bundle="$$base/Library/PreferenceBundles/ScreenshotToolsSettings.bundle"; \
	    mkdir -p "$$bundle"; \
	    base64 -d Settings/baidu-translate-tutorial.b64 > "$$bundle/百度翻译注册教程.jpg" 2>/dev/null || base64 -D Settings/baidu-translate-tutorial.b64 > "$$bundle/百度翻译注册教程.jpg"; \
	    base64 -d Settings/baidu-ocr-tutorial.b64 > "$$bundle/百度OCR获取教程.jpg" 2>/dev/null || base64 -D Settings/baidu-ocr-tutorial.b64 > "$$bundle/百度OCR获取教程.jpg"; \
	    chmod 0644 "$$bundle/百度翻译注册教程.jpg" "$$bundle/百度OCR获取教程.jpg"; \
	    test $$(wc -c < "$$bundle/百度翻译注册教程.jpg") -eq 610936; \
	    test $$(wc -c < "$$bundle/百度OCR获取教程.jpg") -eq 286598; \
	    wrote=1; \
	  fi; \
	done; \
	test "$$wrote" -eq 1

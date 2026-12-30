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
ScreenshotTools_FRAMEWORKS = Foundation UIKit CoreGraphics QuartzCore Photos CoreImage ImageIO LinkPresentation CydiaSubstrate AVFoundation CoreMedia CoreVideo Accelerate Metal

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
	@# 插件图标 B：推送工具只支持文本，
	@# 六种尺寸合一 icons.b64 入仓（[像素] 分节），打包时按节解码。
	@# 必须精确像素（listicon 29/58/87、icon 60/120/180）：
	@# iOS 按后缀+像素算逻辑尺寸，大图原样复制会显示过大。
	@# rootless 带 var/jb 前缀、roothide 无前缀。Sileo 插件图标
	@# 只认 control Icon 的 https 远程 PNG（file:// 本地图不读，
	@# 隐根随机 jbroot 也写不死，真机已证不显示），指向仓库
	@# ScreenshotTools/icon.png（B 版蓝底白相机白星 180px，
	@# 与 icons.b64 [180] 同图）；包内这套是设置列表图标。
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

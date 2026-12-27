ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME ?= rootless
INSTALL_TARGET_PROCESSES = ScreenshotServicesService SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ScreenshotTools
ScreenshotTools_FILES = Tweak.xm Overlay.m FrameConfig.c FrameDocument.m STFrame.m FrameSnapshot.c STLongStitch.m STRecord.m STEditor.m STLiveRecord.m STIcons.m STWatermark.m STBuiltinFrame.m STAlbumSaver.m STScrollCapture.m STLongScrollStitcher.mm STFreezeSelect.m STTextServices.m
ScreenshotTools_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-error
ScreenshotTools_LIBRARIES = z
# SB 内零 Vision/LT：OCR/扫码/系统翻译全走 stocrtool 守护进程
# （真机 .ips 实证 SB 内 perform 中 ANE 模型 dealloc 崩溃、
# usesCPUOnly=YES 未阻止），tweak 不链接 Vision。
ScreenshotTools_FRAMEWORKS = Foundation UIKit CoreGraphics QuartzCore Photos CoreImage ImageIO CydiaSubstrate AVFoundation CoreMedia CoreVideo Accelerate Metal

BUNDLE_NAME = ScreenshotToolsSettings ScreenshotToolsCCFrame ScreenshotToolsCCEdit ScreenshotToolsCCLong
ScreenshotToolsSettings_FILES = Settings/Settings.m Settings/FrameLibrary.m Settings/FrameEditor.m Settings/FrameZip.c Settings/WatermarkZip.c STIcons.m STTextServices.m FrameConfig.c FrameDocument.m STFrame.m FrameSnapshot.c STBuiltinFrame.m STWatermark.m
ScreenshotToolsSettings_INSTALL_PATH = /Library/PreferenceBundles
ScreenshotToolsSettings_RESOURCE_DIRS = Settings/Resources
ScreenshotToolsSettings_CFLAGS = -fobjc-arc -fno-autolink
# Preferences is already loaded by the Settings host; the CI SDK lacks its link stub.
ScreenshotToolsSettings_LDFLAGS = -undefined dynamic_lookup
ScreenshotToolsSettings_FRAMEWORKS = Foundation UIKit CoreFoundation CoreGraphics QuartzCore CoreImage ImageIO UniformTypeIdentifiers PhotosUI Photos Accelerate
ScreenshotToolsSettings_LIBRARIES = archive z
ScreenshotToolsSettings_INSTALL = 1

ScreenshotToolsCCFrame_BUNDLE_NAME = ScreenshotToolsCCFrame
ScreenshotToolsCCFrame_FILES = ControlCenter/Module.m STIcons.m
ScreenshotToolsCCFrame_INSTALL_PATH = /Library/ControlCenter/Bundles
ScreenshotToolsCCFrame_RESOURCE_DIRS = ControlCenter/ResourcesFrame
ScreenshotToolsCCFrame_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
ScreenshotToolsCCFrame_FRAMEWORKS = Foundation UIKit CoreFoundation
ScreenshotToolsCCFrame_LDFLAGS = -undefined dynamic_lookup
ScreenshotToolsCCFrame_INSTALL = 1

ScreenshotToolsCCEdit_BUNDLE_NAME = ScreenshotToolsCCEdit
ScreenshotToolsCCEdit_FILES = ControlCenter/Module.m STIcons.m
ScreenshotToolsCCEdit_INSTALL_PATH = /Library/ControlCenter/Bundles
ScreenshotToolsCCEdit_RESOURCE_DIRS = ControlCenter/ResourcesEdit
ScreenshotToolsCCEdit_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
ScreenshotToolsCCEdit_FRAMEWORKS = Foundation UIKit CoreFoundation
ScreenshotToolsCCEdit_LDFLAGS = -undefined dynamic_lookup
ScreenshotToolsCCEdit_INSTALL = 1

ScreenshotToolsCCLong_BUNDLE_NAME = ScreenshotToolsCCLong
ScreenshotToolsCCLong_FILES = ControlCenter/Module.m STIcons.m
ScreenshotToolsCCLong_INSTALL_PATH = /Library/ControlCenter/Bundles
ScreenshotToolsCCLong_RESOURCE_DIRS = ControlCenter/ResourcesLong
ScreenshotToolsCCLong_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
ScreenshotToolsCCLong_FRAMEWORKS = Foundation UIKit CoreFoundation
ScreenshotToolsCCLong_LDFLAGS = -undefined dynamic_lookup
ScreenshotToolsCCLong_INSTALL = 1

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

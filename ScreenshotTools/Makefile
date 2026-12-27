ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME ?= rootless
INSTALL_TARGET_PROCESSES = ScreenshotServicesService SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ScreenshotTools
ScreenshotTools_FILES = Tweak.xm Overlay.m FrameConfig.c FrameDocument.m STFrame.m FrameSnapshot.c STLongStitch.m STRecord.m STEditor.m STLiveRecord.m STIcons.m STWatermark.m STBuiltinFrame.m STAlbumSaver.m STScrollCapture.m STLongScrollStitcher.mm STFreezeSelect.m STTextServices.m
ScreenshotTools_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-error
ScreenshotTools_LIBRARIES = z
# Vision 在 SpringBoard 内直跑（OCR/扫码 usesCPUOnly=YES 绕开 ANE
# dealloc 崩溃，串行队列+单飞+看门狗，见 STTextServices.m）；系统
# 翻译 _LTTranslator 走 dlopen 私有 Translation 框架，不链接。
ScreenshotTools_FRAMEWORKS = Foundation UIKit CoreGraphics QuartzCore Photos CoreImage ImageIO CydiaSubstrate AVFoundation CoreMedia CoreVideo Accelerate Metal Vision

BUNDLE_NAME = ScreenshotToolsSettings ScreenshotToolsCCFrame ScreenshotToolsCCEdit ScreenshotToolsCCLong
ScreenshotToolsSettings_FILES = Settings/Settings.m Settings/FrameLibrary.m Settings/FrameEditor.m Settings/FrameZip.c Settings/WatermarkZip.c STIcons.m FrameConfig.c FrameDocument.m STFrame.m FrameSnapshot.c STBuiltinFrame.m STWatermark.m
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

# stocrtool 守护进程已退役（真机多轮拉起失败，改 SB 内直跑）：
# STOCRTool.m 与 stocrtool-entitlements.plist 仅留档不编译，包内
# 不再有 usr/bin/stocrtool；LaunchDaemon plist 保留文件但 Disabled，
# postinst bootout 并删设备上旧 plist、清心跳/残留请求。

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk

before-package::
	chmod 0755 $(THEOS_STAGING_DIR)/DEBIAN/postinst 2>/dev/null || true
	chmod 0755 $(THEOS_STAGING_DIR)/DEBIAN/prerm 2>/dev/null || true
	chmod 0644 $(THEOS_STAGING_DIR)/Library/LaunchDaemons/com.netskao.screenshottools.ocrd.plist 2>/dev/null || true
	chmod 0644 $(THEOS_STAGING_DIR)/var/jb/Library/LaunchDaemons/com.netskao.screenshottools.ocrd.plist 2>/dev/null || true

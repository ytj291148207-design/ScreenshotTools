from pathlib import Path
import plistlib,subprocess,sys

def check(root):
    lib = Path(root)/'Library'
    tweak = lib/'MobileSubstrate/DynamicLibraries/ScreenshotTools.dylib'
    prefs = lib/'PreferenceBundles/ScreenshotToolsSettings.bundle'
    ccf = lib/'ControlCenter/Bundles/ScreenshotToolsCCFrame.bundle'
    cce = lib/'ControlCenter/Bundles/ScreenshotToolsCCEdit.bundle'
    ccl = lib/'ControlCenter/Bundles/ScreenshotToolsCCLong.bundle'
    def plist(p): return plistlib.loads(p.read_bytes())
    filt = plist(tweak.with_suffix('.plist'))['Filter']
    targets = filt['Bundles']
    assert set(targets) == {'com.apple.springboard','com.apple.ScreenshotServicesService','com.apple.UIKit'}, targets
    assert 'replayd' in filt.get('Executables', []), filt
    entry = plist(lib/'PreferenceLoader/Preferences/ScreenshotTools.plist')['entry']
    info = plist(prefs/'Info.plist')
    assert entry['bundle'] == info['CFBundleExecutable'] == 'ScreenshotToolsSettings'
    assert entry['detail'] == info['NSPrincipalClass'] == 'ScreenshotToolsSettingsController'
    assert plist(ccf/'Info.plist')['NSPrincipalClass'] == 'STScreenshotToolsCCModule'
    assert plist(cce/'Info.plist')['NSPrincipalClass'] == 'STScreenshotToolsEditCCModule'
    assert plist(ccl/'Info.plist')['NSPrincipalClass'] == 'STScreenshotToolsLongCCModule'
    assert (ccf/'cc_frame.png').is_file() and (cce/'cc_edit.png').is_file() and (ccl/'cc_long.png').is_file()
    assert (lib/'Application Support/ScreenshotTools').is_dir()
    # OCR/扫码/系统翻译已改 SpringBoard 内直跑（Vision CPU-only +
    # _LTTranslator dlopen），stocrtool 守护进程退役：包内不得再有
    # stocrtool 二进制（rootless/roothide 两处都查）。
    assert not (Path(root)/'usr/bin/stocrtool').is_file(), 'stocrtool must not ship'
    assert not (Path(root)/'var/jb/usr/bin/stocrtool').is_file(), 'stocrtool must not ship'
    # LaunchDaemon plist 保留文件（snapshot push 无法删远端）但必须
    # Disabled 且不 RunAtLoad/KeepAlive，postinst 还会 bootout 并删
    # 设备上的副本，launchd 无从拉起旧守护进程。
    daemon = lib/'LaunchDaemons/com.netskao.screenshottools.ocrd.plist'
    if not daemon.is_file(): daemon = Path(root)/'var/jb/Library/LaunchDaemons/com.netskao.screenshottools.ocrd.plist'
    assert daemon.is_file(), 'ocrd LaunchDaemon plist missing'
    d = plist(daemon)
    assert d['Label'] == 'com.netskao.screenshottools.ocrd', d
    assert d.get('Disabled') and not d.get('RunAtLoad') and not d.get('KeepAlive'), d
    for file, tokens in [(tweak,['STDeviceFrameEnabled','STSideBySideEnabled','STLongScreenshotEnabled','STRecFrameEnabled','STRecAskBGMEnabled','STPluginEnabled','action.deviceframe.v2','action.longscreenshot','result.longsaved','result.nooverlap','disableUpdateMask','deviceFrame:','STActiveFrame','applyOnce:','active.stf','result.customsaved','result.builtinsaved','CIPerspectiveTransform','left_top','template_width','template_height','PHAssetChangeRequest','SSSScreenshotsViewController','SSScreenshotsWindowRootViewController','套壳','拼图','长截图','录屏套壳','CIPerspectiveTransform','STScrollStitcher','scroll.start','VNRecognizeTextRequest','VNDetectBarcodesRequest','setUsesCPUOnly:','_LTTranslator','_LTParagraphTranslationRequest','translate:useDedicatedTextMachPort:']),
                         (prefs/'ScreenshotToolsSettings',['ScreenshotToolsSettingsController','STDeviceFrameEnabled','STSideBySideEnabled','STLongScreenshotEnabled','STRecFrameEnabled','STRecAskBGMEnabled','STPluginEnabled','toggleChanged:','套壳选择','STFrameLibraryController','STFrameEditor','导入 ZIP 素材包','importArchive:','archive_read_open_filename','STZipListFile','STZipExtractFile','active.stf','template_width','right_bottom','JSON 单屏（single）','CIPerspectiveTransform','exportCFG','STActiveFrame','frame.cfg', '录屏套壳','导入 BGM','导入 BGM 不保留原视频音频']),
                         (ccf/'ScreenshotToolsCCFrame',['STScreenshotToolsCCModule','STCCFrameButtonController']),
                         (cce/'ScreenshotToolsCCEdit',['STScreenshotToolsEditCCModule','STCCEditButtonController']),
                         (ccl/'ScreenshotToolsCCLong',['STScreenshotToolsLongCCModule','STCCLongButtonController','com.netskao.screenshottools.scroll.start'])]:
        data = file.read_bytes()
        for token in tokens:
            assert token.encode() in data or token.encode('utf-16le') in data, (file,token)
        if sys.platform == 'darwin': subprocess.run(['lipo',str(file),'-verify_arch','arm64','arm64e'],check=True)
    print(root, 'verified: JSON CFG and ZIP, both actions, switches, preference controller, photo writer, host filters and CC')

if __name__ == '__main__':
    for package in sys.argv[1:]: check(package)

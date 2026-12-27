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
    # OCR/扫码/系统翻译回 stocrtool 守护进程（Clippa clippad 模式；
    # SB 内直跑真机实证 ANE dealloc 崩溃、usesCPUOnly 未阻止）：
    # 包内必须有 stocrtool 二进制（rootless 在 var/jb/usr/bin、
    # roothide 在 usr/bin，check 的 root 形制两种都认）。
    tool = Path(root)/'usr/bin/stocrtool'
    if not tool.is_file(): tool = Path(root)/'var/jb/usr/bin/stocrtool'
    assert tool.is_file(), 'stocrtool must ship'
    # LaunchDaemon plist 必须启用：RunAtLoad+KeepAlive、mobile 用户、
    # Program 指向 stocrtool（包内为占位路径，postinst 探测实际
    # jbroot 后重写为实际路径并 bootout/bootstrap/kickstart 拉起）。
    daemon = lib/'LaunchDaemons/com.netskao.screenshottools.ocrd.plist'
    if not daemon.is_file(): daemon = Path(root)/'var/jb/Library/LaunchDaemons/com.netskao.screenshottools.ocrd.plist'
    assert daemon.is_file(), 'ocrd LaunchDaemon plist missing'
    d = plist(daemon)
    assert d['Label'] == 'com.netskao.screenshottools.ocrd', d
    assert not d.get('Disabled') and d.get('RunAtLoad') and d.get('KeepAlive'), d
    assert d.get('UserName') == 'mobile', d
    assert str(d.get('Program', '')).endswith('/usr/bin/stocrtool'), d
    # SB 侧零 Vision/LT：tweak 二进制不得含识别/翻译框架符号，
    # 它们只许出现在 stocrtool 里。
    tweak_data = tweak.read_bytes()
    for token in ['VNRecognizeTextRequest','VNDetectBarcodesRequest',
                  'VNImageRequestHandler','setUsesCPUOnly:',
                  '_LTTranslator','_LTParagraphTranslationRequest',
                  'translate:useDedicatedTextMachPort:']:
        assert token.encode() not in tweak_data, ('tweak must not contain', token)
    for file, tokens in [(tweak,['STDeviceFrameEnabled','STSideBySideEnabled','STLongScreenshotEnabled','STRecFrameEnabled','STRecAskBGMEnabled','STPluginEnabled','action.deviceframe.v2','action.longscreenshot','result.longsaved','result.nooverlap','disableUpdateMask','deviceFrame:','STActiveFrame','applyOnce:','active.stf','result.customsaved','result.builtinsaved','CIPerspectiveTransform','left_top','template_width','template_height','PHAssetChangeRequest','SSSScreenshotsViewController','SSScreenshotsWindowRootViewController','套壳','拼图','长截图','录屏套壳','CIPerspectiveTransform','STScrollStitcher','scroll.start','ocr_req_','ocr_daemon.alive','com.netskao.screenshottools.ocr.request']),
                         (prefs/'ScreenshotToolsSettings',['ScreenshotToolsSettingsController','STDeviceFrameEnabled','STSideBySideEnabled','STLongScreenshotEnabled','STRecFrameEnabled','STRecAskBGMEnabled','STPluginEnabled','toggleChanged:','套壳选择','STFrameLibraryController','STFrameEditor','导入 ZIP 素材包','importArchive:','archive_read_open_filename','STZipListFile','STZipExtractFile','active.stf','template_width','right_bottom','JSON 单屏（single）','CIPerspectiveTransform','exportCFG','STActiveFrame','frame.cfg', '录屏套壳','导入 BGM','导入 BGM 不保留原视频音频','识别测试','翻译测试','ocr_daemon.alive']),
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

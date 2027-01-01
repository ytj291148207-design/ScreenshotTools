from pathlib import Path
import plistlib,struct,subprocess,sys

def check(root):
    lib = Path(root)/'Library'
    tweak = lib/'MobileSubstrate/DynamicLibraries/ScreenshotTools.dylib'
    prefs = lib/'PreferenceBundles/ScreenshotToolsSettings.bundle'
    def plist(p): return plistlib.loads(p.read_bytes())
    filt = plist(tweak.with_suffix('.plist'))['Filter']
    targets = filt['Bundles']
    assert set(targets) == {'com.apple.springboard','com.apple.UIKit'}, targets
    assert 'replayd' in filt.get('Executables', []), filt
    entry = plist(lib/'PreferenceLoader/Preferences/ScreenshotTools.plist')['entry']
    info = plist(prefs/'Info.plist')
    assert entry['bundle'] == info['CFBundleExecutable'] == 'ScreenshotToolsSettings'
    assert entry['detail'] == info['NSPrincipalClass'] == 'ScreenshotToolsSettingsController'
    assert entry['label'] == 'ScreenshotTools', entry
    assert not list((lib/'ControlCenter/Bundles').glob('ScreenshotToolsCC*.bundle')), 'CC modules must not ship'
    assert (lib/'Application Support/ScreenshotTools').is_dir()
    # 鱿鱼手势 Snapper3 安装检测伪装占位必须随包：空 dylib +
    # 不匹配任何进程的 filter plist + 设置 bundle 占位。
    snap_dyn = lib/'MobileSubstrate/DynamicLibraries'
    assert (snap_dyn/'Snapper3.dylib').is_file(), 'Snapper3 presence stub dylib missing'
    snap_filt = plist(snap_dyn/'Snapper3.plist')['Filter']
    assert snap_filt.get('Executables') == ['ScreenshotToolsSnapperPresenceStubNeverRuns'], snap_filt
    snap_info = plist(lib/'PreferenceBundles/Snapper3Preferences.bundle/Info.plist')
    assert snap_info['CFBundleIdentifier'] == 'com.jontelang.snapper3preferences', snap_info
    # Sileo 插件图标走 control Icon 的 https 远程图（仓库
    # ScreenshotTools/icon.png，B 版蓝底白相机白星；file://
    # 本地图 Sileo 不读、隐根随机 jbroot 写不死，真机已证）。
    # 包内这套是设置列表图标，必须真带 PNG 且像素精确。
    # CydiaIcon.png 是软件源图标、放包里没用，不再打包。
    assert not (Path(root)/'CydiaIcon.png').exists(), 'CydiaIcon.png must not ship in deb'
    for icon, size in [(prefs/'listicon.png',29),(prefs/'listicon@2x.png',58),
                       (prefs/'listicon@3x.png',87),(prefs/'icon.png',60),
                       (prefs/'icon@2x.png',120),(prefs/'icon@3x.png',180)]:
        data = icon.read_bytes()
        assert data[:8] == b'\x89PNG\r\n\x1a\n', ('icon not PNG', icon)
        assert struct.unpack('>II', data[16:24]) == (size,size), ('icon size', icon, size)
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
    # SB/宿主侧零 Vision、零 LT：识别与 Apple Translate（原生）
    # 只在 stocrtool 守护里跑。宿主进程内直连 _LTTranslator 用
    # 的是宿主 audit token、拿不到守护签名身份，真机 code=11，
    # 已删；tweak 二进制不得再含 LT 符号。
    tweak_data = tweak.read_bytes()
    for token in ['VNRecognizeTextRequest','VNDetectBarcodesRequest',
                  'VNImageRequestHandler','setUsesCPUOnly:',
                  '_LTTranslator','_LTParagraphTranslationRequest',
                  'translate:useDedicatedTextMachPort:']:
        assert token.encode() not in tweak_data, ('tweak must not contain', token)
    # 守护签名身份：entitlements 必须真签进 stocrtool 二进制
    # （application-identifier 对齐 Clippa clippad 口径，只看源
    # plist 不够，查二进制 entitlement blob 里的键与值）。
    tool_data = tool.read_bytes()
    for token in ['application-identifier',
                  'com.netskao.screenshottools.ocrd',
                  'com.apple.private.translation']:
        assert token.encode() in tool_data, ('stocrtool entitlement missing', token)
    for file, tokens in [(tweak,['STRecFrameEnabled','STRecAskBGMEnabled','STPluginEnabled','disableUpdateMask','STActiveFrame','applyOnce:','active.stf','CIPerspectiveTransform','left_top','template_width','template_height','PHAssetChangeRequest','套壳','长截图','录屏套壳','ocr_req_','ocr_daemon.alive','com.netskao.screenshottools.ocr.request']),
                         (prefs/'ScreenshotToolsSettings',['ScreenshotToolsSettingsController','STRecFrameEnabled','STRecAskBGMEnabled','STPluginEnabled','toggleChanged:','套壳素材','STFrameLibraryController','STFrameEditor','导入 ZIP 素材包','importArchive:','archive_read_open_filename','STZipListFile','STZipExtractFile','active.stf','template_width','right_bottom','JSON 单屏（single）','CIPerspectiveTransform','exportCFG','STActiveFrame','frame.cfg', '录屏套壳','导入 BGM','导入 BGM 不保留原视频音频','识别测试','翻译测试','ocr_daemon.alive'])]:
        data = file.read_bytes()
        for token in tokens:
            assert token.encode() in data or token.encode('utf-16le') in data, (file,token)
        if sys.platform == 'darwin': subprocess.run(['lipo',str(file),'-verify_arch','arm64','arm64e'],check=True)
    for token in ['STDeviceFrameEnabled','STSideBySideEnabled','STLongScreenshotEnabled','STImageEditEnabled','action.deviceframe.v2','action.longscreenshot','action.imageedit','result.longsaved','result.customsaved','SSSScreenshotsViewController','STScrollCaptureStart','STLongScrollStitcher']:
        assert token.encode() not in tweak_data, ('removed native-preview token must not ship', token)
    print(root, 'verified: JSON CFG and ZIP, switches, preference controller, photo writer, host filters, no CC modules, no native-preview three buttons')

if __name__ == '__main__':
    for package in sys.argv[1:]: check(package)

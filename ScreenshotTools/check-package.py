from pathlib import Path
import plistlib,struct,subprocess,sys,zlib

def png_rgba_pixels(data):
    assert data[:8] == b'\x89PNG\r\n\x1a\n'
    pos, idat, header = 8, b'', None
    while pos < len(data):
        length = struct.unpack('>I', data[pos:pos+4])[0]
        kind = data[pos+4:pos+8]
        chunk = data[pos+8:pos+8+length]
        if kind == b'IHDR': header = struct.unpack('>IIBBBBB', chunk)
        elif kind == b'IDAT': idat += chunk
        pos += length + 12
    width, height, depth, color, _, _, interlace = header
    assert (depth, color, interlace) == (8, 6, 0), header
    raw, stride, rows, offset, previous = zlib.decompress(idat), width * 4, [], 0, bytearray(width * 4)
    for _ in range(height):
        filt, row = raw[offset], bytearray(raw[offset+1:offset+1+stride])
        offset += stride + 1
        for i in range(stride):
            left = row[i-4] if i >= 4 else 0
            up = previous[i]
            upper_left = previous[i-4] if i >= 4 else 0
            if filt == 1: row[i] = (row[i] + left) & 0xff
            elif filt == 2: row[i] = (row[i] + up) & 0xff
            elif filt == 3: row[i] = (row[i] + ((left + up) // 2)) & 0xff
            elif filt == 4:
                p = left + up - upper_left
                pa, pb, pc = abs(p-left), abs(p-up), abs(p-upper_left)
                predictor = left if pa <= pb and pa <= pc else up if pb <= pc else upper_left
                row[i] = (row[i] + predictor) & 0xff
            else: assert filt == 0, filt
        rows.append(bytes(row)); previous = row
    return width, height, rows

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
    # PreferenceLoader 不替入口图标裁圆角，四角必须透明，
    # 否则设置列表会像方块一样压过其他插件的圆角图标。
    # CydiaIcon.png 是软件源图标、放包里没用，不再打包。
    assert not (Path(root)/'CydiaIcon.png').exists(), 'CydiaIcon.png must not ship in deb'
    # 服务注册教程默认图只随设置包资源发布一份（打包时由
    # Settings/*.b64 解码），postinst/打开教程时只补缺失到素材根
    # 「服务注册教程」夹；不再 base64 嵌进双架构二进制撑包。
    for name, size in [('百度翻译注册教程.jpg', 610936),
                       ('百度OCR获取教程.jpg', 286598)]:
        data = (prefs/name).read_bytes()
        assert len(data) == size and data[:3] == b'\xff\xd8\xff' \
            and data[-2:] == b'\xff\xd9', \
            ('tutorial image', name, len(data))
    # postinst 源码守卫（脚本不在 payload 里、dpkg-deb -x 查不到）：
    # 教程三件套文件名必须在脚本里，建夹清单必须按名称长度
    # 短到长。真机空夹曾因源路径单押 JB 探测+静默跳过，候选
    # 搜索与装后校验的标记一并守住、防回退成旧逻辑。
    postinst = Path(__file__).resolve().parent/'layout/DEBIAN/postinst'
    if postinst.is_file():
        script = postinst.read_text(encoding='utf-8')
        for token in ['百度翻译注册教程.jpg', '百度OCR获取教程.jpg',
                      '00-说明.txt', 'try_tutorial_root',
                      'tutorial present', 'ERROR tutorial missing']:
            assert token in script, ('postinst tutorial guard', token)
        order = ['缓存', 'BGM', '图标素材', '水印素材', '历史贴图',
                 '套壳素材', '服务注册教程', '滚动长截图素材']
        line = next((x for x in script.splitlines()
                     if x.startswith('for D in "缓存"')), '')
        assert [line.index(f'"{name}"') for name in order] == \
            sorted(line.index(f'"{name}"') for name in order), \
            ('asset folder creation order', line)
    loader = lib/'PreferenceLoader/Preferences'
    for icon, size in [(prefs/'listicon.png',29),(prefs/'listicon@2x.png',58),
                       (prefs/'listicon@3x.png',87),(prefs/'icon.png',60),
                       (prefs/'icon@2x.png',120),(prefs/'icon@3x.png',180),
                       (loader/'ScreenshotTools.png',60),
                       (loader/'ScreenshotTools@2x.png',120),
                       (loader/'ScreenshotTools@3x.png',180)]:
        data = icon.read_bytes()
        assert data[:8] == b'\x89PNG\r\n\x1a\n', ('icon not PNG', icon)
        assert struct.unpack('>II', data[16:24]) == (size,size), ('icon size', icon, size)
        width, height, rows = png_rgba_pixels(data)
        assert (width, height) == (size, size), ('icon decoded size', icon, size)
        alpha = lambda x, y: rows[y][x*4+3]
        assert [alpha(0,0), alpha(size-1,0), alpha(0,size-1),
                alpha(size-1,size-1)] == [0,0,0,0], ('icon corners not rounded', icon)
        assert alpha(size//2,size//2) == alpha(size//2,0) == 255, ('icon body transparent', icon)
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
                         (prefs/'ScreenshotToolsSettings',['ScreenshotToolsSettingsController','STRecFrameEnabled','STRecAskBGMEnabled','STPluginEnabled','toggleChanged:','套壳选择','全屏套壳','区域套壳','长截图素材','特殊功能','触发功能','编辑功能','按键功能','STButtonFeaturesController','一键恢复图标','一键恢复名称','STRecordFrameSettingsController','状态栏隐藏','截图仅保留选区框','STSpecialFeaturesController','STScreenshotKeepSelectionFrame','watermarkPreviewLongPress:','选择水印素材','套壳素材','STFrameLibraryController','STFrameEditor','导入 ZIP 素材包','importArchive:','archive_read_open_filename','STZipListFile','STZipExtractFile','active.stf','template_width','right_bottom','JSON 单屏（single）','CIPerspectiveTransform','exportCFG','STActiveFrame','frame.cfg', '录屏套壳','导入 BGM','导入 BGM 不保留原视频音频','识别测试','翻译测试','ocr_daemon.alive','服务注册教程','百度翻译注册教程.jpg','百度OCR获取教程.jpg'])]:
        data = file.read_bytes()
        for token in tokens:
            assert token.encode() in data or token.encode('utf-16le') in data, (file,token)
        if sys.platform == 'darwin': subprocess.run(['lipo',str(file),'-verify_arch','arm64','arm64e'],check=True)
    for token in ['STDeviceFrameEnabled','STSideBySideEnabled','STLongScreenshotEnabled','STImageEditEnabled','action.deviceframe.v2','action.longscreenshot','action.imageedit','result.longsaved','result.customsaved','SSSScreenshotsViewController','STScrollCaptureStart','STLongScrollStitcher']:
        assert token.encode() not in tweak_data, ('removed native-preview token must not ship', token)
    print(root, 'verified: JSON CFG and ZIP, switches, preference controller, photo writer, host filters, no CC modules, no native-preview three buttons')

if __name__ == '__main__':
    for package in sys.argv[1:]: check(package)

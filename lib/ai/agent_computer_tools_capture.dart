part of 'agent_computer_tools.dart';

/// 截屏与进程域：屏幕分辨率探测、系统命令执行、截图目录轮转、截图落盘。
/// 原为 AgentComputerTools 私有实例方法，抽出后仍为库私有 extension。
extension _AgentComputerToolsCaptureExt on AgentComputerTools {
  /// S3-2：屏幕分辨率探测（按平台系统命令，结果缓存 5 分钟）。
  Future<void> _probeScreenResolution() async {
    final cached = _screenProbedAt;
    if (_screenW != null &&
        _screenH != null &&
        cached != null &&
        DateTime.now().difference(cached) < AgentComputerTools._screenProbeTtl) {
      return;
    }
    ({int w, int h})? probed;
    try {
      if (Platform.isMacOS) {
        // osascript Finder 桌面 bounds 最快；失败退 system_profiler。
        var r = await _run(
          'osascript',
          ['-e', 'tell application "Finder" to get bounds of window of desktop'],
          timeout: const Duration(seconds: 5),
        );
        var size = AgentComputerTools.parseScreenBoundsForTest(r.out);
        if (size == null) {
          r = await _run(
            'system_profiler',
            ['SPDisplaysDataType'],
            timeout: const Duration(seconds: 8),
          );
          size = AgentComputerTools.parseSystemProfilerResolutionForTest(r.out);
        }
        probed = size;
      } else if (Platform.isWindows) {
        // PowerShell Screen.Bounds（wmic 在新 Win11 已移除，仅作 fallback）。
        var r = await _run(
          'powershell',
          [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            'Add-Type -AssemblyName System.Windows.Forms; '
                '\$b=[System.Windows.Forms.Screen]::PrimaryScreen.Bounds; '
                '"\$(\$b.Width)x\$(\$b.Height)"',
          ],
          timeout: const Duration(seconds: 8),
        );
        var size = AgentComputerTools.parseWxHResolutionForTest(r.out);
        if (size == null) {
          r = await _run(
            'wmic',
            [
              'path',
              'Win32_VideoController',
              'get',
              'CurrentHorizontalResolution,CurrentVerticalResolution',
            ],
            timeout: const Duration(seconds: 8),
          );
          size = AgentComputerTools.parseWmicResolutionForTest(r.out);
        }
        probed = size;
      } else if (Platform.isLinux) {
        var r = await _run('xdpyinfo', [], timeout: const Duration(seconds: 5));
        var size = AgentComputerTools.parseXdpyinfoDimensionsForTest(r.out);
        if (size == null) {
          // Wayland/精简发行版常缺 xdpyinfo，退 xrandr --current。
          r = await _run(
            'xrandr',
            ['--current'],
            timeout: const Duration(seconds: 5),
          );
          size = AgentComputerTools.parseXrandrCurrentForTest(r.out);
        }
        probed = size;
      }
    } catch (_) {}
    if (probed != null && probed.w > 0 && probed.h > 0) {
      _screenW = probed.w;
      _screenH = probed.h;
      _screenProbedAt = DateTime.now();
    }
  }

  Future<({int exitCode, String out, String err})> _run(
    String exe,
    List<String> args, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    // C4：测试桩优先——recorder 断言命令序列不触真实系统命令。
    final override = runOverrideForTest;
    if (override != null) {
      return override(exe, args, timeout: timeout);
    }
    Process? proc;
    try {
      // A10：Process.start+kill——此前 Process.run 超时只丢 Future 不终止
      // 底层进程，挂死的 screencapture/osascript/xdotool 常驻累积，每次
      // 重试再起一个（同文件 _keyType 已用此正确范式）。超时 kill 后返 124。
      proc = await Process.start(exe, args);
      final stdoutBuf = StringBuffer();
      final stderrBuf = StringBuffer();
      final outDone = proc.stdout
          .transform(const SystemEncoding().decoder)
          .fold<StringBuffer>(
            stdoutBuf,
            (b, s) => b..write(s),
          );
      final errDone = proc.stderr
          .transform(const SystemEncoding().decoder)
          .fold<StringBuffer>(
            stderrBuf,
            (b, s) => b..write(s),
          );
      final code = await proc.exitCode.timeout(timeout, onTimeout: () {
        try {
          proc?.kill(ProcessSignal.sigkill);
        } catch (_) {}
        return 124;
      });
      // 收尾读尽管道，防子进程因管道满阻塞退出后缓冲残留。
      String outText = '';
      String errText = '';
      try {
        final parts = await Future.wait([outDone, errDone]).timeout(
          const Duration(seconds: 2),
          onTimeout: () => <StringBuffer>[stdoutBuf, stderrBuf],
        );
        outText = parts[0].toString().trim();
        errText = parts[1].toString().trim();
      } catch (_) {
        outText = stdoutBuf.toString().trim();
        errText = stderrBuf.toString().trim();
      }
      return (
        exitCode: code,
        out: outText,
        err: code == 124 && errText.isEmpty
            ? '执行超时（${timeout.inSeconds}s）已熔断'
            : errText,
      );
    } catch (e) {
      return (exitCode: 127, out: '', err: '$e');
    } finally {
      // 双保险：任何异常路径都不留活进程。
      try {
        proc?.kill(ProcessSignal.sigkill);
      } catch (_) {}
    }
  }

  Future<Directory> _shotsDir() async {
    final dir = Directory(
      p.join(Directory.systemTemp.path, AgentComputerTools.shotsDirNameForTest),
    );
    try {
      final t = FileSystemEntity.typeSync(dir.path, followLinks: false);
      if (t == FileSystemEntityType.link ||
          (t != FileSystemEntityType.notFound &&
              t != FileSystemEntityType.directory)) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
    return dir.create(recursive: true);
  }

  Future<void> _rotateShots(Directory dir) async {
    try {
      final entities = await dir.list().toList();
      final files = entities
          .whereType<File>()
          .where(
            (f) =>
                (f.path.endsWith('.jpg') || f.path.endsWith('.png')) &&
                p.basename(f.path).startsWith('shot-'),
          )
          .toList();
      if (files.length <= 20) return;
      // A14：统一按 mtime 升序删最旧——此前超 60 张走文件名排序，
      // shot- 时间戳名在跨目录残留/时钟回拨时“最旧”判断失真，可能误删新图。
      final mtimes = <String, DateTime>{};
      for (final f in files) {
        try {
          mtimes[f.path] = (await f.stat()).modified;
        } catch (_) {
          mtimes[f.path] = DateTime.fromMillisecondsSinceEpoch(0);
        }
      }
      files.sort(
        (a, b) => (mtimes[a.path] ?? DateTime.fromMillisecondsSinceEpoch(0))
            .compareTo(
              mtimes[b.path] ?? DateTime.fromMillisecondsSinceEpoch(0),
            ),
      );
      // S3-10：与 browser 侧截图轮转同口径——一律删到 20（此前 >60 时保留
      // 59，与 browser_service >60 删到 20 不一致）。
      const keep = 20;
      while (files.length > keep) {
        final victim = files.removeAt(0);
        try {
          await victim.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<String> _describeFile(String path) async {
    try {
      final len = await File(path).length();
      return '约 $len 字节。';
    } catch (_) {
      return '';
    }
  }

  /// 全屏截图入口：region 校验→平台落盘（_grabRawShot）→收尾（_finalizeShot）。
  /// B3：region 可选区域截图（Windows 365 MCP crop 口径）——x/y/width/height
  /// 均给且合法时只截该区域（错误恢复期放大局部细节，不必全屏再裁）。
  Future<AgentToolResult> _screenshot(Map<String, dynamic> args) async {
    late final Directory dir;
    try {
      dir = await _shotsDir();
    } catch (e) {
      return AgentToolResult(ok: false, output: '截图目录不可写：$e');
    }
    // B3：region 解析（纯函数 judgeRegionForTest 同口径；C8 起与点击
    // 共用 resolveCoordinate 双口径——≤1000 归一化、>1000 像素）。
    final region = _regionOf(args);
    if (args.containsKey('x') ||
        args.containsKey('y') ||
        args.containsKey('width') ||
        args.containsKey('height')) {
      if (region == null) {
        return AgentToolResult(
          ok: false,
          output: 'computer_screenshot region 非法：x/y/width/height 须同时给出且 0<width,height≤10000、x/y≥0（坐标口径同点击：≤1000 归一化或屏幕像素）',
        );
      }
    }
    final stamp = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final file = File(p.join(dir.path, 'shot-$stamp.jpg'));
    final notes = StringBuffer();
    final failure = await _grabRawShot(file, region, notes: notes);
    if (failure != null) return failure;
    return _finalizeShot(file, dir, region: region, notes: notes);
  }

  /// 平台原始截图落盘（不含轮转/缩放/描述）。返回 null=成功，否则失败结果。
  /// B7：Linux 区域参数未生效时经 notes 如实标注（不谎报区域图）。
  Future<AgentToolResult?> _grabRawShot(
    File file,
    ({int x, int y, int width, int height})? region, {
    StringBuffer? notes,
  }) async {
    // 稳定帧复用同一路径时先删旧文件（Windows GDI+ Save 对现存文件可能失败）。
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
    if (Platform.isMacOS) {
      final extra = region == null
          ? <String>['-x', '-t', 'jpg', file.path]
          : <String>[
              '-x',
              '-t',
              'jpg',
              '-R',
              '${region.x},${region.y},${region.width},${region.height}',
              file.path,
            ];
      final r = await _run('screencapture', extra);
      if (r.exitCode != 0 || !await file.exists()) {
        return AgentToolResult(
          ok: false,
          output: '本机截图失败（screencapture）：${r.err.isEmpty ? 'exit=${r.exitCode}' : r.err}',
        );
      }
    } else if (Platform.isLinux) {
      // 依次尝试 gnome-screenshot / import(ImageMagick) / scrot。
      var ok = false;
      String lastErr = '';
      var r = region == null
          ? await _run('gnome-screenshot', ['-f', file.path])
          : await _run('gnome-screenshot', [
              '-f',
              file.path,
              // gnome-screenshot 无区域参数：区域走 import 裁剪（见下）。
            ]);
      if (r.exitCode == 0 && await file.exists()) {
        ok = true;
        // B7：gnome-screenshot 无区域参数——region 非空时如实标注全屏图。
        if (region != null) {
          notes?.write('⚠️ 区域参数未生效（gnome-screenshot 无区域参数），实际为全屏截图。\n');
        }
      } else {
        lastErr = r.err.isEmpty ? 'gnome-screenshot exit=${r.exitCode}' : r.err;
      }
      if (!ok) {
        // import：区域裁剪为 WxH+X+Y，全屏为 -window root。
        r = await _run('import', [
          if (region == null) '-window',
          if (region == null) 'root',
          if (region != null) '-crop',
          if (region != null) '${region.width}x${region.height}+${region.x}+${region.y}',
          file.path,
        ]);
        if (r.exitCode == 0 && await file.exists()) {
          ok = true;
        } else {
          lastErr = r.err.isEmpty ? 'import exit=${r.exitCode}' : r.err;
        }
      }
      if (!ok) {
        r = await _run('scrot', [file.path]);
        if (r.exitCode == 0 && await file.exists()) {
          ok = true;
          // B7：scrot 同口径——区域参数未生效时标注全屏图。
          if (region != null) {
            notes?.write('⚠️ 区域参数未生效（scrot 未传区域参数），实际为全屏截图。\n');
          }
        } else {
          lastErr = r.err.isEmpty ? 'scrot exit=${r.exitCode}' : r.err;
        }
      }
      if (!ok) {
        return AgentToolResult(
          ok: false,
          output:
              '本机截图失败：Linux 需 gnome-screenshot / ImageMagick(import) / scrot 任一（$lastErr）',
        );
      }
    } else if (Platform.isWindows) {
      // PowerShell：主屏截图存 JPEG，需 System.Windows.Forms + Drawing。
      const ps =
          r"Add-Type -AssemblyName System.Windows.Forms,System.Drawing; $b=[System.Windows.Forms.Screen]::PrimaryScreen.Bounds; $bmp=New-Object System.Drawing.Bitmap($b.Width,$b.Height); $g=[System.Drawing.Graphics]::FromImage($bmp); $g.CopyFromScreen($b.Location,[System.Drawing.Point]::Empty,$b.Size); $bmp.Save($env:MYIDE_SHOT,'System.Drawing.Imaging.ImageFormat::Jpeg');";
      final r = await _run(
        'powershell',
        [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          ps.replaceAll(
            r'$env:MYIDE_SHOT',
            "'${file.path.replaceAll("'", "''")}'",
          ),
        ],
        timeout: const Duration(seconds: 20),
      );
      if (r.exitCode != 0 || !await file.exists()) {
        return AgentToolResult(
          ok: false,
          output:
              '本机截图失败（PowerShell）：${r.err.isEmpty ? 'exit=${r.exitCode}' : r.err}',
        );
      }
      // B3：Windows 侧无原生区域参数——全屏落盘后按 region 裁剪
      // （DrawImage 需 Drawing2D.InterpolationMode，避免拉伸失真）。
      if (region != null) {
        final cropped = File('${file.path}.crop.jpg');
        final cropPs =
            "Add-Type -AssemblyName System.Drawing; "
            "\$src=[System.Drawing.Image]::FromFile('${file.path.replaceAll("'", "''")}'); "
            "\$dst=New-Object System.Drawing.Bitmap(${region.width},${region.height}); "
            "\$g=[System.Drawing.Graphics]::FromImage(\$dst); "
            "\$g.InterpolationMode=[System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic; "
            "\$g.DrawImage(\$src,(New-Object System.Drawing.Rectangle(0,0,${region.width},${region.height})),(New-Object System.Drawing.Rectangle(${region.x},${region.y},${region.width},${region.height})),[System.Drawing.GraphicsUnit]::Pixel); "
            "\$dst.Save('${cropped.path.replaceAll("'", "''")}','System.Drawing.Imaging.ImageFormat::Jpeg'); "
            "\$src.Dispose(); \$dst.Dispose();";
        final cr = await _run(
          'powershell',
          ['-NoProfile', '-NonInteractive', '-Command', cropPs],
          timeout: const Duration(seconds: 20),
        );
        if (cr.exitCode != 0) {
          return AgentToolResult(
            ok: false,
            output: '区域裁剪失败（PowerShell）：${cr.err.isEmpty ? 'exit=${cr.exitCode}' : cr.err}',
          );
        }
        // 裁剪产物即最终截图：替换原文件（原全屏图轮转名不变）。
        try {
          await file.delete();
          await cropped.rename(file.path);
        } catch (_) {}
      }
    } else {
      return AgentToolResult(ok: false, output: '当前平台不支持本机截图');
    }
    return null;
  }

  /// 有界读文件头（≤256KB，RandomAccessFile 不整文件读）解析 JPEG 尺寸。
  Future<({int w, int h})?> _shotDimensions(File file) async {
    RandomAccessFile? raf;
    try {
      raf = await file.open();
      final head = await raf.read(256 * 1024);
      return AgentComputerTools.jpegDimensionsForTest(head);
    } catch (_) {
      return null;
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  /// 流式 sha256（openRead 分块，不整文件读）——帧比较与去重口径。
  Future<String?> _fileHash(File file) async {
    try {
      final digest = await sha256.bind(file.openRead()).first;
      return digest.toString();
    } catch (_) {
      return null;
    }
  }

  /// A2：截图缩放（最长边 shotMaxEdge + 总像素 maxShotPixels + JPEG70，
  /// dsh 口径）。系统命令实现零新依赖：macOS sips / Windows System.Drawing
  /// 重编码 / Linux ImageMagick convert（缺失则降级原图并附注）。
  /// 返回最终图尺寸（缩放失败返回原尺寸），实际回传尺寸用于 A4 坐标兜底。
  Future<({int w, int h})?> _normalizeShot(
    File file,
    ({int w, int h})? shot,
    StringBuffer notes,
  ) async {
    if (shot == null) return null;
    final target = AgentComputerTools.scaledShotSizeForTest(
      shot.w,
      shot.h,
      maxEdge: shotMaxEdge,
    );
    if (target.w == shot.w && target.h == shot.h) return shot;
    var ok = false;
    if (Platform.isMacOS) {
      final edge = target.w > target.h ? target.w : target.h;
      final r = await _run(
        'sips',
        [
          '-Z',
          '$edge',
          '-s',
          'format',
          'jpeg',
          '-s',
          'formatOptions',
          '${AgentComputerTools.shotJpegQuality}',
          file.path,
        ],
        timeout: const Duration(seconds: 20),
      );
      ok = r.exitCode == 0;
    } else if (Platform.isWindows) {
      // FromFile 持锁：先存临时文件，Dispose 后替换原图。
      final tmp = '${file.path}.scaled.jpg';
      final ps =
          "Add-Type -AssemblyName System.Drawing; "
          "\$src=[System.Drawing.Image]::FromFile('${file.path.replaceAll("'", "''")}'); "
          "\$dst=New-Object System.Drawing.Bitmap(${target.w},${target.h}); "
          "\$g=[System.Drawing.Graphics]::FromImage(\$dst); "
          "\$g.InterpolationMode=[System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic; "
          "\$g.DrawImage(\$src,0,0,${target.w},${target.h}); "
          "\$enc=@([System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders())|Where-Object{\$_.MimeType -eq 'image/jpeg'}; "
          "\$ep=New-Object System.Drawing.Imaging.EncoderParameters(1); "
          "\$ep.Param[0]=New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality,${AgentComputerTools.shotJpegQuality}L); "
          "\$dst.Save('${tmp.replaceAll("'", "''")}',\$enc,\$ep); "
          "\$g.Dispose(); \$dst.Dispose(); \$src.Dispose();";
      final r = await _run(
        'powershell',
        ['-NoProfile', '-NonInteractive', '-Command', ps],
        timeout: const Duration(seconds: 20),
      );
      if (r.exitCode == 0) {
        try {
          await file.delete();
          await File(tmp).rename(file.path);
          ok = true;
        } catch (_) {}
      }
    } else if (Platform.isLinux) {
      final r = await _run(
        'convert',
        [
          file.path,
          '-resize',
          '${target.w}x${target.h}',
          '-quality',
          '${AgentComputerTools.shotJpegQuality}',
          file.path,
        ],
        timeout: const Duration(seconds: 20),
      );
      ok = r.exitCode == 0;
    }
    if (!ok) {
      notes.write('截图缩放未完成（系统缩放工具不可用/失败），按原图回传。\n');
      return shot;
    }
    return await _shotDimensions(file) ?? target;
  }

  /// 截图收尾：轮转→分辨率探测→有界读尺寸→缩放→内容hash去重→
  /// 构造输出与 modelImages（A1 视觉回传）。相同画面不重复附图省 token。
  Future<AgentToolResult> _finalizeShot(
    File file,
    Directory dir, {
    ({int x, int y, int width, int height})? region,
    StringBuffer? notes,
  }) async {
    await _rotateShots(dir);
    // S3-2：截图成功即探测/刷新分辨率缓存，并把分辨率透出给模型——
    // 归一化坐标(0~1000)可按「像素*1000/分辨率」反推，不再盲猜屏幕像素。
    await _probeScreenResolution();
    final nb = notes ?? StringBuffer();
    final rawDims = await _shotDimensions(file);
    final desc = await _describeFile(file.path);
    // A2：缩放后尺寸即模型实际看到的图——A4 坐标兜底必须用该口径。
    final finalDims = await _normalizeShot(file, rawDims, nb);
    if (finalDims != null) {
      _shotW = finalDims.w;
      _shotH = finalDims.h;
    }
    final hash = await _fileHash(file);
    final unchanged = hash != null && hash == _lastShotHash;
    if (hash != null) _lastShotHash = hash;
    // R-COORD-DPI：物理像素与逻辑点换算关系透出（DPR 用缩放前原图计算）。
    String resLine = '';
    if (_screenW != null && _screenH != null) {
      resLine = '屏幕（逻辑）分辨率: $_screenW x $_screenH（多显示器时为主屏口径）\n';
      if (rawDims != null) {
        final scaleX = rawDims.w / _screenW!;
        final scaleY = rawDims.h / _screenH!;
        final rounded = (scaleX + scaleY) / 2;
        final scaleStr = rounded >= 1.5
            ? rounded.round().toString()
            : rounded.toStringAsFixed(2);
        resLine += '截图物理像素: ${rawDims.w} x ${rawDims.h}（DPR≈$scaleStr）\n';
        if (rounded >= 1.2) {
          resLine +=
              '⚠️ 高分屏：截图像素 ÷ $scaleStr ≈ 点击坐标（逻辑点），不要直接用截图像素点击。\n';
        }
      }
    } else if (finalDims != null) {
      // A4：逻辑分辨率未知时归一化按截图像素近似换算（高分屏可能偏移）。
      resLine = '截图像素: ${finalDims.w} x ${finalDims.h}'
          '（屏幕逻辑分辨率未知：归一化坐标按截图像素近似换算，高分屏可能偏移，建议显式 coordinate_space="pixels"）\n';
    }
    if (finalDims != null &&
        rawDims != null &&
        (finalDims.w != rawDims.w || finalDims.h != rawDims.h)) {
      resLine += '回传图已缩放至 ${finalDims.w} x ${finalDims.h}'
          '（最长边$shotMaxEdge/总像素≤${AgentComputerTools.maxShotPixels}/JPEG${AgentComputerTools.shotJpegQuality}）\n';
    }
    // B2-9：截图即观测——重置连续交互计数（"观测后再动"闭环的观测侧）。
    _interactionsSinceObserve = 0;
    final regionLine = region == null
        ? ''
        : '区域截图: (${region.x},${region.y}) ${region.width}x${region.height}（屏幕像素）\n';
    final modelImages = <String>[];
    var visionLine = '';
    if (unchanged) {
      visionLine = '画面与上一张截图相同，无可见变化，未重复附图片（省 token）。\n';
    } else {
      try {
        // 缩放后文件（≤1.15MP/JPEG70，约100~400KB）整体读入构造 dataUrl。
        final bytes = await file.readAsBytes();
        modelImages.add('data:image/jpeg;base64,${base64Encode(bytes)}');
        visionLine = '截图已随本结果作为图片附件回传（视觉模型可直接在图上定位坐标）。\n';
      } catch (_) {
        visionLine = '截图图片读取失败，仅返回路径文本。\n';
      }
    }
    return _untrusted(
      'computer_screenshot',
      '本机截图已存 ${file.path}，$desc'
      '$regionLine'
      '$resLine'
      '$visionLine'
      '${nb.toString()}'
      '下一步如需点击请先在截图上定位，坐标按上方换算说明处理后再调 computer_click'
      '（支持 0-1000 归一化或屏幕像素；像素坐标请显式传 coordinate_space="pixels"，'
      '默认 normalized 会把 ≤1000 的值按归一化换算）。',
      modelImages: modelImages,
    );
  }

  /// A3：单帧抓取（全屏原始图）并返回内容 hash；失败返回 null。
  Future<String?> _grabShotTo(File file) async {
    final failure = await _grabRawShot(file, null);
    if (failure != null) return null;
    return _fileHash(file);
  }

  /// A3：动作后自动稳定截图并合并结果——settleMs 后逐帧比较（两帧相同
  /// 即稳定提前结束，总预算 stableFrameBudgetMs），最终帧走 _finalizeShot
  /// 回传；与上一张相同则只附注无可见变化；失败不掩盖动作成功。
  Future<AgentToolResult> _attachAutoShot(
    String name,
    AgentToolResult result,
  ) async {
    const failNote = '（动作后自动截图失败，请 computer_screenshot 手动观测）';
    try {
      final dir = await _shotsDir();
      final stamp = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
      final file = File(p.join(dir.path, 'shot-$stamp.jpg'));
      await Future<void>.delayed(
        Duration(milliseconds: shotSettleMs.clamp(100, 2500)),
      );
      var hash = await _grabShotTo(file);
      if (hash == null) return _extendResult(result, note: failNote);
      final sw = Stopwatch()..start();
      var stable = false;
      while (sw.elapsedMilliseconds < AgentComputerTools.stableFrameBudgetMs) {
        await Future<void>.delayed(
          const Duration(milliseconds: AgentComputerTools.stableFrameIntervalMs),
        );
        final h = await _grabShotTo(file);
        if (h == null) return _extendResult(result, note: failNote);
        if (h == hash) {
          stable = true;
          break;
        }
        hash = h;
      }
      final shot = await _finalizeShot(file, dir);
      return _extendResult(
        result,
        shot: shot,
        note: stable
            ? null
            : '（画面在 ${AgentComputerTools.stableFrameBudgetMs}ms 内未完全静止，已回传最后一帧）',
      );
    } catch (e) {
      return _extendResult(result, note: '（动作后自动截图异常：$e）');
    }
  }

  /// B2/C1：macOS 前台应用进程名（System Events frontmost，5s 超时）；
  /// 非 macOS/查询失败返回 null（调用方降级，不谎报已确认）。
  Future<String?> _frontmostAppName() async {
    if (!Platform.isMacOS) return null;
    try {
      final r = await _run(
        'osascript',
        [
          '-e',
          'tell application "System Events" to get name of first application process whose frontmost is true',
        ],
        timeout: const Duration(seconds: 5),
      );
      if (r.exitCode != 0) return null;
      final name = r.out.trim();
      return name.isEmpty ? null : name;
    } catch (_) {
      return null;
    }
  }

  /// B2：前台禁用守卫（dsh"永不操作自身+密码管理器默认禁止"）。
  /// blocked=拒绝文案；note=降级附注（查询不可用放行但明示未检查）。
  Future<({String? blocked, String? note})> _frontmostGuard() async {
    if (!Platform.isMacOS) return (blocked: null, note: null);
    final name = await _frontmostAppName();
    if (name == null) {
      return (
        blocked: null,
        note: '（前台应用未确认：System Events 查询不可用，本次未执行禁用名单检查）',
      );
    }
    final list = blockedApps ?? AgentComputerTools.defaultBlockedAppsForTest();
    if (AgentComputerTools.isBlockedAppForTest(name, list)) {
      return (
        blocked: '已拒绝：前台应用 "$name" 在禁止操控列表（保护 IDE 自身与密码管理器）。'
            '请切换到目标应用，或在设置→电脑控制调整禁用列表。',
        note: null,
      );
    }
    return (blocked: null, note: null);
  }
}

/// 极简 RTF → 纯文本（零依赖，尽力而为）。
///
/// RTF 是带控制字的文本格式（`{\rtf1 ...}`），不是 ZIP/OOXML。这里只覆盖
/// 可读正文所需的最小子集：
/// - `\par` / `\line` 换行，`\tab` 制表，`\~` 不间断空格；
/// - `\uN` Unicode 码点（含负数有符号 16 位归一），并跳过其后一个 ANSI 回退
///   字符（Word 中文常写 `\u20013?` 或 `\u20013\'d6\'d0`，回退 `?`/GBK 字节
///   不应与 Unicode 正文重复显示）；
/// - `\'hh` 十六进制代码页字节一律不输出：现代 Word 对非 ASCII 多以 `\uN`
///   给出，忽略回退字节可避免 GBK 双字节被按 latin1 误读成乱码/重复；
/// - `\\` `\{` `\}` 转义为字面字符；
/// - 跳过 `fonttbl`/`colortbl`/`stylesheet`/`info`/`pict`/`object` 等目标组
///   （这些组含大量非正文控制字/二进制），按 `{}` 嵌套正确定位组尾。
///
/// 复杂样式、嵌入对象、老式纯 ANSI 代码页文档不保证完整；这类文件在 UI 由
/// 「外部打开」交系统应用兜底。纯函数、无 Flutter 依赖，可直接单测。
String rtfToPlainText(String rtf) {
  final out = StringBuffer();
  final n = rtf.length;
  var i = 0;

  // 组栈：true 表示该组是被跳过的目标组或嵌套在跳过组内，整组忽略到匹配 `}`。
  final skipStack = <bool>[];
  final unicodeFallbackStack = <int>[];
  var unicodeFallbackCount = 1;
  var pendingUnicodeFallback = 0;

  bool skipping() => skipStack.isNotEmpty && skipStack.last;

  // 判断位置 i 的 '{' 是否开启一个应整体跳过的目标组（{\fonttbl ...}、{\*\shppict} 等）。
  bool startsSkippableDestination(int bracePos) {
    var j = bracePos + 1;
    while (j < n && (rtf[j] == ' ' || rtf[j] == '\t' || rtf[j] == '\n')) {
      j++;
    }
    // 可选 {\*\destination}：先吃 \* 再吃空白。
    if (j + 1 < n && rtf[j] == '\\' && rtf[j + 1] == '*') {
      j += 2;
      while (j < n && rtf[j] == ' ') {
        j++;
      }
    }
    if (j >= n || rtf[j] != '\\') return false;
    final wordStart = j + 1;
    var k = wordStart;
    while (k < n && _isAlpha(rtf[k])) {
      k++;
    }
    if (k == wordStart) return false;
    const destinations = {
      'fonttbl',
      'colortbl',
      'stylesheet',
      'info',
      'themedata',
      'datastore',
      'pict',
      'object',
      'shppict',
      'xmlopen',
      'filetbl',
      'colorschememapping',
      'latentstyles',
      'rsidtbl',
      'listtables',
      'listoverridetable',
      'revtbl',
      'annotationtbl',
      'generator',
      'mmathPr',
    };
    return destinations.contains(rtf.substring(wordStart, k).toLowerCase());
  }

  while (i < n) {
    final c = rtf[i];

    if (c == '{') {
      final skip = startsSkippableDestination(i);
      skipStack.add(skip || (skipStack.isNotEmpty && skipStack.last));
      unicodeFallbackStack.add(unicodeFallbackCount);
      pendingUnicodeFallback = 0;
      i++;
      continue;
    }
    if (c == '}') {
      if (skipStack.isNotEmpty) skipStack.removeLast();
      if (unicodeFallbackStack.isNotEmpty) {
        unicodeFallbackCount = unicodeFallbackStack.removeLast();
      }
      pendingUnicodeFallback = 0;
      i++;
      continue;
    }
    if (skipping()) {
      i++;
      continue;
    }

    if (c == '\\') {
      // ANSI 回退字节：\\uN 后最多 ucN 个字符；忽略 \'hh 序列避免代码页乱码。
      if (i + 3 < n && rtf[i + 1] == "'") {
        i += 4;
        if (pendingUnicodeFallback > 0) pendingUnicodeFallback--;
        continue;
      }
      if (i + 1 < n) {
        final next = rtf[i + 1];
        // 转义字面：\\ \{ \}
        if (next == '\\' || next == '{' || next == '}') {
          if (pendingUnicodeFallback > 0) {
            pendingUnicodeFallback--;
          } else {
            out.write(next);
          }
          i += 2;
          continue;
        }
        // 控制符号（\~ 不间断空格、\- 可选连字符等）：非字母，单字符。
        if (!_isAlpha(next)) {
          if (next == '~' && pendingUnicodeFallback == 0) out.write(' ');
          if (pendingUnicodeFallback > 0) pendingUnicodeFallback--;
          i += 2;
          continue;
        }
      }

      // 字母控制字。
      final wordStart = i + 1;
      var j = wordStart;
      while (j < n && _isAlpha(rtf[j])) {
        j++;
      }
      final word = rtf.substring(wordStart, j).toLowerCase();
      // 可选数字参数（含负号）。
      var param = 0;
      if (j < n && (rtf[j] == '-' || _isDigit(rtf[j]))) {
        final ns = j;
        if (rtf[j] == '-') j++;
        while (j < n && _isDigit(rtf[j])) {
          j++;
        }
        param = int.tryParse(rtf.substring(ns, j)) ?? 0;
      }
      // 控制字后的单个空格是分隔符，属于控制字本身，消费不输出。
      if (j < n && rtf[j] == ' ') j++;
      i = j;

      switch (word) {
        case 'par':
        case 'line':
          out.write('\n');
          pendingUnicodeFallback = 0;
          break;
        case 'tab':
          out.write('\t');
          pendingUnicodeFallback = 0;
          break;
        case 'uc':
          unicodeFallbackCount = param.clamp(0, 16);
          pendingUnicodeFallback = 0;
          break;
        case 'u':
          var code = param;
          if (code < 0) code += 65536; // 有符号 16 位归一到 Unicode 码点。
          // B1（2026-12-22）：码点范围钳制——writeCharCode 合法域 0..0x10FFFF，
          // 损坏/畸形生成器写出 \u99999999 之类超大码点会抛 RangeError，
          // 穿透整篇抽取被 extract 的 catch-all 吞掉（全量静默丢失）。
          // 超限码点跳过不写，其余正文照常。
          if (code > 0 && code <= 0x10FFFF) out.writeCharCode(code);
          // 随后最多 ucN 个 ANSI 回退字符不输出。注意（2026-12-22 复核）：
          // 控制字后的单个空格是终止符（上方通用逻辑已消费），其后的字符
          // 仍属 ucN 个 ANSI 回退字符——\u20013 keep 吞 k 是 MS-RTF 规范
          // 行为（uc1），不是缺陷，勿"修复"。
          pendingUnicodeFallback = unicodeFallbackCount;
          break;
        default:
          // b/i/fs/f0/ql/... 样式与开关控制字：纯文本视图忽略。
          if (pendingUnicodeFallback > 0) {
            // 控制字不算 ANSI 回退字符，保持待吞计数。
          }
          break;
      }
      continue;
    }

    // 普通字面字符。
    if (pendingUnicodeFallback > 0) {
      // \uN 后的 ANSI 回退字符（Word 常写 '?'），按 ucN 计数吞掉。
      pendingUnicodeFallback--;
      i++;
      continue;
    }
    if (c == '~') {
      out.write(' ');
    } else if (c != '\r') {
      out.write(c);
    }
    i++;
  }

  return out.toString();
}

bool _isAlpha(String ch) {
  if (ch.isEmpty) return false;
  final c = ch.codeUnitAt(0);
  return (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);
}

bool _isDigit(String ch) {
  if (ch.isEmpty) return false;
  final c = ch.codeUnitAt(0);
  return c >= 0x30 && c <= 0x39;
}

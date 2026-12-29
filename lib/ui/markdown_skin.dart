import 'package:flutter/material.dart';

import '../settings/settings_store.dart';
import '../theme/app_colors.dart';

/// Markdown 视觉皮肤（与排版档位 [MarkdownPreviewStyle] 正交）。
///
/// 为什么要有这一层：此前 `appMarkdownStyleSheet` 只按「档位」调字号/间距，
/// 颜色与装饰全写死一套——表头一种底色、引用一根蓝条、分隔线一种粗细，
/// 用户看到的永远是同一副面孔，也没法换。这里把「装饰」抽成皮肤：
/// 每套皮肤只决定**视觉语言**（标题配色、表格是网格还是斑马、引用是左侧
/// 色条还是圆角色块、行内码是彩色还是灰底、链接是否带下划线、分隔线样式），
/// 字号/间距仍由档位决定，两者可以任意组合。
///
/// 纯数据 + 纯函数，不持有 widget、不缓存颜色，亮暗主题切换走 [IdeColors]。
enum MarkdownSkin {
  /// 默认：Trae / Codex 那种极简卡片风（现状观感，零回归）。
  trae,

  /// GitHub 文档风：表格斑马纹 + 圆角网格、灰色引用条、行内码灰底。
  github,

  /// Notion 书卷风：无网格线只用浅分隔、圆角色块引用、斜体引用正文、
  /// 行内码柔和强调色。
  notion,

  /// 强调风：标题/链接/引用条统一走强调色，适合投影与大屏演示。
  vivid,

  /// 印刷风：全灰阶单色，无斑马纹、全框细线表格、链接靠下划线区分。
  mono,

  /// 暖纸风：偏暖的灰阶 + 圆角宽网格 + 圆角浅色引用块，长文更耐读。
  warm,

  /// 终端风：等宽字感、行内码与链接走终端绿、表格走细绿框。
  terminal,

  /// 海洋风：标题/表头/引用走信息蓝，圆角卡片，适合技术文档。
  ocean,

  /// 森林风：标题与引用走成功绿，条纹表格，长清单不刺眼。
  forest,

  /// 琥珀风：标题走警告橙，暖灰全框表格，重点段落醒目。
  amber,

  /// 樱粉风：标题与链接走固定樱粉（亮暗各有对比度取值）。
  rose,

  /// 霓虹风：暗底强调，标题/链接/边框走高亮信息色，适合大屏演示。
  neon;

  /// 持久化键（SettingsStore 存的就是 name）。
  static MarkdownSkin fromName(String? name) {
    for (final s in MarkdownSkin.values) {
      if (s.name == name) return s;
    }
    return MarkdownSkin.trae;
  }

  String get label => switch (this) {
    MarkdownSkin.trae => '简洁',
    MarkdownSkin.github => '文档',
    MarkdownSkin.notion => '书卷',
    MarkdownSkin.vivid => '强调',
    MarkdownSkin.mono => '印刷',
    MarkdownSkin.warm => '暖纸',
    MarkdownSkin.terminal => '终端',
    MarkdownSkin.ocean => '海洋',
    MarkdownSkin.forest => '森林',
    MarkdownSkin.amber => '琥珀',
    MarkdownSkin.rose => '樱粉',
    MarkdownSkin.neon => '霓虹',
  };

  String get description => switch (this) {
    MarkdownSkin.trae => '极简卡片：细网格表格、单一强调色引用条',
    MarkdownSkin.github => 'GitHub 文档：斑马纹表格、灰色引用条、灰底行内码',
    MarkdownSkin.notion => 'Notion 书卷：无网格线、圆角色块引用、斜体引言',
    MarkdownSkin.vivid => '强调：标题与链接统一强调色，投影更清楚',
    MarkdownSkin.mono => '印刷：全灰阶单色、全框细线表格、链接靠下划线',
    MarkdownSkin.warm => '暖纸：宽网格圆角表格、圆角浅底引用，长文耐读',
    MarkdownSkin.terminal => '终端：等宽感、行内码与链接走终端绿、细绿框表格',
    MarkdownSkin.ocean => '海洋：标题与表头走信息蓝、圆角卡片、蓝色引用条',
    MarkdownSkin.forest => '森林：标题与引用走成功绿、条纹表格、清单耐读',
    MarkdownSkin.amber => '琥珀：标题走警告橙、暖灰全框表格、重点醒目',
    MarkdownSkin.rose => '樱粉：标题与链接走樱粉、圆角浅底引用、柔和不刺眼',
    MarkdownSkin.neon => '霓虹：高亮信息色标题与细亮框、暗底大屏更抓眼',
  };
}

/// 当前生效的皮肤（全局设置项）。聊天、流式区、悬浮窗、文件预览统一走这里，
/// 避免"预览换了皮肤聊天气泡没换"的同屏割裂；设置未初始化（单测/首帧）回落
/// [MarkdownSkin.trae]，即改造前的现状观感。
MarkdownSkin currentMarkdownSkin() =>
    MarkdownSkin.fromName(SettingsStore.maybeInstance?.markdownSkinName);

/// 一套皮肤在给定主题下的具体取值。每次 build 现算，不缓存（字段少、
/// 纯色值运算，成本远低于重建 TextStyle）。
class MarkdownSkinTheme {
  const MarkdownSkinTheme({
    required this.h1,
    required this.h2,
    required this.h3,
    required this.h4,
    required this.headingLetterSpacing,
    required this.headingWeight,
    required this.inlineCodeFg,
    required this.inlineCodeBg,
    required this.link,
    required this.linkUnderline,
    required this.strongWeight,
    required this.tableHeadFg,
    required this.tableHeadFill,
    required this.tableZebraFill,
    required this.tableBorder,
    required this.tableRadius,
    required this.tableCellBoost,
    required this.quoteBorder,
    required this.quoteFill,
    required this.quoteItalic,
    required this.quoteRadius,
    required this.rule,
    required this.blockSpacingScale,
    required this.listBullet,
    required this.ruleGap,
    this.markFg,
    this.markBg,
  });

  final Color h1;
  final Color h2;
  final Color h3;
  final Color h4;
  final double headingLetterSpacing;
  final FontWeight headingWeight;
  final Color inlineCodeFg;
  final Color inlineCodeBg;
  final Color link;
  final bool linkUnderline;
  final FontWeight strongWeight;
  final Color tableHeadFg;
  final Color tableHeadFill;
  final Color? tableZebraFill;
  final TableBorder tableBorder;
  final BorderRadius tableRadius;
  final EdgeInsets tableCellBoost;
  final Color quoteBorder;
  final Color quoteFill;
  final bool quoteItalic;
  final BorderRadius quoteRadius;
  final BoxDecoration rule;
  final double blockSpacingScale;
  final Color listBullet;

  /// 分隔线上下留白（皮肤可以拉大或收紧）。
  final double ruleGap;

  /// `==高亮==` 的前景/底色：可空，未指定时回落行内码配色（皮肤少改一处）。
  final Color? markFg;
  final Color? markBg;

  Color get highlightFg => markFg ?? inlineCodeFg;
  Color get highlightBg => markBg ?? inlineCodeBg;

  static MarkdownSkinTheme of(MarkdownSkin skin, IdeColors colors) {
    // 樱粉/霓虹用固定色（IdeColors 没有粉/霓虹档），按亮暗分别取对比度。
    final dark = colors.canvas.computeLuminance() < 0.4;
    switch (skin) {
      case MarkdownSkin.ocean:
        return MarkdownSkinTheme(
          h1: colors.statusInfo,
          h2: colors.statusInfo,
          h3: colors.textPrimary,
          h4: colors.textPrimary,
          headingLetterSpacing: -0.1,
          headingWeight: FontWeight.w700,
          inlineCodeFg: colors.statusInfo,
          inlineCodeBg: colors.panelHover,
          link: colors.statusInfo,
          linkUnderline: true,
          strongWeight: FontWeight.w700,
          tableHeadFg: colors.textPrimary,
          tableHeadFill: colors.statusInfo.withValues(alpha: 0.12),
          tableZebraFill: colors.panelHover.withValues(alpha: 0.4),
          tableBorder: TableBorder.all(
            color: colors.statusInfo.withValues(alpha: 0.3),
            width: 0.8,
            borderRadius: BorderRadius.circular(6),
          ),
          tableRadius: BorderRadius.circular(6),
          tableCellBoost: const EdgeInsets.symmetric(
            vertical: 3,
            horizontal: 3,
          ),
          quoteBorder: colors.statusInfo,
          quoteFill: colors.statusInfo.withValues(alpha: 0.08),
          quoteItalic: false,
          quoteRadius: BorderRadius.circular(6),
          rule: BoxDecoration(
            border: Border(
              top: BorderSide(color: colors.statusInfo.withValues(alpha: 0.3)),
            ),
          ),
          blockSpacingScale: 1.05,
          listBullet: colors.statusInfo,
          ruleGap: 6,
        );
      case MarkdownSkin.forest:
        return MarkdownSkinTheme(
          h1: colors.statusOk,
          h2: colors.statusOk,
          h3: colors.textPrimary,
          h4: colors.textPrimary,
          headingLetterSpacing: -0.1,
          headingWeight: FontWeight.w700,
          inlineCodeFg: colors.statusOk,
          inlineCodeBg: colors.panelHover,
          link: colors.statusOk,
          linkUnderline: false,
          strongWeight: FontWeight.w700,
          tableHeadFg: colors.statusOk,
          tableHeadFill: colors.statusOk.withValues(alpha: 0.1),
          tableZebraFill: colors.panelHover.withValues(alpha: 0.45),
          tableBorder: TableBorder.symmetric(
            inside: BorderSide(color: colors.border, width: 0.8),
            outside: BorderSide(color: colors.statusOk.withValues(alpha: 0.25)),
          ),
          tableRadius: BorderRadius.circular(4),
          tableCellBoost: const EdgeInsets.symmetric(
            vertical: 3,
            horizontal: 3,
          ),
          quoteBorder: colors.statusOk,
          quoteFill: Colors.transparent,
          quoteItalic: false,
          quoteRadius: BorderRadius.zero,
          rule: BoxDecoration(
            border: Border(
              top: BorderSide(color: colors.statusOk.withValues(alpha: 0.3)),
            ),
          ),
          blockSpacingScale: 1.08,
          listBullet: colors.statusOk,
          ruleGap: 6,
        );
      case MarkdownSkin.amber:
        return MarkdownSkinTheme(
          h1: colors.statusWarn,
          h2: colors.statusWarn,
          h3: colors.textPrimary,
          h4: colors.textSecondary,
          headingLetterSpacing: 0,
          headingWeight: FontWeight.w700,
          inlineCodeFg: colors.statusWarn,
          inlineCodeBg: colors.panelHover,
          link: colors.statusWarn,
          linkUnderline: true,
          strongWeight: FontWeight.w700,
          tableHeadFg: colors.textPrimary,
          tableHeadFill: colors.statusWarn.withValues(alpha: 0.12),
          tableZebraFill: null,
          tableBorder: TableBorder.all(color: colors.borderStrong, width: 0.8),
          tableRadius: BorderRadius.zero,
          tableCellBoost: const EdgeInsets.symmetric(
            vertical: 2,
            horizontal: 2,
          ),
          quoteBorder: colors.statusWarn,
          quoteFill: colors.statusWarn.withValues(alpha: 0.07),
          quoteItalic: false,
          quoteRadius: BorderRadius.zero,
          rule: BoxDecoration(
            border: Border(
              top: BorderSide(color: colors.statusWarn.withValues(alpha: 0.35)),
            ),
          ),
          blockSpacingScale: 1.0,
          listBullet: colors.statusWarn,
          ruleGap: 6,
        );
      case MarkdownSkin.rose:
        final rose = dark ? const Color(0xFFF2A0BE) : const Color(0xFFC2185B);
        return MarkdownSkinTheme(
          h1: rose,
          h2: rose,
          h3: colors.textPrimary,
          h4: colors.textSecondary,
          headingLetterSpacing: -0.2,
          headingWeight: FontWeight.w600,
          inlineCodeFg: rose,
          inlineCodeBg: colors.panelHover,
          link: rose,
          linkUnderline: true,
          strongWeight: FontWeight.w600,
          tableHeadFg: colors.textPrimary,
          tableHeadFill: colors.panelHover,
          tableZebraFill: null,
          tableBorder: TableBorder.all(
            color: colors.border,
            width: 0.8,
            borderRadius: BorderRadius.circular(10),
          ),
          tableRadius: BorderRadius.circular(10),
          tableCellBoost: const EdgeInsets.symmetric(
            vertical: 3,
            horizontal: 4,
          ),
          quoteBorder: rose,
          quoteFill: colors.panelHover.withValues(alpha: 0.6),
          quoteItalic: true,
          quoteRadius: BorderRadius.circular(8),
          rule: BoxDecoration(
            border: Border(top: BorderSide(color: rose.withValues(alpha: 0.3))),
          ),
          blockSpacingScale: 1.1,
          listBullet: rose,
          ruleGap: 8,
          markFg: colors.textPrimary,
          markBg: rose.withValues(alpha: 0.18),
        );
      case MarkdownSkin.neon:
        final neon = dark ? const Color(0xFF7CF5E2) : const Color(0xFF00897B);
        return MarkdownSkinTheme(
          h1: neon,
          h2: colors.statusInfo,
          h3: colors.textPrimary,
          h4: colors.textPrimary,
          headingLetterSpacing: 0.3,
          headingWeight: FontWeight.w800,
          inlineCodeFg: neon,
          inlineCodeBg: colors.panelHover,
          link: colors.statusInfo,
          linkUnderline: true,
          strongWeight: FontWeight.w800,
          tableHeadFg: neon,
          tableHeadFill: colors.panelHover,
          tableZebraFill: null,
          tableBorder: TableBorder.all(
            color: neon.withValues(alpha: 0.45),
            width: 1,
          ),
          tableRadius: BorderRadius.zero,
          tableCellBoost: EdgeInsets.zero,
          quoteBorder: neon,
          quoteFill: neon.withValues(alpha: 0.08),
          quoteItalic: false,
          quoteRadius: BorderRadius.zero,
          rule: BoxDecoration(
            border: Border(
              top: BorderSide(color: neon.withValues(alpha: 0.45), width: 1.2),
            ),
          ),
          blockSpacingScale: 1.0,
          listBullet: neon,
          ruleGap: 6,
          markFg: colors.textPrimary,
          markBg: neon.withValues(alpha: 0.22),
        );
      case MarkdownSkin.trae:
        return MarkdownSkinTheme(
          h1: colors.textPrimary,
          h2: colors.textPrimary,
          h3: colors.textPrimary,
          h4: colors.textPrimary,
          headingLetterSpacing: 0,
          headingWeight: FontWeight.w700,
          inlineCodeFg: colors.accent,
          inlineCodeBg: colors.panelHover,
          link: colors.accent,
          linkUnderline: true,
          strongWeight: FontWeight.w700,
          tableHeadFg: colors.textPrimary,
          tableHeadFill: colors.panelHover,
          tableZebraFill: null,
          tableBorder: TableBorder.all(color: colors.border),
          tableRadius: BorderRadius.zero,
          tableCellBoost: EdgeInsets.zero,
          quoteBorder: colors.accent,
          quoteFill: colors.panelHover.withValues(alpha: 0.45),
          quoteItalic: false,
          quoteRadius: BorderRadius.zero,
          rule: BoxDecoration(
            border: Border(
              top: BorderSide(color: colors.borderStrong, width: 1),
            ),
          ),
          blockSpacingScale: 1.0,
          listBullet: colors.textSecondary,
          ruleGap: 4,
        );
      case MarkdownSkin.github:
        return MarkdownSkinTheme(
          h1: colors.textPrimary,
          h2: colors.textPrimary,
          h3: colors.textPrimary,
          h4: colors.textPrimary,
          headingLetterSpacing: -0.2,
          headingWeight: FontWeight.w700,
          // GitHub 的行内码是灰底不彩色，靠底色区分而不是文本色。
          inlineCodeFg: colors.textPrimary,
          inlineCodeBg: colors.panelHover,
          link: colors.accent,
          linkUnderline: false,
          strongWeight: FontWeight.w700,
          tableHeadFg: colors.textPrimary,
          tableHeadFill: colors.panelHover,
          tableZebraFill: colors.panelHover.withValues(alpha: 0.4),
          tableBorder: TableBorder.all(
            color: colors.border,
            width: 0.8,
            borderRadius: BorderRadius.circular(6),
          ),
          tableRadius: BorderRadius.circular(6),
          tableCellBoost: const EdgeInsets.symmetric(
            vertical: 1,
            horizontal: 2,
          ),
          quoteBorder: colors.borderStrong,
          quoteFill: Colors.transparent,
          quoteItalic: false,
          quoteRadius: BorderRadius.zero,
          rule: BoxDecoration(
            border: Border(top: BorderSide(color: colors.border, width: 1)),
          ),
          blockSpacingScale: 1.05,
          listBullet: colors.textSecondary,
          ruleGap: 6,
        );
      case MarkdownSkin.notion:
        return MarkdownSkinTheme(
          h1: colors.textPrimary,
          h2: colors.textPrimary,
          h3: colors.textPrimary,
          h4: colors.textSecondary,
          // Notion 标题字距略收、字重偏 600，读起来更"书"。
          headingLetterSpacing: -0.4,
          headingWeight: FontWeight.w600,
          inlineCodeFg: colors.accent,
          inlineCodeBg: colors.accentSoft,
          link: colors.textPrimary,
          linkUnderline: true,
          strongWeight: FontWeight.w600,
          tableHeadFg: colors.textSecondary,
          tableHeadFill: Colors.transparent,
          // 无网格线，只有行间细线：靠 TableBorder.symmetric 的 inside 画。
          tableZebraFill: null,
          tableBorder: TableBorder.symmetric(
            inside: BorderSide(color: colors.border, width: 0.8),
          ),
          tableRadius: BorderRadius.zero,
          tableCellBoost: const EdgeInsets.symmetric(
            vertical: 4,
            horizontal: 4,
          ),
          quoteBorder: Colors.transparent,
          quoteFill: colors.accentSoft.withValues(alpha: 0.16),
          quoteItalic: true,
          quoteRadius: BorderRadius.circular(8),
          rule: BoxDecoration(
            border: Border(top: BorderSide(color: colors.divider, width: 1)),
          ),
          blockSpacingScale: 1.15,
          listBullet: colors.textMuted,
          ruleGap: 8,
        );
      case MarkdownSkin.vivid:
        return MarkdownSkinTheme(
          h1: colors.accent,
          h2: colors.accent,
          h3: colors.textPrimary,
          h4: colors.textPrimary,
          headingLetterSpacing: 0.1,
          headingWeight: FontWeight.w800,
          inlineCodeFg: colors.accent,
          inlineCodeBg: colors.accentSoft,
          link: colors.accent,
          linkUnderline: true,
          strongWeight: FontWeight.w800,
          tableHeadFg: colors.textPrimary,
          // 注意 accentSoft 自带 alpha（亮 0x30 / 暗 0x24），再 withValues 是
          // 覆盖而非叠加，用力过猛会让表头变成饱和蓝底、字看不清。
          tableHeadFill: colors.accentSoft,
          tableZebraFill: colors.panelHover.withValues(alpha: 0.45),
          tableBorder: TableBorder.all(
            color: colors.accent.withValues(alpha: 0.35),
            width: 1,
            borderRadius: BorderRadius.circular(8),
          ),
          tableRadius: BorderRadius.circular(8),
          tableCellBoost: const EdgeInsets.symmetric(
            vertical: 2,
            horizontal: 2,
          ),
          quoteBorder: colors.accent,
          quoteFill: colors.accentSoft,
          quoteItalic: false,
          quoteRadius: BorderRadius.circular(6),
          rule: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: colors.accent.withValues(alpha: 0.4),
                width: 1.5,
              ),
            ),
          ),
          blockSpacingScale: 1.0,
          listBullet: colors.accent,
          ruleGap: 6,
        );
      case MarkdownSkin.mono:
        // 印刷：只用灰阶。层级靠字重与极细线条表达，不用彩色——
        // 黑白打印/截图分享时不会有色块被压成脏灰。
        return MarkdownSkinTheme(
          h1: colors.textPrimary,
          h2: colors.textPrimary,
          h3: colors.textPrimary,
          h4: colors.textPrimary,
          headingLetterSpacing: -0.1,
          headingWeight: FontWeight.w700,
          inlineCodeFg: colors.textPrimary,
          inlineCodeBg: colors.panelHover,
          link: colors.textPrimary,
          linkUnderline: true,
          strongWeight: FontWeight.w700,
          tableHeadFg: colors.textPrimary,
          tableHeadFill: Colors.transparent,
          tableZebraFill: null,
          tableBorder: TableBorder.all(color: colors.borderStrong, width: 0.8),
          tableRadius: BorderRadius.zero,
          tableCellBoost: const EdgeInsets.symmetric(
            vertical: 2,
            horizontal: 2,
          ),
          quoteBorder: colors.textMuted,
          quoteFill: Colors.transparent,
          quoteItalic: false,
          quoteRadius: BorderRadius.zero,
          rule: BoxDecoration(
            border: Border(
              top: BorderSide(color: colors.borderStrong, width: 0.8),
            ),
          ),
          blockSpacingScale: 1.0,
          listBullet: colors.textMuted,
          ruleGap: 6,
        );
      case MarkdownSkin.warm:
        // 暖纸：宽圆角网格 + 浅底圆角引用块，段落更松（×1.1），
        // 适合读长文档；行内码不用彩色，避免整页花花绿绿。
        return MarkdownSkinTheme(
          h1: colors.textPrimary,
          h2: colors.textPrimary,
          h3: colors.textPrimary,
          h4: colors.textSecondary,
          headingLetterSpacing: -0.2,
          headingWeight: FontWeight.w700,
          inlineCodeFg: colors.textPrimary,
          inlineCodeBg: colors.panelHover,
          link: colors.accent,
          linkUnderline: true,
          strongWeight: FontWeight.w700,
          tableHeadFg: colors.textPrimary,
          tableHeadFill: colors.panelHover,
          tableZebraFill: colors.panelHover.withValues(alpha: 0.45),
          // 暖纸只用「内横线 + 圆角外框」的宽网格，竖线靠行间留白区隔。
          tableBorder: TableBorder.all(
            color: colors.border,
            width: 0.8,
            borderRadius: BorderRadius.circular(10),
          ),
          tableRadius: BorderRadius.circular(10),
          tableCellBoost: const EdgeInsets.symmetric(
            vertical: 4,
            horizontal: 4,
          ),
          quoteBorder: colors.statusWarn,
          quoteFill: colors.panelHover.withValues(alpha: 0.6),
          quoteItalic: false,
          quoteRadius: BorderRadius.circular(8),
          rule: BoxDecoration(
            border: Border(top: BorderSide(color: colors.divider, width: 1)),
          ),
          blockSpacingScale: 1.1,
          listBullet: colors.textSecondary,
          ruleGap: 8,
        );
      case MarkdownSkin.terminal:
        // 终端：等宽观感靠字距 + 终端绿点缀（行内码、链接、引用条、表格框）。
        // 绿用 statusOk 而不是自定义色，亮暗两套主题都已调过对比度。
        return MarkdownSkinTheme(
          h1: colors.statusOk,
          h2: colors.statusOk,
          h3: colors.textPrimary,
          h4: colors.textPrimary,
          headingLetterSpacing: 0.2,
          headingWeight: FontWeight.w700,
          inlineCodeFg: colors.statusOk,
          inlineCodeBg: colors.panelHover,
          link: colors.statusInfo,
          linkUnderline: true,
          strongWeight: FontWeight.w700,
          tableHeadFg: colors.statusOk,
          tableHeadFill: colors.panelHover,
          tableZebraFill: null,
          tableBorder: TableBorder.all(
            color: colors.statusOk.withValues(alpha: 0.35),
            width: 0.8,
          ),
          tableRadius: BorderRadius.zero,
          tableCellBoost: EdgeInsets.zero,
          quoteBorder: colors.statusOk,
          quoteFill: Colors.transparent,
          quoteItalic: false,
          quoteRadius: BorderRadius.zero,
          rule: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: colors.statusOk.withValues(alpha: 0.35),
                width: 1,
              ),
            ),
          ),
          blockSpacingScale: 1.0,
          listBullet: colors.statusOk,
          ruleGap: 6,
        );
    }
  }
}

part of 'provider_settings_card.dart';

/// D6：重复参数名检测（纯函数，单测口径）——扫描全部行 key（trim 后
/// 比较，空 key 不参与），返回出现次数 >1 的 key 集合。
Set<String> detectDuplicateParamKeys(Iterable<String> keys) {
  final counts = <String, int>{};
  for (final raw in keys) {
    final k = raw.trim();
    if (k.isEmpty) continue;
    counts[k] = (counts[k] ?? 0) + 1;
  }
  return {
    for (final e in counts.entries)
      if (e.value > 1) e.key,
  };
}

class _ModelParamsTable extends StatefulWidget {
  const _ModelParamsTable({required this.model, required this.onChanged});

  final AiModelOption model;
  final VoidCallback onChanged;

  @override
  State<_ModelParamsTable> createState() => _ModelParamsTableState();
}

class _ModelParamsTableState extends State<_ModelParamsTable> {
  late List<_ParamRow> _rows;

  @override
  void initState() {
    super.initState();
    _rows = [
      for (final e in widget.model.customParams.entries)
        _ParamRow(
          keyCtrl: TextEditingController(text: e.key),
          valueCtrl: TextEditingController(text: e.value),
        ),
      _ParamRow(
        keyCtrl: TextEditingController(),
        valueCtrl: TextEditingController(),
      ),
    ];
  }

  @override
  void dispose() {
    for (final r in _rows) {
      r.keyCtrl.dispose();
      r.valueCtrl.dispose();
    }
    super.dispose();
  }

  void _commit() {
    // D6：两行同 key 此前 out[k]=v 静默覆盖（后行吞前行，输入丢失无提示）。
    // 现存在重复 key 即阻止本次保存，并由 build 标红提示，重复消除后恢复。
    if (detectDuplicateParamKeys(_rows.map((r) => r.keyCtrl.text)).isNotEmpty) {
      setState(() {});
      return;
    }
    final out = <String, String>{};
    for (final r in _rows) {
      final k = r.keyCtrl.text.trim();
      final v = r.valueCtrl.text.trim();
      // key 和值均不为空才保存。
      if (k.isEmpty || v.isEmpty) continue;
      out[k] = v;
    }
    widget.model.customParams = out;
    widget.onChanged();
    // 保证末尾恒有一行空行可继续输入。
    final last = _rows.last;
    if (last.keyCtrl.text.trim().isNotEmpty ||
        last.valueCtrl.text.trim().isNotEmpty) {
      setState(() {
        _rows.add(
          _ParamRow(
            keyCtrl: TextEditingController(),
            valueCtrl: TextEditingController(),
          ),
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // D6：重复 key 行标红（errorText），暂停保存时用户可直接看到冲突行。
    final dupKeys = detectDuplicateParamKeys(_rows.map((r) => r.keyCtrl.text));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('自定义参数', style: TextStyle(color: colors.textMuted, fontSize: 11)),
        const SizedBox(height: 6),
        Table(
          columnWidths: const {
            0: FlexColumnWidth(1),
            1: FlexColumnWidth(1),
            2: IntrinsicColumnWidth(),
          },
          defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          children: [
            for (var i = 0; i < _rows.length; i++)
              TableRow(
                children: [
                  Padding(
                    padding: EdgeInsets.only(
                      right: 6,
                      bottom: i == _rows.length - 1 ? 0 : 6,
                    ),
                    child: TextField(
                      controller: _rows[i].keyCtrl,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 12.5,
                        fontFamily: 'Menlo',
                      ),
                      decoration: InputDecoration(
                        hintText: i == 0 ? 'key，如 temperature' : 'key',
                        isDense: true,
                        filled: true,
                        fillColor: colors.inputFill,
                        // D6：重复 key 行标红提示。
                        errorText:
                            dupKeys.contains(_rows[i].keyCtrl.text.trim())
                            ? '重复参数名'
                            : null,
                        errorStyle: const TextStyle(fontSize: 9),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide(color: colors.border),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide(color: colors.border),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide(
                            color: colors.accent,
                            width: 1.2,
                          ),
                        ),
                      ),
                      onChanged: (_) => _commit(),
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.only(
                      right: 6,
                      bottom: i == _rows.length - 1 ? 0 : 6,
                    ),
                    child: TextField(
                      controller: _rows[i].valueCtrl,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 12.5,
                        fontFamily: 'Menlo',
                      ),
                      decoration: InputDecoration(
                        hintText: i == 0 ? 'value，如 0.7' : 'value',
                        isDense: true,
                        filled: true,
                        fillColor: colors.inputFill,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide(color: colors.border),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide(color: colors.border),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide(
                            color: colors.accent,
                            width: 1.2,
                          ),
                        ),
                      ),
                      onChanged: (_) => _commit(),
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.only(
                      bottom: i == _rows.length - 1 ? 0 : 6,
                    ),
                    child: IconButton(
                      tooltip: '删除该行',
                      visualDensity: VisualDensity.compact,
                      onPressed:
                          _rows.length == 1 &&
                              _rows.first.keyCtrl.text.isEmpty &&
                              _rows.first.valueCtrl.text.isEmpty
                          ? null
                          : () {
                              setState(() {
                                final removed = _rows.removeAt(i);
                                removed.keyCtrl.dispose();
                                removed.valueCtrl.dispose();
                                if (_rows.isEmpty) {
                                  _rows.add(
                                    _ParamRow(
                                      keyCtrl: TextEditingController(),
                                      valueCtrl: TextEditingController(),
                                    ),
                                  );
                                }
                              });
                              _commit();
                            },
                      icon: Icon(
                        Icons.close_rounded,
                        size: 14,
                        semanticLabel: '删除该行',
                        color: colors.textMuted,
                      ),
                    ),
                  ),
                ],
              ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          // D6：存在重复 key 时同步提示"已暂停保存"。
          dupKeys.isEmpty
              ? '每行一对 key/value，均不为空才保存，随请求透传。'
              : '存在重复参数名（${dupKeys.join('、')}），已暂停保存，请修改或删除重复行。',
          style: TextStyle(
            color: dupKeys.isEmpty ? colors.textMuted : colors.statusError,
            fontSize: 10.5,
          ),
        ),
      ],
    );
  }
}

class _ParamRow {
  _ParamRow({required this.keyCtrl, required this.valueCtrl});
  final TextEditingController keyCtrl;
  final TextEditingController valueCtrl;
}

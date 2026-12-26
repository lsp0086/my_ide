// 高亮精度探针（只读诊断，不参与产品构建）。
//
// 用途：把 re_highlight 的 token 树摊平成 `scope «text»` 序列，用来判断某个
// 语言在真实代码上到底把什么标成什么、哪里误判。改 mode / 换引擎后同一份
// 样本要能复跑对比，所以样本固定在本文件里，不读磁盘外部文件。
//
// 跑法：flutter test test/highlight_probe_test.dart
//   注意 re_highlight 依赖 dart:ui，只能在 flutter test 下跑，不能 dart run。
import 'package:flutter_test/flutter_test.dart';
import 'package:re_highlight/languages/all.dart';
import 'package:re_highlight/re_highlight.dart';

class _ProbeRenderer implements HighlightRenderer {
  _ProbeRenderer(this.out);

  final StringBuffer out;
  final List<String> _scopes = <String>[];

  @override
  void addText(String text) {
    final t = text.replaceAll('\n', '⏎');
    if (_scopes.isEmpty) {
      out.write(t);
    } else {
      out.write('${_scopes.last}«$t»');
    }
  }

  @override
  void openNode(DataNode node) {
    _scopes.add(node.scope ?? '');
  }

  @override
  void closeNode(DataNode node) {
    if (_scopes.isNotEmpty) _scopes.removeLast();
  }
}

const Map<String, String> _samples = {
  'typescript': r'''
interface Repo<T extends { id: string }> {
  find<K extends keyof T>(key: K, value: T[K]): Promise<T | null>;
}
const label = `repo:${repo.id as string}`;
type Unwrap<A> = A extends Promise<infer R> ? R : A;
function pick<T, K extends keyof T>(obj: T, keys: K[]): Pick<T, K> {
  return keys.reduce((acc, k) => ({ ...acc, [k]: obj[k] }), {} as Pick<T, K>);
}
''',
  'rust': r'''
#[derive(Debug)]
pub struct Session<'a, T: Clone> { inner: &'a mut Vec<T> }
impl<'a, T: Clone> Session<'a, T> {
    pub fn push_all(&mut self, items: impl IntoIterator<Item = T>) -> usize {
        let start = self.inner.len();
        self.inner.extend(items);
        macro_rules! count { () => { 0 }; ($x:expr) => { $x }; }
        self.inner.len() - start
    }
}
''',
  'vue': r'''
<template>
  <div :class="{ active: isActive }" @click="toggle($event)">
    <span v-if="count > 0">{{ count }} 项</span>
  </div>
</template>
<script setup lang="ts">
const count = ref<number>(0);
function toggle(e: MouseEvent) { count.value++; }
</script>
<style scoped>
.active { color: #f00; }
</style>
''',
  'cpp': r'''
template <typename T, int N>
class Buffer {
 public:
  std::array<T, N> data{};
  explicit Buffer(std::initializer_list<T> init) { std::copy(init.begin(), init.end(), data.begin()); }
};
auto f = [](auto&& x) { return std::forward<decltype(x)>(x); };
''',
  'bash': r'''
set -euo pipefail
for f in "$@"; do
  name="${f##*/}"
  echo "${name%.*}" > "$OUT/${name%.*}.log"
done
if [[ -n ${DEPLOY_HOST:-} ]]; then ssh "$DEPLOY_HOST" 'ls -la'; fi
''',
  'dart': r'''
sealed class Event {}
final class Tick extends Event { const Tick(this.at); final DateTime at; }
mixin Logging on Object { void log(String m) => print('[log] $m'); }
extension on String { String get shout => toUpperCase(); }
Future<void> run() async {
  await Future.wait([for (final e in [Tick(DateTime.now())]) Future.value(e)]);
}
''',
};

void main() {
  test('highlight token 树快照（人工判读误判点）', () {
    final engine = Highlight();
    for (final id in _samples.keys) {
      final code = _samples[id]!;
      final mode = builtinAllLanguages[id];
      expect(mode, isNotNull, reason: '内置语法表缺 $id');
      engine.registerLanguage(id, mode!);
      final out = StringBuffer();
      engine.highlight(code: code, language: id).render(_ProbeRenderer(out));
      // ignore: avoid_print
      print('===== $id =====\n$out\n');
    }
  });
}

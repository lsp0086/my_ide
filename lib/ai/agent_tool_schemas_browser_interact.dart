part of 'agent_tool_schemas.dart';

/// 浏览器交互工具（拖拽/选择/上传/按键/滚动/悬停/对话框/下载/帧/指标/trace/mhtml/路由/cookie/权限）
List<Map<String, dynamic>> _schemaGroupBrowserInteract() => [
      {
        'type': 'function',
        'function': {
          'name': 'browser_drag',
          'description':
              '拖拽元素从from到to（两端均可传 CSS 选择器或 browser_snapshot 的 eN 编号 fromRef/toRef，DOM 变更后旧 ref 明确报 stale）。可选 dataTransfer（对象，键为 MIME 类型如 "text/plain"，值为文本）随拖拽链下发，页面 dragover/drop 读 dataTransfer 才放行的场景必带。draggable 目标自动走 HTML5 原生拖放（Input.dispatchDragEvent 结构化 DragData），非 draggable 回退鼠标合成。需要审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'from': {'type': 'string'},
              'to': {'type': 'string'},
              'fromRef': {
                'type': 'string',
                'description': '起点 eN 编号（与 from 二选一）',
              },
              'toRef': {
                'type': 'string',
                'description': '终点 eN 编号（与 to 二选一）',
              },
              'dataTransfer': {
                'description': 'HTML5 dataTransfer 数据项：{"MIME类型": "文本"}，最多 16 项',
                'type': 'object',
                'additionalProperties': {'type': 'string'},
              },
            },
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_select',
          'description':
              '下拉框选择值。定位二选一：selector 为 CSS 选择器，或 ref 为 browser_snapshot 的 eN 编号。需要审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'selector': {'type': 'string'},
              'ref': {
                'type': 'string',
                'description': 'browser_snapshot 输出的 eN 编号（与 selector 二选一）',
              },
              'value': {'type': 'string'},
            },
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_upload',
          'description':
              '文件上传到file input。定位二选一：selector 为 CSS 选择器，或 ref 为 browser_snapshot 的 eN 编号；file 为工作区内相对路径。'
              'dropzone=true 走拖放区上传（自定义拖放上传区/无 file input）：读取本地文件（总大小 ≤8MB，zone 门禁同口径）'
              '经 Runtime.evaluate 在页面合成 File+DataTransfer 后对目标元素派发 DragEvent(drop)；'
              '目标未 preventDefault drop 时输出提示（可能未挂处理器）。需要审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'selector': {'type': 'string'},
              'ref': {
                'type': 'string',
                'description': 'browser_snapshot 输出的 eN 编号（与 selector 二选一）',
              },
              'file': {'type': 'string'},
              // C3：拖放区上传（默认关，走既有 DOM.setFileInputFiles）。
              'dropzone': {
                'type': 'boolean',
                'description':
                    'true=拖放区上传（合成 File+DataTransfer 派发 drop，≤8MB）；默认 false 走 DOM.setFileInputFiles（须为 file input）',
              },
            },
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_press',
          'description': '按键（可带修饰键组合，如 ctrl+c）。需要审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'key': {'type': 'string'},
              // C6：修饰键（R6-B2 实现于工具层，schema 此前未声明）。
              'ctrl': {'type': 'boolean', 'description': 'Ctrl（同 control）'},
              'meta': {'type': 'boolean', 'description': 'Cmd/Meta（同 cmd）'},
              'shift': {'type': 'boolean'},
              'alt': {'type': 'boolean'},
              'modifiers': {
                'type': 'integer',
                'description': '位掩码直传（Alt=1/Ctrl=2/Meta=4/Shift=8，0~15，优先于各布尔）',
              },
            },
            'required': ['key'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_scroll',
          'description':
              '滚动到元素。定位二选一：selector 为 CSS 选择器，或 ref 为 browser_snapshot 的 eN 编号。'
              'gesture=true 改走 Input.synthesizeScrollGesture 真实滚动手势（方向=元素相对视口中心的偏移，'
              '旧内核不支持时自动回退滚轮事件并注明）；gestureSourceType=mouse/touch（默认 mouse），'
              'speed 为手势速度 px/s（1~10000，默认 800）。需要审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'selector': {'type': 'string'},
              'ref': {
                'type': 'string',
                'description': 'browser_snapshot 输出的 eN 编号（与 selector 二选一）',
              },
              // H3：手势滚动参数（默认不传=既有 scrollIntoView 行为不变）。
              'gesture': {
                'type': 'boolean',
                'description':
                    'true=合成真实滚动手势（Input.synthesizeScrollGesture，-32601 自动回退滚轮）；默认 false 走 scrollIntoView',
              },
              'gestureSourceType': {
                'type': 'string',
                'enum': ['mouse', 'touch'],
                'description': '手势来源类型（默认 mouse）',
              },
              'speed': {
                'type': 'integer',
                'description': '手势滚动速度 px/s（1~10000，默认 800）',
              },
            },
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_hover',
          'description':
              '悬停元素（先等可见、遮挡检查）。定位二选一：selector 为 CSS 选择器，或 ref 为 browser_snapshot 的 eN 编号。force=true 跳过遮挡检查。需要审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'selector': {'type': 'string'},
              'ref': {
                'type': 'string',
                'description': 'browser_snapshot 输出的 eN 编号（与 selector 二选一）',
              },
              'force': {'type': 'boolean'},
            },
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_dialog',
          'description': '处理JS对话框：accept=true接受（promptText填prompt），false关闭。需要审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'accept': {'type': 'boolean'},
              'promptText': {'type': 'string'},
            },
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_download_dir',
          'description': '设置下载接管目录。需要审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'dir': {'type': 'string'},
            },
            'required': ['dir'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_frames',
          'description': '枚举页面frames（id/url）。只读，无需审批。',
          'parameters': {'type': 'object', 'properties': {}},
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_metrics',
          'description':
              '查询当前页性能指标（CDP Performance.getMetrics：LayoutDuration/RecalcStyleDuration/ScriptDuration/JSHeapUsedSize/Nodes/LayoutCount 等）。只读，无需审批。对标 chrome-devtools-mcp performance_analyze_insight。',
          'parameters': {
            'type': 'object',
            'properties': {
              // G-B14：insight=true 走 trace 洞察层（LCP/FCP/长任务 TopN）。
              'insight': {'type': 'boolean'},
            },
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_trace',
          'description':
              '采集页面性能 trace（CDP Tracing.start/end）。action=start 起采集，action=end 结束并落盘 .my_ide/artifacts/。可选 categories（数组或逗号分隔字符串，如 "devtools.timeline,input"）。有副作用，走审批/串行。',
          'parameters': {
            'type': 'object',
            'properties': {
              'action': {
                'type': 'string',
                'enum': ['start', 'end'],
                'description': 'start=开始采集；end=结束并落盘',
              },
              'categories': {
                'description': 'trace 类别（可选）：数组或逗号分隔字符串',
                'oneOf': [
                  {'type': 'array', 'items': {'type': 'string'}},
                  {'type': 'string'},
                ],
              },
            },
            'required': ['action'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_mhtml',
          'description':
              '把当前页存为 MHTML 单文件存档（CDP Page.captureSnapshot，含子资源），落盘 .my_ide/artifacts/ 并返回路径。只读，无需审批。对标 Chrome DevTools"另存为 MHTML"。',
          'parameters': {'type': 'object', 'properties': {}},
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'browser_route',
          'description':
              '请求路由/改写（Fetch 域）。action=add/remove/list/clear。'
              'add 参数：pattern（URL 匹配："~regex:" 前缀=正则；含 "*"=glob；否则子串；"*" 结尾=前缀通配）、'
              'ruleAction=fulfill（mock 响应，配 status/body 或 bodyBase64（二进制 base64）/headers）/abort（阻断，可配 errorReason）/headers（放行并追加请求头）。'
              'list 输出每条命中计数。'
              '用于屏蔽分析脚本、mock 接口（含二进制）、改请求头等排障。有副作用，走审批/串行。',
          'parameters': {
            'type': 'object',
            'properties': {
              'action': {
                'type': 'string',
                'enum': ['add', 'remove', 'list', 'clear'],
              },
              'pattern': {'type': 'string'},
              'ruleAction': {
                'type': 'string',
                'enum': ['fulfill', 'abort', 'headers'],
              },
              'status': {'type': 'integer'},
              'body': {'type': 'string'},
              'bodyBase64': {
                'type': 'string',
                'description': '二进制 mock 响应体（base64，优先于 body）',
              },
              'headers': {'type': 'object'},
              'errorReason': {'type': 'string'},
              'id': {'type': 'string'},
            },
            'required': ['action'],
          },
        },
      },
      {
        // G-B4：cookie/登录态管理（get/set/clear，输出脱敏，set/clear 走写通道审批）。
        'type': 'function',
        'function': {
          'name': 'browser_cookies',
          'description':
              '浏览器 cookie/登录态管理。action=get（读当前 cookie，可选 url 过滤；'
              '敏感值经脱敏后输出）/set（写入：name+value 必填，url 或 domain 之一限定 origin，'
              '可选 path/secure/httpOnly/sameSite/expires）/clear（name 省略=清空全部，'
              '带 name=按 url/domain/path 删除单条）。set/clear 有副作用，走审批/串行。',
          'parameters': {
            'type': 'object',
            'properties': {
              'action': {
                'type': 'string',
                'enum': ['get', 'set', 'clear'],
              },
              'url': {'type': 'string', 'description': 'origin 限定（get/set/clear）'},
              'name': {'type': 'string', 'description': 'cookie 名（set 必填；clear 可选）'},
              'value': {'type': 'string', 'description': 'cookie 值（set 必填）'},
              'domain': {'type': 'string'},
              'path': {'type': 'string'},
              'secure': {'type': 'boolean'},
              'httpOnly': {'type': 'boolean'},
              'sameSite': {
                'type': 'string',
                'enum': ['Strict', 'Lax', 'None'],
              },
              'expires': {
                'type': 'number',
                'description': '过期时间（UNIX 秒；省略=会话 cookie）',
              },
            },
            'required': ['action'],
          },
        },
      },
      {
        // G-B11：运行时权限管理（Browser.grantPermissions/resetPermissions）。
        'type': 'function',
        'function': {
          'name': 'browser_permissions',
          'description':
              '浏览器运行时权限管理（origin 限定）。action=grant（permissions 数组，'
              '白名单：geolocation/notifications/camera/microphone/clipboardReadWrite/'
              'durableStorage/backgroundSync/sensors 等）/clear（清除，origin 省略=默认源）。'
              'grant 后页面 API（如 Notification.requestPermission）可用。有副作用，走审批/串行。',
          'parameters': {
            'type': 'object',
            'properties': {
              'action': {
                'type': 'string',
                'enum': ['grant', 'clear'],
              },
              'permissions': {
                'type': 'array',
                'items': {'type': 'string'},
                'description': '权限名（grant 必填，白名单见描述）',
              },
              'origin': {
                'type': 'string',
                'description': '源限定（如 https://a.test；省略=默认源）',
              },
            },
            'required': ['action'],
          },
        },
      },
      {
        // G1：JS/CSS 代码覆盖率采集（Profiler+CSS 域）。
        'type': 'function',
        'function': {
          'name': 'browser_coverage',
          'description':
              'JS/CSS 代码覆盖率采集。action=start 开启（Profiler 精确覆盖+CSS 样式使用统计，'
              '内核不支持 CSS 统计时降级提示）；action=stop 结束并输出报告：未执行函数清单'
              '（url+函数名+行区间）与各样式表未使用规则汇总（未用/总数+行号样例）。'
              '用于死代码排查/瘦身验证。只读观测（采集有性能开销，无页面状态写入）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'action': {
                'type': 'string',
                'enum': ['start', 'stop'],
                'description': 'start=开始采集；stop=结束并输出报告',
              },
            },
            'required': ['action'],
          },
        },
      },
      {
        // G4：堆内存快照对比（HeapProfiler 域）。
        'type': 'function',
        'function': {
          'name': 'browser_heap_diff',
          'description':
              '堆内存快照对比。首次调用记录基线（按类名聚合 selfSize/对象数），'
              '执行页面操作后再次调用输出增长 TopN（类名+selfSize 增量+对象数增量，降序，'
              '有界 20 项）；对比后基线滚动到最新快照。reset=true 清除基线重新记录。'
              'gc=true 对比前先 GC（HeapProfiler.collectGarbage）减少临时对象噪声。'
              '用于内存泄漏排查。只读观测（快照瞬间暂停渲染器，无页面状态写入）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'topN': {
                'type': 'integer',
                'description': '输出条数上限（1~20，默认 20）',
              },
              'gc': {
                'type': 'boolean',
                'description': 'true=两快照之间先执行 GC（HeapProfiler.collectGarbage）',
              },
              'reset': {
                'type': 'boolean',
                'description': 'true=仅清除基线（下次调用重新记录）',
              },
            },
          },
        },
      },
      {
        // G3：登录态整体导出（cookie+storage，对标 Playwright storageState）。
        'type': 'function',
        'function': {
          'name': 'browser_storage_export',
          'description':
              '登录态整体导出：cookie 全量+当前 origin 的 localStorage/sessionStorage '
              '打包 JSON 落盘 .my_ide/artifacts/（≤2MB，超出截断并标注；含 capturedAt/url '
              '元信息）。输出仅含 cookie 名字计数（值不回显，防会话凭据进对话）。'
              'includeIdb=true 时追加 IndexedDB 只读盘点（≤20 库 × 每库 objectStores 与前 50 条记录，'
              '单值 ≤2KB 截断，输出 64KB 预算；experimental 域不可用时降级提示；配额 meta 一并输出，只读不写）。'
              '用于跨会话恢复登录态。只读标记（仅落 artifacts 有界产物）。',
          'parameters': {
            'type': 'object',
            'properties': {
              // C2：IndexedDB 只读盘点开关（默认关）。
              'includeIdb': {
                'type': 'boolean',
                'description':
                    'true=追加 IndexedDB 只读盘点（≤20 库 × 前 50 条，64KB 输出预算，配额 meta）；默认 false 不采',
              },
            },
          },
        },
      },
      {
        // G3：登录态恢复（cookie 按 CDP 写回、storage 按 evaluate 写回）。
        'type': 'function',
        'function': {
          'name': 'browser_storage_import',
          'description':
              '登录态恢复：browser_storage_export 产物。cookie 批量写回（Storage.setCookies），'
              'storage 写回当前页 origin（需先 browser_open 打开目标站点）。'
              '有副作用（改写登录态），走审批/串行。',
          'parameters': {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '导出 JSON 文件路径（工作区内）',
              },
            },
            'required': ['path'],
          },
        },
      },
      {
        // 20h：触屏事件注入（Input.dispatchTouchEvent 序列）。
        'type': 'function',
        'function': {
          'name': 'browser_touch',
          'description':
              '触屏事件注入（移动端页面手势验证用，Input.dispatchTouchEvent 序列，派发前自动开启触屏模拟）。'
              'action=tap：x/y 必填，touchStart→touchEnd 单点点击；'
              'action=swipe：fromX/fromY/toX/toY 必填，steps 为插值步数（2~100，默认 8），'
              'touchStart→逐步 touchMove→touchEnd。'
              '坐标均为页面 CSS 像素（与 browser_click 的 quad 坐标同空间），非归一化值。需要审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'action': {
                'type': 'string',
                'enum': ['tap', 'swipe'],
                'description': 'tap=单点触摸点击；swipe=触摸滑动',
              },
              'x': {
                'type': 'number',
                'description': 'tap 触点 X（页面 CSS 像素，非归一化，tap 必填）',
              },
              'y': {
                'type': 'number',
                'description': 'tap 触点 Y（页面 CSS 像素，非归一化，tap 必填）',
              },
              'fromX': {
                'type': 'number',
                'description': 'swipe 起点 X（页面 CSS 像素，非归一化，swipe 必填）',
              },
              'fromY': {
                'type': 'number',
                'description': 'swipe 起点 Y（页面 CSS 像素，非归一化，swipe 必填）',
              },
              'toX': {
                'type': 'number',
                'description': 'swipe 终点 X（页面 CSS 像素，非归一化，swipe 必填）',
              },
              'toY': {
                'type': 'number',
                'description': 'swipe 终点 Y（页面 CSS 像素，非归一化，swipe 必填）',
              },
              'steps': {
                'type': 'integer',
                'description': 'swipe 插值步数 2~100（默认 8）',
              },
            },
            'required': ['action'],
          },
        },
      },
      {
        // 20j：窗口查询/控制（Browser.getWindowForTarget/setWindowBounds）。
        'type': 'function',
        'function': {
          'name': 'browser_window',
          'description':
              '浏览器窗口查询/控制。无参数=查询当前页所属窗口（返回 windowId 与 bounds：'
              'left/top/width/height/windowState）。设置：x/y/width/height（正整数，任意组合）'
              '或 windowState（normal/minimized/maximized/fullscreen，单独下发优先于几何参数）。'
              '设置有副作用，走审批/串行。',
          'parameters': {
            'type': 'object',
            'properties': {
              'x': {'type': 'integer', 'description': '窗口 left（正整数）'},
              'y': {'type': 'integer', 'description': '窗口 top（正整数）'},
              'width': {'type': 'integer', 'description': '窗口宽（正整数）'},
              'height': {'type': 'integer', 'description': '窗口高（正整数）'},
              'windowState': {
                'type': 'string',
                'enum': ['normal', 'minimized', 'maximized', 'fullscreen'],
                'description': '窗口状态（设置用，优先于几何参数下发）',
              },
            },
          },
        },
      },
    ];

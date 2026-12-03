# network_monitor

在 macOS 上按 App 统计网络流量：实时速率 + 历史用量（按小时、天、月），带本地网页仪表盘和可选的菜单栏插件。

只用系统自带的 Python 3 和 `nettop`，不需要 root，不需要安装任何依赖。

## 快速开始

```bash
python3 main.py
```

然后打开 <http://127.0.0.1:8787>。

## 开机自启

```bash
scripts/install.sh              # 安装 LaunchAgent 并启动（登录后自动运行，崩溃自动重启）
scripts/install.sh --status     # 查看运行状态
scripts/install.sh --uninstall  # 停止并移除（数据库保留）
```

日志：`~/Library/Logs/network_monitor.log`

## 菜单栏

原生菜单栏应用“网络流量”（`menubar/NetMonBar.swift`，SwiftUI + Swift Charts，不依赖第三方软件）：

- 菜单栏：上下箭头图标 + 今日已用流量，例如 `⇅ 1.2G`（单位 K / M / G）
- 点击弹出固定大小（640×900，屏幕不够高时自动缩到屏幕高度）的面板，界面和网页仪表盘一致：**实时 / 历史 / 排行** 三个标签页、悬停提示、点击应用查看 48 小时和 30 天明细、导出 CSV
- 右上角 `⋯`：流量提醒设置、在浏览器中打开、退出

### 流量提醒

- 每天 / 每月的流量（下载 + 上传，不含代理进程的转发流量）超过上限时，弹出置顶的警告窗口并响铃，菜单栏数字变红
- 默认：每天 1 GB 开启；每月 30 GB 关闭。在 `⋯ → 流量提醒设置…` 或卡片右上角的“上限 / 设置上限”里修改
- 每个周期只提醒一次（每天一次、每月一次）；“测试提醒”可以立即弹一次看看效果
- “实时”页的“今日总量 / 本月总量”卡片会显示上限和已用百分比

```bash
menubar/build.sh                         # 编译出 menubar/build/网络流量.app
```

`scripts/install.sh` 会编译并复制到 `/Applications/网络流量.app`（启动台、聚焦搜索里能找到），并设为登录时启动。从 `⋯` 菜单点“退出”后不会被自动拉起，从启动台再打开即可。

采集程序会被复制到 `~/Library/Application Support/network_monitor/app` 运行，因为 macOS 不允许后台服务读取“文稿”文件夹。修改代码后重新运行 `scripts/install.sh` 生效。

另有 SwiftBar 版插件 `swiftbar/netmon.py`（`scripts/install.sh --swiftbar`），二选一即可。

## 仪表盘

- **实时**：整机速率曲线（5 分钟）、各 App 当前速率和 60 秒走势、代理进程单独列出
- **历史**：3 小时到 12 个月，按 App 堆叠的柱状图，可切换下载/上传/合计，可导出 CSV
- **排行**：今天、昨天、7 天、30 天、本月、上月、12 个月；按类别过滤、搜索；点击任一 App 查看 48 小时和 30 天明细

## 统计口径

- 流量按进程采样，再合并到 App：可执行文件在 `.app` 包里的，归到**最外层**的 `.app`（Chrome 的各种 Helper 都算 Chrome）；系统守护进程归为“系统服务”；其他按进程名归为“命令行”。
- **代理**：App 发给本机代理端口（gost、sing-box、clash 等监听的端口，自动发现）的流量，计入该 App，并标记为“经代理”。代理进程本身的流量是别人流量的转发副本，不计入合计和排行，只单独显示供核对。被代理进程通过回环连接调用的下一跳也会自动识别为代理。`nc`、`socat` 这类本地转发进程（例如 launchd 在 127.0.0.1:10222 上为每个连接拉起的 `nc`）算作中转：流量记在连过去的客户端（如 ssh）名下，`nc` 本身归入代理。
- **TUN 模式**：经过 `utun` 接口的连接直接算在发起连接的 App 名下。
- 不统计纯本机的回环流量（例如本地开发服务器）。

## 数据和配置

- 数据库：`~/Library/Application Support/network_monitor/traffic.db`（SQLite）
  - 10 秒粒度保留 2 天，1 分钟保留 30 天，1 小时保留 1 年，1 天永久
- 配置（可选）：`~/Library/Application Support/network_monitor/config.json`

```json
{
  "port": 8787,
  "proxy_process_names": ["my-proxy"],
  "extra_proxy_ports": [7890],
  "rules": [
    {"match": "node", "name": "Node.js"},
    {"path_regex": "^/opt/homebrew/bin/", "name": "Homebrew 工具"}
  ]
}
```

修改配置后需重启（`scripts/install.sh` 会重新加载）。

## API

| 路径 | 说明 |
|---|---|
| `/api/live` | SSE，每秒推送一次各 App 速率 |
| `/api/live.json` | 最新一秒的快照 |
| `/api/summary` | 今日、本月合计 |
| `/api/top?range=7d` | 各 App 合计（也可用 `from`/`to` 秒级时间戳） |
| `/api/usage?range=30d&top=8[&app=ID][&bucket=1h]` | 时间序列 |
| `/api/export.csv?range=30d` | 导出 CSV |

`range` 可选：`today`、`yesterday`、`month`、`lastmonth`，或 `3h`、`7d`、`365d` 这种写法。

## 已知限制

- 每秒采样一次：存活不到 1 秒的进程（例如很快结束的 `curl`）可能漏记。
- 统计的是 TCP/UDP 载荷，和运营商计费会有几个百分点的差异。
- 没有 `.icns` 图标的 App（例如图标只在 `Assets.car` 里）显示首字母代替。

## 代码结构

```
main.py                     入口
collector/nettop_reader.py  在伪终端里运行 nettop 并解析输出
collector/engine.py         计算差值、代理归属、实时窗口、按 10 秒写库
collector/resolver.py       PID → App 归并
collector/proxy.py          用 netstat 发现代理监听端口
collector/store.py          SQLite 分级表
collector/server.py         HTTP API
web/index.html              仪表盘（无外部依赖）
swiftbar/netmon.py          菜单栏插件
scripts/install.sh          LaunchAgent 安装/卸载
```

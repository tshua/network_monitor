# network_monitor 设计方案：按 App 统计实时与历史流量

目标：在 macOS 15 上，**实时**看到每个 App 的上下行速率，并**持久保存**历史用量（按小时、天、月统计，按 App 排行）。

## 1. 总体架构

```
┌──────────────┐  每秒采样   ┌──────────────┐  写入   ┌──────────┐
│ nettop (系统) │ ─────────▶ │ collector    │ ──────▶ │ SQLite   │
└──────────────┘  累计字节数  │ 计算差值+归并  │         │ 分级汇总表 │
                             └──────┬───────┘         └────┬─────┘
                                    │ 实时推送(SSE)          │ 查询历史
                                    ▼                       ▼
                             ┌─────────────────────────────────┐
                             │ Web 仪表盘 http://127.0.0.1:8787 │
                             │  实时速率表 + 历史图表 + 排行       │
                             └─────────────────────────────────┘
                 （可选）菜单栏小组件 SwiftBar 读同一个 API
```

三个组件：**采集器**（常驻后台，launchd 开机自启）、**存储**（SQLite）、**展示**（本地网页，后续可加菜单栏）。

## 2. 数据来源：`nettop`

已在本机验证：普通用户权限即可运行，不需要 root。

```bash
nettop -P -L 0 -s 1 -x -J bytes_in,bytes_out            # 全部接口，按进程
nettop    -L 0 -s 1 -x -n -t loopback -J bytes_in,bytes_out  # 回环接口，按连接
```

> 实现时的发现：
> - nettop 的输出接到管道时会被块缓冲（样本延迟约一分钟），所以要放在伪终端（pty）里运行；stdin 也必须是 pty，否则 nettop 会空转吃满 CPU。
> - `-t external` 会漏掉经过 TUN 接口（sing-box 的 utun）的连接，所以改为“全部 − 回环”。
> - 进程的累计计数在连接关闭后仍然保留，所以差值是精确的。

- `-P`：按进程汇总；`-L 0`：持续输出 CSV；`-s 1`：每秒一次；`-x`：输出原始数字。
- 输出示例：`node.650,8848783,5756791`，即 `进程名.PID, 累计下行, 累计上行`。
- 数值是**进程启动以来的累计值**，所以采集器要自己算差值：`delta = 当前值 - 上次值`。

需要处理的细节：

| 问题 | 处理 |
|---|---|
| 进程名被截断成 15 个字符（如 `nesessionmanage`） | 用 PID 查完整路径（`ps -o comm= -p PID`，或 `libproc` 的 `proc_pidpath`），结果缓存 |
| PID 退出或被复用 | 以 `(pid, 启动时间)` 作为键；新值小于旧值时视为新进程，差值取当前值 |
| 采集器自己重启 | 第一次采样只记录基线，不计入流量，避免把累计值当成增量 |
| 短命进程（只活不到 1 秒） | 会漏掉一点流量，可以接受；在说明中注明 |

备选方案：直接调用 `NetworkStatistics.framework`（nettop 底层用的私有框架），能拿到逐连接事件、不漏短命进程，但这是私有 API，系统升级可能失效。**第一版先用 nettop**，以后需要更精确再换。

## 3. 进程归并到 App

用户关心的是“微信、Chrome”，不是 `Google Chrome Helper (Renderer)`。归并规则（按顺序）：

1. 可执行文件路径里有 `.app/`：取**最外层**的 `.app`，读它的 `Info.plist` 得到显示名称、Bundle ID 和图标。
   例：`/Applications/Google Chrome.app/Contents/Frameworks/.../Google Chrome Helper.app/...` → **Google Chrome**
2. 系统守护进程（`/usr/libexec`、`/System/...`）：按进程名归入“系统服务”分组，例如 `mDNSResponder`、`apsd`、`nsurlsessiond`。
3. 命令行工具（`node`、`python3`、`curl`）：保留进程名单独显示，可以在设置里手动指定归属。
4. `nsurlsessiond`（替其他 App 做后台下载）：第一版就记在它自己名下；以后可以用 `-P` 去掉后的逐连接模式，按“负责的进程”重新归属。

## 4. 代理（gost / TUN）的归属问题 ⚠️

本机在跑 `gost`。App 走本地代理时：

- App → `127.0.0.1:代理端口`：这段走回环接口，算在 **App** 名下；
- gost → 外网：这段才是真实流量，但算在 **gost** 名下。

如果简单加总，会**重复计数**；如果只看外网接口（`nettop -t external`），流量又会全部记到 gost 名下，看不出是哪个 App 用的。

方案：

- 采集两路数据：回环接口上“App → 代理端口”的流量，和外网接口上的流量；
- 回环上发往代理端口的流量，记为该 App 的“经代理”流量；gost 自己的外网流量只作为总量校验，不在排行里重复显示；
- TUN 模式下流量经过 `utun` 接口，App 的连接会直接出现在 nettop 里，归属正确，只需排除 TUN 进程本身的转发流量。

已实现，并用真实流量验证：经代理下载 5,000,000 字节，记到 curl 名下 5,012,666 字节（含 TLS 开销）；直连（经 TUN）下载 6 MB，也全部记到 curl 名下。另外，代理通过回环连接调用的下一跳（例如 gost 调用 launchd 拉起的 `nc`）会被自动识别为代理进程。

## 5. 存储：SQLite 分级汇总

数据库位置：`~/Library/Application Support/network_monitor/traffic.db`

```sql
CREATE TABLE apps (
  id INTEGER PRIMARY KEY,
  key TEXT UNIQUE,          -- bundle id 或进程名
  name TEXT, path TEXT, icon_path TEXT, category TEXT
);

-- 同一结构，按粒度分表
CREATE TABLE traffic_10s  (ts INTEGER, app_id INTEGER, rx INTEGER, tx INTEGER, PRIMARY KEY(ts, app_id));
CREATE TABLE traffic_1m   (...);
CREATE TABLE traffic_1h   (...);
CREATE TABLE traffic_1d   (...);
```

| 粒度 | 保留时间 | 用途 |
|---|---|---|
| 1 秒 | 只在内存里，保留最近 5 分钟 | 实时速率曲线 |
| 10 秒 | 2 天 | 最近几小时的细节 |
| 1 分钟 | 30 天 | 按天查看 |
| 1 小时 | 1 年 | 按周、月查看 |
| 1 天 | 永久 | 月度、年度统计 |

- 采集器每 10 秒批量写一次，使用 WAL 模式，基本不占磁盘 IO；
- 每小时跑一次汇总和清理；
- 每个 App 每天每种粒度的行数有限，一年的数据库估计在几十 MB 以内。

## 6. 展示：本地 Web 仪表盘

采集器顺带起一个只监听 `127.0.0.1` 的 HTTP 服务：

- `GET /api/live`（SSE，每秒推送）：每个 App 的当前上下行速率；
- `GET /api/usage?from=&to=&bucket=hour`：历史用量；
- `GET /api/top?range=today|7d|30d`：App 排行。

页面分三块：

1. **实时**：按速率排序的 App 表格（图标、名称、↓速率、↑速率、迷你走势图），以及整机速率曲线；
2. **历史**：选择时间范围后显示堆叠面积图（按 App 着色）、每天的柱状图；
3. **排行**：今天、7 天、30 天流量最多的 App；点进某个 App 可以看它自己的历史。

前端用单个 HTML 文件 + 一个图表库（如 ECharts），不需要构建工具。

**菜单栏（第三阶段，可选）**：用 SwiftBar 写个脚本调用 `/api/live`，菜单栏显示整机速率，下拉列出前 5 个 App。以后想要原生体验，再用 SwiftUI 做一个独立的菜单栏 App 读同一个 API。

## 7. 技术选型

- **采集器 + API：Python 3**（系统自带 3.9，标准库就够：`subprocess`、`sqlite3`、`http.server`），无需安装依赖；
- 开机自启：`~/Library/LaunchAgents/com.local.network-monitor.plist`，`KeepAlive` 保证崩溃后自动拉起；
- 资源占用目标：CPU < 1%，内存 < 50 MB。

如果更倾向于做成原生 App，可以改为 **Swift** 实现采集器和 SwiftUI 菜单栏，代价是开发量大一倍左右。

## 8. 目录结构

```
network_monitor/
├── collector/
│   ├── nettop_reader.py   # 启动并解析 nettop 输出，计算差值
│   ├── resolver.py        # PID → App 归并，带缓存
│   ├── store.py           # SQLite 写入、汇总、清理
│   └── server.py          # HTTP API + SSE
├── web/index.html         # 仪表盘
├── launchd/com.local.network-monitor.plist
├── scripts/install.sh     # 安装和卸载 LaunchAgent
└── main.py
```

## 9. 实施阶段

| 阶段 | 内容 | 完成标准 |
|---|---|---|
| 1 | 采集 + 归并 + SQLite + 实时页面 | 打开网页能看到每个 App 的实时速率，重启后历史还在 |
| 2 | 历史图表、排行、代理归属 | 能按天、按月查看；走 gost 的流量能归到具体 App |
| 3 | LaunchAgent 自启、菜单栏、导出 CSV | 开机自动运行，菜单栏能看到速率 |

## 10. 已知限制

- nettop 每秒采样，活不到 1 秒的进程会漏掉少量流量；
- 只统计本机发起或接收的流量；其他设备经过本机共享的流量不在内；
- 统计的是 TCP/UDP 载荷，与运营商计费的数字会有几个百分点的出入（包头、重传）。

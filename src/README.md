# SwapTune

iOS 的 swap / memorystatus 调优工具：能写的参数走 `sysctl`，写不动的直接改内核变量；
开机由守护进程自动重新套用，并可把指定 App 的 jetsam 档位提高。

- 包名 `dev.pear.swaptune`，命令行 `/usr/bin/swaptune`，设置面板在「设置 ▸ SwapTune」。
- 目标设备：iOS 16.0 以上，roothide 与 rootless 引导都打（arm64e；rootless 另含 arm64）。
- 不依赖任何 offset 表：内核变量靠运行时扫描 + `sysctl` 当前值校验定位，跨机型可用。

## 命令

| 命令 | 说明 |
| --- | --- |
| `swaptune` / `info [--json]` | 全部被探测的 sysctl：状态、类型、值、含义 |
| `check` | 这台设备上哪些参数存在，一句话结论 |
| `status [--json]` | 目标值当前是否已在核内（只读 sysctl，不需 root；有待生效项时退出码 70） |
| `set <key> <value> [--dry-run]` | 通过 `sysctlbyname` 写白名单内的 int 参数，先备份再回读校验（root） |
| `set <key> --info` | 一个参数的说明、范围、当前值与不可写原因 |
| `backup save\|show\|restore [--dry-run]`（`restore` 可单用） | 全部可调参数的快照与回滚 |
| `klocate` | （root，只读）逐个定位内核变量并与 sysctl 值比对 |
| `kset <key> <value> [--dry-run]` | （root）直接写一个参数的内核变量，写前校验、写后回读两次 |
| `apply [--dry-run]` | （root）定位并套用全部目标值；开机守护进程跑的就是它 |
| `swapfind` | （root，只读）找 swap 三元组与 (config, files) 对，并与容量核对 |
| `swapset config <n>` / `reclaim-max` / `reclaim-default` | （root）换出文件数量上限、停止回收、恢复出厂阈值 |
| `clean [--dry-run]` | （root）删除早期开机遗留的 swap 文件（内核永不 unlink） |
| `band <pid> <value>` | （root）设置单个进程的 memorystatus band |
| `protect [list] \| add <id> \| remove <id> \| apply` | 保护列表；apply 立即给运行中的进程提到 band 95 |
| `stats [all]` | （root，只读）每个 App 的 footprint、压缩、换出量 |
| `watch [秒]` | （root）apply 一次后常驻，持续给保护 App 补 band，并监听设置文件变化 |
| `settings` | 设置面板存了什么、内核是否已生效、上次 apply 的结果 |
| `report` | 换机型用的一份完整记录：设备信息 + 只读探测 + dry-run + 日志尾部 |
| `kwrite <hex> <value>` | （root）在内核 `__DATA` / `__DATA_CONST` 内写 32 位（按 `klocate` 打印的地址） |

退出码沿用 `sysexits(3)`：0 成功，64 用法错误，70 校验未通过，77 权限不足。

## 文件

除备份快照外都在 `/var/mobile/Library/Preferences/`（roothide 的 shell 里带 `/rootfs` 前缀）：

| 路径 | 写入者 | 内容 |
| --- | --- | --- |
| `dev.pear.swaptune.settings.json` | 设置面板 | `capacity_mb`、`swap_all_apps`；守护进程 kqueue 监听，约 1 秒内重套 |
| `dev.pear.swaptune.protect.json` | 面板 / `protect` | 受保护 App 的 bundle id 数组 |
| `dev.pear.swaptune.status.json` | 守护进程 | 每次 apply 后的结果，面板「最近套用结果」读它 |
| `dev.pear.swaptune.backup.json` | `backup save` / `set` | 全部可调参数的快照 |

守护进程 `dev.pear.swaptune.apply` 跑 `swaptune watch`（RunAtLoad + KeepAlive），日志在
`/var/log/swaptune-apply.log`（超过 2 MiB 自行截断）。手动触发：
`launchctl kickstart -k user/501/dev.pear.swaptune.apply`。

## 安全边界

- 只写白名单内的参数；`set` 写前重新确认参数仍是 4 字节 int。
- 改内核变量的命令只写 `__DATA` / `__DATA_CONST` 里的地址，且写前必须与 sysctl 当前值一致；
  写后回读，核内与 sysctl 不一致就回滚。
- 8 字节参数（如 `memorystatus_freeze_budget_pages_remaining`）不定位、不写入。
- `clean` 只删「修改时间早于本次 `kern.boottime`」且「编号不小于 `vm.swapusage` 推算的在用文件数」的文件。

## 源码

| 文件 | 职责 |
| --- | --- |
| `Sources/main.m` | 命令解析、apply / status / watch、备份与设置文件 |
| `Sources/STProbe.m` | sysctl 探测表与 `sysctlbyname` 写侧 |
| `Sources/STKernel.m` | libjailbreak 的 `gSystemInfo` 常量与 kread/kwrite |
| `Sources/STLocate.m` | 内核变量定位、swap 三元组与 (config, files) 对 |
| `Sources/STBand.m` | memorystatus band 与保护列表 |
| `Sources/STSwapFiles.m` | swap 文件扫描与清理 |
| `Sources/STStats.m` | 每进程内存统计 |
| `Sources/Prefs/STPrefs.m` | 设置面板（容量档位、开关、保护列表、状态行） |

构建用 Apelin 的构建工具（`apelin-project.json`），产物是 `.deb`；不要手工打包。

## 变更记录

### 0.6.8

- `report`：一条命令打出换机型所需的全部资料（设备信息、`check`、`klocate`、
  `swapfind`、`status`、`settings`、两个 dry-run、守护进程日志尾部）；非 root 时跳过内核部分并说明。
- 定位更快：按段搜索、在名字串附近 128 KiB 内先找 oid 指针并立即校验，本机 `klocate`
  2.6 s → 1.0 s（读量 14 万页 → 6.2 万页），`apply --dry-run` 2.0 s → 0.5 s。
- 参数名可以写短：`kern.memorystatus_freeze_pages_min`、`memorystatus_freeze_pages_min`、
  `freeze_pages_min` 三种写法 `info` / `set` / `kset` 都认。
- `clean` 永远保留 `swapfile0`：内核每次开机先打开它，vm.swapusage 暂时为 0 时也不删。
- `swapfind` 的读次数统计把三元组扫描也算进去，命中缓存时明确写「cached」。
- 静态分析（clang --analyze）对工具与面板源码均无告警。

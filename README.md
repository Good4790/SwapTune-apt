# SwapTune 0.6.8 · 源码改动 + macOS 出包说明

上一版 deb 装上去报的是这条：

```
dlopen_preflight(.../SwapTunePrefs.bundle/SwapTunePrefs) => false,
tried: '...' (mach-o file, but is an incompatible architecture
(have 'arm64', need 'arm64e'))
```

原因说清楚：**Preferences 是平台二进制进程，只接受 arm64e 的面板**。我这边编的是 arm64（因为 Linux 工具链的 clang 11 编 arm64e 会丢掉 ptrauth，dyld 直接拒载），两条路都堵着。这一轮我把编译环境翻了个遍：

| 试过的编译器 | 结果 |
| --- | --- |
| theos 自带 clang 11（L1ghtmann 版） | `-arch arm64e` 能出文件，但 `cpusubtype=0x2`（无 ptrauth ABI），且全篇 0 条 `pacibsp`；ld64 报 "incompatible arm64e ABI compiler" |
| 官方 LLVM 18（新下载，已能运行） | 同样没有 arm64e ABI：`-fptrauth-calls` / `+ptrauth` 特性都不存在（上游 LLVM 只实现了 ptrauth 指令，没有 Apple 的 arm64e ABI） |
| Apple clang（Xcode） | 只有它会生成 `pacibsp`、签名指针、`__AUTH` 段 —— 也只有在 macOS 上能跑 |

所以：**源码改动已经全部就绪，只差用 Apple clang 把面板编成 arm64e**。这个包里给了两条路，任选一条，出来的 deb 就是完整的。

---

## 一、方式 A：你有 Mac（Xcode 装好即可）

```sh
cd SwapTune-0.6.8-build
bash macbuild/build.sh
# 产物：./dev.pear.swaptune_0.6.8_st210_icons_merged_iphoneos-arm64e.deb
```

脚本做的事：`xcrun --sdk iphoneos clang -arch arm64e` 编 `swaptune`（可执行）与 `SwapTunePrefs`（bundle）→ `codesign -s -` 加 entitlements → `python3 macbuild/pack.py` 打 deb（纯 Python 实现，不需要 dpkg）。最后会打一行 `lipo -info`，两个产物都应该是 `Non-fat file: ... is architecture: arm64e`。

## 二、方式 B：没有 Mac，用 GitHub Actions（你熟的那套）

1. 建一个仓库，把这个目录整个推上去（`.github/workflows/build.yml` 已在里面）；
2. push 后 Actions 自动跑 `macos-14` 上：编译 → 签名 → 打包；
3. 跑完在 Artifacts 里下载 `swaptune-deb`，里面就是 deb。

工作流只有三步（checkout / build / upload），不依赖任何第三方 action 之外的私有东西。

## 三、装完怎么验

1. 安装 → 注销一次（面板会重新加载）；
2. 设置 → SwapTune：一级页第一屏应能看到「保护档位 band 210」；进「受保护应用」，每行左图标、第一行应用名、第二行灰色 bundle id；
3. 命令行：
   - `swaptune settings` → `protected N app(s), band 210`
   - `swaptune store` → 幂等，第二次跑内容不变
   - `cat /var/mobile/Library/Preferences/dev.pear.swaptune.settings.json` → 含 `protect`、`status`、`_note: "不要删除"`

---

## 四、源码这一轮到底改了什么（四项要求）

### 1. 档位：band 95 → band 210

- `Sources/STBand.h` 新增唯一常量 `ST_PROTECT_BAND 210u`；
- `Sources/main.m`：`apply`、`protect apply`、`watch` 三处强制提升全部走这个常量，日志 `band %u`；`band` 命令取值从 0…100 放开到 **0…1000**；帮助文本、`settings` 输出同步；
- `Sources/Prefs/STPrefs.m`：二级页 footer `band %u`；
- `Resources/Root.plist`：一级页 footer 改 210，并新增一行「保护档位 → band 210」（`protectBandText:`）；
- 文档（README-先看/使用教程/移植指南/src/README.md）里的 95 一并改掉。

### 2. 标识 + 图标

- `STPrefsApp` 增加 `path` 与 `iconFiles`（扫描时顺带解析 `Info.plist`，不二次读盘）；
- 新增 `STProtectCell : PSSwitchTableCell`，通过 specifier 的 `cellClass` 挂到每行：29pt 圆角图标 + 17pt 应用名 + 11pt 灰色 bundle id（中间省略）；
- 图标来源：`CFBundleIcons → CFBundlePrimaryIcon → CFBundleIconFiles`（最大项优先，@3x/@2x/无后缀）→ 老式 `CFBundleIconFiles` → 包内 `AppIcon*/Icon*.png` 兜底；`NSCache` 400 条，无图标用 `NSNull` 记住；
- 不改系统 title 的 frame（可能被 Auto Layout 复位），改为隐藏系统标题、自绘两行；
- `cellClass` 若被忽略，`willDisplayCell` 兜底，两条路径互斥；
- frame/hidden 只在真正变化时写入，避免布局回路。

### 3. 配置合一

- 新增 `Sources/STStore.h/.m`，CLI 与面板共用的唯一读写入口：
  `/var/mobile/Library/Preferences/dev.pear.swaptune.settings.json`
  = 顶层设置键 + `protect[]` + `status{}` + `_note: "不要删除"`；
- 旧 `protect.json` / `status.json` 不删，仅回退读取；`dev.pear.swaptune.plist` 只读不写；
- 原子写 + `chmod 0644` + root 写入时 `chown 501:501`；
- 新增 `swaptune store`（幂等迁移），`postinst` 安装完自动执行一次。

### 4. 代码盘点（查漏补缺）

| 检查项 | 结果 |
| --- | --- |
| 全仓 `band 95` | 0 处（代码 + 面板 + 文档） |
| 旧路径字面量 | 只在 `STStore.m`（故意的回退读取） |
| 写配置的位置 | 只有 `STStore.m`（另 `main.m` 的内核备份文件是状态快照，不属配置） |
| `-Wall -Wextra` | tool / prefs 均 0 warning（Linux clang 11 与 LLVM 18 两条链都过） |
| 死代码 | 无（保护列表的 stat/inode 缓存随合并存储移除，缓存改面板侧 2 秒） |
| 打包脚本 | `macbuild/build.sh` + `macbuild/pack.py` 自包含，不需要 dpkg-deb |

已知取舍：面板与守护进程都是小文件原子写，极端同刻并发可能丢一个键（频率极低，下轮 apply 会补回 status）；图标首次进页面要解一批 PNG，之后走缓存。

---

## 五、附：Linux 上还能编吗

`src/build.sh` 仍然在（arm64）—— 只用来跑 `swaptune` 命令行、验证逻辑没问题；**它的 SwapTunePrefs 装到设备上一定报 incompatible architecture**，别拿去装。要出可用的面板，只能用上面方式 A / B。

---

## 插件源托管（gh-pages 分支）

成品 deb 已迁移到用户站点仓库 `Good4790/Good4790.github.io`，源名称为**飘散的烟**：

```
deb https://good4790.github.io/ ./
```

本仓库的 `gh-pages` 分支已清空（旧的 `…/SwapTune-apt/` 地址现在返回 404），只保留源码与本说明。

| 包 | 版本 | 架构 | 说明 |
| --- | --- | --- | --- |
| `dev.pear.swaptune` | 1.0.0 | arm64e | 读写 memorystatus / swap 内核参数 |
| `org.coolstar.sileo` | 2.5.1-20 | arm64e | Sileo RootHide 构建（汉化 / 日志过滤 / dpkg 修复） |
| `netskao.actionbarreborns` | 1.1-2+fix1 | arm64e | 键盘 dock 三按钮 + 修复"弹出键盘按钮随机不出现" |
| `ws.hbang.newterm33` | 3.0.7 | arm64e | NewTerm3 汉化版，修输出面板遮挡/截断 |
| `com.huami.dyyy` | 4.0.0 | arm64 | 抖音增强（41.7.0 适配） |

维护方式：把新的 deb 放进 `Good4790.github.io` 仓库的 `debs/`，然后重生成索引：

```sh
python3 scripts/regen_apt.py     # 在该仓库根目录执行
```

脚本会重新生成 `Packages`、`Packages.gz`、`Release`（含 MD5/SHA256 与 Size），改完直接 push 即生效。

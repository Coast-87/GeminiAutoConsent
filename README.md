<div align="center">

# GeminiAutoConsent

**Gemini 桌面端的「允许 / 拒绝」确认卡，自动点「允许」。不抢鼠标，不抢焦点，后台静默。**

<br>

[![macOS](https://img.shields.io/badge/macOS-13%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](https://swift.org)
[![Accessibility API](https://img.shields.io/badge/Accessibility-AXUIElement-007AFF)](https://developer.apple.com/documentation/applicationservices/axuielement)
[![No Dependencies](https://img.shields.io/badge/dependencies-0-success)]()
[![License](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

</div>

<br>

---

## 这是什么

Gemini 桌面端在跑 agent 任务时会频繁弹出确认卡：

```
┌────────────────────────────────────────────────┐
│  运行命令                                       │
│  在 npu6 上创建 exp_l0 并应用 L0 优化补丁        │
│                                                │
│  命令                                           │
│  ssh -F .../config -o BatchMode=yes npu6 '...'  │
│                                                │
│  请审核你认为可能敏感的操作和信息。              │
│                                 [ 拒绝 ] [ 允许 ] │
└────────────────────────────────────────────────┘
```

一个长任务能弹几十次。这个工具让它在**后台静默**替你点「允许」——光标不动、窗口不跳、不打断你手上的事。

<br>

## 工作原理

```
                    ┌──────────────────────────────────┐
                    │  GeminiAutoConsent (登录自启)     │
                    └──────────────┬───────────────────┘
                                   │ AXObserver · 事件驱动
                                   │ 兜底轮询 400ms
                                   ▼
             ┌─────────────────────────────────────────┐
             │  macOS Accessibility API                │
             │  AXUIElementCopyAttributeValue          │
             │  AXUIElementPerformAction(kAXPressAction)│
             └────────────────────┬────────────────────┘
                                  │  等价于 VoiceOver 点按
                                  │  无 CGEvent / 无鼠标移动
                                  ▼
             ┌─────────────────────────────────────────┐
             │  Gemini 桌面端 (com.google.GeminiMacOS) │
             │  SwiftUI 原生权限卡                      │
             └─────────────────────────────────────────┘
```

**关键点：为什么不会抢鼠标**

| 方式 | 抢焦点 | 光标移动 | 用于 |
|---|---|---|---|
| `AXUIElementPerformAction(kAXPressAction)` | ❌ | ❌ | **本工具默认** |
| `CGEvent` 键鼠合成 | ✅ | ✅ | 仅 `--key-fallback` 显式开启 |

`AXPress` 是跨进程的无障碍调用，跟 VoiceOver 点按钮是同一条路径。你在别的 app 里打字时它照样能点，并且窗口不会跳到前台。

<br>

## 特性

<table>
<tr><td width="50%" valign="top">

**🎯 三重条件识别**

不误伤普通 OK 对话框：

- 按钮 `AXIdentifier` 为 `tab_stop_允许`
- 同容器内必须有配对的「拒绝」按钮
- 卡片文本必须含「运行命令 / 网络访问 / 请求权限」等标记

</td><td width="50%" valign="top">

**🛡️ 未知卡片守护**

`holdUnknownCards` 默认开启：

- 第一次见到某种卡片 → **只记录，不点击**
- 你手点一次后自动记住该种类
- 以后同类卡片自动放行

防止 UI 升级后盲点陌生控件。

</td></tr>
<tr><td valign="top">

**📋 规则引擎**

- `allow_all` 全放行 / `rules` 白名单
- `deny` 优先级最高，命中即留给你手点
- 正则支持跨行匹配（命令文本本身多行）
- 改 `rules.json` **即时生效**，无需重启

</td><td valign="top">

**🔇 完全静默**

- `LSUIElement` — 无 Dock 图标、无菜单栏
- 无通知、无弹窗、无声音
- 常驻内存 ~11 MB，CPU ~2%
- 日志 5 MB 自动轮转

</td></tr>
<tr><td valign="top">

**🔍 可审计**

每次自动批准写一行日志：

```
18:15:49 已自动点击允许 | run_command |
运行命令 同步优化后的源码到本地... | ssh -F ...
```

想知道它干了什么，`tail -f` 就行。

</td><td valign="top">

**⚡ 热更新**

- `rules.json` 改完立即生效
- `touch PAUSED` 暂停 / `rm` 恢复
- 重新编译部署**不会**丢失辅助功能授权（签名身份稳定）

</td></tr>
</table>

<br>

## 快速开始

### 1. 安装

```bash
git clone https://github.com/Coast-87/GeminiAutoConsent.git
cd GeminiAutoConsent
bash scripts/install.sh
```

安装脚本会：编译 → 打包 `.app` → 用本机 Apple Development 证书签名 → 装 LaunchAgent。

### 2. 授权辅助功能（仅一次）

macOS 的硬门槛，绕不过去。由于用固定证书签名，**只需授权一次**，后续重编不掉权限。

```bash
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
```

点 `+` 添加：

```
~/Library/Application Support/GeminiAutoConsent/GeminiAutoConsent.app
```

勾选后立即生效：

```bash
launchctl kickstart -k gui/$(id -u)/local.gemini.autoconsent
```

### 3. 验证

```bash
bash scripts/diagnose.sh
```

应看到 `state = running` 与 `perms=ok`。

<br>

## 用法

```bash
BIN="$HOME/Library/Application Support/GeminiAutoConsent/bin/gemini-autoconsent"

$BIN --list           # 只列出当前检测到的卡，不点击
$BIN --show-config    # 打印当前生效的配置（含热更新结果）
$BIN --sessions       # 列出所有会话及其状态（只读）
$BIN --watch-sessions # 被动记录会话状态变化，不点击
$BIN --once           # 扫一次，处理完退出
$BIN --dry-run        # 常驻但不点，只记录"会点什么"
$BIN --self-test      # 单元自检（23 项），不接触 Gemini、不写日志
$BIN --verbose        # 详细日志 + 落盘卡片 JSON
$BIN --key-fallback   # AXPress 失败时改用 ⌘⏎（会激活窗口，默认关闭）
$BIN --interval 200   # 轮询间隔毫秒，默认 400
```

### 调试建议

见过新版本的 UI 后，先用 `--list` 确认识别正常：

```bash
$BIN --list
CARD type=run_command [known] sig="运行命令" pid=22134 action=允许 text=运行命令 | 在 npu6 上...
```

`[known]` 表示已信任；`[NEW]` 表示首次出现、会被 hold。

<br>

## 多会话

Gemini 是单窗口 + 单对话渲染：无论你开了几个会话，AX 树里只存在**当前激活**那个对话的节点。后台会话弹出的确认卡在 AX 树里完全不存在，扫描窗口永远看不到。

但 sidebar 里每个会话是一个 `AXButton`，`AXDescription` 带本地化状态后缀，取自 `CONVERSATION_STATUS_BADGE_*_A11Y_VALUE`：

| 状态 | 中文 | 英文 | 含义 |
|---|---|---|---|
| `NEEDS_ATTENTION` | 需要注意 | Needs attention | **有待处理的卡片** |
| `IN_PROGRESS` | 进行中 | In progress | 正在运行 |
| `PENDING_SEND` | 将在恢复联网后发送 | Sending when back online | 离线排队 |
| `FAILED` | 失败 | Failed | 出错 |
| `UNREAD` | 未读 | Unread | 有未读内容 |

`需要注意` 就是后台会话被卡住的唯一结构信号。开启 `switchBackground` 后：

```
检测到后台会话「需要注意」
   ↓  用户空闲 ≥ idleSeconds（默认 90s）
点 sidebar 行切过去
   ↓  等卡片渲染（最多 3s）
点「允许」
   ↓
点原文会话行切回
```

**安全约束**

- 只在你**指针静止**超过 `idleSeconds` 时才切换，你操作时绝不抢窗口
- 同一会话最多连续切换 3 次，两次切换至少间隔 20s
- 未知卡片种类仍然只记录不碰
- 切换期间若卡片规则不通过，立即切回、不点

**查看当前会话状态**

```bash
$BIN --sessions
WINDOW: Gemini - 用户界面重新设计方案
conversations=16
  [NEEDS-ATTENTION] “第九题算子优化方案”，需要注意
  [-] “用户界面重新设计方案”，进行中
  [-] Skill 安装配置
```

注意：**窗口标题不反映当前会话内容**。实测出现过标题写着会话 A、实际渲染的是会话 B 的情况，判断会话请只看 sidebar 状态行。

## 配置

配置文件：`~/Library/Application Support/GeminiAutoConsent/rules.json`，**改动即时生效**——包括把 `switchBackground` 从 `true` 改回 `false`，无需重启。用 `--show-config` 可确认当前生效值。

```json
{
  "mode": "allow_all",
  "preferAlwaysAllow": false,
  "bundleIds": ["com.google.GeminiMacOS"],
  "switchBackground": true,
  "idleSeconds": 90,
  "holdUnknownCards": true,
  "trustedCardSignatures": ["运行命令", "网络访问", "Run command", "Network access"],
  "allow": [],
  "deny": []
}
```

| 字段 | 类型 | 说明 |
|---|---|---|
| `mode` | string | `allow_all` 全放行 / `rules` 只放行 `allow` 命中项 |
| `preferAlwaysAllow` | bool | 优先点「始终允许」（若卡片提供该按钮） |
| `bundleIds` | array | 监听的 app，可加 `com.google.Antigravity` 等 |
| `switchBackground` | bool | 检测后台会话「需要注意」并切换批准 |
| `idleSeconds` | int | 切换前要求的空闲秒数，默认 90 |
| `holdUnknownCards` | bool | 首次出现的卡片种类只记录不点击 |
| `trustedCardSignatures` | array | 视为已信任的卡片标题（卡片的短标题行） |
| `allow` / `deny` | array | 规则列表，`deny` 优先级最高 |

单条规则：

```json
{ "cardType": "run_command", "commandPattern": "ssh .*npu6" }
```

- `cardType`: `run_command` / `network_access` / `app_control` / `file_access` / `*`
- `commandPattern`: 正则，`dotMatchesLineSeparators` 已开启，可跨行

### 示例：只放行 ssh 到 npu6

```json
{
  "mode": "rules",
  "bundleIds": ["com.google.GeminiMacOS"],
  "holdUnknownCards": true,
  "allow": [
    { "cardType": "run_command", "commandPattern": "ssh\\s+.*npu6" },
    { "cardType": "network_access", "commandPattern": "anaconda3/bin/python3" }
  ],
  "deny": [
    { "cardType": "*", "commandPattern": "rm\\s+-rf\\s+/(?!workspace|tmp)" }
  ]
}
```

### 示例：全放行但拦住危险命令

```json
{
  "mode": "allow_all",
  "deny": [
    { "cardType": "*", "commandPattern": "rm\\s+-rf\\s+/(?!workspace|tmp)" },
    { "cardType": "*", "commandPattern": "sudo\\s+rm" },
    { "cardType": "*", "commandPattern": ">\s*/dev/(sd|disk)" }
  ]
}
```

<br>

## 开关与运维

```bash
SUP="$HOME/Library/Application Support/GeminiAutoConsent"

# 暂停 / 恢复
touch "$SUP/PAUSED"
rm "$SUP/PAUSED"

# 看日志
tail -f "$SUP/logs/consent.log"

# 服务状态
launchctl print gui/$(id -u)/local.gemini.autoconsent | grep -E "state|pid"

# 重启服务
launchctl kickstart -k gui/$(id -u)/local.gemini.autoconsent

# 一键体检
bash scripts/diagnose.sh

# 卸载（保留日志和规则）
bash scripts/uninstall.sh
```

<br>

## 文件结构

```
GeminiAutoConsent/
├── src/main.swift            # 单文件守护进程（~750 行）
├── bin/gemini-autoconsent    # 编译产物
├── scripts/
│   ├── install.sh            # 编译 → 打包 .app → 签名 → LaunchAgent
│   ├── uninstall.sh          # 卸载
│   └── diagnose.sh           # 一键诊断
└── README.md

~/Library/Application Support/GeminiAutoConsent/
├── GeminiAutoConsent.app/    # 部署的 .app（TCC 身份）
├── bin/gemini-autoconsent    # 独立 CLI
├── rules.json                # 规则（热更新）
├── known-cards.json          # 已信任的卡片签名
├── PAUSED                    # 存在即暂停
└── logs/
    ├── consent.log           # 审计日志
    ├── consent.log.1         # 轮转备份
    ├── unknown-cards.jsonl   # 被 hold 的新卡片记录
    └── cards/                # --verbose 时的卡片 JSON dump
```

<br>

## 设计决策

<details>
<summary><b>为什么用 AX 而不是二进制 patch？</b></summary>

<br>

把「请求权限」分支改成直接返回允许，技术上可行，但：

- app 有 hardened runtime + library validation，必须重签名
- 每次自动更新就失效
- 重签可能影响 Google 账号登录
- 崩溃风险高

AX 层是官方支持的对外接口，稳定性、可维护性、可审计性都更好，且不影响任何原有行为。
</details>

<details>
<summary><b>卡片签名为什么是标题行，而不是命令全文？</b></summary>

<br>

命令文本每次请求都不同（`exp_l0` → `exp_l1` → `exp_l2`...）。如果签名包含命令，每次都会当成「新卡片」而永不自动放行。

所以签名取卡片的**最短标题行**（≤40 字符的第一条短行，如「运行命令」），它区分的是**卡片种类**而非单次请求。
</details>

<details>
<summary><b>为什么默认 hold 未知卡片？</b></summary>

<br>

Gemini 自动更新后可能新增确认卡类型（如应用控制）。自动点一个从未见过的控件，风险高于收益。

默认行为：第一次遇到 → 记录到 `unknown-cards.jsonl` 并留给你手点；你点过一次，签名写入 `known-cards.json`，此后同类自动放行。

想关闭就把 `holdUnknownCards` 设为 `false`。
</details>

<details>
<summary><b>TCC 授权为什么能持久？</b></summary>

<br>

TCC 是按「签名身份 + bundle id」记账的，ad-hoc 签名每次重编都变，授权会掉。

所以 `install.sh` 优先用本机 Apple Development 证书，并固定 `--identifier local.gemini.autoconsent`。签名不变 → 授权只授一次。

没有证书时退回 ad-hoc 签名，此时重编后需要重新授权。
</details>

<br>

## 边界与限制

| 情况 | 行为 |
|---|---|
| Gemini 被 ⌘H 隐藏 / 窗口全关 | AX 树无卡片节点，不点击；卡片等你回来手点 |
| 后台会话有卡（你切走了） | 默认不处理；开启 `switchBackground` 且你空闲时会切过去处理 |
| 窗口标题与会话内容不符 | 已知现象，判断会话只看 sidebar 状态，不看标题 |
| Gemini 窗口最小化到 Dock | 同上，取决于是否保留 AX 节点 |
| 卡片文案因版本升级变化 | `--list` 可快速确认；必要时在 `buttonKind()` 补关键词 |
| 未知卡片种类 | 默认 hold，记录并留给你判断 |
| 辅助功能权限未授予 | 服务每 30 秒重试，日志与 stderr 提示授权路径 |

适配版本：Gemini `1.153.4.1690`（2026-12）。升级后如失效，先跑 `scripts/diagnose.sh`。

<br>

## 安全说明

- 本工具**不联网**，不发送任何数据。
- 日志只记录卡片类型与命令前 100 字，用于审计。
- `--verbose` 的卡片 dump 会截断到 2000 字符（命令里可能有 `.ssh/config` 路径等）。
- **默认全放行意味着 `rm -rf` 也会被批准。** 如果需要保护，务必配置 `deny` 规则或改用 `rules` 模式。

<br>

## Roadmap

- [ ] 菜单栏状态图标（可选，默认关闭）
- [ ] 支持 Antigravity 的 WebView 内权限卡
- [ ] 规则文件 schema 校验与 `--validate` 命令
- [ ] 统计面板（今日批准数、按卡片类型分布）

<br>

## License

[MIT](LICENSE)

<br>

<div align="center">
<sub>Built for people who'd rather watch the agent work than click 40 times.</sub>
</div>

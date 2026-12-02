# NTFS 预先拦截挂载 + 安全退出 设计

日期：2026-12-01 · 目标版本：**1.1.0（CFBundleVersion 96）**

## 1. 意图与原因

用户在 Finder 里看到同一块 NTFS U 盘出现两份（`NTFSTest` 读写 + `NTFSTest 1` 只读），分不清哪个能用。根因是现有流程"系统先只读挂载 → 我们卸载 → 我们读写挂载"，以及唤醒后系统会再挂一次（1.0.28 已加"卸掉重复只读挂载"的兜底）。

用户要的是：

- **App 运行时**：实时盯住外接存储，只要是 NTFS 就由我们直接读写挂载，**系统的只读挂载根本不出现**；插入、睡眠唤醒、Windows 休眠/快速启动恢复都覆盖。Finder 里永远只有一份。
- **App 退出时**：我们的进程不保留。NTFS 读写挂载完全依赖我们的 `ntfs-3g` 进程，无法在进程退出后继续读写，所以退出时**安全卸载读写挂载，交还系统以只读挂载**。
- **数据安全第一**：退出时若有进程正在读写该盘，**App 不得退出**；必须告诉用户是哪个进程在占用，等用户停止它后再重新退出，确保传输不被打断。
- **网络盘（WebDAV/SMB/NFS）不变**：App 退出时已挂载的网络盘原样保留，之后是否持续、网络变化如何，不在本次范围内（即现状）。

## 2. 目标 / 非目标 / 反目标

**目标**
1. App 运行期间，合格 NTFS 盘不会先出现系统只读挂载。
2. 读写挂载失败时，系统只读挂载仍然出现（盘不能"消失"）。
3. 退出时：无占用 → 干净卸载并交还系统只读；有占用 → 阻止退出并列出占用进程。
4. 任何时刻同一分区在 Finder 中只出现一次。

**非目标**
- Agent 常驻 / 开机自启（用户明确否决，Agent 生命周期保持现状）。
- App 退出后的网络盘维护。
- 改变休眠盘策略：保持只读（见 6.7）。
- 预先拦截 FUSE-T 后端（见 6.8）。

**反目标（即使"能用"也算失败）**
- 退出过程中强制卸载（`umount -f`）一个正在被读写的盘。
- 拦截后读写挂载失败、而盘也没有只读挂载，导致用户看不到数据。
- 在 App 退出后仍拒绝新插入磁盘的挂载（用户插盘没反应）。
- 拦截内置盘、Boot Camp 分区或非 NTFS 卷。

## 3. 现状（实现者需要知道的）

- Agent（LaunchAgent，`Sources/AutoVolumeAgent/main.swift`）已有 DiskArbitration 会话，注册了 appeared / description-changed / disappeared 回调，实时性已经具备；`handleDiskDescriptionIfEligible` 只在磁盘**已被系统挂载、有 volume path** 时才交给 `NTFSAutoMountService.handleDiskEligibleForReadWrite`。
- 读写挂载 = 我们打包的 `ntfs-3g`（经 macFUSE/FSKit），由 helper 准备设备描述符、Agent 启动；挂载后产生一个 `diskN`（kind `macfuse-local`）。`NTFSLocalClaimCoordinator` 用 `DADiskClaim` 占住物理分区——**它不能阻止系统自动挂载**（这正是 13:52 唤醒后重复挂载的原因）。
- App 退出：`applicationWillTerminate` → `LaunchAgentInstaller.stop()` 删除 session 文件；Agent 周期检查发现会话失效后，若仍有本地 NTFS 挂载就继续存活（`Keeping Agent alive while local NTFS volume is mounted`），否则自清理退出。App 与 Agent 之间目前**只有 session 文件**这一条通道，没有请求/应答通道。
- helper 的 `.unmountLocal` 用的是 `forceUnmountOwnedMountPlan`（`umount -f`），**只适合磁盘已拔出等场景，不能用于退出卸载**。
- 现有兜底（1.0.28）：检测到活跃读写挂载时系统又挂了一份，按路径 `diskutil unmount` 掉重复的那份。
- **两种读写后端**：macOS 15.4+ 且 macFUSE ≥ 5.5 时走本地 FSKit（`.macFUSELocal`，`ntfs-3g` 由 Agent 启动）；否则走 FUSE-T（root helper 的 `.mount` 在系统给的挂载点上跑 `ntfs-3g`，该进程不随 App/Agent 退出）。`hasActiveLocalMounts()` 只统计 `.macFUSELocal`。
- **休眠盘**：helper 从不自动清除 Windows 休眠文件（`NTFSHelperProtocol.swift:77`、`NTFSMountPlanner.swift:31`、helper `main.swift:354`），休眠盘保持只读。`alert.ntfs.hibernationRecovered` 文案描述的是旧行为，当前不会触发。
- `NTFSDiskClassifier.isOwnedByOurDriver` 只匹配 `fusefs_ntfs`，**不认识本地后端的 `macfuse-local`**，规则 2 需要扩展它。

## 4. Spike 结论（2026-12-01，macOS 27.0.1，FAT 镜像代替 NTFS，同样走 FSKit）

| 问题 | 结果 |
|---|---|
| 后台用户进程注册 `DARegisterDiskMountApprovalCallback` 并返回 dissenter，能否阻止自动挂载？ | **能**（`hdiutil attach` → 未挂载） |
| 显式 `diskutil mount` 也会被拒吗？ | **会**（`failed to mount: "blocked by spike"`）→ 回退只读需要"放行一次" |
| 是否弹出"无法读取/初始化"之类系统对话框？ | **没有** |
| 回调进程退出后？ | 已被拒的盘**不会自动重挂**，需显式 `diskutil mount` |

## 5. 方案对比

| 方案 | 做法 | 取舍 |
|---|---|---|
| **A. 挂载审批拦截 + 保留现有路径 + 重复兜底（选定）** | Agent 注册挂载审批回调，合格 NTFS 盘直接拒绝系统挂载并自行读写挂载；已被系统挂上的盘走现有"卸载再读写挂载"；重复挂载兜底保留 | 从源头消除双份与闪烁；需处理"放行一次"和挂载点选择；Spike 已验证可行 |
| B. 只靠事后卸载（现状 + 1.0.28 兜底） | 系统挂上后再卸掉 | 改动最小，但 Finder 必然先闪现只读盘、名字可能变成 "X 1"，不满足"根本不出现" |
| C. Agent 常驻 / 开机自启 | 退出 App 后仍拦截 | 用户否决：退出后我们的进程不保留 |

用户选择 A（Agent 生命周期按现状，App 退出即停止 NTFS 处理）。

## 6. 设计

### 6.1 三层防护（App 运行期间）

1. **预先拦截（新）**：Agent 在现有 DA 会话上注册挂载审批回调。对合格盘返回 dissenter，并**异步**调度我们的读写挂载。
2. **现有路径（保留）**：Agent 启动前系统已挂上的 NTFS 盘，继续走 `handleDiskEligibleForReadWrite` 的"卸载只读 → 读写挂载"。
3. **重复兜底（保留，1.0.28）**：仍出现系统重复挂载时按路径卸掉。

### 6.2 审批决策（纯函数，放在 AutoVolumeShared，可测）

输入：bsdName、卷类型（kind）、设备安全策略结论（复用现有 `NTFSLocalDevicePolicy` 等：拒绝内置盘/Boot Camp）、自动读写设置、驱动/helper 是否为当前 build 就绪、App 会话是否活跃、活跃读写挂载集合、放行一次集合、本会话失败集合（`failedBsdNames`）。

输出：`approve` / `dissent(thenMount: Bool)`。

规则（按优先级）：
1. 在**放行一次**集合中 → approve，并从集合移除。
2. 是我们自己的读写挂载产生的盘 → approve。【我的决定】扩展 `NTFSDiskClassifier.isOwnedByOurDriver` 使其同时识别 `macfuse-local`（本地后端）与 `fusefs_ntfs`（FUSE-T），并补测试。
3. 该 bsdName **已有活跃读写挂载** → dissent，不再挂载（唤醒重挂的根治）。
4. App 会话**不活跃**，或该盘处于**退出中**状态（见 6.5）→ approve（退出后、退出过程中绝不拦）。
4a. 本地 FSKit 后端不可用（即会走 FUSE-T）→ approve（见 6.8）。
5. 非 NTFS / 安全策略拒绝 / 设置关闭 / 驱动未就绪 / 本会话已失败 → approve。
6. 其余 → dissent 并调度读写挂载。

### 6.3 回调约束

- 回调在 Agent 主 run loop 上执行，**只能读内存状态、立即返回**；禁止在回调里做任何会 `DispatchQueue.main.sync` 回主线程的操作（`NTFSLocalClaimCoordinator` 就是这么做的，会死锁），挂载工作投递到现有 NTFS 工作队列。
- 驱动是否就绪等需要 IO 的判断，预先缓存在内存里，由工作队列刷新。

### 6.4 被拦截后的挂载流程

- 因为系统没挂，拿不到系统给的 mount path：挂载点由我们决定 `/Volumes/<卷名>`，名字冲突复用现有 `MountPointRules` 规则。
- 复用 `handleDiskEligibleForReadWrite` 的读写挂载主体（安装检查、claim、helper 准备描述符、`ntfs-3g`、记录、休眠恢复提示），把"卸载系统只读挂载"一步变为可选（被拦截路径没有它）。
- **失败回退**：读写挂载失败时，把 bsdName 加入"放行一次"，然后 `diskutil mount <bsd>`，让系统只读挂上；同时按现有逻辑记录失败提示。现有失败路径里的 `diskutil mount` 都必须先放行。

### 6.5 安全退出（App 侧 + Agent 侧）

**App 侧**：在 `applicationShouldTerminate` 中，若存在我们的本地 NTFS 读写挂载：
1. 返回 `.terminateLater`，向 Agent 发"准备退出"请求。
2. Agent 对每个读写挂载执行**非强制**卸载（新 helper 动作，如 `.unmountLocalGraceful`：普通 `umount` / `diskutil unmount`，**绝不 `-f`**）。
3. 全部成功 → 释放 claim → 对这些盘"放行一次"并 `diskutil mount` 交还系统只读 → 应答成功 → App `reply(toApplicationShouldTerminate: true)`。
4. 任一失败（忙）→ **不做任何强制卸载、不退出**，应答"占用中"并附占用进程列表 → App `reply(false)`，弹窗：
   - 标题：「NTFSTest 正在被使用，暂时不能退出」
   - 列出进程名 + PID（如 `Finder (412)`、`CleanMyMac (791)`）
   - 说明："为保证数据完整，请先停止这些程序对该磁盘的读写，然后再退出。"
   - 按钮：「重试退出」/「取消」
   - 该弹窗走 `ModalAlertLayering`（1.0.28），避免被浮动窗口盖住。
5. 【我的决定】为避免"部分成功"：Agent 先对**所有**读写挂载做占用预检（root helper `lsof`），全部空闲才开始逐个非强制卸载；预检发现占用就直接返回占用列表，一块都不动。
6. 【我的决定】若预检后仍有某块卸载失败（竞态），已交还的盘进入**退出中**状态：规则 4 放行、现有路径 2 不再把它改回读写，保持只读；用户点「重试退出」继续处理剩余盘；点「取消」时 App 通知 Agent 结束退出中状态，并把这些盘重新读写挂载（App 仍在运行 = 应当读写）。

**占用进程枚举**：由 root helper 执行（用户态 `lsof` 看不到 Spotlight 等其他用户进程），例如 `lsof -Fpc <mountPoint>`；`diskutil unmount` 失败信息中的 `dissented by PID ...` 也可作为补充来源。返回 `[(pid, name)]`。

**App↔Agent 通道**：当前只有 session 文件。新增一个请求/应答通道（实现者选择：Agent 侧本地 Unix socket，或沿用现有文件约定做请求/应答文件），请求包括"准备退出"和"取消退出"。

【我的决定】**Agent 超时（如 30 秒）或无响应**：弹窗说明"后台服务无响应，无法确认磁盘是否空闲"，提供「重试」/「取消」/「仍然退出」。「仍然退出」只退出 App 本身，**不卸载、不杀 `ntfs-3g`**——读写挂载由独立进程维持，App 退出不会打断任何读写，数据安全不受影响；Agent 恢复后按"非正常退出"流程安全卸载。这是唯一允许在未卸载时退出的情形，避免 Agent 卡死导致永远无法退出/关机。

**非正常退出**（崩溃、强制退出）无法拦截：Agent 发现会话失效后，按现状保持读写挂载存活，并**周期性尝试非强制卸载**，成功后交还系统只读再自行退出；失败只记日志、继续重试，绝不强制。

**系统注销/关机**：`applicationShouldTerminate` 同样会被调用；盘忙时同样阻止（macOS 会提示"NetDiskMount 中断了注销"），与"读写中不能退出"一致。

**Sparkle 安装更新**：【我的决定】同样经过 `applicationShouldTerminate`，适用同一规则：盘忙 → 阻止本次安装并弹同一占用窗口（之后可再次安装）；空闲 → 交还只读、安装、重启后自动恢复读写。更新期间一次"读写 → 只读 → 读写"无法避免（进程必须重启），可以接受。退出请求带上原因（quit / update / logout）仅用于日志与弹窗文案。

**FUSE-T 后端的退出**：【我的决定】"App 退出后不保留我们的进程"同样适用：FUSE-T 读写挂载在退出时也走占用预检 + 非强制卸载 + 交还系统只读。

### 6.6 不变的部分

- 网络盘：退出时不卸载、不处理（现状）。
- Agent 生命周期：保持现状（随 App 启动；会话失效且无本地 NTFS 挂载时自清理退出）。
### 6.7 Windows 休眠/快速启动盘（用户决定：保持只读 + 明确说明）

- 不清除休眠文件（保留既有安全决定，Windows 未保存的会话不受影响）。
- 流程：拦截 → 读写挂载失败且分类为 hibernated（`NTFSMountFailureClassifier`）→ 放行一次 → 系统只读挂载。
- 提示用**专门文案**，替代通用"挂载失败"：例如「NTFSTest 处于 Windows 休眠/快速启动状态，为保护数据已以只读方式挂载。请在 Windows 中选择"关机"而非"睡眠"，或关闭"快速启动"，下次即可读写。」五种语言都要补齐（L10n 测试会校验）。
- 旧的 `alert.ntfs.hibernationRecovered`（描述已被移除的自动清除行为）不再使用，删除前先确认无引用。
- 本地 FSKit 路径目前不区分休眠失败，需要让它也能识别 hibernated 并走上面的提示。

### 6.8 FUSE-T 后端【我的决定】

预先拦截只对本地 FSKit 后端（macOS 15.4+ 且 macFUSE ≥ 5.5）启用。FUSE-T 的 helper `.mount` 依赖系统先给出的挂载点，改造代价大；这些用户继续走现有路径 2 + 重复兜底。为让兜底对 FUSE-T 也成立，把 1.0.28 的重复检测从"仅 `.macFUSELocal`"扩展到两种后端。

## 7. 测试

- **单元（ManualTests，TDD）**：6.2 审批决策的每条规则；放行一次的单次性；"退出协调"纯逻辑（多盘部分成功/部分忙的结果聚合、占用列表格式化）；非强制卸载计划不含 `-f`。
- **构建**：`script/release_all.sh 1.1.0` 两个架构全部测试通过。
- **用户手工验证（每个架构）**：
  1. App 运行中插入 NTFS U 盘：Finder 只出现一份、可写，从未闪现只读盘。
  2. 睡眠唤醒：仍只有一份。
  3. 构造读写挂载失败（如设置里关驱动或用损坏卷）：盘以只读出现，有失败提示。
  4. Windows 休眠/快速启动的盘：以只读出现，显示休眠专门提示，不清除休眠状态。
  5. 退出 App（无占用）：读写盘消失、随即以只读出现；`ps` 无 `ntfs-3g`/Agent 残留。
  6. 退出 App（Finder 正在拷贝大文件到该盘）：弹窗列出占用进程，App 不退出；拷贝完成后「重试退出」成功。
  7. App 退出后插入 NTFS 盘：系统正常只读挂载（未被拦截）。

## 8. 留给实现者的决定

- App↔Agent 请求/应答通道的具体机制与消息格式。
- 新 helper 动作命名与授权（沿用 `isSignedNTFSAgentPeer` 校验）。
- 审批所需 IO 状态的缓存与刷新时机。
- 占用进程去重与展示上限（超过 N 个时折叠）。

## 9. 版本

完成后 `CFBundleShortVersionString` = `1.1.0`，`CFBundleVersion` = `96`，`script/release_all.sh 1.1.0` 产出双架构 DMG 交用户自测。

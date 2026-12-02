# NTFS 预先拦截挂载 + 安全退出 实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** App 运行时由 Agent 在系统挂载前拦截合格 NTFS 盘并直接读写挂载（Finder 永远只有一份）；App 退出时安全卸载读写盘交还系统只读，有进程占用时阻止退出并列出占用进程。

**Architecture:** 所有决策逻辑放进 `AutoVolumeShared` 的纯类型（审批策略、挂载点选择、占用过滤、退出协调、App↔Agent 消息），由 ManualTests 覆盖；Agent / App / root helper 只做薄胶水（DiskArbitration 回调、Unix socket、NSAlert）。分两期：Phase A 拦截（可单独发布），Phase B 安全退出。

**Tech Stack:** Swift 5 语言模式（Swift 6.2 工具链）、DiskArbitration、Unix domain socket、Sparkle 2、自制 ManualTests 测试框架（无 XCTest）。

**Spec:** `docs/superpowers/specs/2026-12-01-ntfs-mount-interception-design.md`（所有路径相对 `AutoVolume/`）

## Global Constraints

- 版本：完成时 `CFBundleShortVersionString` = `1.1.0`，`CFBundleVersion` = `96`；只在最后一个任务改版本号。中途若要交 DMG 给用户，必须用新的从未用过的版本号。
- **不提交 git**：用户只在明确要求时才提交，本计划没有 commit 步骤。
- 禁止任何 Keychain API / `security` 命令（`script/check_no_keychain.sh` 会在构建时拦截）。
- 不改内部标识（`com.autovolume.*`、`AutoVolume` 目录/模块名）。
- 退出路径**绝不**使用 `umount -f` / `forceUnmountOwnedMountPlan`。
- 新增 Shared 源文件必须加入 `script/build_and_run.sh` 的 `SHARED_SOURCES`；新增 Agent 源文件加入 Agent 的 swiftc 列表；App 源文件加入 App 的 swiftc 列表。
- 所有用户可见文案走 `L10nKey`，zh/en/ko/ja/ru 五种语言补齐（`testL10nEveryKeyExistsInAllLanguages` / `testL10nPlaceholdersMatchEnglish` 会校验）。
- 测试：新测试函数写在 `ManualTests/AutoVolumeManualTests.swift`，用 `try expect(cond, "msg")`，并登记到文件末尾的 `tests` 数组。框架遇到第一个失败即退出。

## 命令

快速测试（只编 Shared + ManualTests，约 1 分钟）——Task A1 会把它存为 `script/run_manual_tests.sh`：

```bash
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk MACOSX_DEPLOYMENT_TARGET=14.0 script/run_manual_tests.sh
```

全量构建（含 Agent/App/helper 编译与全部测试，不启动）：

```bash
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk MACOSX_DEPLOYMENT_TARGET=14.0 script/build_and_run.sh --no-launch
```

**关于 RED：** 新 API 的测试第一次运行时通常是"测试二进制编译失败（找不到符号）"，这算合格的 RED；随后补上最小桩使其编译通过并**断言失败**更好，但不强求。

## 实现者须知：规格与代码不一致处（计划已修正）

1. helper 的 `prepareLocalNTFSDescriptor` 要求盘**已被系统挂载**在 `mountPoint`（`NTFSLocalDevicePolicy.accepts` 比对挂载点，且要求 `diskutil unmount` 成功）。被拦截的盘从未挂载，所以新增 helper 动作 `.prepareInterceptedLocalMount`（Task A7），并把设备安全检查从挂载状态检查中拆出（Task A3）。
2. `MountPointRules` 只服务网络盘、拒绝 `/Volumes`，没有重名处理。新增 `NTFSMountPointChooser`（Task A4）。
3. 现有两个卸载动作都可能强制：`.unmountLocal` 直接 `umount -f`，`.unmount` 对 FUSE-T 失败时回退 `-f`。退出用新动作 `.unmountGraceful`（Task B2）。
4. 本地 FSKit 运行器只返回字符串，休眠退出码 14 丢失。在源头分类，`NTFSHelperResponse` 加 `isHibernated`（Task A5）。
5. 审批回调不放在主 run loop（主线程跑网络盘检查周期，会让 diskarbitrationd 等待）：独立 `DASession` + `DASessionSetDispatchQueue` 专用队列；回调读取的状态放进加锁的 `NTFSMountApprovalState`（Task A8/A10）。
6. 规格 6.5 的 Sparkle 处理改用 Sparkle 自带的 `updater(_:shouldPostponeRelaunchForUpdate:untilInvoking:)` 钩子推迟重启，而不是在安装中途拒绝终止（Task B6）。

## Review Focus

1. **Spotlight / fseventsd 占用**：几乎每个新挂载的外接盘都被 `mds`、`mds_stores`、`mdworker*`、`fseventsd` 打开文件；若不过滤，用户永远无法退出。`diskutil unmount` 会自行请这些系统进程放手，所以预检时过滤掉。→ Task B1 测试 `testNTFSBusyProcessFilterHidesSpotlightAndFSEvents`。
2. **无法确认空闲**：`lsof` 超时、输出无法解析、helper 无响应 → 必须当作"无法确认"，弹窗，绝不当作空闲去卸载。→ Task B3 测试 `testNTFSQuitCoordinatorTreatsListingFailureAsUnconfirmed`。
3. **版本错位**：用户从 1.0.x 升级时盘还挂着，旧 Agent 被 `restartAgent` 保留，没有退出通道。App 连接被拒必须立刻得到"无响应"，不得挂起、不得声称空闲。→ Task B4 测试 `testNTFSQuitChannelClientReturnsNilQuicklyWhenNoServer`。
4. **怪异卷名 / 名字冲突**：卷名含 `/`、`:`、`..`、空串，或 `/Volumes/<名>` 已存在 → 必须得到 `/Volumes/` 下一个合法、未占用的单级路径。→ Task A4 测试。
5. **同一 bsdName 换了盘**：放行一次期间拔掉换另一块盘（bsdName 复用）→ 不得消费放行；放行有过期时间；盘消失清除放行。→ Task A8 测试 `testApprovalAllowOnceRequiresSameMedia`、`testApprovalAllowOnceExpires`、`testApprovalDiskDisappearedClearsAllowOnce`。

---

# Phase A：预先拦截

### Task A1：识别本地后端产生的盘 + 快速测试脚本

**Files:**
- Modify: `Sources/AutoVolumeShared/NTFSVolume.swift:59-62`（`NTFSDiskClassifier.isOwnedByOurDriver`）
- Create: `script/run_manual_tests.sh`
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Produces: `NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: String?) -> Bool` 同时认 `fusefs_ntfs` 与 `macfuse`（含 `macfuse-local`），不区分大小写。

- [ ] **Step 1: 创建 `script/run_manual_tests.sh`**（可执行，`set -euo pipefail`）：从 `script/build_and_run.sh` 的 `SHARED_SOURCES=( … )` 块解析源文件列表（awk 取两行之间、去掉 `\` 和空白），编译 `libAutoVolumeShared.dylib` 到 `.manual-build-tests/shared`，再编译并运行 `ManualTests/AutoVolumeManualTests.swift`（`-target arm64-apple-macosx14.0`，rpath 指向该 shared 目录）。`.gitignore` 已有 `.manual-build-*/`，无需改动。
- [ ] **Step 2: 写失败测试**

```swift
func testNTFSDiskClassifierRecognizesBothOfOurBackends() throws {
    try expect(NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: "macfuse-local"), "local FSKit disk is ours")
    try expect(NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: "MacFUSE"), "case-insensitive")
    try expect(NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: "fusefs_ntfs"), "FUSE-T disk is ours")
    try expect(!NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: "ntfs"), "native NTFS is not ours")
    try expect(!NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: nil), "unknown kind is not ours")
}
```

- [ ] **Step 3: 运行快速测试**，预期 FAIL（`macfuse-local`）。
- [ ] **Step 4: 实现**：小写后 `contains("fusefs_ntfs") || contains("macfuse")`。
- [ ] **Step 5: 运行快速测试**，预期全部 PASS。

---

### Task A2：两种后端的活跃读写挂载判断 + 重复兜底扩展到 FUSE-T

**Files:**
- Create: `Sources/AutoVolumeShared/NTFSLiveReadWriteMounts.swift`（加入 `SHARED_SOURCES`）
- Modify: `Sources/AutoVolumeShared/NTFSAutoMountService.swift`（init 参数 `isLocalFSKitMount` → `isLiveReadWriteMount`；重复判断分支约 :169-180）
- Test: `ManualTests/AutoVolumeManualTests.swift`（同时更新 `makeServiceWithLiveLocalMount` 的参数）

**Interfaces:**
- Produces:
  - `public enum NTFSLiveReadWriteMounts`
    - `static func isLive(_ volume: NTFSVolume, mountEntry: (String) -> (fileSystem: String, source: String, ownerUID: uid_t)? = NTFSLiveReadWriteMounts.systemMountEntry) -> Bool`：`.macFUSELocal` → fs 为 `macfuse`、owner 为 `getuid()`、且（`volume.mountSource == nil` 或 source 相等）；`.fuseT` → `NTFSMountPlanner.isOurFUSETMount(fileSystem:source:)`。
    - `static func systemMountEntry(_ path: String) -> (fileSystem: String, source: String, ownerUID: uid_t)?`：基于 `NTFSLocalMountRunner.mountEntry(at:)`。
    - `static func current(store: NTFSMountedVolumesStore = NTFSMountedVolumesStore()) -> [NTFSVolume]`：store 中 `isLive` 为真的记录。
  - `NTFSAutoMountService.init(..., isLiveReadWriteMount: @escaping (NTFSVolume) -> Bool = { NTFSLiveReadWriteMounts.isLive($0) })`，替换 `isLocalFSKitMount` 参数。

- [ ] **Step 1: 写失败测试**

```swift
func testNTFSLiveReadWriteMountsRecognizesBothBackends() throws {
    let local = NTFSVolume(bsdName: "disk4s1", volumeName: "A", devicePath: "/dev/disk4s1",
        mountPoint: "/Volumes/A", mountedAt: Date(), backend: .macFUSELocal, mountSource: "/dev/disk7s1", mediaRegistryID: 1)
    let fuseT = NTFSVolume(bsdName: "disk5s1", volumeName: "B", devicePath: "/dev/disk5s1",
        mountPoint: "/Volumes/B", mountedAt: Date())
    let table: [String: (fileSystem: String, source: String, ownerUID: uid_t)] = [
        "/Volumes/A": ("macfuse", "/dev/disk7s1", getuid()),
        "/Volumes/B": ("nfs", "fuse-t:/B", 0)]
    try expect(NTFSLiveReadWriteMounts.isLive(local, mountEntry: { table[$0] }), "live local mount")
    try expect(NTFSLiveReadWriteMounts.isLive(fuseT, mountEntry: { table[$0] }), "live FUSE-T mount")
    try expect(!NTFSLiveReadWriteMounts.isLive(local, mountEntry: { _ in ("msdos", "/dev/disk4s1", getuid()) }), "native mount is not ours")
    try expect(!NTFSLiveReadWriteMounts.isLive(local, mountEntry: { _ in ("macfuse", "/dev/disk9s1", getuid()) }), "other source is not ours")
    try expect(!NTFSLiveReadWriteMounts.isLive(fuseT, mountEntry: { _ in nil }), "unmounted is not live")
}

func testNTFSAutoMountServiceUnmountsNativeDuplicateOfLiveFUSETMount() throws
// 夹具：store 中有 backend .fuseT 的 disk5s1 @ /Volumes/NTFSTest，isLiveReadWriteMount: { $0.mountPoint == "/Volumes/NTFSTest" }
// 调用 handleDiskEligibleForReadWrite(bsdName: "disk5s1", mountPoint: "/Volumes/NTFSTest 1", personality "ntfs")
// 断言 commandRunner.plans == [["/usr/sbin/diskutil", "unmount", "/Volumes/NTFSTest 1"]]，且 helper 未收到 .mount 请求
```

- [ ] **Step 2: 运行快速测试**，预期编译失败（新类型/参数不存在）。
- [ ] **Step 3: 实现** `NTFSLiveReadWriteMounts`；service 的重复分支改为 `if let prior = …first(where: { $0.bsdName == bsdName }), isLiveReadWriteMount(prior)`（不再限定 `.macFUSELocal`）。更新已有的两个 1.0.28 测试和 `makeServiceWithLiveLocalMount`，改用 `isLiveReadWriteMount: { $0.mountPoint == "/Volumes/NTFSTest" }`。
- [ ] **Step 4: 运行快速测试**，预期全部 PASS。

---

### Task A3：拆分设备安全策略

**Files:**
- Modify: `Sources/AutoVolumeShared/NTFSLocalDevicePolicy.swift`
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Produces:
  - `NTFSLocalDevicePolicy.isEligibleExternalNTFSSlice(_ facts: NTFSLocalDeviceFacts) -> Bool`：bsdName 为完整的 `diskNsM`、非内置、非 whole、leaf、可写、非网络、协议非空且不含 `disk image`/`virtual`、kind 为 ntfs 或 content 为 `Windows_NTFS`。**不看**挂载点。
  - `accepts(_:expectedBSDName:expectedMountPoint:)` 行为不变，内部改为调用上面函数。
  - `acceptsUnmounted(_ facts: NTFSLocalDeviceFacts, expectedBSDName: String) -> Bool`：bsdName 相等 && `facts.mountPoint.isEmpty` && `isEligibleExternalNTFSSlice`。

- [ ] **Step 1: 写失败测试**

```swift
func testNTFSLocalDevicePolicyAcceptsUnmountedExternalSliceOnly() throws {
    let unmounted = NTFSLocalDeviceFacts(bsdName: "disk4s1", volumeKind: "ntfs", mediaContent: "Windows_NTFS",
        isInternal: false, isWhole: false, isLeaf: true, isWritable: true, isNetwork: false, mountPoint: "")
    try expect(NTFSLocalDevicePolicy.acceptsUnmounted(unmounted, expectedBSDName: "disk4s1"), "unmounted external NTFS slice")
    var mounted = unmounted; mounted.mountPoint = "/Volumes/X"
    try expect(!NTFSLocalDevicePolicy.acceptsUnmounted(mounted, expectedBSDName: "disk4s1"), "a mounted slice is not the intercepted case")
    var internal = unmounted; internal.isInternal = true
    try expect(!NTFSLocalDevicePolicy.acceptsUnmounted(internal, expectedBSDName: "disk4s1"), "internal disk (Boot Camp) refused")
    var image = unmounted; image.deviceProtocol = "Disk Image"
    try expect(!NTFSLocalDevicePolicy.acceptsUnmounted(image, expectedBSDName: "disk4s1"), "disk image refused")
    try expect(!NTFSLocalDevicePolicy.acceptsUnmounted(unmounted, expectedBSDName: "disk5s1"), "bsd mismatch refused")
    try expect(NTFSLocalDevicePolicy.accepts(mounted, expectedBSDName: "disk4s1", expectedMountPoint: "/Volumes/X"), "existing mounted path unchanged")
}
```

- [ ] **Step 2: 运行快速测试**，预期编译失败。
- [ ] **Step 3: 实现**三个函数（`accepts` 重构为复用，行为不变）。
- [ ] **Step 4: 运行快速测试**，预期全部 PASS（含原有 `accepts` 测试）。

---

### Task A4：拦截路径的挂载点选择

**Files:**
- Create: `Sources/AutoVolumeShared/NTFSMountPointChooser.swift`（加入 `SHARED_SOURCES`）
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Produces: `public enum NTFSMountPointChooser { static func mountPoint(volumeName: String, bsdName: String, isTaken: (String) -> Bool) -> String }`
  - 名字处理：`/` 和 `:` 替换为 `_`，去掉首尾空白和开头的 `.`；结果为空则用 `bsdName`。
  - 候选依次为 `/Volumes/<名>`、`/Volumes/<名> 1`、`/Volumes/<名> 2` … 直到 `/Volumes/<名> 99`，返回第一个 `isTaken` 为假的；全被占用时返回 `/Volumes/<名> <bsdName>`。
  - 生产调用方传 `isTaken: { var s = stat(); return lstat($0, &s) == 0 }`（任何已存在的条目，包括符号链接，都算占用）。

- [ ] **Step 1: 写失败测试**

```swift
func testNTFSMountPointChooserSanitizesAndAvoidsCollisions() throws {
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "NTFSTest", bsdName: "disk4s1", isTaken: { _ in false }) == "/Volumes/NTFSTest", "plain name")
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "NTFSTest", bsdName: "disk4s1",
        isTaken: { $0 == "/Volumes/NTFSTest" }) == "/Volumes/NTFSTest 1", "collision gets a suffix")
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "../etc", bsdName: "disk4s1", isTaken: { _ in false }) == "/Volumes/_etc", "no traversal")
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "a/b:c", bsdName: "disk4s1", isTaken: { _ in false }) == "/Volumes/a_b_c", "no separators")
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "  ", bsdName: "disk4s1", isTaken: { _ in false }) == "/Volumes/disk4s1", "empty falls back to bsd name")
    try expect(NTFSMountPointChooser.mountPoint(volumeName: "X", bsdName: "disk4s1", isTaken: { _ in true }) == "/Volumes/X disk4s1", "bounded search")
}
```

- [ ] **Step 2: 运行快速测试**，预期编译失败。
- [ ] **Step 3: 实现。**
- [ ] **Step 4: 运行快速测试**，预期全部 PASS。

---

### Task A5：在源头识别休眠失败

**Files:**
- Modify: `Sources/AutoVolumeShared/NTFSHelperProtocol.swift`（`NTFSHelperResponse` 增加字段）
- Modify: `Sources/AutoVolumeShared/NTFSLocalMountRunner.swift`（驱动以状态码退出的分支，约 :91 附近）
- Modify: `Sources/AutoVolumeNTFSHelper/main.swift:354-395`（FUSE-T `.mount` 的应答）
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Produces: `NTFSHelperResponse.isHibernated: Bool?`（init 参数 `isHibernated: Bool? = nil`；Optional 保证旧 helper 应答仍能解码）。本地运行器在驱动以状态码 `status` 退出时设置 `isHibernated = NTFSMountFailureClassifier.classify(exitCode: status, stderr: <已收集的 stderr>) == .hibernated`；helper 的 FUSE-T `.mount` 失败应答同样设置。

- [ ] **Step 1: 写失败测试**：用 `verifySignature: false` 让运行器启动一个临时 shell 脚本（`#!/bin/sh` / `echo 'The disk contains an unclean file system (0, 0). Windows is hibernated' >&2` / `exit 14`，chmod 755，放在临时目录），描述符用 `open("/dev/null", O_RDONLY)`：

```swift
func testNTFSLocalMountRunnerFlagsHibernatedDriverExit() throws
// response = NTFSLocalMountRunner.mount(descriptor: fd, executable: script, mountPoint: tmpDir, volumeName: "X", verifySignature: false)
// 断言 !response.success && response.isHibernated == true
func testNTFSLocalMountRunnerDoesNotFlagOpenFailureAsHibernated() throws
// 同上，但脚本 stderr 输出 "Error opening '/dev/disk4s1': Operation not permitted"、exit 14
// 断言 response.isHibernated != true
func testNTFSHelperResponseDecodesWithoutHibernationField() throws
// try NTFSHelperWireFormat.decodeResponse(Data(#"{"success":false,"message":"x","recoveredFromHibernation":false}"#.utf8)).isHibernated == nil
```

- [ ] **Step 2: 运行快速测试**，预期编译失败。
- [ ] **Step 3: 实现**字段、运行器分类、helper 设置（helper 是无测试的胶水，靠全量构建验证编译）。
- [ ] **Step 4: 运行快速测试**，预期全部 PASS；运行全量构建，预期通过。

---

### Task A6：休眠盘只读提示（替换旧文案）

**Files:**
- Modify: `Sources/AutoVolumeShared/Localization.swift`、`Sources/AutoVolumeShared/Localization+Tables.swift`
- Modify: `Sources/AutoVolumeShared/NTFSAutoMountService.swift`（本地失败分支约 :327、FUSE-T 失败分支约 :375；删除旧的 `recoveredFromHibernation` 分支 :389-401 和 `hibernationRecoveredAlertIDs`）
- Test: `ManualTests/AutoVolumeManualTests.swift`（删除或改写约 :2596 处断言 `alertNTFSHibernationRecovered` 的旧测试）

**Interfaces:**
- Produces: `L10nKey.alertNTFSHibernatedReadOnly`（`"alert.ntfs.hibernatedReadOnly"`，一个参数 `%1$@` = 卷名）。删除 `L10nKey.alertNTFSHibernationRecovered` 及五种语言的对应条目（已确认：只被上述死分支和它的测试引用）。
- 文案（zh / en；ko/ja/ru 由实现者按同义翻译补齐）：
  - zh：`「%1$@」处于 Windows 休眠/快速启动状态，为保护数据已以只读方式挂载。请在 Windows 中选择"关机"而非"睡眠"，或关闭"快速启动"，下次即可读写。`
  - en：`"%1$@" is in a Windows hibernation / Fast Startup state, so it was mounted read-only to protect your data. In Windows, choose Shut Down instead of Sleep, or turn off Fast Startup, and it will mount read-write next time.`
- 行为：读写挂载失败且 `response.isHibernated == true` 时，记录 `.alertNTFSHibernatedReadOnly`（args `[volumeName]`），**代替** `.alertNTFSMountFailed`；其余失败处理（`failedBsdNames`、恢复系统挂载）不变。

- [ ] **Step 1: 写失败测试**

```swift
func testNTFSAutoMountServiceRecordsHibernationNoticeInsteadOfFailure() throws
// FUSE-T 路径：RecordingHelperClient(responseToReturn: NTFSHelperResponse(success: false, message: "hibernated", isHibernated: true))
// 调用 handleDiskEligibleForReadWrite(… personality "ntfs")
// 断言 alerts 中有 messageKey == "alert.ntfs.hibernatedReadOnly" 且 args == [volumeName]，没有 "alert.ntfs.mountFailed"
func testNTFSAutoMountServiceLocalPathRecordsHibernationNotice() throws
// 本地路径：localFSKitAvailability { true }，RecordingLocalDescriptorClient，
// localMountRunner 返回 NTFSHelperResponse(success: false, message: "Local NTFS driver exited with status 14", isHibernated: true)
// 同样断言 hibernatedReadOnly 存在、mountFailed 不存在
```

- [ ] **Step 2: 运行快速测试**，预期 FAIL。
- [ ] **Step 3: 实现**，删除旧 key / 分支 / 测试，补五种语言。
- [ ] **Step 4: 运行快速测试**，预期全部 PASS（含两个 L10n 校验测试）。

---

### Task A7：helper 为被拦截（未挂载）的盘准备描述符

**Files:**
- Modify: `Sources/AutoVolumeShared/NTFSHelperProtocol.swift`（新动作 + 校验）
- Modify: `Sources/AutoVolumeNTFSHelper/NTFSLocalPreparation.swift`（`prepareLocalNTFSDescriptor` 加参数）
- Modify: `Sources/AutoVolumeNTFSHelper/main.swift:291`（`case .prepareLocalMount` 同时处理新动作）
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Produces:
  - `NTFSHelperAction.prepareInterceptedLocalMount`
  - `NTFSHelperRequestValidator.validate` 对新动作的要求与 `.prepareLocalMount` 相同：需要 `devicePath`。
  - helper：`prepareLocalNTFSDescriptor(devicePath:mountPoint:userID:expectedMediaRegistryID:commandRunner:deviceIsMounted: Bool)`。
  - 当 `deviceIsMounted == false` 时：
    - 用 `NTFSLocalDevicePolicy.acceptsUnmounted` 代替 `accepts`；
    - 跳过 `diskutil unmount` 和"等待卸载"的循环；
    - 要求 `!isStillAMountPoint(mountPoint)`；
    - 若 `mountPoint` 已存在，必须是**空**目录（否则抛错，code 11 "NTFS mount folder is not empty"）；
    - 其余身份复核、`open`、`fchown/fchmod` 逻辑不变。
  - 授权与 `.prepareLocalMount` 相同（`isSignedNTFSAgentPeer` + console user）。
  - `NTFSHelperClient.prepareLocalMount(_:)` 直接发送调用方给的 request（已经如此），无需改动。

- [ ] **Step 1: 写失败测试**

```swift
func testNTFSHelperValidatorRequiresDeviceForInterceptedPreparation() throws {
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .prepareInterceptedLocalMount,
        mountPoint: "/Volumes/X")) != nil, "device path required")
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .prepareInterceptedLocalMount,
        devicePath: "/dev/disk4s1", mountPoint: "/Volumes/X", expectedMediaRegistryID: 1)) == nil, "valid request")
    try expect(NTFSHelperRequestValidator.validate(NTFSHelperRequest(action: .prepareInterceptedLocalMount,
        devicePath: "/dev/disk4s1", mountPoint: "/tmp/X")) != nil, "must stay under /Volumes")
}
```

- [ ] **Step 2: 运行快速测试**，预期编译失败。
- [ ] **Step 3: 实现**协议、校验和 helper 胶水。
- [ ] **Step 4: 运行快速测试**，预期 PASS；运行全量构建，预期通过（helper 能编译）。

---

### Task A8：挂载审批状态与策略

**Files:**
- Create: `Sources/AutoVolumeShared/NTFSMountApproval.swift`（加入 `SHARED_SOURCES`）
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Produces:

```swift
public struct NTFSMountApprovalInput {
    public var bsdName: String
    public var volumeKind: String?          // DA kDADiskDescriptionVolumeKindKey
    public var mediaRegistryID: UInt64?
    public var isEligibleDevice: Bool       // NTFSLocalDevicePolicy.isEligibleExternalNTFSSlice(facts)
    public init(bsdName: String, volumeKind: String?, mediaRegistryID: UInt64?, isEligibleDevice: Bool)
}
public enum NTFSMountApprovalDecision: Equatable { case approve; case dissent(scheduleMount: Bool) }

/// 由 DA 审批回调（专用队列）和 ntfsDiskQueue 并发访问：内部用 NSLock 保护全部状态。
public final class NTFSMountApprovalState: @unchecked Sendable {
    public static let allowOnceLifetime: TimeInterval = 60
    public init()
    public func setSessionActive(_ active: Bool)
    public func setQuitting(_ quitting: Bool)
    public func setInterceptionReady(_ ready: Bool)   // 设置开启 && 本地 FSKit 可用 && helper 为当前 build 安装
    public func setReadWriteActive(_ bsdNames: Set<String>)
    public func setExiting(_ bsdName: String, _ exiting: Bool)
    public func isExiting(_ bsdName: String) -> Bool
    public func markFailed(_ bsdName: String)
    public func finishMountAttempt(bsdName: String)   // 清除 pending
    public func allowOnce(bsdName: String, mediaRegistryID: UInt64?, now: Date = Date())
    public func diskDisappeared(bsdName: String)      // 清 allow-once / pending / failed / exiting
    public func decide(_ input: NTFSMountApprovalInput, now: Date = Date()) -> NTFSMountApprovalDecision
}
```

- `decide` 按以下顺序执行规格 6.2 的规则：
  1. allow-once 命中：bsdName 相同、mediaRegistryID 相同（双方都为 nil 也算相同）、未过期 → 移除该条并 `.approve`。若同一 bsdName 的条目 media 不匹配，保留该条目，继续往下判断。
  2. `NTFSDiskClassifier.isOwnedByOurDriver(mountedFileSystemName: volumeKind)` → `.approve`。
  3. bsdName ∈ readWriteActive → `.dissent(scheduleMount: false)`。
  4. `!sessionActive || quitting || exiting ∋ bsdName` → `.approve`。
  4a/5. `!interceptionReady`、`!NTFSDiskClassifier.isNTFSFileSystem(personality: volumeKind)`（kind 为 nil 也放行）、`!isEligibleDevice`、`failed ∋ bsdName` → `.approve`。
  6. bsdName ∈ pending → `.dissent(scheduleMount: false)`；否则加入 pending，返回 `.dissent(scheduleMount: true)`。
- 初始状态：`sessionActive = true`，`interceptionReady = false`（Agent 首次刷新前一律放行）。

- [ ] **Step 1: 写失败测试**（每条一个测试函数，名字如下；共用一个本地辅助 `readyState()`，返回 interceptionReady 为真的状态，以及 `ntfsInput(_ bsd: String = "disk4s1", media: UInt64? = 42)`）
  - `testApprovalDissentsAndSchedulesEligibleNTFS`：`decide(ntfsInput())` == `.dissent(scheduleMount: true)`。
  - `testApprovalDoesNotScheduleTwiceWhilePending`：连续调用两次，第二次为 `.dissent(scheduleMount: false)`；`finishMountAttempt` 之后再调用，又是 `.dissent(scheduleMount: true)`。
  - `testApprovalAllowOnceApprovesExactlyOnce`：`allowOnce("disk4s1", 42)`，第一次 `.approve`，第二次 `.dissent(scheduleMount: true)`。
  - `testApprovalAllowOnceRequiresSameMedia`：`allowOnce("disk4s1", 7)`，再 `decide(ntfsInput(media: 42))` → 不是 `.approve`。
  - `testApprovalAllowOnceExpires`：`allowOnce(now: t0)`，`decide(now: t0 + 61)` → 不是 `.approve`。
  - `testApprovalDiskDisappearedClearsAllowOnce`：`allowOnce` → `diskDisappeared` → 不是 `.approve`。
  - `testApprovalApprovesOurOwnDriverDisk`：kind 为 `"macfuse-local"` → `.approve`。
  - `testApprovalDissentsWithoutMountWhenReadWriteActive`：`setReadWriteActive(["disk4s1"])` → `.dissent(scheduleMount: false)`。
  - `testApprovalApprovesWhenSessionInactiveQuittingOrExiting`：三种情况各自 → `.approve`。
  - `testApprovalApprovesWhenNotReadyNonNTFSUnsafeOrFailed`：未就绪 / kind 为 `"msdos"` / kind 为 nil / `isEligibleDevice: false` / `markFailed` → 都是 `.approve`。
- [ ] **Step 2: 运行快速测试**，预期编译失败。
- [ ] **Step 3: 实现。**
- [ ] **Step 4: 运行快速测试**，预期全部 PASS。

---

### Task A9：服务端执行被拦截盘的挂载（含放行一次的回退）

**Files:**
- Modify: `Sources/AutoVolumeShared/NTFSAutoMountService.swift`
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Consumes: A2 `isLiveReadWriteMount`，A4 `NTFSMountPointChooser`，A5 `isHibernated`，A6 文案，A7 `.prepareInterceptedLocalMount`，A8 `NTFSMountApprovalState`。
- Produces:
  - init 新参数 `approvalState: NTFSMountApprovalState? = nil`，`isPathTaken: @escaping (String) -> Bool = { var s = stat(); return lstat($0, &s) == 0 }`。
  - `public func handleInterceptedDisk(bsdName: String, volumeName: String, mediaRegistryID: UInt64?)`：
    - 挂载点 = `NTFSMountPointChooser.mountPoint(volumeName:bsdName:isTaken: isPathTaken)`，devicePath = `/dev/<bsd>`；
    - 复用本地 FSKit 挂载主体，抽成私有方法 `mountLocally(bsdName:devicePath:volumeName:mountPoint:interceptedMediaRegistryID: UInt64?)`。拦截路径发送 `.prepareInterceptedLocalMount`，已挂载路径保持 `.prepareLocalMount`；
    - 任何退出路径都调用 `approvalState?.finishMountAttempt(bsdName:)`。
  - 私有 `restoreSystemMount(bsdName: String, mediaRegistryID: UInt64?)`：先 `approvalState?.allowOnce(...)`，再执行 `diskutil mount <bsd>`。现有的两处 `diskutil mount` 都改用它（规格 6.4："所有 `diskutil mount` 必须先放行"）。
  - 失败时：`failedBsdNames.insert` 同时 `approvalState?.markFailed`；休眠失败按 A6 记录提示；然后 `restoreSystemMount`。被"驱动仍持有分区"保留 claim 的分支（`retainedLocalClaims`）**不**恢复系统挂载，与现状一致。
  - `public func refreshApprovalState()`：计算
    - interceptionReady = 设置开启 && `localFSKitAvailability?() ?? useLocalFSKit` && `driverInstaller.isHelperInstalled(expectedBuild:)`；
    - readWriteActive = store 中 `isLiveReadWriteMount` 为真的 bsdName 集合；

    把两者写入 `approvalState`。在挂载成功之后、`handleDiskDisappeared` 末尾、`reconcileInactiveLocalMounts` 末尾调用。`handleDiskDisappeared` 同时调用 `approvalState?.diskDisappeared(bsdName:)`。
  - `handleDiskEligibleForReadWrite` 开头新增：`approvalState?.isExiting(bsdName) == true` → 记日志后返回（规格 6.5 第 6 条：退出中的盘保持只读）。

- [ ] **Step 1: 写失败测试**（夹具：本地 FSKit 可用、`RecordingLocalDescriptorClient`、`RecordingCommandRunner`、`isPathTaken: { _ in false }`、`diskIdentity: { _ in 42 }`、共享的 `NTFSMountApprovalState`）
  - `testInterceptedDiskMountsAtChosenPointWithInterceptedAction`：`localMountRunner` 返回 `success`、`mountSource "/dev/disk7s1"`。断言 `helper.prepared?.action == .prepareInterceptedLocalMount`，`prepared?.mountPoint == "/Volumes/NTFSTest"`，store 有 `disk4s1` 记录，且 commandRunner 没有执行任何 `diskutil unmount`/`mount`。
  - `testInterceptedDiskFailureAllowsOnceThenRestoresSystemMount`：runner 返回失败。断言 `commandRunner.plans` 末尾是 `["/usr/sbin/diskutil","mount","disk4s1"]`；随后 `state.decide(ntfsInput())` == `.approve`（放行已登记），再次 `decide` 也是 `.approve`（因为已 `markFailed`）。
  - `testExistingPathRestoreAlsoAllowsOnce`：FUSE-T 失败路径（`RecordingHelperClient` 失败）之后，`state.decide` 的结果是 `.approve`。
  - `testRefreshApprovalStateMarksLiveMountActive`：store 有一条 live 记录，`refreshApprovalState()` 后 `decide` == `.dissent(scheduleMount: false)`。
  - `testExitingDiskIsNotRemountedReadWrite`：`state.setExiting("disk4s1", true)`，调用 `handleDiskEligibleForReadWrite`，断言 helper 没收到请求、commandRunner 为空。
- [ ] **Step 2: 运行快速测试**，预期编译失败或 FAIL。
- [ ] **Step 3: 实现**（重构抽取 `mountLocally`，不改变已挂载路径的现有行为）。
- [ ] **Step 4: 运行快速测试**，预期全部 PASS（包括所有既有 NTFS 测试）。

---

### Task A10：Agent 注册挂载审批

**Files:**
- Modify: `Sources/AutoVolumeAgent/main.swift`

**Interfaces:**
- Consumes: A3 `isEligibleExternalNTFSSlice`，A8 `NTFSMountApprovalState`，A9 `handleInterceptedDisk`、`refreshApprovalState`。
- 胶水（无单元测试，靠全量构建 + 手工验证）：
  - 全局 `let ntfsApprovalState = NTFSMountApprovalState()`，传入 `NTFSAutoMountService(… approvalState: ntfsApprovalState)`。
  - `startNTFSMountApproval()`：
    - 单独 `DASessionCreate`，`DASessionSetDispatchQueue(session, ntfsApprovalQueue)`，其中 `ntfsApprovalQueue = DispatchQueue(label: "com.autovolume.agent.ntfsApproval")`。
    - `DARegisterDiskMountApprovalCallback(session, nil, callback, nil)`。会话保存在全局变量中，保证存活。
  - 回调只做内存操作、立即返回：
    1. 用 `DADiskCopyDescription` 构造 `NTFSLocalDeviceFacts`（mountPoint 取 `""`）。
    2. 用 `NTFSPhysicalIdentity.registryID(for:)` 取 media ID。这是 IOKit 查询，不经过 DA 会话，不会回到主线程，允许调用。
    3. 调用 `ntfsApprovalState.decide`。
    4. `.dissent(true)` → `ntfsDiskQueue.async { ntfsAutoMountService.handleInterceptedDisk(...) }`。
    5. 两种 dissent 都返回 `Unmanaged.passRetained(DADissenterCreate(kCFAllocatorDefault, DAReturn(kDAReturnNotPermitted), "NetDiskMount mounts this disk read-write" as CFString))`；approve 返回 `nil`。
    6. 每次决定记一行 `AutoVolumeLogger.ntfs` 日志（bsd、kind、决定）。
  - 启动顺序：`restoreClaimsForActiveLocalMounts()` → `ntfsDiskQueue.sync { ntfsAutoMountService.refreshApprovalState() }` → `startNTFSMountApproval()` → `startNTFSDiskWatcher()`。
  - `runOnce()` 的 ntfsDiskQueue 块末尾追加 `refreshApprovalState()`。
  - `runCheckCycle` 读取会话状态处同步 `ntfsApprovalState.setSessionActive(appSessionIsActive())`（每次 tick 都更新）。

- [ ] **Step 1: 实现上述胶水。**
- [ ] **Step 2: 运行全量构建**，预期通过（编译 + 全部 ManualTests）。
- [ ] **Step 3: 本机冒烟测试**（可选，需要 NTFS U 盘）：`dist/NetDiskMount.app` 运行时插盘，`grep "approval" ~/Library/Logs/AutoVolume/AutoVolume.log`（按实际日志路径）应看到 dissent，Finder 只出现一份。

---

# Phase B：安全退出

### Task B1：占用进程解析、过滤与展示

**Files:**
- Create: `Sources/AutoVolumeShared/NTFSBusyProcesses.swift`（加入 `SHARED_SOURCES`）
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Produces:
  - `public struct NTFSBusyProcess: Codable, Equatable { public var pid: Int32; public var name: String }`
  - `public enum NTFSBusyProcesses`：
    - `static func parseLsofFields(_ output: String) -> [NTFSBusyProcess]`：解析 `lsof -F pc` 的输出（`p<pid>` 行开始一个进程，随后的 `c<command>` 行给出名字）。按 pid 去重，保持首次出现的顺序。
    - `static func userVisible(_ processes: [NTFSBusyProcess]) -> [NTFSBusyProcess]`：去掉名字等于 `mds`、`mds_stores`、`fseventsd`、`Spotlight`，或以 `mdworker` 开头的进程。
    - `static func displayLines(_ processes: [NTFSBusyProcess], limit: Int = 8) -> (lines: [String], hiddenCount: Int)`：每行形如 `"Finder (412)"`。

- [ ] **Step 1: 写失败测试**
  - `testNTFSBusyProcessesParsesLsofFieldOutput`：输入 `"p412\ncFinder\nf12\np791\ncCleanMyMac\np412\ncFinder\n"`，结果 == `[(412,"Finder"),(791,"CleanMyMac")]`；空串返回 `[]`。
  - `testNTFSBusyProcessFilterHidesSpotlightAndFSEvents`：输入 mds、mds_stores、mdworker_shared、fseventsd、Finder，结果只剩 Finder。
  - `testNTFSBusyProcessesDisplayLinesFoldsOverflow`：10 个进程、limit 8，得到 8 行，hiddenCount == 2；第一行 == `"Finder (412)"`。
- [ ] **Step 2: 运行快速测试**，预期编译失败。
- [ ] **Step 3: 实现。**
- [ ] **Step 4: 运行快速测试**，预期全部 PASS。

---

### Task B2：helper 的列占用与非强制卸载动作

**Files:**
- Modify: `Sources/AutoVolumeShared/NTFSMountPlanner.swift`、`Sources/AutoVolumeShared/NTFSHelperProtocol.swift`
- Modify: `Sources/AutoVolumeNTFSHelper/main.swift`（新增两个 case）
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Produces:
  - `NTFSMountPlanner.gracefulUnmountPlan(mountPoint: String) -> CommandPlan`：`/usr/sbin/diskutil unmount <mp>`。
  - `NTFSMountPlanner.openFilesPlan(mountPoint: String) -> CommandPlan`：`/usr/sbin/lsof -w -b -F pc <mp>`。
  - `NTFSHelperAction.listOpenFiles`、`.unmountGraceful`；`NTFSHelperResponse.busyProcesses: [NTFSBusyProcess]?`。
  - 校验规则：两个新动作都要求 mountPoint 位于 `/Volumes/` 下；若带 `mountSource`，它必须匹配 `^/dev/disk[0-9]+s[0-9]+$`。
  - helper 胶水：
    - 两个动作都要求 `isSignedNTFSAgentPeer`。
    - 挂载必须是我们的：`isOwnedLocalFSKitMountPoint(mp, uid, source)`（带 mountSource 时），或者 statfs 显示为 `NTFSMountPlanner.isOurFUSETMount`（不再依赖内存里的 `mountedNTFSMountPoints`，以免 helper 重启后丢失）。
    - `.listOpenFiles`：用单独的 `ProcessCommandRunner(timeout: 4)` 运行 `openFilesPlan`。
      - 超时或抛错 → `success: false`。
      - 退出码为 0，或退出码为 1 且 stdout 为空 → `success: true`，`busyProcesses` 为解析结果。
      - 其余情况 → `success: false`。
    - `.unmountGraceful`：运行 `gracefulUnmountPlan`。成功条件为 `exitCode == 0 || !isStillAMountPoint(mp)`。失败时把 `stderr` 放进 `message`。**不得回退到 `-f`。**

- [ ] **Step 1: 写失败测试**

```swift
func testGracefulUnmountPlanNeverForces() throws {
    let plan = NTFSMountPlanner(ntfs3gPath: "/x").gracefulUnmountPlan(mountPoint: "/Volumes/X")
    try expect(plan.executable == "/usr/sbin/diskutil" && plan.arguments == ["unmount", "/Volumes/X"], "plain diskutil unmount")
    try expect(!plan.arguments.contains("-f") && !plan.arguments.contains("force"), "never forced")
}
func testOpenFilesPlanUsesFieldOutput() throws {
    try expect(NTFSMountPlanner(ntfs3gPath: "/x").openFilesPlan(mountPoint: "/Volumes/X").arguments == ["-w", "-b", "-F", "pc", "/Volumes/X"], "lsof field output")
}
func testHelperValidatorChecksQuitActions() throws
// .listOpenFiles mountPoint "/tmp/x" → 报错；.unmountGraceful mountSource "/dev/disk7" → 报错；
// .unmountGraceful mountPoint "/Volumes/X" mountSource "/dev/disk7s1" → nil
```

- [ ] **Step 2: 运行快速测试**，预期编译失败。
- [ ] **Step 3: 实现**规划器、协议和 helper 胶水。
- [ ] **Step 4: 运行快速测试**，预期 PASS；运行全量构建，预期通过。

---

### Task B3：退出协调器

**Files:**
- Create: `Sources/AutoVolumeShared/NTFSQuitCoordinator.swift`（加入 `SHARED_SOURCES`）
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Consumes: A2 `NTFSLiveReadWriteMounts.isLive`，A8 state，B1 `NTFSBusyProcesses`，B2 的动作。
- Produces:

```swift
public enum NTFSQuitReason: String, Codable { case quit, update, appGone }
public struct NTFSBusyVolume: Codable, Equatable { public var volumeName: String; public var processes: [NTFSBusyProcess] }
public enum NTFSQuitOutcome: Codable, Equatable { case ready; case busy([NTFSBusyVolume]); case unconfirmed(String) }

public final class NTFSQuitCoordinator {
    public init(helperClient: NTFSHelperClientProtocol, mountedVolumesStore: NTFSMountedVolumesStore,
                commandRunner: CommandRunner, approvalState: NTFSMountApprovalState,
                releaseLocalDisk: @escaping (String) -> Void,
                isLiveReadWriteMount: @escaping (NTFSVolume) -> Bool = { NTFSLiveReadWriteMounts.isLive($0) },
                remountReadWrite: @escaping (NTFSVolume) -> Void,
                logger: AutoVolumeLogger = .ntfs)
    public func prepareQuit(reason: NTFSQuitReason) -> NTFSQuitOutcome
    public func cancelQuit()
}
```

- `prepareQuit` 算法：
  1. `setQuitting(true)`。
  2. volumes = store 中 `isLiveReadWriteMount` 为真的记录。
  3. **预检**：对每块盘发送 `.listOpenFiles`（mountPoint，本地盘带 mountSource）。
     - 有任一应答 `success == false` → `setQuitting(false)`，返回 `.unconfirmed(message)`。
     - 对每块盘取 `userVisible(busyProcesses ?? [])`，若任一非空 → `setQuitting(false)`，返回 `.busy(那些盘)`。此时一块盘都不动。
  4. 对每块盘依次执行：
     1. `setExiting(bsd, true)`；
     2. 发送 `.unmountGraceful`；
     3. 成功：`releaseLocalDisk(bsd)`，从 store 移除记录，`allowOnce(bsd, media)`，执行 `diskutil mount <bsd>`，把该盘记入 `handedBack`；
     4. 失败（竞态）：对该盘 `setExiting(false)`，再对该盘发一次 `.listOpenFiles` 拿进程列表（失败就用空列表）。然后 `setQuitting(false)`，返回 `.busy([该盘])`。已交还的盘保持 exiting。
  5. 全部成功 → 返回 `.ready`，保持 quitting 为 true。
- `cancelQuit`：`setQuitting(false)`；对 `handedBack` 中每块盘执行 `setExiting(false)` 并调用 `remountReadWrite(volume)`，然后清空 `handedBack`。
- `.appGone`（App 崩溃后 Agent 的周期重试）走同一流程。

- [ ] **Step 1: 写失败测试**：使用一个脚本化的假 helper `ScriptedQuitHelperClient`（写在测试文件里，按 action+mountPoint 返回预设应答，并记录请求序列）。
  - `testNTFSQuitCoordinatorReadyUnmountsAndHandsBack`：两块空闲盘 → `.ready`；请求顺序为两次 list、两次 unmountGraceful；`commandRunner.plans` 包含 `diskutil mount disk4s1` 和 `diskutil mount disk5s1`；store 为空；`state.decide(disk4s1)` == `.approve`。
  - `testNTFSQuitCoordinatorBusyTouchesNothing`：disk5 的 list 返回 Finder(412) → `.busy([NTFSBusyVolume(volumeName: "B", processes: [Finder 412])])`；没有任何 unmountGraceful 请求；store 不变。
  - `testNTFSQuitCoordinatorIgnoresSpotlightOnly`：只被 mds_stores 占用 → `.ready`。
  - `testNTFSQuitCoordinatorTreatsListingFailureAsUnconfirmed`：list 返回 `success: false` → `.unconfirmed`，且没有卸载请求。
  - `testNTFSQuitCoordinatorRaceKeepsHandedBackDiskReadOnly`：disk4 卸载成功、disk5 卸载失败 → `.busy([B])`；`state.isExiting("disk4s1")`；`!state.isExiting("disk5s1")`。
  - `testNTFSQuitCoordinatorCancelRemountsHandedBackDisks`：接上一个场景调用 `cancelQuit()`，`remountReadWrite` 收到 disk4s1，且 `!state.isExiting("disk4s1")`。
  - `testNTFSQuitCoordinatorNoMountsIsReady`：store 为空 → `.ready`，没有任何请求。
- [ ] **Step 2: 运行快速测试**，预期编译失败。
- [ ] **Step 3: 实现。**
- [ ] **Step 4: 运行快速测试**，预期全部 PASS。

---

### Task B4：App↔Agent 退出通道（本地 Unix socket）

**Files:**
- Create: `Sources/AutoVolumeShared/NTFSQuitChannel.swift`（加入 `SHARED_SOURCES`）
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Produces:

```swift
public enum NTFSQuitCommand: String, Codable { case prepare, cancel }
public struct NTFSQuitChannelRequest: Codable, Equatable { public var command: NTFSQuitCommand; public var reason: NTFSQuitReason }
public enum NTFSQuitChannel {
    /// ~/Library/Application Support/AutoVolume/agent-quit.sock；UTF-8 超过 103 字节时退回 /tmp/com.autovolume.agent-quit.<uid>.sock
    public static var defaultSocketPath: String { get }
}
public final class NTFSQuitChannelServer {
    public init(path: String, handler: @escaping (NTFSQuitChannelRequest) -> NTFSQuitOutcome)
    public func start() throws      // unlink 旧文件 → bind → chmod 0600 → listen；后台线程串行 accept
    public func stop()
}
public enum NTFSQuitChannelClient {
    /// nil = 没有可确认的应答（无服务端、连接被拒、超时、对端 uid 不同、解码失败）
    public static func send(_ request: NTFSQuitChannelRequest, path: String, timeout: TimeInterval) -> NTFSQuitOutcome?
}
```

- 线格式：JSON + `\n`，模式同 `NTFSHelperWireFormat`（每个连接一个请求、一个应答）。
- 双向校验对端：
  - 服务端用 `LOCAL_PEERCRED` 检查对端 uid == `getuid()`，否则直接关闭连接；
  - 客户端同样检查对端 uid == `getuid()`，否则返回 nil。
- 客户端：连接失败立即返回 nil；`SO_RCVTIMEO` 设为 `timeout`；设置 `SO_NOSIGPIPE`。

- [ ] **Step 1: 写失败测试**：socket 路径用 `"/tmp/ndm-\(UUID().uuidString.prefix(8)).sock"`，保证在 104 字节以内。
  - `testNTFSQuitChannelRoundTrip`：handler 返回 `.busy([NTFSBusyVolume(volumeName: "A", processes: [NTFSBusyProcess(pid: 1, name: "Finder")])])`；客户端得到完全相同的值；handler 收到 `command == .prepare, reason == .update`。
  - `testNTFSQuitChannelClientReturnsNilQuicklyWhenNoServer`：路径不存在 → nil，耗时 < 1s。
  - `testNTFSQuitChannelClientTimesOut`：handler `Thread.sleep(2)`，客户端 `timeout: 0.5` → nil，耗时 < 1.5s。
  - `testNTFSQuitChannelDefaultPathFitsSocketLimit`：`NTFSQuitChannel.defaultSocketPath.utf8.count <= 103`。
- [ ] **Step 2: 运行快速测试**，预期编译失败。
- [ ] **Step 3: 实现。**
- [ ] **Step 4: 运行快速测试**，预期全部 PASS。

---

### Task B5：Agent 接入退出通道与崩溃后重试

**Files:**
- Modify: `Sources/AutoVolumeAgent/main.swift`

**Interfaces:**
- Consumes: B3 `NTFSQuitCoordinator`，B4 `NTFSQuitChannelServer`，A2 `NTFSLiveReadWriteMounts.current()`。
- 胶水：
  - 构造 `ntfsQuitCoordinator`，与服务共用同一个 helperClient（`NTFSHelperClient()`）、`NTFSMountedVolumesStore()`、commandRunner、`ntfsApprovalState`，以及 `releaseLocalDisk: { ntfsLocalClaims.release($0) }`。`remountReadWrite` 实现为 `ntfsDiskQueue.async`：用 `DADiskCreateFromBSDName` 取 description，若已有 volume path，就调用 `ntfsAutoMountService.handleDiskEligibleForReadWrite(...)`，参数与 `handleDiskDescriptionIfEligible` 相同。
  - `NTFSQuitChannelServer(path: NTFSQuitChannel.defaultSocketPath)`：handler 内用 `ntfsDiskQueue.sync` 调用 `prepareQuit` / `cancelQuit`（cancel 返回 `.ready`）。在 `startNTFSDiskWatcher()` 之后 `start()`；失败只记日志。
  - `runCheckCycle` 的会话失效分支（`!bypassSchedule`）：
    - 保活条件扩展为 `ntfsLocalClaims.hasActiveClaims || !NTFSLiveReadWriteMounts.current().isEmpty`；
    - 保活时追加 `ntfsDiskQueue.async { let r = ntfsQuitCoordinator.prepareQuit(reason: .appGone); 记日志 r }`，每 60s 重试一次，结果只写日志，绝不强制；
    - 退出 Agent 前 `quitServer.stop()`。

- [ ] **Step 1: 实现。**
- [ ] **Step 2: 运行全量构建**，预期通过。

---

### Task B6：App 端退出流程、弹窗与 Sparkle 推迟重启

**Files:**
- Create: `Sources/AutoVolumeShared/NTFSQuitPrompt.swift`（加入 `SHARED_SOURCES`）
- Create: `Sources/AutoVolumeApp/NTFSQuitFlow.swift`（加入 App 的 swiftc 列表）
- Modify: `Sources/AutoVolumeApp/AutoVolumeApp.swift`（`AppDelegate`）、`Sources/AutoVolumeApp/UpdateService.swift`
- Modify: `Sources/AutoVolumeShared/Localization.swift`、`Localization+Tables.swift`
- Test: `ManualTests/AutoVolumeManualTests.swift`

**Interfaces:**
- Produces (Shared):

```swift
public enum NTFSQuitPromptAction: Equatable { case retry, cancel, quitAnyway }
public struct NTFSQuitPrompt: Equatable {
    public var title: String; public var message: String
    public var buttons: [(title: String, action: NTFSQuitPromptAction)]   // 第一个是默认按钮；自行实现 Equatable
    /// outcome == .ready → nil；.busy → 重试退出 / 取消；.unconfirmed 或 nil（无应答）→ 重试 / 取消 / 仍然退出
    public static func make(for outcome: NTFSQuitOutcome?, language: ResolvedLanguage? = nil) -> NTFSQuitPrompt?
}
```

- 新 L10nKey（zh / en 如下，ko/ja/ru 由实现者补齐）：

| key | zh | en |
|---|---|---|
| `quit.busy.title`（%1$@ = 用"、"/", "连接的卷名） | `%1$@ 正在被使用，暂时不能退出` | `%1$@ is in use, so NetDiskMount can't quit yet` |
| `quit.busy.message`（%1$@ = 进程行，换行分隔） | `为保证数据完整，请先停止这些程序对该磁盘的读写，然后再退出：\n\n%1$@` | `To keep your data intact, stop these apps from reading or writing the disk, then quit again:\n\n%1$@` |
| `quit.busy.more`（%1$@ = 数量） | `……还有 %1$@ 个` | `…and %1$@ more` |
| `quit.unconfirmed.title` | `无法确认磁盘是否空闲` | `Can't confirm the disk is idle` |
| `quit.unconfirmed.message` | `后台服务没有响应，无法确认 NTFS 磁盘是否正在读写。选择"仍然退出"时磁盘保持读写挂载，不会打断任何传输。` | `The background service didn't respond, so NetDiskMount can't tell whether the NTFS disk is being read or written. If you quit anyway, the disk stays mounted read-write and no transfer is interrupted.` |
| `quit.button.retryQuit` | `重试退出` | `Retry Quit` |
| `quit.button.retry` | `重试` | `Retry` |
| `quit.button.cancel` | `取消` | `Cancel` |
| `quit.button.quitAnyway` | `仍然退出` | `Quit Anyway` |

- Produces (App)：`@MainActor final class NTFSQuitFlow`，方法 `func run(reason: NTFSQuitReason, completion: @escaping (Bool) -> Void)`：
  1. `NTFSLiveReadWriteMounts.current().isEmpty` → 直接 `completion(true)`。
  2. 在后台线程执行 `NTFSQuitChannelClient.send(.init(command: .prepare, reason: reason), path: defaultSocketPath, timeout: 30)`，结果回到主线程处理。
  3. `prompt == nil` → `completion(true)`。
  4. 否则用 `ModalAlertLayering.runModal` 显示 NSAlert：
     - retry → 回到第 2 步；
     - cancel → 后台发送 `.cancel`（结果忽略），然后 `completion(false)`；
     - quitAnyway → `completion(true)`。
  5. 同一时刻只允许一个流程在跑；流程进行中再次触发时直接 `completion(false)`。
- `AppDelegate.applicationShouldTerminate(_:)`：
  - 没有活跃读写挂载 → `.terminateNow`；
  - 否则 `flow.run(reason: .quit) { NSApp.reply(toApplicationShouldTerminate: $0) }`，返回 `.terminateLater`。
  - 注销/关机同样走这里（规格 6.5）。
- `UpdateService`：实现 `updater(_:shouldPostponeRelaunchForUpdate:untilInvoking:)`（以 Sparkle 头文件中的 Swift 名为准）。
  - 没有活跃读写挂载 → `false`；
  - 否则 `flow.run(reason: .update) { ok in if ok { installHandler() } }`，返回 `true`。用户取消时不调用 installHandler：更新已下载，下次退出时安装。
  - `NTFSQuitFlow` 实例由 `AppDelegate` 创建，注入 `UpdateService`。

- [ ] **Step 1: 写失败测试**（全部用 `language: .zh`，避免依赖系统语言）
  - `testNTFSQuitPromptNilWhenReady`：`make(for: .ready) == nil`。
  - `testNTFSQuitPromptBusyListsProcesses`：`.busy([("NTFSTest", [Finder 412, CleanMyMac 791])])` → title == `"NTFSTest 正在被使用，暂时不能退出"`；message 包含 `"Finder (412)"` 和 `"CleanMyMac (791)"`；按钮动作 == `[.retry, .cancel]`，第一个标题为 `"重试退出"`。
  - `testNTFSQuitPromptBusyFoldsLongLists`：10 个进程 → message 包含 `"还有 2 个"`。
  - `testNTFSQuitPromptUnconfirmedOffersQuitAnyway`：`make(for: nil)` 与 `make(for: .unconfirmed("x"))` 的按钮动作都 == `[.retry, .cancel, .quitAnyway]`。
- [ ] **Step 2: 运行快速测试**，预期编译失败。
- [ ] **Step 3: 实现** Shared 的 `NTFSQuitPrompt` 和 L10n（五种语言）。
- [ ] **Step 4: 运行快速测试**，预期全部 PASS。
- [ ] **Step 5: 实现** App 胶水（`NTFSQuitFlow`、`AppDelegate`、`UpdateService`），并把新 App 文件加入 `build_and_run.sh`。
- [ ] **Step 6: 运行全量构建**，预期通过。

---

# 收尾

### Task C1：版本 1.1.0、代码审查、双架构打包

**Files:**
- Modify: `Resources/Info.plist`（`CFBundleShortVersionString` = `1.1.0`，`CFBundleVersion` = `96`）

- [ ] **Step 1:** 用 code-reviewer 审查全部改动，重点关注 Review Focus 的五条和"反目标"；修复 Critical/High 级问题，每个修复先补测试。
- [ ] **Step 2:** 修改 Info.plist 版本。
- [ ] **Step 3:** 运行 `script/release_all.sh 1.1.0`，预期两个架构的测试全部通过，并生成 `dist/NetDiskMount-1.1.0-arm64.dmg` 和 `dist/NetDiskMount-1.1.0-x86_64.dmg`。
- [ ] **Step 4:** 把两个 DMG 路径交给用户，请用户按规格第 7 节的 7 条手工验证逐条自测。不提交 git，不发布 appcast，等用户确认后再说。

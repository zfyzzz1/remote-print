# 阶段4 静态审计报告（2026-12-27）

> 范围：只读通读 `build/RemotePrint/main.m`（2153 行）与 `build/RemotePrint/ShareExt.m`（607 行），
> 未改动任何代码。对照 `build/server/print_server.py` 的接口契约核对了部分假设。
> 视角：真机 iPhone 7 Plus / iOS 15.8.8 / 零基础学生用户。
> 分级：P0 = 会崩/直接造成损失；P1 = 真机上很可能出问题；P2 = 边界/体验/可靠性隐患。

本次审计**没有发现 P0**（没有确定会在真机直接崩溃或必然造成损失的问题），但有 2 个 P1 和若干 P2。

---

## P1

### 1. ShareExt：文件「读取中」点取消不生效，可能取消后仍然打印
- 位置：`ShareExt.m:587-596`（onCancel）、`ShareExt.m:441-462`（didLoadData）、`ShareExt.m:466-467`（startUpload）
- 为什么：
  - `onCancel` 只有 `if (self.busy && self.uploadTask)` 才取消任务；而文件还在
    `loadFileRepresentationForTypeIdentifier:` 阶段时 `busy == NO`、`uploadTask == nil`，走不到取消分支，直接 `finish`。
  - 但读取完成回调 `didLoadData` 仍会被调用（回调块还持有 `ws`），它不会检查 `self.finished`，
    照常 `startUpload` → 把用户已经点了「取消」的文件发出去打印。大文件 / 网盘附件读取要好几秒，窗口很真实。
  - `startUpload` 只判断 `self.busy || self.fileData.length == 0`，没有 `finished` 判断；
    只有任务已创建后那段（`ShareExt.m:526-528`）才检查 `ss.finished`，覆盖不到「读取阶段」。
- 建议：加一个 `cancelled` 标志，`onCancel` 一律置位；`didLoadData` 与 `startUpload` 开头都
  `if (self.finished || self.cancelled) return;`。

### 2. ShareExt：大文件全量进内存且复制两份，扩展内存上限下易被系统杀掉
- 位置：`ShareExt.m:356-362`（NSData 全量读入）、`ShareExt.m:490-495`（再拼一份 multipart body）、`ShareExt.m:512`（HTTPBody）
- 为什么：分享扩展（extension）内存上限远低于主 App（iPhone 7 Plus 上约为百 MB 级别）。一份 60MB 的 PDF
  在扩展里至少要 `data` + `body` 两份完整拷贝，再叠加 URLSession 缓冲，很容易触顶被 jetsam，
  表现就是面板「闪一下没了」、没有任何提示，学生用户会以为是 App 坏了。
- 建议：改用 `uploadTaskWithRequest:fromFile:` 做文件流式上传，避免整份复制；退一步至少对大文件
  设阈值给友好提示，别静默被杀。

---

## P2

### 3. 远程打印页打印按钮无 busy/防抖，可重复提交
- 位置：`main.m:1554-1578`（onPrintText）、`main.m:1629-1666`（uploadData）
- 为什么：两个打印按钮在提交期间没有禁用、没有 busy 标志，双击会发多次请求。服务端 `_new_job`
  按内容去重（`print_server.py:132-136`，且只在 queued/rendering/printing 的 active 状态去重）能兜住
  「同一份内容」，但 UI 会重复闪「正在发送…」，且内容不同（改一个字再点）仍是两个任务。
- 建议：提交期间禁用两个打印按钮 / 加 `busy` 标志，结束后恢复。

### 4. 远程打印轮询无 in-flight 防护，网络慢时请求堆积
- 位置：`main.m:1752-1766`（timer 1.2s + 立即 poll，每次 poll 都新开 dataTask，无「上一次未返回」保护）
- 为什么：单次超时 10s、间隔 1.2s，慢网下最多约 8 个并发 `/jobs` 请求同时挂着；回调里虽用
  `watchingJobID` 过滤了过期结果，但请求本身浪费、且 `jobPollFails` 在堆积下计数失真（可能提前或延后判定失败）。
- 建议：加 `_polling` 标志，上一次返回前不发起下一次；或把轮询改为 completion 里再排下一次。

### 5. 切到「本地打印」tab 后远程轮询不停，失败弹窗可能被吞
- 位置：`main.m:1752`（jobTimer 无离开页面时的清理；RemotePrintViewController 未重写 viewDidDisappear）、
  `main.m:1803`（`ShowAlert(ss, @"打印失败", m)` 在不可见 VC 上 present）
- 为什么：`switchToIndex` 用 `setViewControllers:` 换栈（`main.m:2061-2062`），remoteVC 离屏后 timer 仍在跑、
  还在发请求；此刻若状态变 error，`ShowAlert` 在一个不在 window 层级上的 VC 上 present，系统只会警告、
  弹窗不出现，用户可能没看到失败。状态 label 的文字仍在，切回来能看见，但弹窗是丢的。
- 建议：remoteVC 重写 `viewDidDisappear`，离开栈时 `invalidate` jobTimer / `stopWatchingJob`；失败提示改在
  root 上弹，或把失败状态可靠落到「打印队列」页。

### 6. `pollCurrentJob` 对服务端字段无类型防御，`isEqualToString:` 遇 NSNull 会崩
- 位置：`main.m:1785-1786`（`job[@"state"] ?: @""`、`job[@"detail"] ?: @""` 后直接 `isEqualToString:`）、`main.m:1787`（`[job[@"pos"] integerValue]`）
- 为什么：服务端今天是自家代码、字段恒为 NSString/NSNumber，所以现在不崩；但 `renderJobs` / `stateTextForJob`
  （`main.m:1147-1148`、`1162-1163`）都有 `isKindOfClass:` 防御，这里没有。一旦某字段是 NSNull（将来加字段或异常），
  直接 unrecognized selector 崩溃。
- 建议：与 renderJobs 一致，先判类型再取值，或统一加一个安全取值宏。

### 7. 队列页「正在打印」时每秒全量重建卡片，会换掉正按到一半的「取消」按钮
- 位置：`main.m:1121-1126`（签名含 detail）、`main.m:1128-1143`（重建所有卡片）
- 为什么：注释（`main.m:1119`）声称「内容没变就不重建」，但 detail 在 printing 状态每秒都变
  （`print_server.py:709-712`），签名必变 → 每次刷新都 removeAll + 重建，用户手指刚按到「取消」的瞬间按钮可能被替换、
  点不到；列表长时也有无谓的性能开销。
- 建议：对 active 任务只就地更新 detail/进度条文字，不重建按钮；或签名去掉 detail（只在状态/页数变化时重建）。

### 8. 本地打印读取文件在主线程，大文件会卡 UI
- 位置：`main.m:1009`（`[NSData dataWithContentsOfURL:url]`）、`main.m:1022`（`imageWithData:`）
- 为什么：iPhone 7 Plus 上读大 PDF / 高清照片会明显卡顿或像卡死，安全作用域资源的读取也在这期间。
- 建议：与远程打印一致，把读取放到后台线程，读完回主线程再 present 打印面板。

### 9. `MakeScroll` 的键盘通知 observer 永不移除，反复进出队列页会累积
- 位置：`main.m:708-725`
- 为什么：`addObserverForName:...usingBlock:` 的返回值没有保存、从未 removeObserver。每次 push 队列页
  都新增一个 observer（块弱持有 scrollview，scrollview 释放后块早退不会崩，但注册条目一直留在通知中心，属缓慢泄漏）。
- 建议：保存 observer token，在 VC dealloc / 队列页消失时移除。

### 10. `handleResultData` 空响应边界 → 可能弹空消息框
- 位置：`main.m:1684`（`msg = obj[@"msg"] ?: txt ?: @"发送失败"`）、`main.m:1689`
- 为什么：当服务端返回 200 但 body 为空/非 JSON 时，`txt` 是空串（非 nil），`?:` 不会落到 `@"发送失败"`，
  最终 `ShowAlert` 弹一个 message 为空的框，用户莫名其妙。
- 建议：空串按 nil 处理：`msg.length ? msg : @"发送失败"`。

### 11. 崩溃日志里的版本号写死 "v1.8.2"，升级后误导排查
- 位置：`main.m:813`、`main.m:826`
- 为什么：版本升到 1.8.7 后，崩溃日志仍写 v1.8.2，排查时容易误判成旧版本崩溃。
- 建议：改成读 Info.plist 的 `CFBundleShortVersionString`，或用一个宏统一版本号。

### 12. ShareExt 的 `FindMainAppShareSettings` 在主线程扫 `/var/mobile/...`，且真机沙箱拿不到（死代码）
- 位置：`ShareExt.m:15-46`（被 `readSettings` 在 `ShareExt.m:337`、`ShareExt.m:472` 两处主线程调用）
- 为什么：真机（含 TrollStore，仍受沙箱限制）扩展访问不到 `/var/mobile/Containers/Data/Application` 这个
  父目录，`contentsOfDirectoryAtPath:` 返回空 → 该兜底实际永远不生效，真正的互通完全依赖 App Group。
  它每次还被调两次（展示选项 + 上传各一次），若未来在能读到的环境生效会卡 UI。
- 建议：以 App Group 为主，移除或注释该扫描；或缓存 `readSettings` 结果、避免重复扫。

---

## 已确认无问题（本轮不动）

- **双面/颜色选项互通对齐**（对应 AGENTS C）：主 App `saveOptions` 用 `selectedSegmentIndex` 写 `opt_sides`/`opt_color`
  （0=单面/彩色，1=双面/黑白），ShareExt `readSettings` 映射 `sides==1→"two"`、`color==1→"bw"`，与服务端约定一致，无需修。
- **崩溃自记录**（`RPSignalHandler` / `RPUncaughtExceptionHandler`）基本可用，仅版本号写死（见 P2-11）。
- `RPRunEntranceAnimation` 的 seenSet 用非持有指针做 key：localVC/remoteVC 常驻不释放，实际无问题；若未来重建 VC 需留意
  同地址复用会导致入场动画被跳过（暂不改）。

## 给人类的真机验证点（装新 ipa 后）

1. 钉钉/文件 App 分享 → 远程打印，选一个**大 PDF**（>50MB），看面板会不会闪没（对应 P1-2）。
2. 分享后立刻在「正在读取文件…」阶段点「取消」，确认不会仍然打印（对应 P1-1）。
3. 发一份远程打印后切到「本地打印」tab，等它打完/故意让它失败，看失败提示是否会丢（对应 P2-5）。
4. 队列页在「正在打印」时快速点「取消」，看是否每次都能点上（对应 P2-7）。

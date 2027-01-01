# 阶段3 独立复核报告（2026-12-27）

> 复核对象：`c8250c9`（阶段2 对 `LocalPrintExt.m` + 三个 plist 版本号的改动）。
> 复核人立场：独立 reviewer，站在「真机 iOS 15.8.8 / iPhone 7 Plus / 分享扩展（UIViewController 内嵌在
> 系统分享面板 sheet 里）」角度逐行审。
> 结论：5 项审查里 4 项没问题、1 项有真 bug（4 秒超时在正常使用下会误报），已做最小修复并重新构建验证通过。

## 一、逐项复核结论

### 1. `presentFromRect:inView:animated:completionHandler:` 用法 —— 正确，无需改
- Apple 官方 Discussion 原文（Objective-C 文档数据源 JSON）明确：`presentFromRect:inView:`（即
  `present(from:in:animated:completionHandler:)`）“It is valid to call this method for applications on iPad
  devices. **Calling this method on an iPhone or iPod touch with `animated` set to `YES` causes the printing
  options view to animate upward from the bottom of the screen.**”——即 **iPhone 上合法**，效果与
  `presentAnimated:` 一样从底部弹出。
- 对比 `presentAnimated:` 的原文：“It is valid to call this method for applications on iPhone and iPod touch
  devices. Calling this method on an iPad … animate **from the window frame**.”——它按 window frame 呈现，
  与「扩展里 `UIApplication.sharedApplication` 是 `NS_EXTENSION_UNAVAILABLE_IOS`（取到 nil）、没有 keyWindow」的
  风险点吻合。改锚点式是更稳的写法，方向正确。
- `inView:self.view`、`rect:self.view.bounds`：合理。`presentPrintPanel` 只在 `viewDidAppear` 之后、异步读完
  文件才被调用（`didLoadData` 在 main queue），此时 `self.view` 已进入 window 层级，`window` 非空，不会因
  「view 没布局 / window 为空」而失败。重试路径同样发生在 view 仍在层级里时。
- 返回 `NO` 分支：处理正确——复位 `presenting`、停转圈、给出「请重新打印」提示，不再傻等回调。
- 说明：SDK 头文件里把 `presentFromRect:inView:` 注释成 “// iPad”、`presentAnimated:` 注释成 “// iPhone”，
  这是历史遗留的松散注释，与 Discussion 正文冲突（正文才是准的）。已用正文核实，不是问题。

### 2. 4 秒超时与 completionHandler 的先后关系 —— 有真 bug，已修
- **根因**：`UIPrintInteractionController` 各 present 方法的 completion handler 是「打印任务结束（面板收起，
  打印完成或取消）时才回调」，不是「面板刚弹出时回调」。官方 CompletionHandler 文档原文：“You implement
  this block as the final argument of … When a **print job concludes**, you can reset any state …”。
  参数 `completed` 定义为 “A Boolean value that indicates whether the print job completed successfully”。
- 因此阶段2 的写法——present 成功后 4 秒检查 `presenting` 仍为 YES 就报「打印面板没弹出来」——在正常使用
  下**必然误报**：用户打开面板慢慢选打印机超过 4 秒（常态），4 秒时面板还开着、completion 还没来，
  超时块会把 `presenting` 复位、停转圈、并把状态改成「没弹出来 + 重新打印」，而面板其实还开着。
  虽然后续 completion 回来会把状态改对（不会崩溃、不会永久卡死），但这是实打实的状态错乱/误导。
- **presentGeneration 竞态本身没问题**：completion 和超时块都校验 `gen == presentGeneration`，重试后旧回调/旧超时
  会被正确忽略，这一层是对的，保留。
- **修复（最小改动，不重构）**：给 `UIPrintInteractionController` 设 `delegate = self`，实现
  `printInteractionControllerDidPresentPrinterOptions:`（官方定义：“Tells the delegate that the device has
  **presented the printing-options user interface**”）置 `panelDidPresent = YES`；超时块只有在
  `panelDidPresent == NO`（面板确实没弹出来）时才报失败。这样：
  - 面板正常弹出、用户慢慢选 → delegate 已置位 → 4 秒超时不打扰；
  - 面板静默没弹（不抛异常、也不回调，原 `presentAnimated:` 的坑）→ delegate 不回调 → 4 秒后兜底提示 + 可重试。
- 新增 `panelDidPresent` 属性，每次 `presentPrintPanel` 开头复位为 NO，与 `presentGeneration` 一起防串台。

### 3. 大文件 50MB 拦截 —— 无编译/逻辑漏洞
- `NSFileSize` 读取：`attrs[NSFileSize]` 当 `attributesOfItemAtPath:` 返回 nil（文件不存在/出错）时为 nil，
  `[nil unsignedLongLongValue]` = 0，不会误判「超大」，安全。
- scoped resource：三处 fileURL 分支都是 `BOOL scoped = start…` → 用完后 `if (scoped) stop…`，只在成功 start 后
  stop，成功路径与「超大提前 return」路径都成对，**无泄漏**。
- `data.length` 判断：`didLoadData:` 里 `sizeExceedsLocalPrintLimit:data.length`（NSUInteger → unsigned long long，
  aarch64 下 64 位）类型正确，作为 `loadDataRepresentationForTypeIdentifier` 等「数据已被 provider 物化」分支的
  兜底口，逻辑对。
- 残余风险（非 bug、不改）：`loadDataRepresentationForTypeIdentifier` 在回调前数据已进内存，50MB 阈值只能拦
  后续 UIImage 解码/交给打印面板，拦不住 provider 自己读内存；50MB 的图解码后位图仍可能很大。这是启发式阈值，
  行为与改前一致，留给真机观察。

### 4. 内存 / 线程 / @catch 状态一致性 —— 无新增问题
- 线程：所有 UI 更新都经 `dispatch_async(dispatch_get_main_queue())`；`sizeExceedsLocalPrintLimit:` /
  `localPrintTooBigMessage` 是纯计算/纯字符串，任意队列安全。
- `@catch` 前后一致：异常分支复位 `presenting`、停转圈；此时已调度（若已 present 成功）的超时块会因
  `if (!ss.presenting) return;` 跳过，不会二次报错。completion/超时块内用 weak `ws` 判空，self 释放后空消息不崩。
- 内存：`dataWithContentsOfURL:` 上限 50MB 已拦，`sharedPrintController`/`canPrintData:` 在扩展里安全。

### 5. 远程打印双面（INVESTIGATION.md 问题 A）—— 编码层确认没问题，仅需真机验证，不必改代码
独立重读 `print_server.py` 关键段，与 INVESTIGATION.md 结论一致：
- `_pwg_page_header`：`Duplex@272 = 1 if duplex else 0`、`Tumble@368 = 1 if tumble else 0`（tumble 恒 0）→
  `TwoSidedLongEdge`，语义没反（PWG 5102.4 Table 10）。`TotalPageCount@452`、背面 `CrossFeedTransform@456 /
  FeedTransform@460 = 0xFFFFFFFF`（sheet-back=rotated）与规范 Table 9 一致。
- `_ipp_print_pwg`：`sides` 放在 `0x02`(job-attributes) 组、value-tag `0x44`(keyword)、值 `two-sided-long-edge`，
  RFC 8011 §5.2.8 正确；`document-format(0x49)`/`compression(0x44)` 在 `0x01` 组、`media`/`print-color-mode(0x44)`
  在 `0x02` 组，无「放错组导致整组被忽略」问题。
- `_opts_from`/`handle_bytes`：`sides` 归一、`duplex = (sides=="two" and len(pages)>=2)` 正确。
- **结论**：sides 编码链路没问题；单面现象最可能是爱普生固件对 `image/pwg-raster` 的 `sides` 不完整生效（或
  gzip 多页），属于固件/格式行为，夜里无真机、规则也不许真发打印，**留待白天做最小真机对照**（同一份 2 页
  PDF：现版本 / 关 gzip / 若可行换 image/urf）一锤定音，再决定「手动双面兜底」或换格式。
- 备注：INVESTIGATION.md 第 3 点已自行指出「背面位图转 180° + 页头又写 -1/-1」可能与部分固件叠加成双倍旋转
  （只影响背面朝向，不影响单/双面判定），这属于白天真机验证项，不在本次 LocalPrintExt 复核范围，此处不重复改。

## 二、本次改动（最小、保守）

仅 `build/RemotePrint/LocalPrintExt.m`：
1. `@interface` 增加 `<UIPrintInteractionControllerDelegate>`，新增 `BOOL panelDidPresent` 属性。
2. `presentPrintPanel` 里 `pc.delegate = self`、每次 `self.panelDidPresent = NO`。
3. 超时兜底块加 `if (ss.panelDidPresent) return;`，并更新注释说明 completion 的触发时机。
4. 新增 delegate 方法 `printInteractionControllerDidPresentPrinterOptions:` 置位 `panelDidPresent`。

构建 / 验证：
- `bash build/build.sh` → `BUILD_OK`
- `python3 build/verify_app.py` → `VERIFY_OK`（RemotePrint / ShareExt / LocalPrintExt 三 Mach-O 哈希、entitlements、
  plist 版本 1.8.7(18)、ipa 结构全 OK）

## 三、给白天真机验证的补充点

1. 本地打印面板正常弹出后，**故意停留 >4 秒再选打印机**：不应再出现「打印面板没弹出来」的错误文案
   （本次修复的核心验证点）。
2. 本地打印面板确实弹不出来时：4 秒内应出现兜底提示 + 「重新打印」按钮（本兜底逻辑保留）。
3. 双面（问题 A）：按 INVESTIGATION.md 的最小真机对照方案验证，不必先改代码。

## 四、资料来源

- Apple 文档数据源 JSON（present 三种方法 + delegate + completion handler 的 Discussion 原文）：
  - `https://developer.apple.com/tutorials/data/documentation/uikit/uiprintinteractioncontroller.json`
  - `https://developer.apple.com/tutorials/data/documentation/uikit/uiprintinteractioncontroller/present(from:in:animated:completionHandler:).json`
  - `https://developer.apple.com/tutorials/data/documentation/uikit/uiprintinteractioncontroller/completionhandler.json`
  - `https://developer.apple.com/tutorials/data/documentation/uikit/uiprintinteractioncontrollerdelegate.json`
- 本地 SDK 头文件：
  - `build/iPhoneOS16.5.sdk/System/Library/Frameworks/UIKit.framework/Headers/UIPrintInteractionController.h`
    （三种 present 签名 + delegate 方法、`delegate` 为 weak）
  - `build/iPhoneOS16.5.sdk/System/Library/Frameworks/UIKit.framework/Headers/UIApplication.h:114`
    （`+sharedApplication NS_EXTENSION_UNAVAILABLE_IOS(...)`）
- 双面链路核对源码：`build/server/print_server.py`（`_pwg_page_header` / `_ipp_print_pwg` / `_opts_from` / `handle_bytes`）
- INVESTIGATION.md（阶段1 结论，含 PWG 5102.4 / RFC 8010 / RFC 8011 / CUPS 源码链接）

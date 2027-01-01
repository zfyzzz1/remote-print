# 夜间排查报告（2026-12-27）

> 本报告对应【阶段2：按 INVESTIGATION.md 的建议实施修复】。
> 本次只按阶段2指令动手改 `LocalPrintExt.m` 和三个 plist 的版本号，**没碰** `main.m` / `ShareExt.m` / `print_server.py`。

## 改了什么（按 commit）

单次提交：`c8250c9` 本地打印扩展：改锚点式弹出面板+超时兜底+大文件保护，版本升 1.8.7

改动都在 `build/RemotePrint/LocalPrintExt.m`（+ 三个 plist 版本号）：

1. **弹出方式从 `presentAnimated:` 改成锚点式 `presentFromRect:inView:`**
   - 原来：`[pc presentAnimated:YES completionHandler:...]`
   - 现在：`[pc presentFromRect:self.view.bounds inView:self.view animated:YES completionHandler:...]`，用扩展自己的 `self.view` 作锚点（rect 用 `self.view.bounds`）。
   - 同时处理返回值：`presentFromRect:inView:animated:completionHandler:` 返回 `BOOL`，若返回 `NO` 立刻复位 `presenting`、停转圈、提示「系统打印面板没弹出来，请点「重新打印」再试。」，不再傻等回调。

2. **加了 4 秒超时兜底**
   - present 成功发起后，`dispatch_after` 4 秒检查：若 completion 还没回来（`presenting` 仍为 YES），就复位 `presenting`、停转圈、用 `failWithMessage:` 提示「打印面板没弹出来，请点「重新打印」再试，或改用分享列表里的「远程打印」。」，避免一直转圈卡死。
   - 用 `presentGeneration` 计数防止「旧回调 / 旧超时」在重试后串台：每次 `presentPrintPanel` 自增，completion 和超时块都校验 generation 是否一致。

3. **大文件内存兜底（>50MB）**
   - 三个读文件入口里，能在读入内存前先查文件大小的（`loadFileRepresentationForTypeIdentifier` 的 fileURL 分支、`loadByItem` 的 fileURL 分支），用 `NSFileManager attributesOfItemAtPath:` 拿 `NSFileSize`，超 50MB 直接 `failWithMessage:` 提示改用「远程打印」，不再 `dataWithContentsOfURL:` 硬读。
   - 兜底堵口：`didLoadData:` 里也加了一道 `data.length > 50MB` 的判断（覆盖 `loadDataRepresentationForTypeIdentifier` 等已把数据拿到手的分支），在转 UIImage / 交给打印面板前拦下，避免大图解码把扩展内存打爆。

4. **版本号**：三个 plist 的 `CFBundleShortVersionString` 1.8.6 → 1.8.7，`CFBundleVersion` 17 → 18（三处一致）。

构建与验证结果：
- `bash build/build.sh` → `BUILD_OK`
- `python3 build/verify_app.py` → `VERIFY_OK`（RemotePrint / ShareExt / LocalPrintExt 三个 Mach-O 签名页哈希、entitlements、plist 版本、ipa 结构全部 OK）

## 每个问题的根因 / 证据

### 问题 B（P1）：LocalPrintExt 弹不出系统打印面板
- **根因**：`presentAnimated:`（iPhone 老接口）内部是从 `UIApplication.sharedApplication.keyWindow` 的 rootViewController 去 present；而 share extension 里 `UIApplication.sharedApplication` 被系统标为 `NS_EXTENSION_UNAVAILABLE_IOS`（取到的是 nil），扩展里也没有 keyWindow，所以没有可用的 presenter，面板大概率静默弹不出（不抛异常、completion 永远不回来），用户只会卡在「正在打开系统打印面板…」转圈。
- **证据**：
  - 本地 SDK 头文件：`build/iPhoneOS16.5.sdk/System/Library/Frameworks/UIKit.framework/Headers/UIApplication.h:114` 明确 `+sharedApplication NS_EXTENSION_UNAVAILABLE_IOS(...)`。
  - 本地 SDK 头文件：`build/iPhoneOS16.5.sdk/System/Library/Frameworks/UIKit.framework/Headers/UIPrintInteractionController.h` 里三种 present 签名：
    - `presentAnimated:completionHandler:`（iPhone，按 window frame 呈现）
    - `presentFromRect:inView:animated:completionHandler:`（用传入的 view 做锚点，iPhone 上效果同样是「从屏幕底部向上弹出」，不依赖 keyWindow）
    - `presentFromBarButtonItem:animated:completionHandler:`
  - 公开惯例：app extension 里 present UIKit 控制器一律用锚点式（`presentFromRect:inView:`），因为扩展没有 UIApplication/keyWindow。
- **改法**：按 INVESTIGATION.md 建议换成 `presentFromRect:inView:`，并补上返回值处理和超时兜底。

### 问题 B 补充：大文件 / 内存风险
- **根因**：扩展内存上限约 120MB（iOS 15），原代码把整份文件 `NSData dataWithContentsOfURL:` 读进内存再 `UIImage imageWithData:`，大 PDF/大图可能超限被杀。
- **证据**：iOS app extension 内存上限公开资料（约 120MB，随设备/系统浮动）；`LocalPrintExt.m` 原 `loadFileRepresentationForTypeIdentifier` / `loadByItem` / `didLoadData` 三处直接读内存、转图。
- **改法**：>50MB 提前拦截，提示改用「远程打印」。

### 没做的（问题 A / C / D 相关）
- **问题 A（P0 双面）本次没动**：阶段2指令明确只做 LocalPrintExt 三项修复 + 版本号，双面属于 `print_server.py` 的改动，不在本阶段范围。INVESTIGATION.md 已给出结论（PWG 页头 + IPP `sides` 编码全部正确，单面大概率是爱普生固件对 `image/pwg-raster` 双面的处理问题），留给白天真机对照后再选「手动双面兜底」或「换 image/urf」。
- **问题 C（P2 选项互通）**：INVESTIGATION.md 已确认主 App 与 ShareExt 对 `opt_sides` 的 0/1 语义已对齐（0=单面、1=双面），无需改。
- **问题 D（P2 小 bug 自查）**：本次未逐行重翻 main.m / ShareExt.m / print_server.py（阶段2指令不允许动，除非有把握的小修，而本次没有必须动它们的把握）。

## 没改 / 改不了的原因
- `main.m` / `ShareExt.m` / `print_server.py`：阶段2指令明确「不要动」，且本次 LocalPrintExt 修复不涉及它们。
- P0 双面：需要真机/只读属性对照才能定根因（编码层已证明正确），夜里不能真发打印，按规则留给用户白天验证。
- 真机测试：按硬性规则不能真机，本次改动都走保守路线，真机表现仍需白天确认。

## 醒来后用户要做的
1. **装新版 ipa**：`build/远程打印.ipa`（v1.8.7 build 18）。
2. **重点验证「本地打印」扩展**（本次改动，之前没真机用过）：
   - 在 WPS / 钉钉 / 文件 / 微信里打开一个 PDF 或图片 → 分享 → 「本地打印」，看系统打印面板**能不能弹出来**（这是本次最关键的真机验证点）。
   - 面板里选 EPSON L4160 → 打印，确认能出纸；双面要在面板里手动打开「双面打印」开关（本地 AirPrint 的面板选项由 iOS 自己控制，App 不传双面参数）。
   - 拿一个 >50MB 的大 PDF/大图试一次，应看到「这个文件太大了（超过 50MB）…请改用远程打印」而不是卡死/闪退。
   - 若面板没弹出来，现在 4 秒内会给出「打印面板没弹出来，请点重新打印再试」的提示，不再无限转圈——请把这一步的实际表现告诉我（弹出成功 / 失败提示文案是否合理）。
3. **P0 双面问题**：按 INVESTIGATION.md 的建议做一次最小真机对照（同一份 2 页 PDF：①现在版本、②临时关 gzip、③若可行换 image/urf），一锤定音区分「固件忽略 sides」还是「gzip 多页 bug」，再决定下一步。

---

## 阶段5：追加修复（按 AUDIT.md）

本阶段按指令只动 AUDIT.md 里的 5 条，均做最小改动、不重构、不引入新状态机、不动上传实现方式。
提交：`b1d12b3`（版本号 1.8.7 → 1.8.8，build 18 → 19，三处一致）。

### 1. P1-1 ShareExt「正在读取文件…」阶段取消失效（`build/RemotePrint/ShareExt.m`）
- 新增 `@property (nonatomic, assign) BOOL cancelled`；`onCancel` 一进来就 `self.cancelled = YES`（不依赖 busy/uploadTask）。
- `didLoadData:` 与 `startUpload` 开头加 `if (self.finished || self.cancelled) return;`。
- 效果：文件还在 `loadFileRepresentation` / `loadDataRepresentation` / `loadItem` 阶段点「取消」，读完成回调也会被拦住，不再照常上传打印。

### 2. P1-2 ShareExt 大文件内存拦截（`build/RemotePrint/ShareExt.m`）
- 照 LocalPrintExt 的做法加 50MB 阈值：新增 `sizeExceedsUploadLimit:` / `uploadTooBigMessage`。
- 三个入口：`loadFileRepresentation` 的 fileURL 分支、`loadByItem` 的 fileURL 分支（先用 `NSFileSize` 查大小，超限不读入内存），以及 `didLoadData:` 里 `data.length > 50MB` 兜底（覆盖已把数据拿到手的分支）。
- 超限提示「这个文件太大了（超过 50MB），分享扩展容易闪退。请改用「远程打印」App 里的打印。」并停住，不上传。

### 3. P2-6 `pollCurrentJob` 字段类型防御（`build/RemotePrint/main.m`）
- `state` / `detail` 改成 `isKindOfClass:[NSString class]` 再取值，`pos` 改成 `isKindOfClass:[NSNumber class]` 再取 `integerValue`，避免字段是 NSNull 时触发 unrecognized selector 崩溃（与 `renderJobs`/`stateTextForJob` 的防御保持一致）。

### 4. P2-10 `handleResultData` 空响应弹空框（`build/RemotePrint/main.m`）
- 失败分支的 `msg` 先按 NSString 类型取值、再落空串，`msg.length == 0` 时兜底为「发送失败」，不再弹空框。

### 5. P2-11 崩溃日志版本号写死 v1.8.2（`build/RemotePrint/main.m`）
- 新增 `gCrashVersion[32]` 静态缓冲；`RPSetupCrashLogging` 里从 `NSBundle` 的 `CFBundleShortVersionString` 动态读（读不到/空则兜底「未知」），信号处理和未捕获异常两处日志都用 `%s` 打这个版本，不再写死 v1.8.2。
- 说明：信号处理器是 async-signal-safe 的 C 上下文，所以版本号在 setup 阶段一次性读进 `char` 缓冲，不在信号里碰 NSBundle。

构建与验证结果：
- `bash build/build.sh` → `BUILD_OK`
- `python3 build/verify_app.py` → `VERIFY_OK`（三个 plist 均为 1.8.8 / 19）

## 醒来后用户要做的（阶段5补充）
1. 装新版 ipa：`build/远程打印.ipa`（v1.8.8 build 19）。
2. 真机验证点：
   - 分享一个文件后，在「正在读取文件…」阶段点「取消」，确认不会仍然打印（P1-1）。
   - 分享一个 >50MB 的大 PDF，确认出「文件太大…请改用远程打印 App」提示而不是闪退/闪没（P1-2）。

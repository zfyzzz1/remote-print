# 夜间排查 · 阶段1 调查报告（2026-12-27）

> 范围：只调查、不改代码、不 commit。本文件即 INVESTIGATION.md。
> 结论只基于：仓库代码逐行阅读 + 规范原文（PWG 5102.4 / RFC 8010 / RFC 8011 / CUPS 源码）+ 公开 issue。
> 未能真机、也未能连到 192.168.3.22 打印机（按规则不真发打印、只做只读/字节级检查），因此
> 「爱普生固件行为」这一层只能给中/低可信度，需用户白天真机验证。

---

## 结论速览

| 问题 | 结论 | 可信度 |
|---|---|---|
| A【P0】双面还是单面 | PWG Raster 页头 + IPP `sides` 的**编码全部正确**，没找到编码 bug；单面现象大概率是爱普生固件对 `image/pwg-raster` 的双面处理/忽略，或需要额外属性。建议白天先做一次「字节对照 + 只读属性」验证，再决定走「手动双面兜底」还是换 `image/urf`。 | 编码正确：高；根因在固件：中 |
| B【P1】LocalPrintExt `presentAnimated:` | **有真机风险**：`presentAnimated:` 依赖 `UIApplication.sharedApplication` 的 keyWindow 去 present，而分享扩展里 `sharedApplication` 是 `NS_EXTENSION_UNAVAILABLE_IOS`（返回 nil）→ 面板大概率弹不出。应改成 `presentFromRect:inView:animated:completionHandler:`。 | 高 |
| C【P2】ShareExt 与主 App 选项互通 | **已对齐**（0=单面/1=双面），无需改。 | 高 |

---

## A.【P0】选双面打出来还是单面

### 代码里双面是怎么走的（已逐行确认）
App/ShareExt 发 `sides=two` → 服务端 `_opts_from()` 把 `two` 归一为 `"two"`（`print_server.py:1087`）→
`handle_bytes()` 里 `duplex = (sides == "two" and len(pages) >= 2)`（`:1159`）→
`print_pwg_pages(..., duplex=True)`（`:1160`）→ `sides = "two-sided-long-edge"`（`:804`）→
`_ipp_print_pwg(..., sides="two-sided-long-edge")`（`:813`）→ `add(0x44, "sides", "two-sided-long-edge")`（`:548`）。
整条链路的值、组、tag 都对（见下）。

### 【根因】编码层面找不到 bug，页头与 IPP 请求都符合规范
我把 1796 字节页头每个字段的偏移、语义、以及 IPP Print-Job 请求的字节布局，逐条对照了规范原文和 CUPS 参考实现，**全部正确**：

1. **页头字段偏移全对**（对照 PWG 5102.4 Table 1 "PWG Raster Page Header"）：
   - `PwgRaster` 字符串 @0（写进了 `MediaClass`，正是规范要求的 magic，见 4.3.2.1）
   - `Duplex` @272、`HWResolution` @276/280、`NumCopies` @340、`PageSize` @352/356、`Tumble` @368、
     `Width` @372、`Height` @376、`BitsPerColor` @384、`BitsPerPixel` @388、`BytesPerLine` @392、
     `ColorOrder` @396、`ColorSpace` @400、`NumColors` @420、`TotalPageCount` @452、
     `CrossFeedTransform` @456、`FeedTransform` @460、`ImageBoxRight` @472、`ImageBoxBottom` @476、
     `AlternatePrimary` @480、`PrintQuality` @484、`PageSizeName` @1732。
   - 特别说明：`PageSizeName` 在 **1732** 是对的（对应 CUPS v2 头的 `cupsPageSizeName`），不是 580；
     CUPS 的 `_cupsRasterInitPWGHeader()` 也是 `strlcpy(h->cupsPageSizeName, ...)`（raster-stream.c:222）。
   - 文件开头一次 `RaS2`（sync word 0x52.61.53.32）也对（PWG 5102.4 §4.2；MIME 注册的 magic 也是 `0x52.61.53.32`）。

2. **Duplex/Tumble 语义没反**（对照 PWG 5102.4 Table 10 + CUPS）：
   - `Duplex=1, Tumble=0` → `TwoSidedLongEdge`；`Duplex=1, Tumble=1` → `TwoSidedShortEdge`。
   - 代码 `put_u32(272, 1 if duplex else 0)`、`put_u32(368, 1 if tumble else 0)`（tumble 恒 0）→ 长边翻页，正确。

3. **背面 CrossFeedTransform/FeedTransform**（对照 PWG 5102.4 Table 9）：
   - 这台机器报 `pwg-raster-document-sheet-back = rotated`。
   - Table 9：`TwoSidedLongEdge + Rotated` → `CrossFeedTransform=-1, FeedTransform=-1`；正面永远是 `1,1`。
   - 代码：正面 `1/1`，背面 `0xFFFFFFFF/0xFFFFFFFF`（`print_server.py:476-477`）——与规范 Table 9 一致。
   - **但要留意的点**：代码**同时**把背面位图转 180°（`arr[::-1, ::-1]`，`:515`）。而 CUPS 实际落盘的
     PWG 写出器 `libcupsfilters/rastertopwg.c` 对「已旋转位图 + rotated + 长边」写的是 `1/1`（不是 -1/-1，
     见该文件 `CF_BACKSIDE_ROTATED` 且非 Tumble 的分支），即「位图已转、页头不再声明翻转」。也就是说
     「位图旋转」与「页头 transform」在规范与 CUPS 实现之间并不完全一致（这块本身就是历史坑区，见 libcupsfilters#263）。
     代码现在是「既转位图、又写 -1/-1」，**可能与某些固件叠加成双倍旋转 → 背面倒置**。
     这**不影响「打单面 / 打双面」的判定，只影响背面朝向**，需真机确认。建议第二阶段把背面收敛成「只做一次 180°」：
     保留位图旋转、背面 transform 写 `1/1`（对齐 CUPS rastertopwg 对已旋转位图的写法），再真机看背面朝向。

4. **IPP Print-Job 请求里 `sides` 的写法、组、顺序全对**（对照 RFC 8010 §3.5.1 的 tag 定义 + RFC 8011 §4.2.1.1/§5.2.8）：
   - 组顺序：`0x01`(operation-attributes) → 属性 → `0x02`(job-attributes/Job Template) → `sides/media/print-color-mode` → `0x03`(end-of-attributes) → 文档数据。
   - `sides` 放在 **job-attributes(0x02)** 组、value-tag `0x44`(keyword)、值 `two-sided-long-edge` —— 完全符合 RFC 8011 §5.2.8。
   - `document-format`(0x49=mimeMediaType)、`compression`(0x44=keyword) 是 **operation** 属性，代码放在 `0x01` 组 —— 正确（RFC 8011 §4.2.1.1）。
   - `media`(0x44)、`print-color-mode`(0x44) 是 Job Template 属性，放在 `0x02` 组 —— 正确。
   - 各 value-tag：`0x21`=integer、`0x42`=nameWithoutLanguage、`0x44`=keyword、`0x45`=uri、`0x47`=charset、
     `0x48`=naturalLanguage、`0x49`=mimeMediaType，代码用值全部正确（RFC 8010:1137/1194/1197/1198/1202）。
   - 所以「某个属性放错组导致整组 job-template 被忽略」这个猜想**不成立**。

### 【根因（症状层）】为什么还会单面 —— 需要真机验证的两个假设
既然字节级编码没问题，剩下两种可能，需白天验证（我这边够不到打印机）：

- **假设1（最可能）**：爱普生固件对 `image/pwg-raster` 的 `sides`/页头 `Duplex` 不完整生效。
  佐证：同家族 EPSON L4260 在 CUPS 下也出过双面相关怪问题（cups-filters#742：背面 180° 反转）；
  apple/cups#5418 是 **L4160 本人**的报告，作者明确说 "I use an Epson L4160 printer **with duplex capability**"——
  即 L4160 确实**有双面器**，但固件对双面路径有自己的一套行为（单面打印也会做干墨等待/回吸纸张），
  不完全照标准来。
  iOS AirPrint 走的是 `image/urf`（本机 `document-format-supported` 也包含 `image/urf`），而 AirPrint 双面在爱普生上是好用的 —— 这暗示「换 document-format」可能才是正解。
- **假设2（较低）**：`compression=gzip` 时固件处理多页 PWG Raster 有 bug（把整份 gzip 当单文档解析，双面没触发）。可先禁 gzip 对照。

### 【建议改法】（按「先验证 → 再选路」排序，留给第二阶段）
1. **先只读验证（不真打，符合规则）**：本地写脚本把 `_ipp_print_pwg` 拼出的字节 dump 出来，对照本报告第 1–4 条逐字节校验；再用只读 `Get-Printer-Attributes` 复核 `sides-supported` / `pwg-raster-document-sheet-back` / `document-format-supported`（代码里 `_ipp_get_printer_attributes` 已能查）。
2. **白天一次最小真机对照**（用户操作）：同一份 2 页 PDF 分别用 ①现在版本、②临时关 gzip、③（若可）`image/urf`，看哪种双面生效。这一步能一锤定音区分假设1/2。
3. **兜底方案（改动小、可离线验证逻辑）**：做「手动双面」——先打奇数页 → 返回提示「请把纸翻面再放回」→ 用户点继续 → 打偶数页。仓库里已有旧接口 `/print_continue`（`print_server.py:1165`，现在是 stub）和 `_duplex_pending`/`DUPLEX_TTL` 脚手架（`:51-53`），可以直接捡起来用，风险最低。
4. **换 `image/urf`（治本但工作量大）**：需要自实现 URF 编码（JPEG 基 + URF 头），没有现成库，暂不建议第一版做。

### 【可信度】
- 「PWG 页头偏移/语义、IPP sides 写法全部正确」：**高**（有规范原文 + CUPS 源码双重证据）。
- 「问题出在爱普生固件对 image/pwg-raster 双面」：**中**（有同家族机器的公开 issue 佐证，但没拿到本机真机结论）。
- 「换 image/urf 一定好」：**中**（AirPrint 确实走 URF 且双面可用，但需自实现编码）。

---

## B.【P1】LocalPrintExt（本地打印）真机风险

### 【根因】`presentAnimated:` 在分享扩展里大概率弹不出面板
`LocalPrintExt.m:371` 用的是 `[pc presentAnimated:YES completionHandler:...]`。
这个 iPhone 老接口内部是**从 keyWindow（`UIApplication.sharedApplication.keyWindow` 的 rootViewController）去 present** 的；
而分享扩展（share extension）里：

- `UIApplication` 的 `sharedApplication` 被系统标注为 `NS_EXTENSION_UNAVAILABLE_IOS("Use view controller based solutions where appropriate instead.")`，扩展里取到的是 **nil**；
- 扩展里也没有 keyWindow。

所以 `presentAnimated:` 没有可用的 presenter → 打印面板**弹不出来**（或静默无效果）。代码里虽然有 `@try/@catch` 兜底，但这种情况多半**不抛异常、只是不弹**，`presenting` 会被置 YES 后永远等不到 completion，`failWithMessage:` 不会触发 → 用户只会卡在「正在打开系统打印面板…」的转圈，没有退路。

### 【证据 / 来源 URL】
- 本地 SDK 头文件（最直接证据）：
  - `build/iPhoneOS16.5.sdk/.../UIKit.framework/Headers/UIApplication.h:114`：`+sharedApplication NS_EXTENSION_UNAVAILABLE_IOS(...)`。
  - `build/iPhoneOS16.5.sdk/.../UIKit.framework/Headers/UIPrintInteractionController.h:57-59`：
    `presentAnimated:`（标 iPhone）、`presentFromRect:inView:`、`presentFromBarButtonItem:`（后两者用「自己的 view / bar item」做锚点，不依赖 keyWindow）。
- Apple 文档原文（讨论文本，取自 developer.apple.com 的文档数据源 JSON）：
  - `presentAnimated:completionHandler:`：“…Calling this method on an iPad with `animated` set to `YES` causes
    the printing options view to **animate from the window frame**”——明确按 window frame 呈现。
  - `presentFromRect:inView:animated:completionHandler:`：“…Calling this method on an iPhone or iPod touch with
    `animated` set to `YES` causes the printing options view to **animate upward from the bottom of the screen**”——
    明确**在 iPhone 上也能用**（效果与 `presentAnimated:` 一样从底部弹出），且锚定到传入的 `view`。
  - 即 `presentFromRect:inView:` 是「基于 view」的写法，不依赖 keyWindow，适合扩展。
    （注：`presentAnimated:` 本身在 SDK 里**没有被标废弃**，问题只在于它依赖 window，不是被废弃。）
- 公开惯例：在 app extension 里 present UIKit 控制器，一律用锚点式 present（`presentFromRect:inView:`），因为扩展没有 UIApplication/keyWindow。

### 【建议改法】
把 `LocalPrintExt.m:371` 改为：

```objc
[pc presentFromRect:card.bounds
             inView:card
            animated:YES
      completionHandler:^(UIPrintInteractionController *c, BOOL completed, NSError *err){ ... 原回调不变 ... }];
```

（`card` 是当前扩展自己的容器 view，rect 用 `card.bounds` 即可。）其余逻辑不动。
同时加一个「超时兜底」：`presenting=YES` 后若 3~5 秒内 completion 没回来，就把 `presenting` 复位并提示
「打印面板没弹出来，请重试」，避免转圈卡死（这是现在唯一缺的兜底）。

### 其它风险点（一并确认）
- `UIPrintInteractionController.sharedPrintController`：**能用**（它只是返回共享实例，不依赖 UIApplication；风险在「present 的锚点」而不在取实例）。`canPrintData:` 也是纯静态判断，扩展里安全。
- 扩展内存上限（约 120MB，iOS 15）：`LocalPrintExt.m:221/253` 把整份文件 `NSData dataWithContentsOfURL:` 读进内存再 `UIImage imageWithData:`，大 PDF/大图可能超限被杀。建议在 `didLoadData` 里对超大数据（例如 >50MB）直接提示「文件太大，请用远程打印」再兜底，别硬读成 UIImage。
- 代码里**没有**直接调用 `UIApplication.sharedApplication`，这点是干净的（只有 `presentAnimated:` 内部隐式依赖）。
- 弹不出面板的兜底提示：现在只有 `@try/@catch`，按上面加「超时兜底」后，失败必有提示和「重新打印」按钮（`retryButton` 已存在）。

### 【可信度】
- 「presentAnimated: 依赖 keyWindow / 扩展里 sharedApplication 为 nil」：**高**（SDK 头文件直接标注）。
- 「因此面板弹不出」：**高**（这是已知的 extension present 陷阱，且与 SDK 标注互为印证）。

---

## C.【P2】ShareExt 与主 App 选项互通

### 【根因】已对齐，无 bug
- 主 App：`sidesSeg = [[RPSegControl alloc] initWithItems:@[@"单面", @"双面（自动）"]]`（`main.m:1391`）→
  `selectedSegmentIndex`：0=单面、1=双面。
  `optSides` 返回 `selectedSegmentIndex==1 ? @"two" : @"one"`（`main.m:1469`）。
  `saveOptions` 写 `opt_sides = selectedSegmentIndex`（`main.m:1475`），`syncShareSettings` 再经 `RPWriteShareSettings` 写进 app group（`main.m:1485`，写的是同一个 `selectedSegmentIndex`）。
- ShareExt：`readSettings` 读 app group 的 `opt_sides`，`sides = [g integerForKey:@"opt_sides"]`（`ShareExt.m:262`），
  再 `sides == 1 ? @"two" : @"one"`（`ShareExt.m:287`）。
- 所以两端对 `opt_sides` 的 0/1 语义一致（0=单面、1=双面），发送的 `sides` 值一致（`two`），无需改。

### 【证据 / 来源 URL】
- `build/RemotePrint/main.m:1391-1392 / 1468-1476 / 1480-1486`
- `build/RemotePrint/ShareExt.m:254-291`

### 【建议改法】
不改。第二阶段如需动双面，只动服务端 `print_server.py`，App 侧 `opt_sides` 语义保持 0/1 不动。

### 【可信度】高（两端代码直接对照）。

---

## 附：第二阶段动手时的关键位置速查

- 页头：`print_server.py:452-483`（`_pwg_page_header`，偏移/语义均已验证正确，**别乱动**）。
- 背面转 180°：`print_server.py:512-515`（正确，别动）。
- IPP 请求组装：`print_server.py:521-572`（`_ipp_print_pwg`，组/tag 已正确）。
- sides 归一：`print_server.py:1080-1088`；duplex 判定：`print_server.py:1159`。
- 手动双面旧脚手架：`_duplex_pending`/`_duplex_lock`/`DUPLEX_TTL`（`:51-53`）、`/print_continue`（`:1165`，现为 stub）。
- LocalPrintExt 待改点：`LocalPrintExt.m:371`（presentAnimated → presentFromRect:inView:）、`LocalPrintExt.m:217-231 / 244-279`（大文件内存兜底）。

## 主要资料来源 URL

- PWG 5102.4-2012 "PWG Raster Format"（页头 Table 1、Table 9/10、sync word、magic）：
  https://ftp.pwg.org/pub/pwg/candidates/cs-ippraster10-20120420-5102.4.pdf
- CUPS `cups/raster.h`（cups_page_header2_t、`CUPS_RASTER_SYNC_PWG="RaS2"`、`CUPS_RASTER_PWG_*` 下标）：
  https://github.com/apple/cups/blob/master/cups/raster.h
- CUPS `cups/raster-stream.c`（`_cupsRasterInitPWGHeader`：Duplex/Tumble/CrossFeedTransform/FeedTransform 的权威赋值、`PwgRaster` 写入 MediaClass、PWG 头网络字节序序列化）：
  https://github.com/apple/cups/blob/master/cups/raster-stream.c
- RFC 8010（IPP 传输编码：0x01/0x02/0x03 分隔 tag、0x21/0x42/0x44/0x45/0x49 value-tag）：
  https://www.rfc-editor.org/rfc/rfc8010.txt
- RFC 8011（Print-Job 请求 §4.2.1.1；`sides` Job Template 属性 §5.2.8；`media` §5.2.11）：
  https://www.rfc-editor.org/rfc/rfc8011.txt
- 同家族 EPSON 双面公开 issue（佐证「固件行为不标准」）：
  - https://github.com/OpenPrinting/cups-filters/issues/742 （EPSON L4260 双面背面 180° 反转）
  - https://github.com/OpenPrinting/libcupsfilters/issues/263 （背面转换的根因与修复，说明「只转一次 + 页头描述坐标系」）
  - https://github.com/apple/cups/issues/5418 （EPSON L4160 双面干墨/回吸怪行为）
- UIKit 头文件（本地）：`build/iPhoneOS16.5.sdk/System/Library/Frameworks/UIKit.framework/Headers/{UIApplication.h, UIPrintInteractionController.h}`

# 远程打印（RemotePrint）项目说明 —— 给 AI agent 的工作须知

## 0. 一句话背景
用户（15 岁，iPhone 7 Plus / iOS 15.8.8 / TrollStore 自签，没有开发者证书）自己改了很多版的
Objective-C「远程打印」App：手机把要打印的东西（文字 / PDF / 图片 / Word）发到家里 Windows 电脑上的
`print_server.py`，由它通过 IPP 直接发给家里的 **EPSON L4160**（支持彩色/黑白、自动双面）。
App 里还有两个分享扩展：ShareExt（「远程打印」，走家里电脑打）、LocalPrintExt（「本地打印」，v1.8.6
刚加，直接用系统 AirPrint 弹系统打印面板）。

现在是凌晨，用户睡了。你的任务是**自主排查并修复下面清单里的问题**，尽量少出 bug、人性化一点。

## 1. 目录结构（都在本仓库里，cwd = /home/user/Doubao/chats/38458571476107522）
```
build/
  RemotePrint/
    main.m                 主 App（单文件 ~2600 行，ObjC ARC，纯代码 UI）
    ShareExt.m             分享扩展「远程打印」
    LocalPrintExt.m        分享扩展「本地打印」（v1.8.6 新加，真机没验证过）
    Info.plist / ShareExt-Info.plist / LocalPrintExt-Info.plist
    ent.plist              ldid 签名用 entitlements（platform-application + app group）
    AppIcon*.png / bg*.jpg 图片资源
  server/print_server.py   服务端 v2.2 快照（Windows 上真跑的就是这一份）
  build.sh                 一键编译 + ldid 签名 + 打包成 build/远程打印.ipa
  verify_app.py            验证：Mach-O 签名页哈希 + entitlements + plist 版本 + ipa 结构
  iPhoneOS16.5.sdk/        交叉编译用 SDK（已 gitignore）
  zigpkg/                  zig 0.13.0（当 C 编译器用，已 gitignore）
  tools/ldid               自签工具
```
（`*.bak_*`、`*.unsigned`、`*.ipa` 都是备份/中间产物，不要删、不要改。）

## 2. 构建 / 验证命令
```bash
cd /home/user/Doubao/chats/38458571476107522
bash build/build.sh          # 编译 3 个二进制 + ldid 签名 + 打 ipa，最后打印 BUILD_OK
python3 build/verify_app.py  # 应打印 VERIFY_OK
```
编译是 `zig cc -target aarch64-ios.14.0 -isysroot iPhoneOS16.5.sdk`，链接 UIKit / Foundation /
UniformTypeIdentifiers / CoreGraphics / QuartzCore（见 build.sh 的 CC_OPTS）。
编译带 `-w`（关警告），所以写错变量名/签名不会报错 —— 务必自己把代码读仔细。
需要新 framework 才改 build.sh（慎改）。

## 3. 硬性规则（务必遵守）
1. **不能真机测试**。UI / 扩展行为的改动要保守，只做有把握的小改动；不确定的写进报告让人类醒来决定。
2. 不要改：服务器口令 token、App 里默认服务器地址逻辑、ent.plist 的权限、bundle id。
3. 不要引入第三方库、Swift、新文件（除非必要）。
4. 用户界面文案一律中文、短、口语化，和现有文案语气一致。
5. **每改一步就 commit**：`git add -A && git commit -m "中文说明"`。做完后 `git log --oneline` 能看出改了什么。
6. 不要删除或重命名任何已有文件；不要动 `*.bak_*`、`*.unsigned`。
7. 只能改：`build/RemotePrint/*.m`、三个 plist（版本号）、`build/server/print_server.py`、`build/build.sh`、`build/verify_app.py`。
8. `build/server/print_server.py` 的改动**不会自动到 Windows**——你改的是副本，主控会负责同步部署。
   它是 Windows 上跑的服务端（Python 3 + PIL/numpy，路径 `C:\Windows\Fonts` 等），别写 Linux 专属的东西。
9. 改完把三个 plist 的 `CFBundleShortVersionString` 1.8.6 → 1.8.7，`CFBundleVersion` 17 → 18（三处一致）。
10. **不要向真实打印机发打印任务**（大半夜打印机出声会吵醒人）。可以查 IPP 属性（只读请求）、
    可以本地写脚本检查你构造的字节，但不真发打印。

## 4. 待修问题清单（按用户报告）

### A.【P0】选「双面」打出来还是单面（用户原话："选的双面打印出来的还是单面"）
已知事实（已核实）：
- App 端 `optSides` 选双面时返回 `"two"` → `/print_text` JSON 里 sides=two，或 `/print_file?sides=two`
  → 服务端 `_opts_from` 得 `sides="two"` → `handle_bytes` 里 `duplex = (sides=="two" and len(pages)>=2)`
  → `print_pwg_pages(duplex=True)` → `pwg_raster_document(duplex=True)` + `_ipp_print_pwg(sides="two-sided-long-edge")`。
- 服务端拼的 PWG Raster 页头 1796 字节，字段偏移是按 CUPS `cups_page_header2_t` 来的
  （Duplex@272, HWResolution@276/280, NumCopies@340, PageSize@352/356, Tumble@368, Width@372, Height@376,
  BitsPerColor@384, BitsPerPixel@388, BytesPerLine@392, ColorSpace@400, NumColors@420, TotalPageCount@452,
  CrossFeedTransform@456, FeedTransform@460, AlternatePrimary@480, ... PageSizeName@1732）。
- 实测这台打印机（EPSON L4160 Series，IPP `https://192.168.3.22:631/ipp/print`）的属性：
  - sides-supported = one-sided; two-sided-short-edge; two-sided-long-edge
  - pwg-raster-document-sheet-back = rotated
  - document-format-supported = application/octet-stream; image/pwg-raster; image/urf; image/jpeg
  - print-color-mode-supported = color; monochrome; auto-monochrome; process-monochrome; auto
  - media-ready = iso_a4_210x297mm
  - pwg-raster-document-resolution-supported = hh（默认分辨率）
- 你要**先查资料再改**（shell 里可以 `curl` 搜网页/看规范）。可疑方向（不一定对，要查证）：
  * IPP Print-Job 请求里 sides 属性要放对 group（0x02 job template，tag 0x44 keyword）——检查现在的写法
  * PWG Raster 页头 Duplex / Tumble 取值语义是否用反（0=NoDuplex, 1=Duplex? 以规范为准）
  * PWG Raster 双面时 TotalPageCount / CrossFeedTransform / FeedTransform 该怎么填
  * 是不是 IPP 的 "sides" 只在某些 document-format 或某些条件才生效（例如需要 media 匹配、需要 ipp-attribute-fidelity）
  * EPSON 固件对 PWG Raster 的 sides 会不会直接忽略；是不是要送 `duplex` 之类的其它属性
  * 有没有可能 `print-color-mode`/`media`/`compression` 等属性放错组导致整个 job-template 组被忽略
- 目标：**真的修好自动双面**；如果查证后确认这台机器 PWG Raster 根本不吃 sides，再退而求其次（任选改动小可行的）：
  1) 换 document-format（image/urf 或 application/octet-stream）——但要确认能不能送
  2) 做「手动双面」引导：先打奇数页 → App 提示把纸翻面点继续 → 再打偶数页（print_server.py 里有
     `/print_continue` 旧接口和 `_duplex_pending`，可以翻出来看）
  把结论和证据写进报告。

### B.【P1】LocalPrintExt（「本地打印」分享扩展）真机风险自查
v1.8.6 新加的：别的 App 分享面板点「本地打印」→ 直接 `UIPrintInteractionController` 弹系统打印面板。
用户还没真机用过。风险点（请查资料确认）：
- `[pc presentAnimated:YES completionHandler:...]` 在 **share extension** 里是否行得通（iOS 上它可能是从
  UIApplication keyWindow 去 present；扩展里没有 keyWindow；常见做法是 `presentFromRect:inView:animated:completionHandler:`）
- extension 里 `UIPrintInteractionController.sharedPrintController` 能否正常用；extension 内存上限（~120MB）下大 PDF 会不会被杀
- 有没有用到 `UIApplication.sharedApplication`（扩展里用了会崩 / 警告）
- 弹不出面板时有没有兜底提示
有坑就改成稳妥写法（例如 presentFromRect:inView:），改到即使失败也有明确提示和退路。

### C.【P2】ShareExt 与主 App 选项互通
分享扩展读写 app group 的 `opt_sides` 等（1=双面）；确认跟主 App 的 `sidesSeg.selectedSegmentIndex` 对齐（0=单面 1=双面）。
不对齐就修。

### D.【P2】其它人性化 / 小 bug 自查
用户之前吐槽过并已修：看不到队列和取消、点远程打印动画闪到本地打印、切换不了打印选项、
出了一份黑白一份颜色、进度要看到当前第几页。
现在快速翻一遍 main.m / ShareExt.m / print_server.py，找还剩下的明显 bug / UX 小问题
（例如：失败提示不友好、状态残留、超时、重复点击重复提交、进度轮询没停、写完设置没同步等），只改有把握的。

## 5. 工作方式
- 先看代码 → 再查资料 → 再动手。
- 每完成一项：改代码 → `bash build/build.sh` → `python3 build/verify_app.py` → git commit。
- 最后写 `/home/user/Doubao/chats/38458571476107522/NIGHT_REPORT.md`：
  ```markdown
  # 夜间排查报告（2026-12-27）
  ## 改了什么（按 commit）
  ## 每个问题的根因 / 证据（引用了哪些资料 URL）
  ## 没改 / 改不了的原因
  ## 醒来后用户要做的（装新版 ipa、真机验证点）
  ```
# remote-print — 远程打印（iOS App + 源码）

自研的「远程打印」iPhone App：家里 Windows 电脑上跑 `print_server.py`，手机在局域网或外网把文字、PDF、图片、Word 直接发给爱普生 L4160 打印机（IPP 直打）。
支持「用其他应用打开 / 分享」直接唤起打印（Share Extension）和本地打印面板（LocalPrintExt）。
App 按 arm64 真机编译、ldid 假签名，通过 TrollStore（巨魔）安装，最低 iOS 14。

## 目录

| 路径 | 说明 |
| --- | --- |
| `dist/远程打印.ipa` | 打包好的 App（**v1.8.8 / build 19**，真机 arm64，用 TrollStore 安装） |
| `build/RemotePrint/main.m` | App 主程序源码（Objective-C，单文件为主） |
| `build/RemotePrint/ShareExt.m` | 「分享/用其他应用打开」扩展源码 |
| `build/RemotePrint/LocalPrintExt.m` | 本地打印扩展源码（系统打印面板） |
| `build/RemotePrint/*.plist` | 主程序与两个扩展的 Info.plist、ent.plist（签名权限） |
| `build/RemotePrint/AppIcon*.png`、`bg*.jpg` | 图标与界面背景图 |
| `build/build.sh` | 一键构建：zig cc 交叉编译 → ldid 签名 → 打包 ipa |
| `build/tools/ldid` | 签名工具 |
| `build/verify_app.py` | 构建产物校验（Mach-O 签名页、Info.plist 版本、ipa 完整性） |
| `build/server/print_server.py` | 家里电脑上的打印服务（Windows / Python） |
| `build/server/pwg_encode.c/.dll/.lib` | 打印加速组件（C 源码 + Windows dll，需和 print_server.py 放同一文件夹） |
| `build/server/使用说明.txt` | 使用说明（v1.8.2 版文档） |
| `docs/` | 开发过程中的审计与排查记录（AUDIT / REVIEW / NIGHT_REPORT 等） |

## 重新构建

`build/build.sh` 需要两个体积较大的工具（未入库，原项目中被 .gitignore 忽略）：

- `build/iPhoneOS16.5.sdk/` — iPhoneOS 16.5 SDK
- `build/zigpkg/ziglang/zig` — zig cc 交叉编译工具链

把它们放回 `build/` 下对应路径后执行：

```bash
bash build/build.sh      # 产物：build/远程打印.ipa
python3 build/verify_app.py
```

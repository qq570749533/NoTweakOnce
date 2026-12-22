# NoTweakOnce

长按主屏应用图标，本次启动不加载任何插件（一次性，下次启动自动恢复）。

## 兼容与打包口径

- Package：`com.notweakonce`；Name：长按无插件启动；版本：`1.0.2`；架构：`iphoneos-arm64e` 单切片；压缩：xz。
- 依赖：`firmware (>= 16.0)`、`mobilesubstrate`。
- 注入目标（Filter Bundles）：`com.apple.springboard`。

## 工作链路

1. 长按菜单追加「无插件启动」快捷项。
2. 点击后挂内存标记并结束旧进程；标记带 TTL（最长存活 45s，防止点了没启动一直挂着），注入后延迟 20s 释放，覆盖 bootstrap / create 两条进程创建路径。
3. 进程创建时 hook `FBProcessManager`，往命中应用的启动环境注入 `_MSSafeMode` / `_SafeMode`，注入器识别后跳过全部插件；标记释放后下次启动自动恢复正常加载。

## 工程结构

```
Sources/NoTweakOnce.m            # 长按菜单挂钩 + 内存标记 + 启动环境注入
layout/DEBIAN/control            # 包元数据
layout/.../NoTweakOnce.plist     # MS 注入过滤（SpringBoard）
Makefile                         # theos 工程（Foundation + BackBoardServices，root 库）
```

## 本地编译（需 macOS / Xcode 或完整 theos 工具链）

```bash
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide THEOS_PLATFORM_DEB_COMPRESSION_TYPE=xz
```

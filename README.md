# Aster

Mac 上的灵动岛。

- **MacBook（有镜头）**：信息从镜头两边长出来，左边是天气，右边是下一件日程。
- **Mac mini 和外接屏（没有镜头）**：菜单栏正中间的一颗小胶囊。

点开后有时间、天气、月历、待办、电脑状态和计时；Mira 可以帮忙排日程（用你自己的 AI Key）；Claude Code 和 DeepSeek Harness 在这台 Mac 上跑任务时会亮灯，显示进度、待确认和完成。

需要 macOS 14 或更新版本，支持 Apple 芯片和 Intel。用法见「使用说明.txt」，每个版本改了什么见「改动说明.md」。

## 自己编译

1. 装好 Xcode 命令行工具：在终端输入 `xcode-select --install`。
2. 双击「安装 Aster.command」。它会编译、装进「应用程序」，并在桌面做一个安装包。

从 GitHub 下载的 ZIP 双击会被系统拦下，用 `git clone` 下载就不会。

## 文件夹

| 位置 | 内容 |
|---|---|
| `source/AsterApp.swift` | 应用本体：窗口、菜单栏、日历、天气、AI 接口、亮灯开关 |
| `source/灵犀-灵动岛.html` | 界面 |
| `source/集成/` | Claude Code 和 DeepSeek Harness 的亮灯插件 |
| `build/` | 版本号和界面用到的图片 |
| `design/` | 图标、动画和早期设计稿 |

改版本号在 `build/Info.plist`。

## 注意

AI Key 只存在每台电脑自己的钥匙串里，代码里没有，也不要写进来。

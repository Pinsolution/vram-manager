# VRAM Manager · 显存管家

<p align="center"><img src="vram-manager.png" width="128" alt="VRAM Manager icon"></p>

一个面向 **8GB 显存党** 的 Windows 原生显存可视化与释放工具（纯 PowerShell + WPF，零依赖）。
最初为「明日方舟：终末地 + MaaEnd / MAA 自动化挂机」场景设计，也适用于任何想看清"谁吃了我的显存"的场景。

## 功能

- **直观可视化**：顶部环形饼图 + 分段显存条 + 表格行内占比条
- **按进程统计专用显存**：基于 Windows GPU 性能计数器 + DXGI 显卡枚举（区分独显 / 核显）
- **智能合并同名进程**（可展开单个 PID），支持过滤搜索
- **一键设置 Windows GPU 偏好**：把浏览器、QQ、微信、网易云等 2D 常驻软件卸载到核显，给游戏腾显存
- **一键重启助手清模型**：重启 MaaEnd / MAA 释放约 2GB+ DirectML 模型显存，且保留定时任务
- **后台异步采集**：界面不卡顿，刷新保留滚动位置
- **单实例运行**：重复双击不会多开，而是唤醒已有窗口
- **系统托盘常驻** + 一键管理员提权

## 使用

1. 下载本仓库并解压（推荐放在 `MaaEnd` 安装目录下的 `vram-manager` 子文件夹，"重启助手"功能可自动找到 `MaaEnd.exe`）。
2. 双击 `启动显存管家.vbs`（隐藏启动，全程不闪黑窗）。
3. 关闭窗口会缩到托盘，双击托盘图标唤醒，右键可退出。

## 安全说明

- 纯文本开源脚本，无二进制、无混淆；
- 只读取性能计数器 / `nvidia-smi`，GPU 偏好写入的是 Windows 官方的 `HKCU\Software\Microsoft\DirectX\UserGpuPreferences`；
- 内置系统关键进程保护名单（`dwm` / `csrss` / `explorer` 等永不处理）。

## License

[MIT](./LICENSE)

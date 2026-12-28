# 方案 B · WinGuard 任务栏延迟

适用于 Windows 11 x64 主屏横向任务栏。绿点表示 Google 探测成功，黄点表示达到 `config.json` 的 `highLatencyMs`，红点「离线」表示本次探测失败。文字随系统深浅色和任务栏 DPI 调整，默认左键点击即可打开本机 Web 看板（可在设置中关闭「点击打开本地 Web 看板」以恢复鼠标穿透）。

## 安装

1. 若旧监控正在运行，先从托盘退出。双击**当前仓库**的 `启动监控.vbs`，保留根目录的 `taskbar-status.ps1`。悬浮卡片可以照常使用。
2. 复制 [Mod 源码](winguard-taskbar-net.wh.cpp) 全文，或在仓库根目录执行下方命令。辅助脚本只会覆盖剪贴板。

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\windhawk\copy-mod.ps1
   ```

3. 在 Windhawk 新建本地 Mod，替换全部模板代码，编译并启用。保留已有 ZenDesktop 插件。要移除任务栏显示，禁用本 Mod 即可。

## 调试

- 默认在系统托盘左侧，每秒读取一次。若与应用图标重叠，在 Mod 设置中切换位置、调整间距或字号。会自动避开同侧可见的 ZenDesktop 歌词窗口，不为其他任务栏图标预留空间。
- 无显示时，先在 PowerShell 查看快照。若不存在或时间不变，检查是否启动了当前版本。再检查 Windhawk 调试日志中是否有 `Attached to Shell_TrayWnd`。

  ```powershell
  Get-Content "$env:LOCALAPPDATA\WinGuardMonitor\taskbar_status.json" -Raw | ConvertFrom-Json
  ```

- `updatedAtMs` 和 `expiresAtMs` 是 UTC Unix 毫秒。超时设置为 0 时按文件过期时间隐藏，默认配置下为 10 秒，设为 1–300 秒可覆盖。退出监控后等待超时，再启动即可验证隐藏和恢复。缺失或损坏的快照会直接隐藏。
- 新增桥接仅在本机读写。快照保留延迟、连通状态、直连或代理、国家代码和 IP 类型，不含完整 IP、代理地址及密钥。Mod 不联网，原监控的网络探测照常运行。

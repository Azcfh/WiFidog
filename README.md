# WiFi Dog · Wi-Fi 自动切换

Windows 小工具：Wi-Fi 断了、网卡被禁用或无线电被关掉时，自动把它打开并切回你指定的网络。
附带系统托盘、单实例、开机自启和定时休眠/关机/唤醒。

> 只在你指定的 Wi-Fi 之间切换，不会去连陌生网络；网络正常时完全不碰连接。

## 功能

- **断网看门狗**：定时检测联网状态，没网时自动重连 / 切换
- **Wi-Fi 白名单**：只在你填写的目标网络之间切换，按顺序作为优先级
- **自动打开 Wi-Fi**：网卡被禁用、无线电关闭时尝试恢复（需要管理员权限）
- **托盘常驻**：右键菜单启停监控、打开面板、退出
- **单实例**：双击多少次都只有一个面板，第二次启动会把已有窗口叫到前台
- **定时开关机**：每天定时休眠/关机，定时从休眠/睡眠唤醒
- **配置跟随目录**：整个文件夹可以随意移动，配置和日志生成在脚本旁边

## 系统要求

- Windows 10 / 11
- Windows PowerShell 5.1（系统自带，无需安装）
- 目标 Wi-Fi 已经在系统里保存过配置文件（含密码）
- 管理员权限用于：开机自启、启用被禁用的网卡、开关无线电、修改电源计划
- 面板默认以普通权限启动；需要上面这些功能时，点面板里的「提权运行」再启动监控

## 快速开始

1. 下载仓库（Code → Download ZIP）或 `git clone`
2. 双击 `WiFi-Auto.bat`，打开控制面板
3. 在「目标 Wi-Fi」里填写网络名称，每行一个，顺序就是优先级
4. 点「保存设置」，再点「启动监控」
5. 需要登录后自动运行，勾选「开机自动启动」

也可以把 `wifi-auto.config.example.json` 复制为 `wifi-auto.config.json` 直接改。

> Wi-Fi 名称区分大小写，必须和系统里保存的配置文件名称完全一致。

## 安装器（EXE）

不想手动解压、没装 Git 的话，用安装器：

1. 从 GitHub Releases 下载 `WiFiDogSetup.exe`
2. 双击，选安装目录（默认 `%LOCALAPPDATA%\WiFiDog`）
3. 可勾选「创建桌面快捷方式」和「安装后启动」
4. 点「安装 / 更新」

安装器会下载仓库 `main` 分支的 ZIP（失败会再试 `master`），解压后把文件复制到安装目录。
再次运行就是更新，会保留 `wifi-auto.config.json` 和日志，不会覆盖你的 Wi-Fi 设置。

- 安装器源码：`installer/WiFiDogSetup.cs`
- 本地构建：`powershell -ExecutionPolicy Bypass -File .\installer\build.ps1`
- 构建产物：`dist/WiFiDogSetup.exe`（已在 `.gitignore` 中，请作为 Release 附件上传）
- 未签名 EXE 首次运行会被 SmartScreen 拦截，选择「更多信息 → 仍要运行」
- EXE 里写死了仓库地址 `Azcfh/WiFidog`，换仓库要同步改源码里的 URL

## 面板说明

| 区域 | 作用 |
|---|---|
| 当前状态 | 网卡、无线电、当前 SSID、联网状态、附近可见的目标网络 |
| 检查间隔 | 5 – 3600 秒；断网时实际重试间隔不会低于 60 秒 |
| 目标 Wi-Fi | 每行一个，顺序即切换优先级；留空时监控不会做任何切换 |
| 开机自动启动 | 创建计划任务 `WiFiAutoFixer`，登录后隐藏运行 |
| 启动 / 停止监控 | 立即启停后台监控进程 |
| 关闭面板时停止监控 | 勾选：点 X 停监控并退出；不勾：点 X 缩到托盘继续跑 |
| 定时开关机 | 每天定时休眠/关机、定时唤醒，见下节 |

保存设置后，运行中的监控会在下一轮自动读取新间隔和目标列表，不需要重启。

## 托盘

- 双击图标：打开/恢复面板
- 右键菜单：打开面板 / 启动监控 / 停止监控 / 退出
- 新图标可能被 Windows 收进 `^` 里，可在「设置 → 个性化 → 任务栏 → 其他系统托盘图标」中固定

## 定时开关机

- **每天关机**：可选「休眠（推荐，可唤醒）」或「彻底关机」
- **每天唤醒**：从休眠/睡眠唤醒，到点由 Windows 唤醒定时器触发
- 关机任务带 60 秒倒计时，期间可以点「取消待执行关机」

**彻底关机的限制**：Windows 的唤醒定时器只能从休眠/睡眠唤醒，彻底关机（S5）之后
Windows 叫不醒机器。想在 S5 后定时开机，只能靠：

1. BIOS 的 RTC 定时开机（`RTC Alarm` / `Wake on RTC` / `Resume by RTC`）
2. 有线网络唤醒（WoL，需要另一台常开设备定时发魔术包，BIOS 允许 S5 唤醒）
3. 智能插座 + BIOS 的「来电自启」

笔记本的 BIOS 不一定提供这些选项，所以默认推荐休眠方案。

## 命令行

```powershell
# 只读诊断，不切换，不需要管理员
powershell -ExecutionPolicy Bypass -File .\wifi-auto.ps1 -Diagnose

# 一次性检查并修复（等价于面板启动监控跑一轮）
powershell -ExecutionPolicy Bypass -Command "$env:WIFI_AUTO_LAUNCHER='1'; & '.\wifi-auto.ps1' -Once -ShowState"

# 控制台手动选网（需要先设置启动标记）
powershell -ExecutionPolicy Bypass -Command "$env:WIFI_AUTO_LAUNCHER='1'; & '.\wifi-auto.ps1' -Ask"
```

`wifi-auto.ps1` 有启动校验：只有 `WiFi-Auto.bat`/面板启动，或带 `-Autostart`（计划任务用）
时才进入自动切换；直接运行会打印提示退出。`-Diagnose` 不受限制。

## 文件

| 文件 | 作用 |
|---|---|
| `WiFi-Auto.bat` | 唯一入口，双击打开控制面板 |
| `WiFi-Auto-GUI.ps1` | 控制面板（WinForms） |
| `wifi-auto.ps1` | 后台监控脚本 |
| `wifi-auto.config.example.json` | 配置文件示例 |
| `wifi-auto.config.json` | 本机实际配置（**不要提交到 Git**） |
| `wifi-auto.log` | 运行日志（自动生成，超过 2MB 转存 `.old`） |
| `installer/` | 安装器源码与编译脚本 |
| `dist/WiFiDogSetup.exe` | 编译出的安装器（不进 Git，作为 Release 附件） |

## 配置文件

`wifi-auto.config.json` 由面板保存，字段：

```json
{
    "intervalSeconds": 20,
    "networks": ["YourWiFi-1", "YourWiFi-2"],
    "powerOffEnabled": false,
    "powerOffTime": "23:00",
    "powerOffMode": "hibernate",
    "powerOnEnabled": false,
    "powerOnTime": "08:00"
}
```

- `networks` 顺序即优先级，留空则监控不做切换
- `powerOffMode`：`hibernate`（休眠）或 `shutdown`（彻底关机）

## 安全与隐私

- 不读取、不保存、不上传 Wi-Fi 密码；连接使用 Windows 已保存的配置文件
- 不包含任何遥测或网络上传；联网检测只做 TCP 连通性测试
- 会创建计划任务并可能以管理员运行，请自行审查源码后再使用
- 未签名的 `.bat` 首次运行可能被 SmartScreen 拦截，选择「仍要运行」即可

## 已知限制

- 彻底关机（S5）后无法用软件唤醒，见上文三种硬件方案
- WPA2-企业网络依赖系统里已保存的凭据，凭据过期会连接失败并记日志
- 部分无线网卡驱动不支持软件开关无线电，只能启用网卡
- 面板是 WinForms，缩放比例特别高时可能需要调整窗口大小

## 开发与发布

```bash
cd wifi-dog          # 进入项目目录
git init
git add .
git status          # 确认 wifi-auto.config.json / wifi-auto.log 没有被加入
git commit -m "Initial commit"

# 已安装 GitHub CLI 的话
gh repo create wifi-dog --public --source . --remote origin --push
```

构建并发布安装器：

```bash
powershell -ExecutionPolicy Bypass -File .\installer\build.ps1
gh release create v1.0.1 .\dist\WiFiDogSetup.exe --title "v1.0.1" --notes "WiFi Dog installer"
```

也可以让 GitHub Actions 自动完成。推一个 `v*` tag 即可：

```bash
git tag v1.0.1
git push origin v1.0.1
```

工作流在 `.github/workflows/release.yml`：在 Windows runner 上编译
`dist/WiFiDogSetup.exe`，然后自动创建 Release 并上传。手动在 Actions 页面点
`Run workflow` 只构建不发布。

或者先在 GitHub 网页建空仓库，再：

```bash
git remote add origin https://github.com/<你的用户名>/wifi-dog.git
git branch -M main
git push -u origin main
```

`.gitignore` 已经排除本机配置和日志，`.gitattributes` 保证 `.bat` 以 CRLF 检出，
避免 cmd 解析出错。

## License

GPL-3.0-or-later。Copyright (C) 2026 Azcfh。完整文本见 [LICENSE](LICENSE)。

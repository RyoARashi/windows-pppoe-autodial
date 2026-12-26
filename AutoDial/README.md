# Windows 宽带自动拨号脚本

这是一个不需要第三方软件的 Windows PPPoE 自动拨号工具。登录 Windows 后，轻量守护程序会检查宽带连接；连接可用时保持静默，断线后自动重拨。

## 轻量模式

当前版本不再让 PowerShell 常驻后台。安装时会使用 Windows 自带的 .NET Framework 编译器，把 `AutoDialDaemon.cs` 编译成约 20 KB 的 `AutoDialDaemon.exe`。计划任务直接运行这个小程序，只有在真正需要拨号时才短暂调用系统 `rasdial.exe`。

默认资源策略：

- 登录后约 2 秒开始首次检查，不再固定等待 10 秒。
- 在线状态按 3、6、12、24、30 秒逐步降低检查频率；长期在线时每分钟只唤醒 2 次。
- 拨号失败后按 5、10、20、40、80、160、300 秒退避。
- 账号密码错误等持续性失败直接等待 300 秒，避免反复尝试。
- 正常在线和等待期间不写日志，只在启动、在线、断线、拨号结果变化时记录。
- 计划任务优先级设为低于正常值，不抢占前台程序资源。

测试环境中，守护进程的私有内存约 19 MB、工作集约 25 MB，8 秒内的 CPU 时间约 0.06 秒，其中大部分是一次性的启动开销。具体数值会随 Windows 和 .NET Framework 版本变化。

## 新安装

先确认“设置 > 网络和 Internet”中已有 Windows 宽带（PPPoE）连接，然后双击 `Install.cmd`。安装程序会：

1. 请求管理员权限并列出系统已有的拨号连接。
2. 提示选择连接、输入宽带账号和两次密码。
3. 使用当前 Windows 用户的 DPAPI 密钥加密密码，保存为 `password.dpapi`。
4. 编译轻量守护程序，创建 `AutoDialPPPoE` 计划任务并立即启动。

重启电脑后仍需登录 Windows，脚本会在登录后自动开始工作。

也可以在 PowerShell 中运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoDial.ps1
```

## 从旧版升级

如果已经安装过旧版，直接双击 `Update.cmd`。升级过程会：

- 保留原宽带连接、账号和已加密密码，不需要重新输入凭据。
- 停止旧的 PowerShell 常驻进程。
- 编译并启用轻量守护程序。
- 把旧版默认时序升级为新的快速启动、自适应低负载时序。

以后再次运行 `Update.cmd` 时，会保留已经设置的 v2 时序参数。也可以运行下面的等效命令：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoDial.ps1 -PreserveCredentials
```

## 日常检查

查看计划任务状态：

```powershell
Get-ScheduledTask -TaskName AutoDialPPPoE | Get-ScheduledTaskInfo
```

查看守护进程：

```powershell
Get-Process AutoDialDaemon -ErrorAction SilentlyContinue
```

停止计划任务后，可手动检查或拨号一次：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Start-AutoDial.ps1 -Once
```

日志位于 `autodial.log`，超过 1 MB 后轮换为 `autodial.log.old`。

## 配置

`config.json` 由安装程序生成。修改后可在“任务计划程序”中重启 `AutoDialPPPoE`，或重新运行 `Update.cmd`：

| 参数 | 默认值 | 说明 |
| --- | ---: | --- |
| `startupDelaySeconds` | 2 | 登录后等待多少秒再开始首次检查 |
| `checkIntervalSeconds` | 3 | 刚上线或刚启动时的检查间隔 |
| `maxCheckIntervalSeconds` | 30 | 长期在线时的最大检查间隔 |
| `dialTimeoutSeconds` | 45 | 单次拨号超时时间 |
| `retryDelaySeconds` | 5 | 第一次失败后的等待时间 |
| `maxRetryDelaySeconds` | 300 | 连续失败时的最大等待时间 |
| `logMaxBytes` | 1048576 | 日志轮换阈值 |

## 卸载

双击 `Uninstall.cmd`，或者运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Uninstall-AutoDial.ps1
```

卸载会删除计划任务和编译出的 `AutoDialDaemon.exe`，并删除脚本生成的配置、加密密码、PID 文件和日志；源代码不会删除。

## 安全说明

密码只以加密形式落盘，并绑定到安装时的 Windows 用户；更换用户或电脑后需要重新安装。拨号时程序调用 Windows 自带的 `rasdial.exe`，因此该子进程在运行期间会从命令行接收密码，系统管理员或其他高权限程序可能在这段时间看到该参数。普通家庭电脑使用通常没有问题；如果需要严格防止本机管理员取得密码，应由路由器负责拨号。

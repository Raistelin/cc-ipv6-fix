# 证据 01 — IPv6 回环被拒绝，且可随代理服务启停复现

本文是"根因不是控制台，而是系统层拒绝 IPv6 回环连接"这一结论的原始依据。

所有测试在同一台机器、同一个系统会话中完成，未重启。

---

## 1. 地址族分别测试

用裸 TCP socket 直连 `13688`，不做任何 MQTT 协议交互，只看能不能建立连接。

### IPv4

```powershell
$s = New-Object Net.Sockets.Socket([Net.Sockets.AddressFamily]::InterNetwork,
                                   [Net.Sockets.SocketType]::Stream,
                                   [Net.Sockets.ProtocolType]::Tcp)
$s.Connect([Net.IPAddress]::Loopback, 13688)
$s.Connected
```

```
True
```

### IPv6

```powershell
$s = New-Object Net.Sockets.Socket([Net.Sockets.AddressFamily]::InterNetworkV6,
                                   [Net.Sockets.SocketType]::Stream,
                                   [Net.Sockets.ProtocolType]::Tcp)
$s.Connect([Net.IPAddress]::IPv6Loopback, 13688)
```

```
Exception calling "Connect" with "1" argument(s):
"An attempt was made to access a socket in a way forbidden by its access permissions [::1]:13688"
```

`WSAEACCES` / `WinError 10013`。

注意错误措辞：**forbidden by its access permissions**。这不是连接被拒（`WSAECONNREFUSED` / 10061），也不是超时。端口是开着的，`Get-NetTCPConnection` 能看到 `[::]:13688` 处于 Listen，只是这个连接动作被策略挡下来了。

---

## 2. 关键对照实验：启停代理服务

同一条命令，只改变 `clash_verge_service` 的运行状态。

```powershell
# A. 服务运行中
Get-Service clash_verge_service | Select-Object Status
# Status: Running
Test-IPv6Loopback          # → 拒绝（WSAEACCES 10013）

# B. 停止服务
Stop-Service clash_verge_service -Force
Test-IPv6Loopback          # → 连接成功

# C. 再启动服务
Start-Service clash_verge_service
Test-IPv6Loopback          # → 拒绝（WSAEACCES 10013）
```

| 步骤 | 服务状态 | `::1:13688` |
|---|---|---|
| A | Running | 拒绝 10013 |
| B | Stopped | **连接成功** |
| C | Running | 拒绝 10013 |

三次全部可复现，方向随服务状态翻转。

---

## 3. 为什么先前误判为"与代理无关"

第一轮测试用的是杀进程的方式：

```powershell
Stop-Process -Name clash-verge -Force
```

结果是 `::1` 连接**仍然失败**，于是得出了"与 Clash 无关"的错误结论。

原因：`clash_verge_service` 是 Windows 服务，由 SCM 托管，`Stop-Process` 杀掉它之后 SCM 会立刻把它拉起来。看上去进程没了，实际过滤规则还在。

只有 `Stop-Service` 才会真正让它退出。

**这一步的判断错误代价很高** —— 它把排查方向推向了"控制台自身"和"Windows 网络栈配置"，绕了很久才回来重新测试代理。

---

## 4. 已逐项排除的非原因

每一项都单独测过，全部不成立：

| 假设 | 测试方法 | 结果 |
|---|---|---|
| Windows 防火墙拦截 | 三个 profile 全部关闭后重测 | 仍拒绝 → 排除 |
| IPv6 全局禁用策略 | 查 `DisabledComponents` 注册表值 | 未设置 → 排除 |
| 端口被系统保留 | 查 `netsh int ipv4 show excludedportrange` | 保留段为 5357 / 13508 / 50000-50059，不含 13688 → 排除 |
| 端口转发冲突 | `netsh interface portproxy show all` | 空 → 排除 |
| 代理主机名映射 | 往 hosts 追加 `127.0.0.1 localhost` | `GetHostAddresses('localhost')` 仍返回 `::1, 127.0.0.1` → 无效 |
| 会话隔离 | 手动在 Session 1 前台启动 GCUService | 同样 `Connect Fail !` → 排除 |
| broker 认证逻辑 | 手工构造 CONNECT 包 | 收到 `CONNACK 20 02 00 00` → 通过，排除 |
| 核显被禁用 | BIOS 中开启核显后重测 | 现象不变 → 排除 |
| ACPI WMI 类缺失 | 枚举 `root\WMI` 相关类 | 正常 → 排除 |

hosts 那条特别值得一提：Windows 会优先采用 `prefixpolicies` 里的地址族优先级，而不是 hosts 文件的登记顺序。本机 `::1/128` 的 precedence 是 50，属于最高档，所以无论 hosts 怎么写，`localhost` 的第一个候选地址仍然是 `::1`。

---

## 5. 由此推出的修复方向

既然：

- 故障点在"连 `::1` 被拒绝"
- 故障不在控制台的任何配置里
- 而控制台连接时用的字面量是 `localhost`

那么最直接的修法就是**让控制台不走 `localhost` 这个名字**，直接连 `127.0.0.1`。

这正是 [patch-gcuservice.ps1](../scripts/patch-gcuservice.ps1) 做的事，细节见 [04-il-notes.md](04-il-notes.md)。

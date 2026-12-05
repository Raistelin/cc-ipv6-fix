# 机械革命电竞控制台 · 系统信息空白 / 无限转圈 / GCUService 循环崩溃

> **根因：`GCUService.exe` 硬编码 `localhost`，Windows 优先解析为 IPv6 `::1`，而 TUN 类代理服务在该地址族上拒绝连接 → 服务每 5~8 秒自杀重启 → 前端拿不到任何硬件数据。**

本仓库记录一次完整的故障定位过程，包含可复现的对照实验、二进制补丁和验证脚本。适用于控制台本体完好、但"系统信息"「系统监控」全空（CPU / 风扇 / 内存显示 0）的情况。

> **不想读原理、只想修好？** 下载 [v1.0.0 发布包](https://github.com/Raistelin/cc-ipv6-fix/releases/latest)，解压后看 `START-HERE.txt`，三步搞定。出问题可以一键还原。

---

## 1. 症状

| 现象 | 说明 |
|---|---|
| 控制台打开后长时间转圈，或只显示静态菜单 | 前端 UWP 能启动，但拿不到数据 |
| 「设备信息 → 系统监控」里 CPU 使用率 0%、温度 0°C、风扇转速 0 | 实时数据通道断 |
| 「系统信息」页面项目名在，数值全空 | 同上 |
| 任务管理器里 `GCUService.exe` 反复出现又消失 | 存活 5~8 秒，退出后由 `GCUBridge` 再次拉起 |
| 重装控制台 / 换版本 / 重启电脑 / 重装显卡驱动 | **全部无效** |

---

## 2. 环境

```
机型      MECHREVO Yaoshi16Pro Series (GM6IX7B)
CPU       Intel Core i7-14650HX
GPU       NVIDIA RTX 4070 Laptop + Intel UHD Graphics
系统      Windows 11 (build 26300)
控制台    5.17.51.19  (UWP ControlCenter3 + UniwillService)
GCUService 1.0.2.70  (7,083,256 bytes)
代理      Clash Verge Rev, TUN 模式开启
```

> 版本号很关键。不同控制台版本二进制不同，补丁偏移必须按实际文件计算，脚本已做成自动定位。

---

## 3. 架构（逆向结论）

```
ControlCenter3 (UWP 前端)  ──┐
                             ├── MQTT over TCP 13688 ──┐
SystrayComponent (托盘)  ────┤                         │
                             │                         ▼
GCUService.exe ──────────────┘              GCUBridge.exe
   (M2Mqtt 4.3.0.0 客户端)                   (MQTTnet 2.8.5 broker)
   Session 1, 由 GCUBridge 拉起                LocalSystem 服务
```

- `GCUBridge` 是 **MQTT broker**，监听 `0.0.0.0:13688` 与 `[::]:13688`
- `GCUService` 是 **数据采集端**，采集 CPU / 风扇 / 内存 / 电池并经 MQTT 上报
- 两者都靠 `GCUBridge` 服务管理生命周期

### 认证凭据（硬编码，供排查用）

`GCUService` 使用单实例凭据：

```
clientId  MyControlCenter
username  MyControlCenterUser
password  MyControlCenterPwd888881772688
```

其他前缀遵循 `{prefix}_{i}` / `{prefix}_User_{i}` / `{prefix}_Pwd888881772688_{i}` 规则：
`UWPClient` `MyTray` `MyKeyboard` `PluginClient` `MyTPDetector` `MyDynamicDesktop` `OcTool` `OcScanner` `OpenCL`

---

## 4. 定位过程

### 4.1 反编译：连接地址写死为 `localhost`

`MqttClientCtrl::SetClient()` 的 IL：

```csharp
SetClient("MyControlCenter", "MyControlCenterUser", "MyControlCenterPwd888881772688");
// 内部：
ldstr   localhost
ldc.i4  13688
call    MqttClient::.ctor(string, int, bool, ...)
...
try   { client.Connect(clientId, user, pwd, true, 10000); }
catch { Console.WriteLine("Connect Fail !"); ClientConnection.Invoke("Disconnection"); }
```

### 4.2 抓 stdout：连接失败

手动前台启动 `GCUService.exe`，捕获标准输出：

```
clinet subscribed 1
Connect Fail !
System monitor error System.NullReferenceException ...
   在 MyControlCenter.MySystemManager.StopCPUGPUConbineONOFFTimers()
```

`Connect Fail !` 后 `StartMainWork()` 永不执行 → 无数据采集 → 前端空白。

### 4.3 关键对照实验：IPv6 回环被拒绝

用原始 MQTT CONNECT 包分别打两个地址族：

| 目标 | 结果 |
|---|---|
| `127.0.0.1:13688` | `CONNACK 20 02 00 00` ✅ 认证通过 |
| `::1:13688` | **WSAEACCES 10013 — 拒绝访问** ❌ |

而 `localhost` 在本机的解析顺序是：

```
[Net.Dns]::GetHostAddresses('localhost')
InterNetworkV6  ::1          ← 第一个
InterNetwork    127.0.0.1
```

M2Mqtt 只取第一个地址，于是每次都撞死在 `::1` 上。

### 4.4 为什么是 TUN 代理

停止代理服务后立刻恢复：

| 操作 | `::1:13688` |
|---|---|
| `clash_verge_service` 运行中 | 拒绝（WSAEACCES 10013） |
| `Stop-Service clash_verge_service` | **连接成功** |
| 再 `Start-Service` | 又拒绝 |

**三次可复现。**

拦截发生在 `clash_verge_service`（SYSTEM 权限常驻服务）维护的系统级网络过滤器里，**不在 TUN 的配置层**。详见 §7。

---

## 5. 修复

把 `GCUService.exe` 里 3 处 `localhost` 常量原地替换为等长的 `127.0.0.1`。

- 二者 ASCII 长度都是 9 字节，UTF-16 编码都是 18 字节
- `.NET` 的 `ldstr` 操作数存放在 `#US` 堆，UTF-16 编码
- **等长替换不改变任何元数据偏移，不破坏 PE 结构**

```
修补前  6C 00 6F 00 63 00 61 00 6C 00 68 00 6F 00 73 00 74 00   "localhost"
修补后  31 00 32 00 37 00 2E 00 30 00 2E 00 30 00 2E 00 31 00   "127.0.0.1"
```

### 用法

```powershell
# 打补丁（自动备份 + 校验 + 重启服务）
.\scripts\patch-gcuservice.ps1

# 还原
.\scripts\patch-gcuservice.ps1 -Restore

# 只检查不修改
.\scripts\patch-gcuservice.ps1 -DryRun
```

### 验证

```powershell
.\scripts\diagnose.ps1
```

期望输出：

```
GCUService 存活 > 60s           (修复前 5~8s 必退)
TCP 127.0.0.1:13688 Established
System/CpuInfo     {"CpuUsage":"12","CpuTemperature":"58"}
System/FanInfo     {"CpuFanDuty":30,"GpuFanDuty":30,"CpuFanRpm":1773,"GpuFanRpm":1837}
System/MemoryInfo  {"TotalMemory":31.7,"TotalUsingMemory":13.1,"MemoryUsage":41}
```

> 界面里 CPU 使用率短暂显示 0 属正常（系统 Idle），温度与风扇转速才是关键判据。

---

## 5.1 排查时的两个坑

这两个坑会让人误判"服务又崩了"，实际只是测试手法的问题：

**① 不要用 `MyControlCenter` 凭据做连通性测试**

`MyControlCenter` 是 `GCUService` 自己的 clientId。broker 在同一 clientId 上有新连接时会踢掉旧连接，所以用它建测试连接 = 把真正在跑的数据采集服务踢下线，接着就会看到"服务又循环重启了"。

测试请用空闲前缀，例如 `UWPClient_15` / `MyTray_15`。本仓库脚本已避开这一点。

**② 遥测不是主动推送的，要先请求**

连上 broker 收到的那批 `Keyboard/Status`、`Fan/Control`、`Customize/SupportInfo` 只是连接时的状态回放。真正的实时数据必须由前端（或脚本）向 `System/Control` 发布：

```json
{"Action":"System_ON"}
```

之后 `System/CpuInfo`（约 1.5 秒一条）、`System/FanInfo`、`System/MemoryInfo` 才会开始流。不请求就只会看到静态 topic，容易误判成"服务没工作"。

---

## 6. 为什么重装没用

因为**故障不在控制台里**。控制台只是"受害者"——它按设计连 `localhost`，是系统层把 IPv6 回环那条路堵了。

重装控制台、换 5.17.x 任意版本、重装显卡/芯片组驱动、重置 ACPI WMI 类、开关核显、重装系统，都不会改变 `clash_verge_service` 的行为。

同理，网上大量"控制台转圈 → 卸载重装"的教程对这类故障天然无效——**症状相同，成因不同**。

---

## 6.1 换版本前必读：5.17.51.48 是空壳构建

网上教程最常推荐的两条是"重装"和"换个新版本"。**后者在 5.17.51.48 上会把人坑得更深。**

| | 5.17.51.19 | 5.17.51.48 |
|---|---|---|
| `GCUService.exe` | 7,083,256 B | 14,509,616 B |
| 核心方法体 | 完整 | **被替换为 `throw new Exception("Runtime exception")`** |

体积翻倍、能力归零。`MySystemManager`、`MyFanManager` 等核心类的方法体整段被替换成抛异常，一调用就崩，崩了又被拉起来 —— 表面症状和本文描述的问题一模一样，成因完全不同。

详见 [docs/03-shell-build-48.md](docs/03-shell-build-48.md)。

---

## 6.2 证据与深入文档

结论都附了原始依据，可以自己核对：

| 文档 | 内容 |
|---|---|
| [docs/01-repro-wsaeacces.md](docs/01-repro-wsaeacces.md) | WSAEACCES 10013 的双栈测试、启停代理服务的三次对照实验、九项已排除假设 |
| [docs/02-mqtt-protocol.md](docs/02-mqtt-protocol.md) | clientId 规则、连接时序、完整 topic 清单与周期、实测输出 |
| [docs/03-shell-build-48.md](docs/03-shell-build-48.md) | 48 版空壳构建的二进制对比与桩方法特征 |
| [docs/04-il-notes.md](docs/04-il-notes.md) | `#US` 堆 UTF-16 编码原理、三个命中偏移、为什么等长替换安全、相关 IL 片段 |

---

## 7. 代理侧能不能配法规避

**不能。** 以下全部实测无效：

| 配置项 | 结果 |
|---|---|
| `tun.strict-route: false` 关闭严格路由 | 仍拒绝 |
| `tun.route-exclude-address: [::1/128, 127.0.0.1/32]` | 仍拒绝 |
| `tun.stack: system`（替代默认的 gvisor） | 仍拒绝 |
| `tun.auto-route: false` | 仍拒绝 |
| 完整删除 `tun:` 段 | 仍拒绝（TUN 网卡依旧 Up） |
| **`Stop-Service clash_verge_service`** | **有效** |

原因：过滤器由服务自身维护，与内核配置解耦。而停服务等于代理内核也停（`verge-mihomo` 是它的子进程），不实用。

### 可行的替代方案

**方案 A（推荐）** — 打本仓库的补丁，代理保持原样。控制台走 IPv4，与 TUN 井水不犯河水。

**方案 B** — 改走系统代理：

1. 关闭 TUN 模式，开启系统代理
2. `services.msc` → `Clash Verge Service` → 启动类型改为「手动」→ 停止
3. 重启验证

代价：TUN 功能不可用；UWP 应用走系统代理需要额外做回环豁免（`CheckNetIsolation LoopbackExempt`）。

---

## 8. 同类线索

- [clash-verge-rev Discussion #3575 — tun 模式，localhost 无法解析成 127.0.0.1](https://github.com/clash-verge-rev/clash-verge-rev/discussions/3575)
- [OpenRevo — 机械革命控制中心协议研究](https://github.com/Qrzzzz/OpenRevo)（确认 `GCUBridge` = MQTT broker:13688，42 个主题常量）
- 大量"控制台转圈"的中文教程，均止步于重装

---

## 9. 已知边界

- 补丁针对 **5.17.51.19**（`GCUService.exe` = 7,083,256 bytes）验证。其他版本脚本会按实际文件搜索，命中数不符时中止。
- 控制台**升级/重装会覆盖补丁**，需重新执行。
- 若日后更换代理软件或升级代理内核，该问题可能自行消失，届时可还原。
- `5.17.51.48` 版本的 `GCUService.exe`（14,509,616 bytes）是**空壳构建**，该版本不可用，详见 [6.1](#61-换版本前必读5175148-是空壳构建)。

---

## 10. 许可

MIT

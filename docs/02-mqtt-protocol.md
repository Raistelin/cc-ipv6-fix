# 证据 02 — MQTT 协议细节与实测数据

从二进制里读出来的协议常量，加上实际抓到的报文，用于让别人不必再逆向一遍。

---

## 1. 连接参数

`GCUService` 通过 `M2Mqtt 4.3.0.0` 连 broker，参数硬编码。

### 单实例凭据

```
clientId   MyControlCenter
username   MyControlCenterUser
password   MyControlCenterPwd888881772688
```

### 多实例前缀

`ClientManager` 的类型接收 `(prefix, count)`，内部按模板生成第 `i` 个身份：

```
clientId  {prefix}_{i}
username  {prefix}_User_{i}
password  {prefix}_Pwd888881772688_{i}
```

已知前缀：

| 前缀 | 用途 |
|---|---|
| `UWPClient` | 前端 UWP 主窗口（`BridgeType = 0`） |
| `MyTray` | 托盘组件 |
| `MyKeyboard` | 键盘外设控制 |
| `PluginClient` | 插件通道 |
| `MyTPDetector` | 触摸板检测（单实例） |
| `MyDynamicDesktop` | 动态桌面（单实例） |
| `OcTool` | 超频工具（单实例） |
| `OcScanner` | 超频扫描（单实例） |
| `OpenCL` | GPU 计算（单实例） |

> **注意**：用 `MyControlCenter` 建测试连接会踢掉真正的 `GCUService`，因为 broker 在同一 clientId 上有新连接时会断开旧连接。调试时请改用 `UWPClient_15` 这类空闲槽位。

---

## 2. 连接时序

```
GCUService                     GCUBridge (broker)
    |                                |
    |---- TCP connect localhost:13688
    |---- CONNECT ------------------>|
    |<--- CONNACK 20 02 00 00 -------|   0x00 = accepted
    |---- SUBSCRIBE ---------------->
    |<--- SUBACK --------------------|
    |                                |
    |  (stdout: "clinet subscribed 1")
    |                                |
    |---- app: ClientConnection.Invoke("Connection")
    |                                |
    |     StartMainWork() 开始工作
```

原始输出里 `clinet subscribed` 是厂商代码的拼写错误，`subscribed` 少写了一个 `b`。

---

## 3. Topic 清单（实测）

连接建立后立即收到的状态回放，都是一次性：

| Topic | 示例载荷 |
|---|---|
| `Customize/SupportInfo` | `{"CustomizeTarget":17,"ProjectID":25,"ServiceReady":1,...}` |
| `Settings/DeviceSwitchItemStatus` | `{"WIFIEnable":true,"BTEnable":true,"WebCamEnable":false,"TochpadEnable":true,"ScreenBrightness":70}` |
| `Keyboard/Status` | `{"solution":"EC","type":"SingleZone","brightNess":"3","powerStatus":"On",...}` |
| `HidLightbar/Status` | `{"solution":"ITE","type":"MEZone_Lighbar4","brightNess":"3",...}` |
| `HidLightbar_Hinge/Status` | 同上 |
| `HidLightbar_Logo/Status` | 同上 |
| `HidLightbar_Sync/Status` | 全 null 的占位 |

**周期性遥测需要先请求**，向 `System/Control` 发布：

```json
{"Action":"System_ON"}
```

之后才开始流：

| Topic | 周期 | 示例 |
|---|---|---|
| `System/CpuInfo` | ~1.5 s | `{"CpuUsage":"13","CpuTemperature":"58"}` |
| `System/FanInfo` | ~1.5 s | `{"CpuFanDuty":30,"GpuFanDuty":30,"CpuFanRpm":1782,"GpuFanRpm":1837}` |
| `System/MemoryInfo` | ~1.5 s | `{"TotalMemory":31.7,"TotalUsingMemory":13.7,"MemoryUsage":43}` |
| `System/NetworkInfo` | ~1.5 s | `{"NetworkDownload":"75 Kbps","NetworkUpload":"30 Kbps"}` |
| `System/DiskInfo` | ~5 s | `{"SSD_One_Model":"YMTC PC411-1TB-B","SSD_One_Temperature":"46",...}` |
| `System/BatteryInfo` | ~6 s | `{"BatteryLifePercent":"98","BatteryCapacity":"0 mWh","BatteryCycleCount":"7"}` |
| `System/GpuInfo` | 按需 | `{"GpuUsage":"0","GpuTemperature":"47","GpuCoreFreq":"210",...}` |
| `System/HardwareInfo` | 一次性 | `{"ProcessorInfo":"Intel(R) Core(TM) i7-14650HX,..."}` |
| `System/FanErrorInfo` | 一次性 | `{"FanErrorStatus":0}` |

对应的控制 topic：

| Topic | 载荷 | 作用 |
|---|---|---|
| `System/Control` | `{"Action":"System_ON"}` / `{"Action":"System_OFF"}` | 启停遥测 |
| `Fan/Control` | `{"Action":"Fan_ON"}` | 启动风扇上报 |

---

## 4. 一次完整采集的原始输出

`request-telemetry.ps1 -Seconds 14` 的结果：

```
=== Result ===
  Customize/SupportInfo        x1   {"CustomizeTarget":17,"ProjectID":25,"ServiceReady":1,...}
  Fan/Control                  x1   {"Action":"Fan_ON"}
  HidLightbar/Status           x1   {"solution":"ITE","type":"MEZone_Lighbar4",...}
  HidLightbar_Hinge/Status     x1   {...}
  HidLightbar_Logo/Status      x1   {...}
  HidLightbar_Sync/Status      x1   {"solution":null,...}
  Keyboard/Status              x1   {"solution":"EC","type":"SingleZone",...}
  Settings/DeviceSwitchItemStatus x1 {"WIFIEnable":true,...}
  System/BatteryInfo           x2   {"BatteryLifePercent":"98","BatteryCycleCount":"7"}
  System/Control               x1   {"Action":"System_ON"}
  System/CpuInfo               x8   {"CpuUsage":"13","CpuTemperature":"58"}
  System/DiskInfo              x2   {"SSD_One_Model":"YMTC PC411-1TB-B",...}
  System/FanErrorInfo          x1   {"FanErrorStatus":0}
  System/FanInfo               x7   {"CpuFanDuty":30,"GpuFanDuty":30,"CpuFanRpm":1782,"GpuFanRpm":1837}
  System/HardwareInfo          x1   {"ProcessorInfo":"Intel(R) Core(TM) i7-14650HX,..."}
  System/MemoryInfo            x7   {"TotalMemory":31.7,"TotalUsingMemory":13.7,"MemoryUsage":43}
  System/NetworkInfo           x7   {"NetworkDownload":"75 Kbps","NetworkUpload":"30 Kbps"}
```

注意 `System/Control` 和 `Fan/Control` 也出现了 —— 那是客户端自己发布的报文被 broker 回送给订阅者。

---

## 5. 故障时的输出

同一个脚本，在补丁打上之前：

```
=== Result ===
  [X]  Nothing received. GCUService may not be running.
```

或者只收到状态回放、没有 `System/CpuInfo` —— 因为 `GCUService` 根本没连上 broker，没有任何一端在处理 `System_ON`。

---

## 6. 前端的连接

前端的 `GamingCenter3_Cross` 进程也直接连 `13688`，用的是 `UWPClient` 前缀。它不受 `localhost` 解析问题影响 —— 前端代码走的是 `127.0.0.1`（或者它连的时候 `::1` 恰好可用），所以界面能打开、能显示菜单，只是拿不到数据。

这也解释了为什么症状看起来是"界面正常但数据空白"，而不是"程序打不开"。

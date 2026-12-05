# 证据 04 — 反编译记录：`localhost` 是怎么被写进去的

本文记录补丁所依据的字节层证据，方便别人核对，也方便日后版本变化时重新定位。

工具：Mono.Cecil 0.11.5，只读分析，不修改原文件。

---

## 1. 为什么搜 ASCII 会 0 命中

.NET 程序集里的字符串字面量（`ldstr "..."` 的操作数）存放在 **`#US`（User Strings）堆**里，编码是 **UTF-16LE**，每个字符串前面还有一个压缩长度前缀。

所以 `localhost` 在文件里的样子是：

```
0x13  6C 00 6F 00 63 00 61 00 6C 00 68 00 6F 00 73 00 74 00
│     └──────────────── 9 个 UTF-16 字符，18 字节 ────────────┘
└─ 压缩长度前缀：0x13 = (18 << 1) | 1，最低位 1 表示"这是 Unicode 字符串"
```

用 `grep -a localhost` 或者按 ASCII 搜索，一个都找不到。必须按 UTF-16LE 搜：

```powershell
[Text.Encoding]::Unicode.GetBytes('localhost')   # 18 字节
```

---

## 2. 三个命中位置

在 `GCUService.exe`（7,083,256 字节，v1.0.2.70）中：

| 偏移 | 上下文 |
|---|---|
| 6,871,251 | MQTT 客户端构造参数（主连接） |
| 6,872,088 | 备用/重连路径 |
| 6,883,021 | 另一处客户端初始化 |

三处长度都是 18 字节，前后不共享其他字面量边界，等长替换安全。

---

## 3. 为什么等长替换是安全的

```
替换前  l o c a l h o s t    →  9 个 ASCII / 18 字节 UTF-16
替换后  1 2 7 . 0 . 0 . 1    →  9 个 ASCII / 18 字节 UTF-16
```

字节数完全相同，所以：

- `#US` 堆的整体长度不变
- 后续所有字符串的偏移不变
- 元数据表（`#~` / `#Strings` / `#Blob` / `#GUID`）不被触碰
- PE 头、节表、`EntryPoint` 全部原样
- 不需要重签名，不需要重算任何校验和

这跟"打补丁修改 IL 指令"是两件事 —— 后者会改变代码大小，需要考虑分支偏移和元数据重排。这里只换了堆里的一段常量字节。

---

## 4. 相关 IL 片段

`MqttClientCtrl::SetClient()` 里的调用序列：

```il
ldstr    "MyControlCenter"            // #US 堆
ldstr    "MyControlCenterUser"
ldstr    "MyControlCenterPwd888881772688"
call     MqttClientCtrl::CreateClient(string, string, string)

// CreateClient 内部：
ldstr    "localhost"                  // ← 被补丁替换的目标
ldc.i4   13688
newobj   MqttClient::.ctor(string, int32, bool, ...)
ldc.i4.1                              // cleanSession
ret

// 之后：
.try {
    // MqttClient::Connect(clientId, user, pwd, cleanSession, timeout=10000)
    leave.s  OK
}
catch [Exception] {
    ldstr   "Connect Fail !"
    call    Console::WriteLine(string)
    // ClientConnection.Invoke("Disconnection")
    leave.s  OK
}
```

`catch` 里只打印 `Connect Fail !` 然后走断开回调 —— 没有降级、没有重试、没有换 `127.0.0.1` 的兜底逻辑。这就是为什么一次失败就等于彻底不工作。

---

## 5. 另一处值得注意的逻辑

`Application_Startup`（203 条 IL 指令）末尾：

```il
IL_02E5:  ...
IL_02FD:  call  System.Windows.Application::Shutdown()
          ret
IL_0303:  call  WMICPUGPUCombineRunSupport()
          ldc.i4.s 85
          bne.un.s ...
```

`WMICPUGPUCombineRunSupport() == 85` 这个分支**在 `ret` 之后，不可达**。也就是说这段判断永远不会执行。

这类死代码说明代码库里存在过版本迭代的残留，间接印证了控制台本身的维护状态。

---

## 6. 初始化路径上的一个副作用

`InitalizeStartPerparation()`（122 条 IL 指令）在 `IL_004A` 处调用 `Set_APExistToEC(true)`。

这个方法会向 EC（嵌入式控制器）写入"AP 存在"标志。如果 `GCUService` 反复重启，这个写入会被反复执行 —— 属于补丁要消除的附带影响之一。服务稳定运行后这个循环自然消失。

---

## 7. 重新定位方法

版本变化后偏移会变，脚本用搜索而非硬编码偏移：

```powershell
$bytes   = [IO.File]::ReadAllBytes($ExePath)
$pattern = [Text.Encoding]::Unicode.GetBytes('localhost')
$replace = [Text.Encoding]::Unicode.GetBytes('127.0.0.1')

# 等长检查
if ($pattern.Length -ne $replace.Length) { throw 'length mismatch' }

# 逐字节扫描，命中后跳过整段（避免重叠匹配）
```

先跑 `-DryRun` 确认命中数量和偏移，再决定是否写入：

```powershell
.\scripts\patch-gcuservice.ps1 -DryRun
```

期望输出：

```
[OK] Found 3 occurrence(s) at offset(s): 6871251, 6872088, 6883021
```

命中数为 0 说明文件已经打过补丁，或者该版本的字符串堆布局不同，需要重新分析。

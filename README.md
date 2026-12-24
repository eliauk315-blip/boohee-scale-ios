# 薄荷体脂秤（BooheeScale）

一个极简 iOS App：连接薄荷 × 蚂蚁阿福体脂秤（蓝牙广播名 `AFU-BH-TZ-B1`，与沃莱同厂的 `AFU-WL-TZ-A1` 协议基本相同），读取体重，稳定后写入 Apple 健康（HealthKit `bodyMass`）。之后 Muse 就可以读 Apple 健康里的体重，画体重变化曲线。

纯 SwiftUI + CoreBluetooth + HealthKit，无第三方依赖，iOS 16+。

## 用 Xcode 打开并装到 iPhone

1. 在 Mac 上双击打开 `BooheeScale.xcodeproj`。
2. 左侧选中工程 → 选中 target `BooheeScale` → `Signing & Capabilities`：
   - 勾选 `Automatically manage signing`；
   - `Team` 选择你自己的 Apple ID（没有付费开发者账号也可以，选 Personal Team）；
   - 如果提示 Bundle Identifier 冲突，把 `com.example.BooheeScale` 改成一个你自己的唯一值，例如 `com.你的名字.BooheeScale`；
   - 确认 Capabilities 里有 **HealthKit**（工程已带 `BooheeScale.entitlements`，正常会自动显示；如果没有，点 `+ Capability` 手动添加 HealthKit）。
3. 用数据线把 iPhone 连到 Mac，在 Xcode 顶部设备列表里选中你的 iPhone。
4. 点左上角运行按钮（▶），等编译安装完成。第一次运行 iPhone 上可能提示「不受信任的开发者」，去 iPhone「设置 → 通用 → VPN 与设备管理」里信任你的 Apple ID。
5. App 首次打开会请求健康授权，允许写入「体重」。蓝牙权限弹窗也要允许。

### 免费 Apple ID 签名的限制

- 免费 Apple ID 签名的 App **7 天后过期**，过期后打不开，需要连电脑用 Xcode 重新运行安装一次（数据不会丢，历史记录还在）。
- 想免得每周连电脑，可以用 **AltStore / SideStore** 这类工具在局域网里自动续签，原理相同，都是用你的 Apple ID 重新签名。
- 付费 Apple Developer 账号（99 美元/年）签名有效期为 1 年，一般用不上。

## 首次使用步骤

1. **关掉阿福 App 的蓝牙占用**：秤一次只能连一个中心设备。把蚂蚁阿福 App 从后台划掉（或暂时关掉它的蓝牙权限），否则本 App 可能连不上或连上没数据。
2. 打开本 App，点「开始扫描」。
3. **踩上秤唤醒它**（秤平时休眠，踩上去才广播）。设备列表里名字含 `AFU`、`BH-TZ`、`WL-TZ` 的会排在最前面并标「疑似体脂秤」；其他附近设备也能看到（调试用，显示名字 / RSSI / 服务 UUID）。
4. 点秤的名字连接。连接成功后 App 会自动发现服务、订阅所有 notify/indicate 特征（预期服务 `FFB0`、通知特征 `FFB2`）。
5. 站上秤保持不动。界面实时显示解析出的体重；数值锁定（帧内锁定标志）或连续约 1.5 秒变化 ≤ 0.05 kg 后自动锁定一次，写入 Apple 健康。同一次上秤只写一次；下秤断开或点「重置本次称重」后可以再称。
6. 打开 iPhone「健康」App → 搜索「体重」，确认新记录已写入，数据来源是本 App。

## 原始报文日志与校准

界面底部是原始报文日志，每帧一行 hex 加解析结果。点「复制全部日志」可以一键复制。

已知的不确定点：

- **AF 45 帧**：实时体重的字节偏移没有公开确认。目前的实现是启发式扫描帧内的 2/3 字节小端整数（20000–200000 克），再靠连续帧稳定性锁定。第一次称重后，请把日志复制发回给 Muse（注明你当时秤上显示的真实体重），就能对照校准出准确偏移。
- **AC 复合帧**：体重在 `raw[10..12]` 的公式未经实测验证，代码里只在经典位置解析不出合理体重时才用它，并做了 20–200 kg 合理性校验，日志里会标「AC复合帧(待校准)」。

经典 AC 帧的解析是确定的：体重克数 = `((raw[3]-0x68)<<16)+(raw[4]<<8)+raw[5]`，`raw[6]` 为 `0x02–0x05` 表示锁定，`raw[8..9]` 为大端阻抗（欧姆）。

## 工程结构

```
BooheeScale.xcodeproj/          Xcode 工程（单 target）
BooheeScale/
  BooheeScaleApp.swift          App 入口
  ContentView.swift             界面：体重、扫描、设备列表、历史、日志
  BluetoothManager.swift        扫描/连接/订阅/稳定判定/写健康
  ScaleParser.swift             AC 经典帧、AC 复合帧、AF45 启发式解析
  HealthKitManager.swift        HealthKit 授权与 bodyMass 写入
  Models.swift                  数据模型
  Info.plist                    蓝牙/健康权限说明、后台模式 bluetooth-central
  BooheeScale.entitlements      HealthKit capability
  Assets.xcassets/              图标与强调色（占位，可自行替换）
```

Info.plist 里已包含：`NSBluetoothAlwaysUsageDescription`、`NSHealthShareUsageDescription`、`NSHealthUpdateUsageDescription`，以及后台模式 `bluetooth-central`。

## 常见问题

- **扫描不到秤**：秤休眠时不广播，先踩上去唤醒再扫描；确认 iPhone 蓝牙已开、本 App 蓝牙权限已允许。
- **连不上 / 连上没数据**：多半是阿福 App 还占着连接。划掉阿福 App 后台，必要时把秤电池取下重装再试。
- **体重数值明显不对**：把日志复制发回 Muse 校准（见上）。
- **健康里没写入**：检查「健康」App → 头像 → App → 本 App，确认「体重」写入权限打开；App 内历史列表每条记录也会显示写入成功/失败状态。

> 2026-12-24: 修复防重复逻辑——只有 Apple 健康确认写入成功后才标记已写，写入失败会自动重试，不再跳过补写。

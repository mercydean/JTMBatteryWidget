# JTM 黄金锂电 · iOS 电量小组件 App

专为 **国轩高科 JTM 黄金锂电（72V 20Ah，嘉佰达 JBD 蓝牙保护板）** 打造的原生 iOS 电量监测与屏幕插件应用。

## 核心功能

- **嘉佰达（JBD / 小象电动）蓝牙协议原生直连**：自动连接标准 `FF00 / FF01 / FF02` GATT 通道（兼容 `FFE0 / FFF0` 变体），支持 BLE 20 字节分包重组与校验。
- **主屏幕 + 锁屏全套小组件（WidgetKit）**：
  - 主屏幕小号：大号电量百分比、进度条、总电压、预估续航、充放电状态、上次同步时间。
  - 主屏幕中号：环形电量仪表 + 总电压、实时电流、剩余容量（Ah）、电池温度。
  - 锁屏小组件：圆形电量环、矩形进度条（含电压与续航）、时间上方单行摘要（`JTM 86% · 79.2V`）。
- **24 串电芯明细监控**：查看每串电芯电压、最高/最低单体电压与压差（mV），实时显示保护板告警与充/放电 MOS 状态。
- **免 Mac 侧载 App Group 自动适配**：内置 `ALTAppGroups` 与 `embedded.mobileprovision` 动态解析，使用 SideStore / AltStore / Sideloadly 免费 Apple ID 重签名后，主 App 与小组件依然能正常共享电量数据。
- **内置蓝牙 Hex 调试日志 & 模拟数据预览**：无需靠近电动车即可先写入演示数据测试小组件；如遇到特殊定制版保护板，可一键复制原始蓝牙通信日志排查。

---

## 免 Mac 云打包与安装到 iPhone 指南

### 第一步：用 GitHub Actions 云端免费编译 `.ipa`

1. 将本项目推送到你自己的 GitHub 仓库（公开仓库可免费无限次运行 `macos-latest`；私有仓库每月含免费额度）。
2. 打开仓库顶部的 **Actions** 页面 → 选择 **Build Unsigned iOS IPA** → 点击 **Run workflow**（或每次 `push` 自动触发）。
3. 等待约 2～3 分钟编译完成后，在本次运行底部的 **Artifacts** 中下载 `JTMBattery-unsigned-ipa.zip`，解压得到 `JTMBattery-unsigned.ipa`。

### 第二步：将 `.ipa` 安装到 iPhone（任选其一）

#### 方式 A：SideStore（推荐，首次用 Windows 电脑安装后，后续在手机端自动续签）
1. 在 Windows 电脑安装 [SideStore](https://sidestore.io/) 并配对 iPhone。
2. 将 `JTMBattery-unsigned.ipa` 传到 iPhone 的“文件”App。
3. 打开 SideStore → 点左上角 `+` → 选择 `JTMBattery-unsigned.ipa`。
4. **重要**：当提示是否保留扩展插件（App Extensions）时，务必选择 **Keep App Extensions**（保留小组件扩展），否则桌面和锁屏小组件不会出现！

#### 方式 B：Sideloadly（Windows 电脑直接 USB 线安装）
1. 下载并打开 [Sideloadly](https://sideloadly.io/)，用数据线连接 iPhone，输入你的 Apple ID。
2. 拖入 `JTMBattery-unsigned.ipa`，点击 **Start** 安装。
3. 在 iPhone 的 **设置 → 通用 → VPN与设备管理** 中信任你的开发者证书（iOS 16+ 需同时开启 **设置 → 隐私与安全性 → 开发者模式**）。

> 说明：免费个人 Apple ID 签名的 App 有效期为 7 天，到期前用 SideStore / Sideloadly 续签即可（不丢数据）。如果使用巨魔商店（TrollStore）或开发者证书则无 7 天限制。

---

## 添加小组件与日常同步说明

1. **首次绑定电池**：打开 **JTM黄金锂电** App → 允许蓝牙权限 → 靠近电动车（约 5 米内）→ 点击左上角蓝牙按钮扫描并选择你的电池。
2. **添加小组件**：
   - **主屏幕**：长按桌面空白处 → 点左上角 `+` → 搜索 **JTM黄金锂电** → 选择小号或中号组件。
   - **锁屏**：长按锁屏 → 自定 → 锁定屏幕 → 点击时间下方小组件栏 → 添加 **JTM黄金锂电**（圆形 / 矩形 / 顶部单行）。
3. **关于蓝牙同步距离与刷新机制**：
   - iOS 系统限制小组件本身不能直接发起蓝牙连接，蓝牙读取由主 App 完成并通过 App Group 实时推送给小组件。
   - App 已开启 `bluetooth-central` 后台蓝牙能力：只要手机靠近电动车且 App 未被手动上滑杀掉，靠近时可自动重连并同步小组件。
   - 在远离电动车时，小组件会保留并展示**最后一次同步到的电量、电压、预估续航及同步时间**；靠近车后直接**点一下桌面或锁屏小组件**，即可一键拉起并刷新最新电量。

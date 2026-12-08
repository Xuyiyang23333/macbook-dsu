# MacBook DSU (`macbook-dsu`)

> Stream Apple Silicon MacBook's built-in 6-axis IMU as a Cemuhook DSU (UDP 1001) motion server — **no `sudo` required, zero external dependencies**.

将 Apple Silicon MacBook 内置的 6 轴惯性传感器（`AppleSPUHIDDevice`）直接桥接为标准 **Cemuhook DSU (UDP 1001)** 体感服务端，可用于 **MacNativeGames**（《塞尔达传说：旷野之息 / 王国之泪》原生版）以及 Cemu、Dolphin、Ryujinx 等模拟器。

- **免 `sudo` 运行**：普通用户权限直接唤醒并读取 SPU 传感器
- **零第三方依赖**：原生 Swift + AppKit 菜单栏应用，以及纯 Python 3 标准库 CLI 版本
- **稳定防抖**：内置静止零偏校准、平滑陀螺仪死区、加速度轻度平滑与低抖动单调时间戳

---

## 1. 安装与使用

### 方式一：下载菜单栏 App（推荐）
1. 前往 [Releases](https://github.com/Xuyiyang23333/macbook-dsu/releases) 下载最新 `MacBookDSU.app.zip`，解压后将 `MacBookDSU.app` 拖入 `/Applications`。
2. **首次打开提示**：应用采用本地 ad-hoc 签名（未经过 Apple 公证），如果首次打开被系统拦截，可在终端执行一次：
   ```bash
   xattr -cr /Applications/MacBookDSU.app
   ```
   或右键点击 App → **打开**。
3. 启动后顶部菜单栏会出现陀螺仪图标，点击可查看实时连接状态、加速度/陀螺仪读数、暂停/重启、一键静置 0.5 秒校准以及打开「偏好设置…」。

### 方式二：从源码编译打包 App
需要 macOS 14+ 与 Xcode Command Line Tools：
```bash
git clone https://github.com/Xuyiyang23333/macbook-dsu.git
cd macbook-dsu
./app/build_app.sh
open build/MacBookDSU.app
```

### 方式三：直接运行 Python CLI
```bash
python3 macbook_dsu.py
```
启动后会自动进行 0.5 秒静止零偏校准，随后监听 `127.0.0.1:26760`（Slot `0`，`200 Hz`）。

---

## 2. 在 MacNativeGames 中接入

### 游戏内菜单开启（推荐）
1. 启动游戏后按 **`1`** 键（或手柄 **`L3 + R3`**）打开设置面板。
2. 进入 **Input**，向下滚动找到 **DSU** 选项并开启。
3. Server 保持 `127.0.0.1:26760`，Slot 设为 `0`。

### 或通过环境变量启动
```bash
open --env TOTK_DSU=127.0.0.1:26760 --env TOTK_DSU_SLOT=0 "Tears of the Kingdom.app"
```

---

## 3. 参数与轴向微调

默认参数已针对 MacNativeGames 的体感与神庙机关对齐：
- `--accel-axes`（默认 `x,y,z`）：平放笔记本时重力指向 `z = -1g`
- `--gyro-axes`（默认 `x,z,-y`）：对齐标准 DSU pitch / yaw / roll 方向
- `--gyro-deadzone`（默认 `0.4` °/s）：平滑陀螺仪死区，滤除静止微抖
- `--accel-smooth`（默认 `0.25`）：加速度计轻度 EMA 平滑，抑制机身/扬声器振动
- `--gyro-scale`（默认 `1.0`）：体感灵敏度倍率
- `--rate`（默认 `200`）：采样与推流频率（Hz）
- `--no-calibrate`：跳过启动时的 0.5 秒静止校准

菜单栏 App 用户可在「偏好设置…」中直接修改以上参数并实时生效。

---

## 4. 测试与验证

```bash
# 离线协议与坐标映射单元测试
python3 test_dsu_client.py

# 连接运行中的服务端进行端到端实测
python3 test_dsu_client.py --live --port 26760

# 一键拉起临时服务端并完成端到端实测
python3 test_dsu_client.py --spawn-server
```

---

## 5. 硬件兼容性说明

- **支持**：内置 SPU 6 轴 IMU 的 Apple Silicon MacBook（M2 / M3 / M4 / M5 系列 MacBook Air 与 MacBook Pro，以及部分 M1 Pro / M1 Max 机型）。
- **不支持**：基础款 M1 MacBook Air / 13 寸 M1 MacBook Pro（2020）、Intel Mac 以及桌面端 Mac（Mac mini / Mac Studio / Mac Pro）无此内置传感器。

---

## 6. 致谢 (Credits)

本项目代码完全从零独立实现，协议与硬件接口参考了以下开源项目与公开规范：
- [olvvier/apple-silicon-accelerometer](https://github.com/olvvier/apple-silicon-accelerometer) — Apple Silicon SPU HID 传感器接口的社区逆向研究
- [v1993/cemuhook-protocol](https://github.com/v1993/cemuhook-protocol) — Cemuhook DSU (1001) UDP 协议规范
- [MacNativeGames](https://github.com/ly05010419/MacNativeGames) — macOS 原生游戏运行时与 DSU 接入参考

---

## 7. 开源协议

本项目基于 [Mozilla Public License 2.0 (MPL-2.0)](LICENSE) 开源。

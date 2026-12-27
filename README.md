# 小米平板 5 Pro（elish）手写笔自动无线充电守护

非官方、实验性的用户态守护脚本：为运行主线内核 6.18 的 Xiaomi Pad 5 Pro（`elish` / M2105K81AC）在吸附原装手写笔时自动启动 IDT P9418 反向无线充电，并在达到目标后停充。

> [!WARNING]
> 这是通过 root 直接操作 GPIO 和充电芯片寄存器的脚本，不是上游内核驱动，也不是小米官方软件。仅适用于已在 **elish（K81A / 小米平板 5 Pro Wi-Fi）** 上验证过 GPIO/充电芯片节点一致的系统。不要用于其他机型。使用风险自负。

## 功能

- 手写笔吸附后自动启动反向无线充电；实测由约 80% 充到 90%。
- 目标值 `TARGET_SOC=85`。本机手写笔上报按 10% 量化，因此会继续到读到 90% 后停充。
- 达到目标后进入 `charged until detach`：关闭 TX 与 GPIO，等取下笔后才重新进入待机，避免在充电座上反复补电。
- 使用 HyperOS 原厂 `StylusBattery` 电量卡片，不绘制仿制 UI：
  - 显式发送原厂广播 `com.android.settings.stylus.STYLUS_STATE_SOC`，`state=4` 表示充电、`state=2` 表示未充电，`connect=2`。
  - **不发送任何自建通知**。保护暂停只记录日志并自动重试，避免旧通知在恢复充电后还留在通知栏。
- 低延迟：
  - 吸附/取下检测 `IDLE_POLL=0.25s`。
  - 上电后轮询充电芯片 ID `0x15,0x94` 就绪，而不是固定盲等。
  - TX 启动后每 `0.25s` 取首个有效电量，随后切回 2 秒常规采样。
- 安全保护：
  - 笔温超过 60℃ 或平板温度超过 45℃ 停充，冷却 300 秒后再试。
  - 单次充电会话超过 1500 秒停充并冷却。
  - 后台 watchdog 超时强制关 TX 和 GPIO。
  - 温度或发射状态异常时无效遥测最多容忍 10 秒；只有笔温有效、发射状态健康（`TX_DATA & 0x08`）且电量寄存器为 `0xff`（暂时未就绪）时才容忍最多 30 秒。按墙钟时间而不是采样次数计算。
  - 正常退出/收到 SIGTERM 时关闭 TX 并拉低 GPIO。

## 验证环境

- 设备：Xiaomi Pad 5 Pro Wi-Fi `elish`（K81A / CSOT 面板）
- 系统：HyperOS 4 / Android 17
- 内核：6.18.32，含手写笔身份修复（`NVTCapacitivePen`: bus `001c`, vendor `0022`, product `4d80`）及原厂 Pogo 键盘上电修复
- Root：Magisk 31.1，`/data/adb/service.d` 开机服务

已在真机确认：自动启动充电、电量从 80% 到 90%、达到目标后关闭 TX、原厂弹窗正常显示、低延迟复测变快、旧通知可清除且不再生成。不同固件/内核上的寄存器或 GPIO 含义可能不同，不作保证。

## 安装

需要 Magisk、`/data/adb/magisk/busybox` 的 `ash` 和 `flock`，并启用开机服务目录 `/data/adb/service.d`。手动测试时也要使用 Magisk BusyBox ash；本机 `/system/bin/sh` 下 `flock` 无法使用描述符 9。升级时先取下笔并确认停充，再替换脚本，等下次启动生效。新旧版本使用不同的锁，不要同时启动。

```sh
adb push elish_pen_autocharge.sh /data/local/tmp/elish_pen_autocharge.sh
adb shell su -c 'cp /data/local/tmp/elish_pen_autocharge.sh /data/adb/service.d/90_elish_pen_autocharge.sh'
adb shell su -c 'chown 0:0 /data/adb/service.d/90_elish_pen_autocharge.sh; chmod 0755 /data/adb/service.d/90_elish_pen_autocharge.sh'
```

Magisk 在开机时启动脚本。旧版持久化 PID 在重启后可能被其他线程复用，导致守护误退出。新版持有文件锁，最后一个持有描述符的进程退出后自动释放。已用 BusyBox ash 验证互斥和重新获取，手动启动后实测笔从 0% 充至 90% 自动停充；新版尚未验证冷启动。

- 锁文件：`/data/adb/elish_pen_autocharge.lock`（文件存在不代表锁被占用，运行时不要删除）
- 日志：`/data/local/tmp/elish_pen_autocharge.log`

### 原厂弹窗

脚本只向已安装的原厂组件 `com.miui.securitycore` 发送显式广播，不包含仿制 UI 或 APK。若原厂系统把笔识别为小米智能笔 version 3，首次连接引导未完成时可能拦截电量卡片，可执行一次原厂对应的偏好设置：

```sh
adb shell settings put system stylus_first_connect 1
```

## 查看日志与停止

```sh
adb shell 'tail -n 50 /data/local/tmp/elish_pen_autocharge.log'
```

停止和卸载：取下手写笔，确认日志显示停充。不要向旧 PID 文件中的进程发信号。删除开机脚本后重启，当前守护会随关机退出。

```sh
adb shell su -c 'rm -f /data/adb/service.d/90_elish_pen_autocharge.sh'
```

## 注意

- **充电进行中不要手动执行 `gpioget gpiochip3 22 47` 或 `gpioset`**，会与守护脚本抢占 GPIO 导致异常断充。需要检查引脚状态时先停止守护进程，或只查看日志里的 `pins=`。
- 日志中的 `soc=0xff(255%)` 是芯片启动初期电量寄存器尚未就绪，不代表 255%，脚本不会用该值刷新原厂电量卡片。
- 这是设备专属工作；它不会修改内核、固件或系统分区，但会改变 `/data/adb/service.d` 并需要 root。

## 许可

[GPL-2.0-only](LICENSE)

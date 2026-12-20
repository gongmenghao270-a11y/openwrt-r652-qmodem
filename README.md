# PLERY R652 V1.2（AlwayLink M01K43 / M01K44）ImmortalWrt 24.10 + QModem 云编译方案

## 1. 硬件实测适配亮点（Run #10 编译候选）
- **平台**：联发科 MT7981BA（Filogic 820）+ 256MB DDR3L + 4MB SPI-NOR（`W25Q32JVSIQ`）+ 128MB SPI-NAND（`W25N01GVZEIG`）
- **保留 USB 3.0 全速**：实机确认移远 `RM500U-CNV`（`2c7c:0900`）已工作在 **USB 3.0 5000Mbps （ECM，`cdc_ether` / `usb0`）**，DTS 已启用完整 `&xhci` USB 3.0
- **5G 模组供电 GPIO**：实机确认 `GPIO 25`（`5gpower`）与 `GPIO 2`（`5gpwrkey`）正常工作时为 `output-low`，已在 DTS 中通过 `gpio-hog` 固定
- **原厂校准与 MAC 自动读取**：通过 `nvmem-layout` 自动读取 4MB SPI-NOR 上的 `Factory@0x0`（MT7981 Wi-Fi EEPROM）和 `ledeinfo@0x18`（本机 MAC）
- **全套中文与插件**：默认中文界面 + 东八区时间、**`FUjr/QModem`（`luci-app-qmodem-next` 中文菜单 + Unisoc 仅使用 `QENG` 读取服务小区和邻区）**、**PassWall**（单核 `xray-core` 控体积）、**DDNS**、**UPnP**、`watchcat`、`ttyd`、`luci-ssl-openssl`（禁用 `libustream-mbedtls`）、Hardware Flow Offloading（不含 iStore）

## 2. 全套灯光逻辑说明
- **顶部状态灯（`GPIO 5` 蓝 + `GPIO 6` 红）**：
  - 正常联网 → **蓝灯常亮**
  - 有默认路由但探测暂未通过 → **紫灯（蓝+红同亮）**
  - 无默认路由 → **红灯常亮**
- **顶部灯一键开关**：按机身 **`Alive LED Switch`（`GPIO 7`）** 可随时一键开/关顶部状态灯（夜间模式，状态持久化在 `/etc/r652_top_led_off`）
- **4G / 5G 信号灯（`GPIO 10~13`）**：
  - 驻留 5G：`RSRP >= -95 dBm` 亮 **5G 蓝灯**，`< -95 dBm` 亮 **5G 黄灯**
  - 回落 4G：`RSRP >= -95 dBm` 亮 **4G 蓝灯**，`< -95 dBm` 亮 **4G 黄灯**
  - 首次按 -95 dBm 分档，同制式之后按 -98 / -92 dBm 滞回。连续 4 轮无有效读数时熄灭信号灯。
- **基础灯**：Wi-Fi 蓝灯（`GPIO 9`，`default-on`）常亮。2.5G WAN（`GPIO 8`）、LAN2（`GPIO 4`）、LAN3（`GPIO 22`）均绑定对应网口 `link tx rx`

## 3. GitHub Actions 云编译步骤
1. 在 GitHub 新建一个仓库（公开或私有均可），将本目录（`F:\shuaji\R652\02_ImmortalWrt云编译`）下的全部文件推送到 `main` 分支。
2. 打开仓库的 **Actions** → 选择 **Build ImmortalWrt 24.10 for PLERY R652 (AlwayLink M01K43/M01K44)** → 点击 **Run workflow**。
3. 等待编译完成（约 30~50 分钟），在页面底部 **Artifacts** 下载 `R652-ImmortalWrt-24.10-QModem`，解压后你会得到：
   - `immortalwrt-mediatek-filogic-alwaylink_m01k43-squashfs-factory.bin`（**首次从原厂刷入用这个**）
   - `immortalwrt-mediatek-filogic-alwaylink_m01k43-squashfs-sysupgrade.bin`（以后在 ImmortalWrt 内升级用这个）
   - `R652-BuildInfo.txt` 与 `SHA256SUMS.txt`。日常产物不含原厂首刷专用的 `flash/platform.sh`

## 4. Run #10 使用边界

- 已运行 ImmortalWrt 的 R652 使用匹配机型的 sysupgrade 镜像。仓库 `flash/platform.sh` 仅用于另行核实分区和备份后的原厂迁移，日常升级不用它。
- `scripts/diy-part2.sh` 负责生成固件内脚本和应用 QModem 补丁。`files/` 是对应的可读副本，修改生成脚本时应同步核对。
- 开机锁只在 USB 枚举和 SIM 身份均可验证时恢复。旧版无绑定记录需在当前 SIM 下重新保存。锁定时若未开启开机锁，回读确认后清除原有开机锁。
- 需要 PIN 的 SIM 须在网络配置中填写同一卡槽的 PIN 和 ICCID。没有可靠的卡槽和卡号信息时跳过。失败或结果不明时停止自动重试，需人工确认。未启用 PIN 的 SIM 不受影响。
- 默认使用 IPv6 Relay。显式关闭 RA Master 后才允许手动开启扩展前缀。双栈任一族仍能通过探测时 Watchcat 不干预，持续双栈失联后仅尝试恢复有本地异常证据的蜂窝接口。
- 短信默认保留模组或 SIM 上的原件，请留意剩余容量。数据库仍写入持久存储。

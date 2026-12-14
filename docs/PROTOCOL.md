# KRemote 协议与架构参考

## 1. MediaTek PW6 (`/dev/stpbt`) 接管机制

- **设备节点**: `/dev/stpbt`（MediaTek CONSYS 字符设备，需预先通过 `/usr/bin/wmt_cli bluetooth on` 激活蓝牙子系统）
- **原生蓝牙互斥**: 扫描 `/proc/<pid>/fd` 找出占用 `/dev/stpbt` 的进程。若为 `btmanagerd` / `acsbtfd`，通过 `/sbin/initctl stop` 停止；
- **Wi-Fi 安全红线**: `wmt_service`、`mtk_wmtd`、`wifid`、`wifim`、`stp_main`、`mtk_stp_psm`、`connfem` 为 Wi-Fi 与组合芯片关键进程，绝不向其发送停止或终止信号，确保 BLE 接管期间 Wi-Fi 与语音识别云端请求正常工作。
- **非阻塞退出**: 通过 `os.Pipe()` 配合 Linux `SYS_POLL` 实现 `Close()` 瞬间唤醒阻塞的 `Read()`，保证停止服务时可立即归还 `/dev/stpbt`。

## 2. 纯 Go 用户态 BLE Central 协议栈 (`internal/ble`)

- **HCI H4 (`hci.go`)**: 处理 `0x01` Command、`0x02` ACL（含基于 `Number of Completed Packets` 的发包流控与接收端 `PB` 分片重组）、`0x04` Event（含 `LE Adv Report`、`LE Ext Adv Report`、`Encryption Change`、`LTK Request`）。
- **L2CAP (`l2cap.go`)**: 固定通道路由 `0x0004` (ATT)、`0x0005` (LE Signaling，自动应答 `Connection Parameter Update Request` 并同步下发 `HCI_LE_Connection_Update`)、`0x0006` (SMP)。
- **SMP (`smp_crypto.go`, `smp.go`)**:
  - 密码原语：`AES-128`、`AES-CMAC`、`c1`、`s1`、`ah`、`f4`、`f5`、`f6`、`g2`（均通过 Bluetooth Core Spec Vol 3 Part H Appendix D 官方测试向量验证）；
  - 配对模式：Central Just Works 自动协商 **LE Secure Connections (P-256 ECDH)**，若外设不支持 SC 自动降级为 **LE Legacy Just Works**；
  - 持久化：`pairing_keys.json` 保存 `LTK` / `EDIV` / `Rand` / `IRK` / `IdentityAddr`，支持 RPA 地址解析与加密恢复。
- **GATT Client (`gatt.go`)**: 支持 `ExchangeMTU`、`DiscoverServiceTree`、`ReadValue`（自动 `ReadBlob` 拼接长 Report Map）、`WriteValue`、`Subscribe`（CCCD）、ATT `0x05/0x0F` 认证自动触发加密并重试，以及 `gatt_cache.json` Handle 缓存。

## 3. G9N9N HID 与 ATVV 语音协议 (`internal/g9n9n`)

### 3.1 G9N9N 全批次 HID 按键兼容性
- **`0x0110 / 26.2`（原生完全版）**: Report ID `1`，索引描述符 `IndexedConsumerDescriptor`，Notification 负载 2 字节索引。
- **`26.7 / 26.0`（短报文批次）**: Notification 负载为 1 字节或 2 字节索引（在部分 OS 原生栈会被丢弃，用户态直接解析无任何障碍）。
- **`0x011B`（杰理兼容版）**: Report ID `2`，Notification 负载为 16-bit 小端 Consumer Usage（如 `0x0042` 上键）。

### 3.2 Google ATVV (`AB5E0001-5A21-4F05-BC7D-AF01F617B664`)
- `Transmit` (`AB5E0002-...`): 主机下发 `GET_CAPS` (`0A 01 00 00 03 03`)、`MIC_OPEN` (`0C 00`)、`MIC_CLOSE` (`0D <sessionID>`)、`MIC_EXTEND` (`0E <sessionID>`，每 10 秒保活)。
- `Audio` (`AB5E0003-...`): 外设推送 16kHz 4-bit **High-nibble-first IMA-ADPCM** 流，经因果二项 FIR 滤波 + 数字增益封装为 44 字节头 PCM16LE WAV。
- `Control` (`AB5E0004-...`): 处理 `0x0B` (Caps)、`0x08` (Start Search)、`0x04` (Audio Start)、`0x0A` (Audio Sync)、`0x00` (Audio Stop)、`0x0C` (Mic Refused)，并附带 2.5 秒音频断流看门狗兜底静默断流批次。

## 4. 本地通信端口

- `127.0.0.1:8765`: `kremote` 守护进程控制 HTTP API（`/status` `/scan` `/pair` `/connect` `/disconnect` `/forget` `/config` `/logs` `/test/asr` `/test/ai`）。
- `127.0.0.1:8766`: `kremote.koplugin` 内置 `SimpleTCPServer` 事件与语音注入端口（`/koreader/event/...`、`/koreader/voice/state`、`/koreader/voice/text`）。
- 远程输入仅在接收窗口打开时监听 Wi-Fi 地址，优先使用 TCP 8089。该独立进程只接收一次加密输入，不提供遥控器控制接口。

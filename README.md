# mynet_ios

MyNet iOS 客户端仓库（`gnb_ios`）：原生 SwiftUI App + Network Extension（`NEPacketTunnelProvider`）+ OpenGNB C 内核 + 内嵌 Go agent（`mynet_agent`），功能对齐 Android 端。

## 架构概览

- **主 App（`club.mynet.gnb`）**：SwiftUI 界面（连接 / 节点 / 设置），通过内嵌 `libmynet_agent.a` 启动进程内 Go agent 与本机 localapi（`http://127.0.0.1:8096`），读取 App Group 中扩展写入的隧道状态与对端列表；负责登录、设备认领、网关切换、代理出口策略、DNS / 域名规则、配置同步等控制面操作。
- **PacketTunnel 扩展（`club.mynet.gnb.tunnel`）**：`startTunnel` 启动内嵌 Go agent（复用扩展进程内 agent）并加载 `libgnb_ios.a`（OpenGNB v1.6.9 iOS 驱动 + `gnb_proxy`），按 `ios_vpn.conf` / `android_vpn.conf` 的 `mode`（`rule` / `bypass_lan` / `global`）构建 `NEIPv4Settings` 路由、排除段与 DNS 设置，运行期间每 2 秒写一次 `run/status.json`、`run/peers.json`，并上报流量/在线数给 agent；支持 app 消息 IPC（`STATUS` / `PEERS` / `REBIND` / `DNS_RELOAD` / `DNS_REFRESH`）。
- **合规 TUN 桥接**：采用 `NEPacketTunnelFlow`（`readPackets` / `writePackets`）+ `socketpair(AF_UNIX, SOCK_DGRAM)` 桥接给 `gnb_drv_ios.c`，100% 公开 API，无 4 字节 Darwin `utun` PI 头。
- **智能 DNS**：虚拟 IP `198.18.0.53` 拦截 DNS，国内域名直连 223.5.5.5 / 119.29.29.29，海外/代理域名走出口 DNS（默认 1.1.1.1, 8.8.8.8）；支持自定义强制出口/直连域名热生效、云端基线刷新；内嵌 `chinaip.txt` / `interip.txt` 供 `bypass_lan` 排除，24 小时自动刷新。
- **50 MB Jetsam 内存裁剪**：硬编码锁定 `--index-service-worker=off`、`--pf-worker=0`、`--memory=tiny`、`--node-worker-queue=255`、`--index-worker-queue=255`。压缩沿用节点配置，默认 `zip auto` 和 `zip-level -1`，级别 0 回退到 -1。级别 0 会同时关闭入站解压，导致对端压缩的 DNS 响应和数据包无法交付。
- **App Group 共享容器（`group.club.mynet.ios`，模拟器/无 entitlement 时回退 `Library/Application Support/mynet_group`）**：
  - `<container>/mynet/`：agent home（`conf/`、`var/bundle.json`、`var/proxy/`、`logs/`、`conf/local/custom_*_domains.txt`）
  - `<container>/conf/`、`<container>/run/`：隧道配置与运行时文件（`node.conf`、`route.conf`、`address.conf`、`security/`、`status.json`、`peers.json`、`last_error.txt`、`logs/std.log`）

### iOS 平台限制

- 系统不支持按应用 VPN 分流（无 Android `addAllowedApplication` / `addDisallowedApplication` 等价能力），应用分流设置仅保存偏好，隧道作用于全部流量。
- 真机安装需要付费 Apple Developer 账号（`NetworkExtension` + `App Groups` entitlement），项目默认使用团队 `GZ4LT9W9H9`；模拟器可完成 UI / agent / 配置逻辑验证，但无法验证真实网络隧道。

## 构建

### 依赖产物

1. `dist/ios-arm64/libgnb_ios.a`（及模拟器 `dist/ios-sim-<arch>/libgnb_ios.a`）：`./scripts/build_gnb_ios.sh iphoneos|iphonesimulator`；无本机 iOS SDK 时可交叉编译（见脚本 `IOS_SDK_PATH`）。
2. `dist/ios-arm64/libmynet_agent.a`（及模拟器目录）：`./scripts/build_agent_ios.sh iphoneos|iphonesimulator`，需要 Go 1.24+（`GO_BIN=/path/to/go`）与 Xcode SDK；依赖同级仓库 `../mynet_agent`（`agent_bridge/go.mod` replace）。
3. 真机签名需要 Xcode 与付费 Apple Developer 账号。首次构建前用 `brew install xcodegen` 安装 XcodeGen，再执行 `make generate-xcodeproj` 生成工程。

### 常用命令

```bash
# 模拟器产物 + 编译运行（本机 Xcode）
# 保留默认签名（无需 DEVELOPMENT_TEAM），模拟器才能解析 App Group 共享容器；
# 传 CODE_SIGNING_ALLOWED=NO 时 App / 扩展会回退到各自进程的 Library/Application Support/mynet_group。
make build-lib-ios-sim build-agent-ios-sim
make generate-xcodeproj
xcodebuild -project gnb_ios/gnb_ios.xcodeproj -scheme gnb_ios \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  -derivedDataPath build/xcode-derived build

# 真机 arm64 产物
make build-lib-ios build-agent-ios

# 导出对标上游 opengnb 基线的纯净 iOS 补丁
make patch-upstream
```

### CI

GitHub Actions（[`.github/workflows/ios-build.yml`](.github/workflows/ios-build.yml)）会编译 `libgnb_ios.a`、运行 `agent_bridge` 的 `go test`、交叉编译 `libmynet_agent.a`，再做 App + PacketTunnel 的无签名编译验证；配置 ASC Secrets 后会继续自动签名导出 IPA。由于 `agent_bridge/go.mod` 以 `../../mynet_agent` 引用同级仓库，CI 将 `mynet_ios` 与 `mynet_agent` 分别 checkout 到 `src/mynet_ios`、`src/mynet_agent`；若 `mynet_agent` 为私有仓库，需在仓库 Secrets 中配置可读取它的 `MYNET_AGENT_TOKEN`。

## 真机上机前检查清单

- 如使用其他团队，请在 `gnb_ios/project.yml` / Xcode 工程中修改 `DEVELOPMENT_TEAM`。确保 App ID（`club.mynet.gnb`、`club.mynet.gnb.tunnel`）已开启 App Groups（`group.club.mynet.ios`）与 Network Extensions（Packet Tunnel）。
- 验证 `PacketTunnel` 在真机启动：GNB 数据面建链、`status.json` / `peers.json` 刷新、Wi-Fi ↔ 5G 切换触发 `REBIND`、息屏保活与内存占用。
- 验证扫码认领 / 账号登录 / 网关切换 / 代理出口 / 自定义域名 / 云端域名刷新在真实网关下的端到端行为。

## P6.3 公共控制面（2026-12-24）

依赖 mynet_agent fcd3b11。App 和 PacketTunnel 各自持有进程内 embedded.Runtime，复用 Android 的 WS、心跳、设备上报、配置同步和任务停止语义。原生侧保留 App Group、扩展内存限制、localapi 端口接管、隧道、DNS 和代理适配。API 负责业务判定，公共 Agent 负责调用和同步，UTC/GNB 继续负责策略和数据面。本次未接入 iOS 嵌入式 utcd。

- 登录、登出、网关和认领通过 ChangeGeneration 停止旧代，再修改身份。认领后使用同一代次拉取，失败不再回退应用旧缓存。停止时等待控制面、DNS 刷新及 localapi 重试任务退出。
- 主 App 和扩展在共享容器 var/projection.lock 上协调节点切换与配置提交。启动初始化与身份变更最多等锁 3 秒，下载后使用请求上下文等锁。竞争者已替换配置时拒绝迟到结果。锁不合并两个进程的 WS，也不提供跨进程全局代次。
- AgentStateSnapshot 携带进程内 generation。PacketTunnel 在异步设置网络前核对节点并捕获代次，定时器和停止上报通过 MynetAgentUpdateVpnStatsV2 传回。代次 0 或过期时不更新运行时。请成套重建静态库、native/mynet_agent.h 对应的调用端与扩展。
- Mac race 的 4 个桥接用例通过，含两个独立文件描述符争锁、取消和释放后重获。代理测试改用回环动态端口，与 Android 并行通过。make build-agent-ios、build-lib-ios、generate-xcodeproj 后，Xcode Debug generic/platform=iOS、CODE_SIGNING_ALLOWED=NO 构建成功，主程序和内嵌扩展均为 arm64，静态库导出 V2 符号。
- 尚未在 iPhone 验证实际并发、挂起唤醒、凭据、连接归属及 Jetsam 预算。本机无可用模拟器设备。完整边界和后续计划见 mynet_agent/docs/EMBEDDED_RUNTIME_P6.md。

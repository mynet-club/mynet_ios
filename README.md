# mynet_ios

MyNet iOS 客户端仓库（`gnb_ios`）：原生 SwiftUI App + Network Extension（`NEPacketTunnelProvider`）+ OpenGNB C 内核 + 内嵌 Go agent（`mynet_agent`），功能对齐 Android 端。

## 架构概览

- **主 App（`club.mynet.gnb`）**：SwiftUI 界面（连接 / 节点 / 设置），通过内嵌 `libmynet_agent.a` 启动进程内 Go agent 与本机 localapi（`http://127.0.0.1:8096`），读取 App Group 中扩展写入的隧道状态与对端列表；负责登录、设备认领、网关切换、代理出口策略、DNS / 域名规则、配置同步等控制面操作。
- **PacketTunnel 扩展（`club.mynet.gnb.tunnel`）**：`startTunnel` 启动内嵌 Go agent（复用扩展进程内 agent）并加载 `libgnb_ios.a`（iOS 驱动及所选 GNB 基线），按 `ios_vpn.conf` / `android_vpn.conf` 的 `mode`（`rule` / `bypass_lan` / `global`）构建 `NEIPv4Settings` 路由、排除段与 DNS 设置，运行期间每 2 秒写一次 `run/status.json`、`run/peers.json`，并上报流量/在线数给 agent；支持 app 消息 IPC（`STATUS` / `PEERS` / `REBIND` / `DNS_RELOAD` / `DNS_REFRESH`）。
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

### 选择 GNB 源码

两条工作流从 `release-inputs.json` 读取 Agent、UTC 提交和应用版本。发行使用 `v1.7.0-beta-rc.1`（应用 1.7.0、构建 28），签名之前须核对版本及构建号均未被占用。更新时同步维护该清单和 `gnb.revision`，使用 `python3 scripts/release_inputs.py` 查看输入。

默认读取 `gnb.revision` 的完整提交号，从同级 `mynet_gnb_main` 或 `mynet_gnb` 导出锁定的 GNB 源码。缺失或版本不符时中止。CI 按同一提交检出共享仓库，私有仓需设置具有只读权限的 `MYNET_GNB_TOKEN`。推送 iOS 分支前先确保 GNB 提交已在远端可读。

```bash
make build-lib-ios build-lib-ios-sim
# 在开发期间可显式选择其他共享工作树
export MYNET_GNB_ROOT="$(cd ../mynet_gnb_main && pwd)"
make -C "$MYNET_GNB_ROOT/tests" IOS_ROOT="$PWD" check-ios-host
```

静态库读取共享的 `mynet/extensions.list`，编入 Probe、Proxy 和 UTC。仅对核心选择 iOS TUN 驱动，普通和安全索引在停止或重绑期间都停止新探测。链接 Probe 不自动启用受管探测。显式指定源码路径会覆盖版本锁，仅用于开发。切换源码后重建静态库及 PacketTunnel。历史目录 `third_party/opengnb` 不再参与默认构建。

### 嵌入式 UTC 依赖

默认构建 ARM64，先在同级 mynet_utc 独立源码树构建对应 SDK 的静态库。OPENSSL_IOS_TARBALL 指向 OpenSSL 3.5.10 官方源码压缩包，脚本校验 SHA256。禁止混用 macOS、设备与模拟器产物。

```bash
(cd ../mynet_utc && bash scripts/dev/build-ios-utcd.sh iphoneos)
(cd ../mynet_utc && bash scripts/dev/build-ios-utcd.sh iphonesimulator)
```

开发时可显式设置 MYNET_EMBED_UTCD=0 验证无承载拒绝路径，构建与 Xcode 校验需使用相同设置。启动时由 Agent 核对身份与历史，宿主等待租约和策略确认后才启动工作线程。连接失效时停止核心并通知系统，重新连接需重新取得有效代次。

### 依赖产物

1. `dist/ios-arm64/libgnb_ios.a`（及模拟器 `dist/ios-sim-<arch>/libgnb_ios.a`）：`./scripts/build_gnb_ios.sh iphoneos|iphonesimulator`；无本机 iOS SDK 时可交叉编译（见脚本 `IOS_SDK_PATH`）。
2. `dist/ios-arm64/libmynet_agent.a`（及模拟器目录）：`./scripts/build_agent_ios.sh iphoneos|iphonesimulator`，需要 Go 1.24+（`GO_BIN=/path/to/go`）与 Xcode SDK；依赖同级仓库 `../mynet_agent`（`agent_bridge/go.mod` replace）。
3. 真机签名需要 Xcode 与付费 Apple Developer 账号。首次构建前用 `brew install xcodegen` 安装 XcodeGen，再执行 `make generate-xcodeproj` 生成工程。

### 常用命令

模拟器默认使用宿主架构。交叉构建时，两个静态库脚本的 `SIM_ARCH` 和 xcodebuild 的 `MYNET_SIM_ARCH` 需一致。更新工程定义后重新生成 Xcode 工程。

平台驱动只负责 TUN、套接字和生命周期。宿主在启动前通过 `gnb_ios_packet_ops` 注入智能 DNS，未注入时原样传递 IP 包。异步 DNS 回包核对隧道代次，避免重连后写入复用的描述符。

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

```

### CI

GitHub Actions（[`.github/workflows/ios-build.yml`](.github/workflows/ios-build.yml)）会编译 `libgnb_ios.a`、运行 `agent_bridge` 的 `go test`、交叉编译 `libmynet_agent.a`，再做 App + PacketTunnel 的无签名编译验证；只有手动触发且配置 ASC Secrets 后才会继续签名导出 IPA。由于 `agent_bridge/go.mod` 以 `../../mynet_agent` 引用同级仓库，CI 将 `mynet_ios` 与 `mynet_agent` 分别 checkout 到 `src/mynet_ios`、`src/mynet_agent`；若 `mynet_agent` 为私有仓库，需在仓库 Secrets 中配置可读取它的 `MYNET_AGENT_TOKEN`。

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

## P6.4 双进程控制权和退出（2026-12-24）

App 与 PacketTunnel 使用同一版本的 Agent 静态库。App Group 的 var/tunnel.control 独占锁由扩展持有，控制面任务退出后释放。App 持有自动控制权期间创建 var/app.control 标记，交接完成后删除；扩展最多等 3 秒，进程挂起、崩溃时仍能继续启动。App 每 2 秒检查共享状态，扩展运行时保留手动操作，停止自动 WS、心跳和后台拉取。先到的 VPN 状态通知等待交接，localapi 按独立的端口重试策略接管。App 处于被动状态时自身 WS 断开不代表隧道离线。

共享身份变更由 projection.lock 串行，公共 Agent 以 var/identity.epoch 拦截同身份重新认领和 A→B→A 的旧任务。不要互传两个进程各自的 generation。PacketTunnel 启用受管 UTC 数据面。普通节点无需 UTC 配置。受管历史、缺失能力、失效租约和启动未确认均不能降级为普通直连。真机换网、内存峰值及真实路径仍待验收。

iPhone 13、iOS 27.0.1 开发签名实测，主 App 单独在线，启动 VPN 后 App 被动、扩展 WS 和心跳在线。结束主 App 后扩展独立上报，重新打开 App 未抢占。8096 在主进程退出后有约 7 秒连接空窗，随后扩展接管。接管短测扩展 phys_footprint 峰值约 12.9 MiB，不代表 Jetsam 压测通过。

首次停止耗时约 20 秒，未按计划重连。阶段计时发现 primary worker 已退出，index worker 仍在处理成批的定时发送。构建脚本仅将普通和安全索引线程的这类发送接入 native/gnb_ios_bridge.c 的 gnb_ios_index_send。在 core 请求停止后跳过剩余发送，仍等待工作线程退出，再释放核心、停止 Agent。未改第三方源码、协议或运行时发送间隔。

- Mac 两个进程共享目录，App → 扩展 → App 三段自动 WS、心跳、拉取累计各 3 次，WS 峰值 1。主机 tests/index_stop.c 覆盖运行、停止 1024 次抑制及重新运行。两个 arm64 索引对象均引用桥接入口。
- iPhone 诊断包连续两次停止均命中取消分支，停止入口到完成前分别 637 ms、414 ms。回归使用临时探针，原签名包按同版本备份覆盖恢复，不卸载。物理网络切换、系统强制挂起、真实换账号与长期资源回收仍需独立验证。
- 最终仅加 Swift 观测，双库与签名构建一致。主程序同 PID 前台→后台→前台，交接期 3 个样本均无提前 WS 或心跳，扩展在线后 revision=1。停止约 504 ms，锁释放后 App 重新连接。9 项断言通过，扩展峰值约 13.1 MiB。恢复包为同版本签名备份，无法逐字节对照设备原安装包。
- 构建须同时更新 Go 和 C 静态库，再生成工程并构建 App 与内嵌扩展。仅更新 Go 库不会带入停止修复。测试范围与本地原始证据索引见 mynet_agent/docs/EMBEDDED_RUNTIME_P6.md。

### P6.5 真机后台补验（2026-12-24，部分通过）

复用 P6.4 的签名与双库，在临时副本加入 Swift 探针。未替换仓库内库文件，不能据此确认 P6.5 新 Go 源码已在 iOS 运行。

- 56.08 秒后台窗口，扩展采集 560 条，WS 与心跳持续，配置 revision 为 1，观察到 3 个不同心跳时间戳。只对实际重叠的时间窗比较主 App 与扩展，未采到同时持有控制面。两轮独立启停后扩展退出，主 App 回到 held=0、WS/HB=true、api=true。
- **8096 后台连续可达未通过**。扩展通过 TCP connect 探测 127.0.0.1:8096，仅 305/560 成功。未记录 errno 或 HTTP 响应，不能判定是端口移交、探测开销还是系统限制。下轮分别记录监听进程、错误码、HTTP 状态和前后台时间线。
- footprint 采样峰值为扩展 13,780,712 B、App 27,805,488 B。不能推断长期挂起、内存压力与 Jetsam 安全。未验真实账号切换、同身份重新认领或跨进程 A→B→A。
- 已清除设备探针，覆盖恢复原签名 0.1.0(1) 并启动，未留扩展。证据在本机 /private/tmp/p65ios.STeoVL 的 takeover/resumed.txt、cycle/cycle{1,2}-{start,stop}.txt、cycle/cycle.log 与 cycle/final-evaluation.json。初评包含两个失败项，修正双活比对窗口后仍保留 8096 异常。早期锁屏尝试的 trial.log 被执行者重试覆盖，无法复核该次原始日志。

### P6.5 补验：8096 随 PacketTunnel 交接（2026-12-24）

原实现两进程先抢先得，主 App 启动监听后不会因扩展持锁而让出端口。挂起期间 TCP 握手也不能证明 App 可以处理 HTTP。旧探针未记录 errno，无法逐次归因。新实现复用 tunnel.control，App 进入后台主动关闭监听，前台仅在扩展未持锁时重新接管。扩展直接尝试 bind，停止时先关监听再放锁。无 VPN 时 App 后台不承诺提供服务。Swift 只传场景生命周期。

- 隔离测试见 agent_bridge/localapi_reconcile_test.go。首轮真机观察到同一 App PID 6381 在扩展退出后恢复监听。交接阶段仍有 6 次连接拒绝，未实现零间隙。证据 /private/tmp/p65iosdiag.yarr7M/after-auto-stop.log。
- 第二轮真机 /private/tmp/p65iosdiag2.XqRj1s/after-return-60s.log，04:26:09 至 04:27:10 UTC。扩展 PID 6395 持有 8096，61 秒 610/610 次 TCP 成功，socket/connect errno 均 0。WS、心跳持续，beat 推进，rev=1。HTTP 状态每 5 秒异步刷新，采样值均为 200，未单独计数。停止并重启 App 后 PID 6408 重获监听。已清理探针并恢复原签名 0.1.0(1)，无扩展残留。
- 仅同一租户内已授权身份可参与业务切换。当前未找到第二个可安全切换的身份或节点。禁止跨租户连接，排除该测试。

### P6.5 补验：保留 8096 监听队列

前台 App 和扩展经 App Group 内私有 Unix socket 传递同一 TCP listener 的文件描述符。接收方校验 loopback 地址与端口、确认接收，原端停止接受并限时排空已有 HTTP 请求，再允许对端启动服务。App 退后台仍释放监听。对端挂起、握手超时或 IPC 不可用时走锁与重新绑定路径，可能有间断。已建立的连接不会迁移。

- 主机 race 双向两轮 22/22，拒绝错误地址后原端仍可服务。见 /private/tmp/p65handoff-host.d1n2Pj/go-test.log。
- iPhone 前台同一 App PID 6489，连续 4 轮启停、4 个扩展 PID、8 次归属变化。App 1000 次、扩展 718 次 TCP 连接全部成功，独立 HTTP 状态请求 App 23、扩展 16 全部返回 200 且命中 mynetd。App 中位间隔 114.2 ms（约 8.8 Hz），扩展约 100 ms。交接边界样本相距 61–123 ms，不能当作真实中断时间或证明绝对无缝。探针未收集到协议阶段日志，不能逐轮证明是否走回退。
- 证据 /private/tmp/p65handoff-device.V8DFY1/snapshot-final.log、cleanup-check.log、restored-version.log、post-restore-processes.log。已清理探针并恢复 0.1.0 原签名包，无扩展残留。

### Probe 智能组网

登录并选择在线节点后，断开隧道，在连接页的网络策略中启用 Probe。设置仅影响当前节点，下次连接生效。Agent 的签名心跳与 PacketTunnel 共用该节点的 conf/online/<节点号> 目录。重新启用时清理旧租约和观测请求，拒绝向备用配置目录写入。无有效授权时暂停受管探测。自动任务还要求安全索引、双方能力和网关授权。开关只表示已配置，不能据此判定已直连。

独立验证设置逻辑可用以下命令。

```bash
tmp=$(mktemp -d)
swiftc gnb_ios/App/ProbeSettings.swift tests/probe_settings.swift -o "$tmp/probe-settings" && "$tmp/probe-settings"
```

连接后，网络策略显示本地策略头中的版本、配对数和剩余时间。它只说明策略已到达，实际配对由 GNB 校验。直连统计要求相应 IP 协议族具备 PONG 标志、正的往返耗时和 75 秒内的更新时间。静态地址本身不计入。开发调试版在前台刷新时将当前时间、策略摘要、收发字节及实测连接数覆盖写入应用私有缓存 probe-diagnostics.json。断开或关闭功能后在刷新时移除，发行构建不写该文件。

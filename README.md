# mynet_ios

MyNet iOS 客户端仓库。当前处于 **Phase 1（`gnb_ios`）**，聚焦验证 `NEPacketTunnelProvider` + OpenGNB C 内核在真机上的连通性、Wi-Fi ↔ 5G 切换、息屏保活与 50 MB Jetsam 内存稳定性。

## 上游基线与 PR 策略

- **基线来源**：上游官方 [opengnb/opengnb](https://github.com/opengnb/opengnb) **v1.6.9**（commit `4948ca6`，位于 `third_party/opengnb/`）。
- **最小侵入原则**：仅在 `third_party/opengnb/src/gnb_tun_drv.h` 与 `src/gnb_core.c` 增加 `#if defined(GNB_IOS_BUILD) || (defined(__APPLE__) && TARGET_OS_IPHONE)` 驱动绑定分支；iOS TUN 驱动（`native/gnb_drv_ios.c`）与桥接层（`native/gnb_ios_bridge.c`）均独立维护，方便真机验证后直接执行 `make patch-upstream` 导出纯净补丁回馈上游。

## 架构要点（Phase 1）

- **合规 TUN 桥接（方案 A）**：采用 `NEPacketTunnelFlow`（`readPackets` / `writePackets`）+ `socketpair(AF_UNIX, SOCK_DGRAM)` 桥接给 `gnb_drv_ios.c`，100% 公开 API，无 4 字节 Darwin `utun` PI 头。
- **50 MB Jetsam 内存裁剪**：硬编码锁定 `--index-service-worker=off`、`--pf-worker=0`、`--memory=tiny`、`--node-worker-queue=255`、`--index-worker-queue=255`、`--zip-level=0`，将 Extension 总物理内存压至 ~12–18 MB。
- **App Group 共享容器（`group.club.mynet.ios`）**：
  - `<AppGroup>/conf/`：静态配置（主 App 开启 `UIFileSharingEnabled`，通过 Finder USB 或 iOS「文件」App 导入后一键同步到此目录）
  - `<AppGroup>/run/`：运行时文件（`gnb.map`、`gnb.pid`、`node_cache.dump`、`logs/std.log`、`status.txt`）

## 本地构建前置条件

1. **付费 Apple Developer 账号（$99/年）**：`NetworkExtension`（`packet-tunnel-provider`）与 `App Groups` 不支持免费 Personal Team 真机签名。
2. **C 静态库交叉编译在编译机 192.168.100.20**（本机不装 Xcode）：`.20` 上 Debian clang 以 `-target arm64-apple-ios15.0` + osxcross SDK sysroot 直出 `dist/ios-arm64/libgnb_ios.a`，`scripts/build_gnb_ios.sh iphoneos` 无 `xcrun` 时自动走该模式（可用 `IOS_SDK_PATH` 指定 sysroot）。
3. **XcodeGen**（生成 `.xcodeproj`，可在任意 macOS 上跑）：`brew install xcodegen`。
4. **真机签名/安装时才需要 Xcode**（或 `xcodebuild`）：仅在最后一步填 `DEVELOPMENT_TEAM` 后构建上机。

## 常用命令

```bash
# 1. 本机 macOS Clang 编译自检（无需完整 Xcode，验证 C 内核与桥接层零报错）
make build-lib-host

# 2. 编译真机 arm64 静态库 dist/ios-arm64/libgnb_ios.a（在 .20 上执行；本机有 Xcode 时也可本地跑）
rsync -a --exclude '.git' native scripts Makefile third_party root@192.168.100.20:/opt/build-gnb-ios/
ssh root@192.168.100.20 'cd /opt/build-gnb-ios && ./scripts/build_gnb_ios.sh iphoneos'
rsync -a root@192.168.100.20:/opt/build-gnb-ios/dist/ios-arm64 dist/

# 3. 生成 Xcode 工程并打开真机签名调试（需 XcodeGen + 填写 DEVELOPMENT_TEAM）
make generate-xcodeproj

# 4. 导出对标上游 opengnb@4948ca6 的纯净 iOS 补丁
make patch-upstream
```

## App Store Connect 前置配置（签名链路卡点）

GitHub Actions Stage 1（真 `iPhoneOS.sdk` 编 `libgnb_ios.a` + 无签名双 Target 构建）不依赖 Apple 账号，永远会绿。
签名导出 `.ipa`（`gnb_ios-signed-ipa` Artifact）需要以下 Portal 侧前置，缺一则 archive 报
`Communication with Apple failed: You are not allowed to perform this operation`（ASC Key 对 Identifiers/Provisioning 无写权限）：

1. **接受最新 Program License Agreement**：App Store Connect 首页黄条 → **Business** → **Agreements, Check** → 接受待签协议（最常见的「not allowed」原因）。
2. **确认 API Key 权限**：**Users and Access** → **Integrations**（App Store Connect API）→ Key `2R3723Q82P` → 角色需 **App Manager**（或 Admin），且 **Access to Certificates, Identifiers & Profiles** = **All resources**。Key 的角色/权限创建后不可改——不满足则新建 Key（Role 选 App Manager，勾选上述 Access），再更新 GitHub Secrets `ASC_KEY_ID` 与 `ASC_KEY_P8_BASE64`。
3. **（可选）预注册 Identifiers**：**Certificates, Identifiers & Profiles** → **Identifiers** → `+` → **App IDs** → 填 `club.mynet.gnb`（名称 MyNet GNB iOS）与 `club.mynet.gnb.tunnel`（MyNet GNB Packet Tunnel），勾选 Capabilities：**App Groups**（`group.club.mynet.ios`）与 **Network Extensions**（Packet Tunnel）。Xcode 自动签名也能代注册，但需步骤 2 的权限；预注册可让首跑更稳。
4. **（ad-hoc/development 导出）注册测试设备**：**Devices** → `+` 填测试机 UDID（Xcode → Window → Devices and Simulators 读取）。当前账号已有 5 台已注册设备，可直接使用。

完成后在 Actions 上 **Re-run jobs**（或重新 `workflow_dispatch`），`gnb_ios-signed-ipa` Artifact 即导出。

## 后续阶段规划

- **Phase 2**：数据面切回 `mynet_gnb`，集成 `mynet_agent`（Go `gomobile` XCFramework）+ `mynet_gui`（`WKWebView`）。
- **Phase 3**：Proxy Exit 客户端分流（虚拟 DNS / FakeIP）与 `utcd` 加速及 Fail-Open。

# 专用真机切网测试

仅在获准切换无线网络的专用 iPhone 使用。测试操作系统 Wi‑Fi 开关，使用手机已选节点和现有 VPN 配置，最后恢复 Wi‑Fi 开启。先在 MyNet 检查节点、Probe 开关和系统 VPN 授权，确认 Wi‑Fi、蜂窝网络均可用。测试机接入 USB 并保持解锁。

在本目录独立生成工程，避免重装 MyNet。首次安装测试程序应能访问 Apple 的 ppq.apple.com。若遇到开发者证书未受信任，核对描述文件和在线验证错误码。-1001 表示在线验证超时。应在隧道未启动时先完成测试程序验证。

```sh
xcodegen generate
xcodebuild -scheme Roam -destination "platform=iOS,id=$TEST_UDID" -derivedDataPath ./build -only-testing:RoamUITests/Roam/testCycle test
```

只在开发团队需要创建测试描述文件时显式开启 Xcode 的自动配置。不要上传本机测试日志、设备标识或截图。若中断时 Wi‑Fi 已关闭，用相同命令选择 testWifiOn 恢复。
测试成功只代表界面操作成功。需独立采集两端匿名计数、策略过期时间、PONG 和业务回包，按 READY_START、CELLULAR_START、WIFI_RETURN 对齐。一个测试会话完成三步，避免 VPN 接通后再次安装测试程序。

testCycle 在连接后保留 85 秒空闲观察窗口，关闭 Wi-Fi 后检查蜂窝路径及 API 健康状态，等待 118 秒再恢复 Wi-Fi。testUnderlay 用于 VPN 断开时比较两种网络，最后会自动连接 MyNet。仅记录网络类型、时间、HTTP 状态及系统错误码。开关操作成功不能代替对端数据回包验收。

## 复用已验证的切换器

用同一份构建产物首次运行成功后，保留设备上的 RoamUITests-Runner 和匹配的 xctestrun 文件。后续单次切换可直接使用以下命令，按需要选择一条。

```sh
python3 switch.py off ./build/Build/Products/Roam_iphoneos*.xctestrun
python3 switch.py on ./build/Build/Products/Roam_iphoneos*.xctestrun
```

脚本要求设置 TEST_UDID，使用 UseDestinationArtifacts 复用已安装的测试程序。它不会重新安装，也不会在启动报错后重试。首次构建时可先运行 build-for-testing 生成清单。若签名过期、切换器被移除或测试代码有更新，请在断开隧道且 Apple 在线验证可用时安装并验证新构建。控制中心临时断开 Wi‑Fi 时，系统开关仍可能显示开启，需要结合手机实际源地址确认是否重连。

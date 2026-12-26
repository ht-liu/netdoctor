# NetDoctor

macOS 15+ 原生网络诊断与修复工具。诊断默认只读；修复先生成配置快照，可回滚。

## 系统要求

- macOS 15 或更高版本
- Apple Silicon（当前构建产物为 arm64）
- 首次读取 Wi‑Fi 名称时需要授予定位权限（仅用于读取 SSID，不采集或上传定位）

## 下载

在 [Releases](https://github.com/ht-liu/netdoctor/releases) 下载 `NetDoctor.app`，或按下面的“构建”一节从源码编译。

当前构建为本地 ad-hoc 签名，未经过 Apple 公证。首次打开若被 Gatekeeper 拦截，请在 Finder 中右键 App 并选择“打开”。

## 目录结构

```
Sources/NetDoctorCore/   诊断、修复、历史、导出等核心逻辑
Sources/NetDoctorApp/    SwiftUI / AppKit 界面与菜单栏监测
Sources/NetDoctorCLI/    只读命令行工具
Tests/                   XCTest 单元测试
Resources/               应用图标
scripts/                 构建与图标生成脚本
```

## 功能

- 链路与接口：活动接口、默认路由、IPv4、子网、MAC、Wi‑Fi 电源与 SSID。
- VPN 开启时的活动接口：仍以承载流量的物理网卡（如 en0）做链路、IP 与 DHCP 判断；VPN 状态单独按隧道与路由识别，不对 utun 执行 DHCP 续租。
- 流式诊断：读取配置后逐项显示检测结果与当前进度，不再等全部检测结束才渲染。
- 全量耗时：主诊断、DNS 测速、应用路径、代理/VPN 各阶段均显示耗时；DNS、应用和代理/VPN 结果流式出现，端口并行检测。
- 诊断历史：每次完成诊断自动保存报告，支持选择两份报告比较 DNS、代理、IP、网关和结果变化。
- 诊断包：导出脱敏 ZIP，包含报告、README 和 manifest；IP、MAC、Wi‑Fi 名称、DNS、网关、代理与 PAC 地址、VPN 服务名、hosts 正文、Token、Authorization、Cookie 与 URL 敏感参数自动隐藏，仅保留接口名、配置方式和检查状态等排查所需信息。
- 诊断互斥：主诊断、持续监测、应用诊断、代理/VPN 检测、DNS 测速与修复不会同时运行，避免互相拖慢或读到不同时间点的状态。
- 持续监测：菜单栏显示健康状态，可配置 1/5/15/30 分钟只读检查；网络切换或 Mac 唤醒后自动补检，异常与恢复本机通知。检查过程逐项显示结果，App 重启后恢复设置，开启时关闭窗口不会退出。
- 通知诊断：展示 macOS 通知权限状态，可主动请求权限、刷新状态和发送测试通知；被关闭时提供系统通知设置入口。
- 常驻与暂停：可设置登录时自动启动、启动后仅驻留菜单栏；支持暂停 30 分钟、1 小时和手动恢复，暂停期间不执行定时或事件检查。
- 历史趋势：支持最近 24 小时（每小时）和最近 7 天（每天）健康条，显示正常/警告/异常次数，并可导出 CSV；历史页同时列出最近网络变化，支持保留 10 条、30 条、100 条、365 天或不自动清理。默认最近 10 条，保存新历史时会自动按策略把旧报告移到废纸篓，也可手动预览清理。
- 历史批量管理：支持逐条多选、全选、清空选择和批量删除；确认后只将选中的报告移到废纸篓，不影响未选记录。
- 应用级代理诊断：可选浏览器、微信、Git、Docker 或指定域名，分别解析应用代理环境变量、系统代理和直连路径，并做真实 HTTPS 探测。
- 代理/VPN 节点专项检测：每次实时检查客户端、VPN 服务、隧道扩展、IPv4/IPv6 路由、直连/代理出口与 Google/GitHub，区分“主程序运行”“VPN 连接”“节点可用”。
- VPN 客户端识别：覆盖 Shadowrocket、Surge、ClashMac、Neko Route、Tailscale、Cloudflare WARP、Proxifier、WireGuard、OpenVPN、Clash Verge、Stash、Quantumult X、Loon、Hiddify、Outline 和 ZeroTier；其他客户端由系统 VPN 服务兜底。
- Shadowrocket：同时检查主进程、VPN 服务和 `MacPacketTunnel`，断开时给出开启 VPN 与检查节点的下一步。
- 路由判定：识别 IPv4 默认路由、`0.0.0.0/1` 分流和策略路由；macOS 自带的 IPv6 `utun` 不再被误报为 VPN 已连接。
- 代理探测：HTTP 与 SOCKS 分别做真实请求；PAC 不冒充直连；DNS 未走 VPN 时不把局域网 DNS 误报为泄漏。
- Wi‑Fi 名称：CoreWLAN 优先，`system_profiler` 与 `ipconfig getsummary` 回退；首次启动请求定位权限。
- 网络概览：诊断页展示当前网络、DNS、网关、MAC、接口、IP 和子网掩码。
- IP 配置：通过 `ipconfig getsummary` 的 `ConfigMethod` 和 `State` 区分 DHCP、手动 IP 与无租约状态。
- DNS：系统 DNS 配置、真实域名解析、返回地址和耗时。
- DNS 工具：显示当前生效 DNS；对当前自动 DNS 和腾讯、阿里、114、Google、Cloudflare、Quad9 共 6 个预设执行 3 次解析测速，按中位延迟排序，可切换、恢复自动 DNS，并可恢复切换前 DNS（重启 App 后仍可恢复）。
- DNS 切换成功判定：执行 `networksetup -setdnsservers` 后必须回读实际 DNS 并与目标一致；命令退出 0 但回读不一致会明确报失败。
- DNS 操作反馈：切换成功后轻量刷新当前 DNS、自动重测，按实际地址匹配并置顶“当前”行，无需重新完整诊断。
- 代理：HTTP、HTTPS、SOCKS、PAC、绕过域名及代理实际连通性。
- VPN：服务状态和默认路由是否经过隧道。
- HTTP/TLS：Apple 与腾讯端点的状态、DNS、连接、TLS 和总耗时。
- 境外连通性：依次检查 Google 与 GitHub；不可达时标记为环境状态，不误判本机故障。
- 代理环境变量：检查 HTTP_PROXY、HTTPS_PROXY、ALL_PROXY 等，凭据自动脱敏。
- 状态语义：`信息` 表示已连通但服务器拒绝请求，不生成修复动作；`警告` 才表示需要人工排查。
- 页签切换：使用原生分段选择器，并为诊断、DNS、修复、执行日志设置独立视图身份，避免 AppKit 复用旧滚动视图。
- 空状态：诊断、DNS、修复和执行日志分别显示下一步操作，不再共用同一段诊断提示。
- 网络质量：网关与公网延迟/丢包；可选运行 `networkQuality`。
- 修复：DNS 刷新、DHCP 续租、关闭失效代理、Wi‑Fi 开启、经确认后注释可疑 hosts 条目。
- 诊断页一键修复：诊断完成后若发现可修复问题，直接在诊断页展示修复项与“一键修复”；修复或回滚后自动重新诊断，问题解决后修复区自动消失。
- 修复反馈：执行后显示每一步结果与输出；失败且没有成功步骤时不显示回滚按钮。
- 回滚：恢复代理与 hosts；缓存刷新和 DHCP 续租不会伪造配置恢复。

## 构建

```sh
git clone https://github.com/ht-liu/netdoctor.git
cd netdoctor
swift test
./scripts/build-app.sh
open dist/NetDoctor.app
```

当前构建为本地 ad-hoc 签名，不包含 Developer ID 公证。公开分发前必须使用 Developer ID Application 证书签名并完成 notarization。

## 只读 CLI

```sh
.build/debug/netdoctor-cli --diagnose-only
.build/debug/netdoctor-cli --diagnose-only --hosts
.build/debug/netdoctor-cli --diagnose-only --network-quality
.build/debug/netdoctor-cli --diagnose-only --dns-benchmark
.build/debug/netdoctor-cli --diagnose-only --proxy-diagnostics
.build/debug/netdoctor-cli --diagnose-only --stream
```

CLI 只允许只读诊断，不接受修复参数。

## 安全边界

- 普通诊断不改变网络配置。
- 低风险动作在用户确认后执行，并保存修复前快照。
- hosts、Wi‑Fi 电源等高风险动作单独确认。
- 不自动关闭 VPN、不删除 VPN 配置、不修改系统安全设置。
- 修复前快照保存在 `~/Library/Application Support/NetDoctor/`，默认保留最近 10 次。
- 日志会截断并脱敏常见密码、Token、Authorization 和 Cookie 字段。

## 许可与参考

本项目采用 [MIT 许可证](LICENSE)。

本项目为独立重写。诊断思路参考 MIT 许可的 [hwl513782273/NetFix](https://github.com/hwl513782273/NetFix)，未复制其界面或修复实现。系统能力依据 Apple 官方 `networksetup`、Network.framework 与 `networkQuality` 文档。

Shadowrocket、Surge、Clash、Tailscale 等名称是其各自所有者的商标，本项目与这些厂商无关联。

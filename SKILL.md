---
name: bmd-download
description: 下载 Blackmagic 官网大文件（DaVinci Resolve Studio / Desktop Video 驱动 / 相机固件 / Fusion / ATEM / 各类 SDK 等 BMD 全系产品线），解决国内网络下载官网安装包报 "This URL is invalid or has expired"、完全无法下载的问题，以及大文件下载中断、晚高峰速度极慢的问题。只要用户提到达芬奇、DaVinci Resolve、Blackmagic 任何软件/驱动/固件下载、官网下载链接失效过期报错、下载九个G大文件、CloudFront 优选 IP / 边缘节点测速，就用本 skill。核心能力：官网 API 自动换最新签名直链（免表单项通用）、官网全目录任意产品任意历史版本、直连 CloudFront 断点续传、链接失效自动重换、全网段优选 IP 自动测速与自动切换、拥堵或频繁断线时自动切分块并行。
---

# BMD Download — Blackmagic 官网大文件下载

脚本在本 skill 目录下：`bash scripts/bmd.sh <子命令>`（v1.3.0）

## 动手前先看

1. **显式传保存目录**（`download` 的第 3 个参数），下到用户的项目目录。不要下到 skill 目录或任何代码仓库目录——9GB 的安装包混进仓库会被 `git add -A` 卷进提交（踩过）。
2. **先看磁盘**：达芬奇安装包 9–11GB。脚本会检查空间并在不够时拒绝，但开始前就该告诉用户够不够。
3. **汇报前读日志**：以日志为准——`下载完成: N 字节` 之后紧跟的那行才是结论。`zip CRC 校验通过` 才是校验过内容；`大小一致` 后面跟着 `未做内容校验` 表示只比了字节数。断线了几次、有没有切并行模式、实际速度，都从日志里读出来照实说，不要因为进程正常结束就说"稳定跑完"。

## 什么时候用

- 用户要下载 DaVinci Resolve / Studio 安装包（任何版本，脚本自动查最新）
- 用户要下载任何 BMD 软件：Desktop Video 驱动、相机固件、Fusion Studio、ATEM、HyperDeck、各类 SDK（`list` 列产品线，`versions` 查版本历史，支持指定历史版本回退）
- 用户报官网下载跳转报错 **"This URL is invalid or has expired"**、完全无法下载 —— 官网直链是短时效签名 URL，浏览器换链流程在国内网络经常走不通；本 skill 现场换新鲜直链直连下载
- 用户报大文件下载中途断了要重头再来 —— 断点续传，重跑同命令接着下
- 用户要"优选 IP / 测速 CloudFront 节点"

## 子命令速查

```bash
# 拿最新版直链（打印 URL、有效期、文件大小）
bash scripts/bmd.sh link studio windows       # studio × windows|winarm|mac|linux
# 免费版 free 需要完整注册表单, 脚本不支持, 让用户去官网页面下载

# 全自动下载（推荐）: 换链 → 空间检查 → 优选节点 → 断点续传 → 校验
bash scripts/bmd.sh download studio windows /保存目录             # 显式指定保存目录
bash scripts/bmd.sh download studio windows /保存目录 --no-probe   # 跳过优选, 用默认DNS
bash scripts/bmd.sh download studio windows /保存目录 --parallel  # 强制分块并行

# BMD 全系软件 (官网全目录: 驱动/固件/Fusion/ATEM/SDK 等)
bash scripts/bmd.sh list                                  # 列产品线
bash scripts/bmd.sh versions desktop-video windows        # 查版本历史(新到旧)
bash scripts/bmd.sh download desktop-video windows /保存目录       # 下最新版
bash scripts/bmd.sh download desktop-video@16.3 windows /保存目录  # 指定历史版本

# 优选 IP 测速（存 ~/.bmd/ips.txt，两段并行约1-3分钟）
bash scripts/bmd.sh probe              # 全量网段1MB粗筛(并发8) + 前16名8MB精测(并发4)
bash scripts/bmd.sh probe --quick      # 只重测已知节点, 约半分钟
```

`download` 一条命令到底：断了自动续、卡速自动换节点、链接过期自动换新链接、连续 3 次没能下完自动切分块并行、完成后校验。中断后重跑同一条命令即续传。海外直连型网络（API 可 https 直达）自动跳过前置优选。

## 必须知道的行为细节（脚本已内置，解释给用户时用）

| 现象/坑 | 原因与处理 |
|---|---|
| 直链"过期" | CloudFront 签名 URL 寿命约 2h50m，重新生成即可 |
| 换链接接口 403 | 限流（观察到约 3 次/小时/IP，未精确测量）；脚本缓存未过期链接、自动退避重试 |
| API 必须带浏览器 UA + 先访问页面拿 cookie | WAF 规则，缺一个就 403/400，脚本已内置 |
| 官网 API 要代理、下载不要代理 | BMD 自家边缘对大陆 IP 全站 301 降级 https→http，80 端口可用；下载文件必须直连 CloudFront。脚本自动探测代理（env `BMD_PROXY` 可指定）；完全无代理时回落 http 明文换链：每次运行提示一次，只校验直链域名，**zip CRC 不防篡改**；该路由只缓存 10 分钟，代理恢复后自动回到 https |
| 默认 DNS 节点晚高峰可能堵到 <50KB/s | 优选后同文件实测到过 16-42 MB/s；两段并行测速约 1-3 分钟，结果存 `~/.bmd/ips.txt`，超 12 小时自动重测；海外型网络默认跳过优选，`--probe` 强制 |
| 连接中途断开（rc=56 等） | 自动从断点续传；本轮拿到不足 1MB 才换节点；连续 3 次没能一口气下完自动切分块并行 |
| 卡速（45 秒低于 100KB/s） | 轮换到下一个优选节点；连续断流自动重测优选 |
| 写盘失败（磁盘满） | 直接中止并保留已下进度，不空转重试 |
| 分块并行模式 | 各边缘节点路径带宽互相独立。只下载**文件末尾之后**的部分，已下部分原样保留；worker 块内断点续传；收尾按顺序追加到文件末尾，任何时刻文件都是有效前缀。磁盘峰值 ≈ 剩余部分 + 一个块（64MB）。worker 数 = 可用优选节点数，最多 5 |
| 磁盘空间 | 单线程需要 ≥ 还没下的字节数，不够直接拒绝；并行另加一个块的余量，不够就留在单线程 |
| CF 中国网段(120.52.x/180.163.x/111.13.x) | 从国内抽测为连接超时，不可用，脚本已排除 |
| 172.64.x.x 等 Cloudflare IP | 服务不了 CloudFront 的域名（证书不匹配），别拿来优选 BMD |
| 免费版 vs Studio | Studio 走免表单的 Download Only 接口；免费版接口要求完整注册表单，本 skill 不支持，免费版让用户去官网页面下 |

## 输出与产物

- `link` 输出：版本号、文件名、字节数、直链（一行）、有效期截止时间
- `download` 的结论行：zip 文件 = 字节数一致 + CRC 通过；非 zip 文件或 `BMD_LIMIT` 测试模式 = 只核对字节数，日志写明"未做内容校验"
- 优选缓存：`~/.bmd/ips.txt`（IP、速度B/s、测速时间，按速度降序）
- 链接缓存：`~/.bmd/url_<downloadId>`（没有后缀；剩余有效期 >10 分钟就复用）
- 并行分块：保存目录下的 `.parts_<文件名>/`，完成后自动删除；中途失败会保留，重跑同一条命令接着用

## 环境要求

Git Bash (Windows) 上实测；curl、python/python3。代理探测顺序：`BMD_PROXY` env → https 直连 → 127.0.0.1 常见端口 (7890/7897/10808/10809/1080) → `ALL_PROXY`/`https_proxy` env → http 明文直连回落（换链结果强制校验 `*.blackmagicdesign.com` 域名）。所有 curl 都用 `--noproxy` 显式钉死代理行为，`NO_PROXY=*` 或全局 `https_proxy` 不会干扰。

## 失败排查

- `link` 报 403 且重试无效：限流了，等 1 小时，或换网络出口
- `probe` 大量 000：正常，多数区域边缘节点从国内不可达，看排上名的即可
- `probe` **全部** 000 且一分钟内"测完"：不是网络问题，是参数层错误（典型：候选列表 `~/.bmd/cand.txt` 行尾带 `\r`）
- `download` 反复断：看日志 rc 码；rc=28 超时会换节点，rc=56 断线会续传
- 出现 `.parts_<文件名>` 目录：并行模式的分块，没下完时会保留；重跑同一条命令续传
- 校验失败：删掉残文件重跑，断点续传不会自动修复坏块

## 没有实测记录的部分

- **海外直连路径**（API 可 https 直达、跳过优选那条分支）：没有在海外网络上跑过
- **Linux / macOS / WSL**：只在 Git Bash 上测过；并行模式用到的 `tail -c`、`stat -f` 兜底没有在 BSD 环境验证过
- **分块并行（v1.3.0 重写）**：用 MB 级故障注入回归测过，也在真实的 9.65GB 文件上跑通过（注入断线触发自动切换，CRC 通过）；还没在真实拥堵网络里自然触发过。它是在断线/拥堵时兜底用的，不一定比干净的单连接快——同一天实测：5 节点并行约 16 MB/s，最佳节点单连接一口气跑到过 34 MB/s

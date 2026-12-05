#!/bin/bash
# bmd.sh — Blackmagic 官网(DaVinci Resolve Studio 等)大文件下载一体化工具
# 能力: 自动换最新签名直链(约2h50m寿命) + 断点续传 + CloudFront 全网段优选 + zip CRC 校验
# 依赖: bash + curl + python3；平台: Git Bash(Windows) / Linux / macOS
# 用法: bash bmd.sh link|download|probe ...  (详见 README.md 或 bmd.sh help)
set -u

VERSION="1.3.0"
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"
CACHE="$HOME/.bmd"; mkdir -p "$CACHE"
rm -f "$CACHE/http_warned" 2>/dev/null   # v1.2.0 及之前的"永久只告警一次"标志, 现改为每次运行提示一次
PY=""   # 探测可用的python(跳过Windows商店stub, 它无输出)
for _c in python python3; do
  _p=$(command -v "$_c" 2>/dev/null) || continue
  case "$_p" in *WindowsApps*) continue ;; esac
  if echo '{}' | "$_p" -c "import sys,json" >/dev/null 2>&1; then PY="$_p"; break; fi
done
API="https://www.blackmagicdesign.com"
DLHOST="sw.blackmagicdesign.com"

log() { echo "[$(date '+%F %T')] $*" >&2; }   # 永远走stderr, 不污染被捕获的stdout
fsize() { stat -c %s "$1" 2>/dev/null || stat -f %z "$1" 2>/dev/null || echo 0; }  # GNU/BSD(macOS)兼容
load_edges() { # $1=目标数组名; 从 ips.txt 读前5个IP (不用mapfile, 兼容macOS bash3)
  local _arr=$1 _l; eval "$_arr=()"
  while IFS= read -r _l; do [ -n "$_l" ] && eval "$_arr+=(\"\$_l\")"; done \
    < <(awk '!/^#/{print $1}' "$CACHE/ips.txt" 2>/dev/null | head -5)
}

free_bytes() { df -Pk "$1" 2>/dev/null | awk 'END{ if (NF>=6 && $4 ~ /^[0-9]+$/) print $4*1024 }'; }   # 所在磁盘剩余字节, 取不到则输出空
current_route() { cat "$CACHE/proxy" 2>/dev/null; }
warn_http() { # 走 http 明文路由时每次运行提示一次。apicall 都在 $() 子 shell 里执行, 所以放在主 shell 的调用点
  [ "$(current_route)" = direct-http ] || return 0
  [ "${http_warned:-0}" = 1 ] && return 0
  http_warned=1
  log "⚠️ 没有可用代理, 官网 API 正走 http 明文直连(BMD 边缘对大陆 IP 强制 301 降级, 80 端口可用)"
  log "   明文通道可被窃听或篡改。脚本只校验了返回直链的域名; zip CRC 能发现意外损坏, 但不能证明内容没被改过。建议配置 BMD_PROXY"
}

usage() {
  echo "bmd.sh — Blackmagic 官网大文件下载一体化工具 v$VERSION"
  cat <<'EOF'
用法:
  bmd.sh link <产品> <windows|winarm|mac|linux>
      查最新版本并换取直链, 打印 URL/大小/有效期 (可粘到 IDM/FDM/浏览器)
  bmd.sh download <产品> <windows|winarm|mac|linux> [保存目录] [--no-probe|--probe] [--parallel[=N]]
      全自动下载: 换链 → 优选节点 → 断点续传 → 自动换链/换节点 → zip CRC 校验
      --no-probe   跳过优选测速, 用默认 DNS
      --probe      强制重新优选(忽略缓存; 海外直连型网络默认跳过优选, 用它强制)
      --parallel[=N]  强制分块并行模式(N=worker数, 默认=可用优选节点数, 最多5):
                   各边缘节点带宽独立可叠加, 按块并行下载"文件末尾之后"的部分,
                   已下部分原样保留; 连续3次断线/卡速没下完也会自动切入
  bmd.sh list
      列出官网全目录产品线 (BMD全系: 达芬奇/驱动/固件/Fusion/ATEM/SDK等39条线)
  bmd.sh versions <产品键> [平台]
      按新到旧列出该产品的所有版本 (含需注册标记)
  bmd.sh probe [--quick]
      CloudFront 优选测速, 两段并行(粗筛1MB×并发8 → 前16精测8MB×并发4)
      全量约1-3分钟, --quick 只重测已知节点约半分钟
      结果存 ~/.bmd/ips.txt, 12小时内自动复用

产品键:
  studio                            达芬奇 Studio 最新版(走快捷接口)
                                    (免费版 free 要求完整注册表单, 本脚本不支持, 请去官网页面下载)
  <目录产品键>                      其它BMD软件(走官网全目录), 如 desktop-video / fusion-studio / camera / atem
  <目录产品键>@<版本>               指定历史版本, 如 desktop-video@16.3 (版本号见 versions 输出)

环境变量:
  BMD_PROXY=socks5h://127.0.0.1:10808   手动指定访问官网API用的代理(仅API, 下载永远直连)
  BMD_LIMIT=2097152                     测试模式: 只下载前N字节
  BMD_CHUNK=8388608                     并行模式的分块大小(默认64MB)

缓存目录 ~/.bmd/: 直链(自动按有效期复用) / 目录(12h) / 优选IP排名 / 代理探测结果
EOF
}

# ---------- 代理探测与路由(只用于官网API; 下载文件永远直连) ----------
# 路由 token: direct=https直连 | direct-http=http明文直连 | 其他=经该代理URL的https
# curl 的 NO_PROXY 环境变量优先级高于显式 -x/--proxy: NO_PROXY=* 会把代理测试静默变直连;
# 反之 https_proxy/ALL_PROXY 会让"必须直连"的请求静默走代理。所以每处 curl 都用
# --noproxy 显式钉死: 带代理的请求用空列表(不排除任何主机), 直连的请求用 '*'(排除全部)。
# BMD 自家边缘(openresty, TLS对端持 DigiCert 签发的 *.blackmagicdesign.com 真证书)对大陆
# 来源IP全站强制301降级https→http, 但80端口服务完好——无任何代理时回落 direct-http 换链。
want_test() { # $1=路由token; 判定标准: latest-version 返回JSON
  local base="https://www.blackmagicdesign.com" np='*' px=()
  case "${1:-}" in
    ""|direct) ;;
    direct-http) base="http://www.blackmagicdesign.com" ;;
    *) np=''; px=(-x "$1") ;;
  esac
  curl ${px[@]+"${px[@]}"} --noproxy "$np" -s --connect-timeout 8 -m 15 -A "$UA" \
    -H 'Content-Type: application/json' -X POST "$base/api/support/latest-version" \
    -d '{"product":"davinci-resolve-studio","platform":"windows"}' 2>/dev/null \
    | grep -q '"downloadId"'
}
find_proxy() { # → stdout: 路由token(direct|direct-http|代理URL); 全部候选失败输出空串
  local cached=""
  [ -s "$CACHE/proxy" ] && cached=$(cat "$CACHE/proxy")
  if [ -n "$cached" ]; then
    # 明文路由只缓存 10 分钟: 代理恢复后能自动回到 https, 不会因为一次抖动长期停在明文
    if [ "$cached" = direct-http ]; then
      local ts; ts=$(cat "$CACHE/proxy_ts" 2>/dev/null || echo 0)
      [ $(( $(date +%s) - ts )) -lt 600 ] || cached=""
    fi
    if [ -n "$cached" ] && want_test "$cached"; then echo "$cached"; return; fi
  fi
  local p
  # direct-http(http明文)放最末: 仅当代理与https直连全部不可用时才回落, 避免有可用代理的用户被静默降级成明文
  for p in "${BMD_PROXY:-}" direct \
           "socks5h://127.0.0.1:7890" "socks5h://127.0.0.1:7897" \
           "socks5h://127.0.0.1:10808" "socks5h://127.0.0.1:10809" "socks5h://127.0.0.1:1080" \
           "${ALL_PROXY:-}" "${https_proxy:-}" direct-http; do
    [ -n "$p" ] || continue
    if want_test "$p"; then echo "$p" > "$CACHE/proxy"; date +%s > "$CACHE/proxy_ts"; echo "$p"; return; fi
  done
  echo ""; return
}
set_route() { # $1=find_proxy输出的token → 设置 route_base/route_np/route_px; 空token返回1
  route_base="https://www.blackmagicdesign.com"; route_np='*'; route_px=()
  case "${1:-}" in
    direct) ;;
    direct-http) route_base="http://www.blackmagicdesign.com" ;;   # 告警在主 shell 里做, 见 warn_http
    "") return 1 ;;
    *) route_np=''; route_px=(-x "$1") ;;
  esac
  return 0
}

apicall() { # apicall <method> <path> [data]   (自动带路由/浏览器UA/会话cookie, 缺一样WAF就403)
  local p; p=$(find_proxy)
  set_route "$p" || { echo "PROXY_FAIL"; return; }
  curl ${route_px[@]+"${route_px[@]}"} --noproxy "$route_np" -s --connect-timeout 15 -m 40 -A "$UA" -b "$CACHE/ck" \
    -H 'Content-Type: application/json;charset=UTF-8' \
    -H 'Accept: application/json, text/plain, */*' \
    -H "Origin: $route_base" -H "Referer: $route_base/products/davinciresolve/download" \
    -H 'X-Requested-With: XMLHttpRequest' -X "$1" "$route_base$2" ${3:+-d "$3"}
}

sess() { # 官网WAF要求: POST register 前先访问页面拿会话cookie
  local p; p=$(find_proxy)
  set_route "$p" || return 1
  [ "$p" = "direct-http" ] && rm -f "$CACHE/ck"  # 旧jar中Secure标记的cookie不会随http发送, 重建
  curl ${route_px[@]+"${route_px[@]}"} --noproxy "$route_np" -s -c "$CACHE/ck" --connect-timeout 15 -A "$UA" \
    "$route_base/products/davinciresolve/download" -o /dev/null
}

# ---------- 换直链(带缓存+限流退避) ----------
reg_link() { # $1=downloadId → stdout: 签名直链 (缓存复用+限流退避+域名校验)
  local did=$1 f="$CACHE/url_$did" u exp now i
  if [ -s "$f" ]; then  # 未过期(>10分钟)的链接直接复用, 省限流额度
    u=$(cat "$f"); exp=$(echo "$u" | sed 's/.*Expires=//' | tr -dc '0-9'); now=$(date +%s)
    if [ -n "$exp" ] && [ "$exp" -gt $((now+600)) ]; then echo "$u"; return 0; fi
  fi
  for i in 1 2 3; do
    sess
    u=$(apicall POST "/api/register/us/download/$did" '{"country":"US","origin":"www.blackmagicdesign.com"}')
    if echo "$u" | grep -q '^https\?://'; then
      # http明文路由下换链响应可能被篡改, 强制校验直链域名
      case "$u" in
        https://*.blackmagicdesign.com/*|http://*.blackmagicdesign.com/*) echo "$u" > "$f"; echo "$u"; return 0 ;;
      esac
      log "换链返回的直链域名异常, 拒绝使用: $(echo "$u" | head -c 60)"; return 1
    fi
    if echo "$u" | grep -q 'Must register'; then
      log "该下载项需要完整注册表单, 本脚本只支持免表单项(Studio/驱动/固件等); 请去官网页面下载"; return 1
    fi
    log "换链接失败(第${i}次): $(echo "$u" | head -c 60)  (持续403=限流, 每小时约3次/IP)"
    sleep $((i*20))
  done
  return 1
}

# ---------- 官网全目录 (BMD 全系软件: 驱动/固件/Fusion/ATEM/SDK 等) ----------
fetch_catalog() { # → $CACHE/catalog.json, 缓存12小时
  local f="$CACHE/catalog.json" ts
  if [ -s "$f" ]; then
    ts=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0)
    [ $(( $(date +%s) - ${ts:-0} )) -lt 43200 ] && return 0
  fi
  apicall GET "/api/support/us/downloads.json" > "$f" 2>/dev/null && [ -s "$f" ] && return 0
  log "拉取官网目录失败"; return 1
}

catalog_pick() { # $1=产品 $2=平台 $3=版本(可空) → stdout: "downloadId|名称|是否需注册"; 未匹配返回1
  fetch_catalog || return 1
  local out rc
  out=$("$PY" -c "
import json, sys
prod, plat, ver = sys.argv[2], sys.argv[3], sys.argv[4]
CAT = {'windows':'Windows','winarm':'Windows ARM','mac':'Mac OS X','linux':'Linux'}
plat = CAT.get(plat, plat)
d = json.load(open(sys.argv[1], encoding='utf-8'))
cand = []
for it in d['downloads']:
    platmap = it.get('urls') or {}
    pools = [platmap[plat]] if plat and plat in platmap else (list(platmap.values()) if not plat else [])
    did = ''
    for urls in pools:
        for u in urls or []:
            if u.get('product') == prod:
                did = u.get('downloadId',''); break
        if did: break
    if not did: continue
    if ver and ver not in (it.get('name') or '').split() and ver not in (it.get('downloadTitle','') or it.get('name') or ''):
        continue
    cand.append((it.get('numericDate') or 0, it.get('name') or '?', bool(it.get('requiresRegistration')), did))
if not cand: sys.exit(3)
cand.sort(key=lambda r: -r[0])
_, name, reg, did = cand[0]
print('%s|%s|%s' % (did, name, 'REG' if reg else 'FREE'))" "$CACHE/catalog.json" "$1" "$2" "${3:-}" 2>/dev/null)
  rc=$?
  if [ $rc -eq 3 ] || [ -z "$out" ]; then
    log "目录中未匹配到: $1 $2 ${3:+(版本 $3)}"
    log "用 bmd.sh versions $1 $2 查看可用版本; 注意 studio/free 之外的产品键用 bmd.sh list 查"
    return 1
  fi
  echo "$out"
}

get_link() { # get_link <product> <platform>  → stdout: URL
  # 产品键支持 产品@版本号 (如 desktop-video@16.3) 精确选历史版本
  local key=$1 plat=$2 prod ver
  prod="${key%%@*}"; ver="${key#*@}"; [ "$ver" = "$key" ] && ver=""
  local did=""
  if [ "$prod" = studio ] || [ "$prod" = free ]; then
    local prodname
    case "$prod" in
      studio) prodname="davinci-resolve-studio" ;;
      free)   prodname="davinci-resolve" ;;
    esac
    local vj; vj=$(apicall POST /api/support/latest-version "{\"product\":\"$prodname\",\"platform\":\"$plat\"}")
    [ -n "$vj" ] && [ "$vj" != "PROXY_FAIL" ] || { log "官网API不可达(代理探测失败), 可设 BMD_PROXY=socks5h://ip:端口 重试"; return 1; }
    did=$(echo "$vj" | "$PY" -c "import sys,json;d=(json.load(sys.stdin).get('$plat') or {});print(d.get('downloadId',''))" 2>/dev/null)
    [ -n "$did" ] || { log "查最新版本失败: $(echo "$vj" | head -c 80)"; return 1; }
    log "最新版本: $key $(echo "$vj" | "$PY" -c "import sys,json;d=(json.load(sys.stdin).get('$plat') or {});print('%s.%s b%s'%(d.get('major','?'),d.get('minor','?'),d.get('build','?')))" 2>/dev/null) ($plat)"
  else
    local pick; pick=$(catalog_pick "$prod" "$plat" "$ver") || return 1
    did="${pick%%|*}"
    local rest="${pick#*|}"
    local reg="${rest##*|}"
    local name="${rest%|*}"
    if [ "$reg" = "REG" ]; then
      log "$name 需要完整注册表单, 本脚本只支持免表单项(Studio/驱动/固件等); 请去官网页面下载"; return 1
    fi
    log "目标: $name ($plat)"
  fi
  reg_link "$did"
}

# ---------- CloudFront 优选 ----------
edges_fresh() { # ~/.bmd/ips.txt 存在、有可用节点且 <12h → 真
  [ -s "$CACHE/ips.txt" ] || return 1
  [ "$(grep -c -v '^#' "$CACHE/ips.txt")" -ge 1 ] || return 1  # 优选全灭只剩表头不算有效缓存, 否则会跳过重测12h
  local ts; ts=$(awk 'NR==1{print $2}' "$CACHE/ips.txt" 2>/dev/null)
  [ -n "$ts" ] && [ $(( $(date +%s) - ts )) -lt 43200 ]
}

probe_one() { # $1=IP $2=样本字节 $3=最长秒 $4=结果文件 → 追加 "ip code speed" 行(并发调用)
  local r
  # 双端口注册: http直链(80)与https直链(443)下 --resolve 都能命中, 否则 http URL 时固定无效、测的是随机DNS边缘
  r=$(curl -s --noproxy '*' --resolve "$DLHOST:443:$1" --resolve "$DLHOST:80:$1" -r $POFF-$((POFF+$2-1)) -o /dev/null \
      -w '%{http_code} %{speed_download}' --max-time "$3" -A "$UA" "$PURL" 2>/dev/null)
  echo "$1 $r" >> "$4"
}

probe() { # probe [--quick]  → ~/.bmd/ips.txt (两段并行: 粗筛1MB×并发8 → 前16精测8MB×并发4)
  local quick=false; [ "${1:-}" = "--quick" ] && quick=true
  local url; url=$(get_link studio windows) || return 1
  curl -s --noproxy '*' --connect-timeout 10 "https://d7uri8nf7uskq.cloudfront.net/tools/list-cloudfront-ips" -o "$CACHE/cfips.json" \
    || { log "拉取 CloudFront IP 列表失败"; return 1; }
  "$PY" -c "
import json, sys, ipaddress
d = json.load(open(sys.argv[1], encoding='utf-8'))
ranges = d['CLOUDFRONT_GLOBAL_IP_LIST'] + d['CLOUDFRONT_REGIONAL_EDGE_IP_LIST']
CN = ('120.52','180.163','111.13','223.','119.147','120.253','116.129','36.103','120.232','118.193')
seen, ips = set(), []
for r in ranges:
    first = str(ipaddress.ip_network(r).network_address)
    if first.startswith(CN): continue  # CF中国网段从国内抽测为连接超时, 不可用
    p16 = first.rsplit('.', 2)[0]
    if p16 not in seen:
        seen.add(p16); ips.append(first)
print('\n'.join(ips))" "$CACHE/cfips.json" | tr -d '\r' > "$CACHE/cand.txt"  # Windows python文本输出是CRLF, \r带入--resolve会让curl秒败
  if $quick && [ -s "$CACHE/ips.txt" ]; then  # quick: 只重测上次的可用节点
    awk '!/^#/{print $1}' "$CACHE/ips.txt" > "$CACHE/cand.txt"
  fi
  local len off; len=$(curl -sI --noproxy '*' --connect-timeout 15 -A "$UA" "$url" | tr -d '\r' | awk 'tolower($1)=="content-length:"{print $2}')
  off=$(( ${len:-9600000000} / 2 ))   # 文件中部冷数据, 对所有节点公平
  PURL="$url"; POFF=$off   # 供 probe_one(后台子进程)使用
  local total ip pids=()
  total=$(wc -l < "$CACHE/cand.txt")

  # ---- 第1段: 并行粗筛, 目标是"通且不龟速"(206 且 ≥256KB/s), 排名仅作精测入场券 ----
  log "粗筛 $total 个节点: 每节点1MB样本/最长5秒, 并发8..."
  : > "$CACHE/ips.raw"
  while read -r ip; do
    ip=${ip%$'\r'}; [ -n "$ip" ] || continue   # 双保险: 兜底剥掉可能残留的CR
    probe_one "$ip" 1048576 5 "$CACHE/ips.raw" &
    pids+=($!)
    [ ${#pids[@]} -lt 8 ] || { wait "${pids[@]}"; pids=(); }
  done < "$CACHE/cand.txt"
  [ ${#pids[@]} -gt 0 ] && wait "${pids[@]}"
  local survivors; survivors=$(awk '$2==206 && $3>=262144 {print $1, $3}' "$CACHE/ips.raw" | sort -k2 -rn | head -16 | awk '{print $1}')
  log "粗筛完成: 存活 $(echo "$survivors" | grep -c .) 个"

  # ---- 第2段: 并行精测前16, 大样本定排名; 全军覆没则退回粗筛结果 ----
  local src="$CACHE/ips.raw"
  if [ -n "$survivors" ]; then
    log "精测存活前16: 每节点8MB样本/最长8秒, 并发4..."
    : > "$CACHE/ips2.raw"
    pids=()
    for ip in $survivors; do
      probe_one "$ip" 8388608 8 "$CACHE/ips2.raw" &
      pids+=($!)
      [ ${#pids[@]} -lt 4 ] || { wait "${pids[@]}"; pids=(); }
    done
    [ ${#pids[@]} -gt 0 ] && wait "${pids[@]}"
    awk '$2==206 && $3>0' "$CACHE/ips2.raw" | grep -q . && src="$CACHE/ips2.raw"
  fi
  awk -v ts="$(date +%s)" -v d="$(date '+%F %T')" \
      'BEGIN{print "# "ts" "d} $2==206 && $3>0 {print $1, $3}' "$src" | sort -k2 -rn > "$CACHE/ips.txt"
  log "优选完成, 可用节点 $(($(wc -l < "$CACHE/ips.txt")-1)) 个, Top5:"
  sed -n '2,6p' "$CACHE/ips.txt" | awk '{printf "  %-16s %6.2f MB/s\n", $1, $2/1048576}'
}

# ---------- 目录查询子命令 ----------
cmd_list() { # list: 列出官网全目录的产品线
  fetch_catalog || return 1
  warn_http
  "$PY" -c "
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
prods = {}
for it in d['downloads']:
    for urls in (it.get('urls') or {}).values():
        for u in urls or []:
            e = prods.setdefault(u.get('product','?'), [0, False])
            e[0] += 1
            e[1] = e[1] or bool(it.get('requiresRegistration'))
print('%-30s %6s  %s' % ('产品键','下载项',''))
for k in sorted(prods):
    n, reg = prods[k]
    print('%-30s %6d  %s' % (k, n, '(部分版本需注册表单)' if reg else ''))
print()
print('查看版本: bmd.sh versions <产品键> [平台]   下载: bmd.sh download <产品键> <平台> [@版本见versions]')" "$CACHE/catalog.json"
}

cmd_versions() { # versions <产品键> [平台]: 按新到旧列版本
  fetch_catalog || return 1
  warn_http
  "$PY" -c "
import json, sys
prod = sys.argv[2]
CAT = {'windows':'Windows','winarm':'Windows ARM','mac':'Mac OS X','linux':'Linux'}
plat = CAT.get(sys.argv[3], sys.argv[3]) if len(sys.argv) > 3 else ''
d = json.load(open(sys.argv[1], encoding='utf-8'))
rows = {}
for it in d['downloads']:
    platmap = it.get('urls') or {}
    pools = [platmap[plat]] if plat and plat in platmap else (list(platmap.values()) if not plat else [])
    hit = False
    for urls in pools:
        for u in urls or []:
            if u.get('product') == prod: hit = True; break
        if hit: break
    if not hit: continue
    key = it.get('name') or '?'
    e = rows.setdefault(key, [it.get('numericDate') or 0, it.get('date') or '', bool(it.get('requiresRegistration'))])
    e[0] = max(e[0], it.get('numericDate') or 0)
if not rows:
    print('未找到产品: %s  (产品键用 bmd.sh list 查)' % prod, file=sys.stderr); sys.exit(1)
print('%-14s %-52s %s' % ('日期','版本',''))
for name in sorted(rows, key=lambda k: -rows[k][0]):
    _, dt, reg = rows[name]
    print('%-14s %-52s %s' % (dt, name, '[需注册表单]' if reg else ''))" "$CACHE/catalog.json" "$1" "${2:-}"
}

# ---------- 下载 ----------
verify_zip() { # $1=文件路径 → 返回 0=CRC通过  3=未做CRC(非zip或测试模式, 只核对了字节数)  1=CRC失败
  [ -z "${BMD_LIMIT:-}" ] || return 3
  [[ "$1" == *.zip ]] || return 3
  local zpath="$1"
  command -v cygpath >/dev/null 2>&1 && zpath=$(cygpath -w "$zpath")  # env变量不做MSYS自动转换,需手动转Windows路径
  log "zip CRC 校验中(9-10GB约需1-3分钟)..."
  local crc; crc=$(BMD_ZIP="$zpath" "$PY" -c "
import os, zipfile
p = os.environ['BMD_ZIP']
bad = zipfile.ZipFile(p).testzip()
print('CRC_OK' if bad is None else 'CRC_BAD:'+bad)")
  log "CRC: $crc"
  [ "$crc" = "CRC_OK" ] && return 0
  return 1
}

finish_download() { # $1=文件路径: 字节数已核对一致后做内容校验, 如实打印结论 → 0=成功
  verify_zip "$1"
  local vrc=$?
  case $vrc in
    0) log "✅ 大小一致, zip CRC 校验通过: $1" ;;
    3) log "✅ 大小一致: $1"
       log "ℹ️ 未做内容校验(非 zip 文件或 BMD_LIMIT 测试模式), 只核对了字节数" ;;
    *) log "❌ zip CRC 校验失败! 删除残文件重跑"; return 1 ;;
  esac
  return 0
}

# ---------- 分块并行下载(全网段拥堵 / 频繁断线模式) ----------
# 2026-10-28 实测: 拥堵时所有边缘节点单路径都被限速, 但不同节点的路径带宽互相独立,
# 多 worker 各钉一个节点按块并行, 总吞吐可叠加。
# v1.3.0 重写, 三条原则:
#  1) 单线程已下的文件原样保留, 并行只下载"文件末尾之后"的部分, 不拷贝、不删除已有数据。
#     (v1.2.0 是先删掉残档再从头下, 而且磁盘峰值要 2 倍文件大小)
#  2) worker 在块内断点续传, 连接频繁被重置(rc=56)时也能推进。(v1.2.0 每次断开都从块头重下)
#  3) 收尾时按顺序把块追加到文件末尾, 追加成功的块随即删除。任何时刻文件都是有效前缀,
#     中途失败后单线程可以从文件末尾直接续传。
pd_truncate() { # $1=文件 $2=保留的字节数(其后的内容截掉)
  local f="$1"
  command -v cygpath >/dev/null 2>&1 && f=$(cygpath -w "$f")
  "$PY" -c "import sys; open(sys.argv[1],'r+b').truncate(int(sys.argv[2]))" "$f" 2>/dev/null \
    || log "❌ 截断 $1 失败, 请手动处理后再重跑"
}

pd_renew() { # 带锁换链: 并发 worker 只有一个真正调用, 其余等待后重读
  local lock="$CACHE/renew.lock" waited=0 age new
  until mkdir "$lock" 2>/dev/null; do
    age=$(( $(date +%s) - $(stat -c %Y "$lock" 2>/dev/null || stat -f %m "$lock" 2>/dev/null || echo 0) ))
    [ "$age" -gt 120 ] && { rm -rf "$lock"; continue; }   # 超过120s的锁视为残留(进程被杀), 强制接管
    sleep 5; waited=$((waited+5)); [ $waited -ge 90 ] && return 1
  done
  new=$(bash "$0" link "$1" "$2" 2>/dev/null | grep -m1 '^https\?://')
  rm -rf "$lock"
  if [ -n "$new" ]; then echo "$new" > "$CACHE/pd_url"; return 0; fi
  return 1
}

pd_bounds() { # $1=块号 → 设置 pd_ns pd_ne(块的原始范围) pd_start pd_want(实际要下的范围; 0 表示已被文件覆盖)
  pd_ns=$(( pd_base + $1 * pd_chunk ))
  pd_ne=$(( pd_ns + pd_chunk )); [ "$pd_ne" -gt "$pd_expected" ] && pd_ne=$pd_expected
  pd_start=$pd_ns; [ "$pd_start" -lt "$pd_s0" ] && pd_start=$pd_s0
  pd_want=$(( pd_ne - pd_start ))
}

pd_part_ok() { # $1=块文件 $2=应有的字节数
  [ -s "$1" ] && [ "$(fsize "$1")" = "$2" ]
}

pd_count() { # stdout: "<已完成块数> <未完成块数>"
  local k d=0 m=0
  for (( k=0; k<pd_total; k++ )); do
    pd_bounds "$k"; [ "$pd_want" -gt 0 ] || continue
    if pd_part_ok "$pd_parts/part_$(printf '%04d' $k)" "$pd_want"; then d=$((d+1)); else m=$((m+1)); fi
  done
  echo "$d $m"
}

pd_bytes() { # stdout: 分块目录内文件的总字节数
  local f s=0
  for f in "$pd_parts"/* "$pd_parts"/.[!.]*; do [ -f "$f" ] && s=$(( s + $(fsize "$f") )); done
  echo "$s"
}

pd_worker() { # $1=worker编号: 轮到自己名下的块逐块下载, 块内断点续传(进度存 part_XXXX.part)
  local w=$1 k p tmp piece edge tries rc have
  for (( k=w; k<pd_total; k+=pd_nwork )); do
    [ -f "$pd_parts/.write_error" ] && return
    pd_bounds "$k"; [ "$pd_want" -gt 0 ] || continue
    p="$pd_parts/part_$(printf '%04d' $k)"
    pd_part_ok "$p" "$pd_want" && continue
    tmp="$p.part"
    have=$(fsize "$tmp"); [ "$have" -le "$pd_want" ] || { rm -f "$tmp"; have=0; }
    for tries in 1 2 3 4 5 6 7 8; do
      [ "$have" -lt "$pd_want" ] || break
      edge=${pd_edges[$(( (k + tries - 1) % ${#pd_edges[@]} ))]}
      piece="$tmp.try.$$"
      curl -sf --noproxy '*' --resolve "$DLHOST:443:$edge" --resolve "$DLHOST:80:$edge" \
           -r $((pd_start+have))-$((pd_start+pd_want-1)) -o "$piece" \
           --connect-timeout 15 --speed-time 45 --speed-limit 20480 -A "$UA" \
           "$(cat "$CACHE/pd_url")" 2>/dev/null
      rc=$?
      if [ -s "$piece" ]; then cat "$piece" >> "$tmp"; fi   # 断线前已收到的字节先并进进度, 下次从断点接着要
      rm -f "$piece"
      have=$(fsize "$tmp")
      if [ "$have" -eq "$pd_want" ]; then mv -f "$tmp" "$p"; break; fi
      if [ $rc -eq 22 ]; then
        log "块$k HTTP 错误(多半是链接过期), 带锁换链..."
        pd_renew "$pd_key" "$pd_plat" || sleep 30
      elif [ $rc -eq 23 ] || [ $rc -eq 37 ]; then
        log "块$k 写入失败(磁盘已满或没有写权限)"
        : > "$pd_parts/.write_error"; return
      else
        [ $tries -lt 8 ] && sleep $(( tries < 4 ? tries : 3 ))
      fi
    done
  done
}

parallel_download() { # <key> <plat> <url> <outdir> <fname> <expected> <workers>
  # → 0=已拼完(校验交给调用方)  1=没能下完, 可回退单线程(文件仍是有效前缀)  2=收尾失败, 直接停
  pd_key=$1; pd_plat=$2; pd_url=$3; pd_outdir=$4; pd_fname=$5; pd_expected=$6
  pd_chunk=${BMD_CHUNK:-67108864}   # 64MB/块
  pd_nwork=$7
  pd_edges=(); load_edges pd_edges
  [ ${#pd_edges[@]} -ge 2 ] || { log "并行模式需要至少 2 个优选节点, 当前只有 ${#pd_edges[@]} 个"; return 1; }
  pd_parts="$pd_outdir/.parts_$pd_fname"
  pd_file="$pd_outdir/$pd_fname"
  pd_s0=$(fsize "$pd_file")          # 进入并行时文件已有的字节数: 原样保留, 并行只下其后的部分
  [ "$pd_s0" -lt "$pd_expected" ] || return 0
  mkdir -p "$pd_parts" || return 2
  find "$pd_parts" -name '*.try.*' -delete 2>/dev/null   # 上次被杀的 worker 留下的碎片
  rm -f "$pd_parts/.write_error"
  echo "$pd_url" > "$CACHE/pd_url"

  # 块的划分沿用上次的基准; 对不上(文件比基准还短)就清空重来
  pd_base=$(cat "$pd_parts/base" 2>/dev/null || echo "$pd_s0")
  case "$pd_base" in ''|*[!0-9]*) pd_base=$pd_s0 ;; esac
  if [ "$pd_base" -gt "$pd_s0" ] || [ "$pd_base" -ge "$pd_expected" ]; then
    rm -rf "$pd_parts"; mkdir -p "$pd_parts"; pd_base=$pd_s0
  fi
  echo "$pd_base" > "$pd_parts/base"
  pd_total=$(( (pd_expected - pd_base + pd_chunk - 1) / pd_chunk ))

  # 两次并行之间文件可能被单线程续传过: 已被文件覆盖的块作废; 跨界的块裁掉头部(没下完的重下)
  local k p live=0
  for (( k=0; k<pd_total; k++ )); do
    pd_bounds "$k"
    p="$pd_parts/part_$(printf '%04d' $k)"
    if [ "$pd_want" -le 0 ]; then rm -f "$p" "$p.part"; continue; fi
    live=$((live+1))
    if [ "$pd_start" -gt "$pd_ns" ]; then
      if [ -s "$p" ]; then tail -c +$(( pd_start - pd_ns + 1 )) "$p" > "$p.cut" && mv -f "$p.cut" "$p"
      else rm -f "$p.part"; fi
    fi
  done

  # 空间: 还要下载的部分 + 收尾时一个块的余量(块追加进文件、删除之前短暂并存)
  local need free; need=$(( pd_expected - pd_s0 - $(pd_bytes) + pd_chunk )); [ "$need" -lt 0 ] && need=0
  free=$(free_bytes "$pd_outdir")
  if [ -n "$free" ] && [ "$free" -lt "$need" ]; then
    log "并行模式空间不足: 约需 $((need/1024/1024))MB, 该磁盘只剩 $((free/1024/1024))MB, 不进入并行"
    return 1
  fi
  log "并行模式: 已下的 $((pd_s0/1024/1024))MB 原样保留, 只下其后 $(( (pd_expected-pd_s0)/1024/1024 ))MB: $live 块 × $((pd_chunk/1024/1024))MB, $pd_nwork worker"

  local round=0 wasted=0 before after stats w pid alive tick
  local -a wpids tmp_edges
  while :; do
    round=$((round+1)); [ $round -gt 400 ] && { log "并行模式轮次用尽, 已下的块保留在 $pd_parts"; return 1; }
    if [ $wasted -ge 1 ]; then   # 上一轮毫无进展: 节点排名可能已经变了
      log "上一轮没有进展, 重测优选刷新节点表..."
      probe --quick >/dev/null 2>&1 && { tmp_edges=(); load_edges tmp_edges; [ ${#tmp_edges[@]} -ge 1 ] && pd_edges=("${tmp_edges[@]}"); }
    fi
    before=$(pd_bytes)
    wpids=(); tick=0
    for (( w=0; w<pd_nwork; w++ )); do pd_worker $w & wpids+=($!); done
    while :; do   # 等worker, 每30秒报一次进度
      alive=0; for pid in "${wpids[@]}"; do kill -0 "$pid" 2>/dev/null && alive=1; done
      [ "$alive" -eq 1 ] || break
      sleep 10; tick=$((tick+1))
      [ $((tick % 3)) -eq 0 ] && log "并行进行中: 已完成 $(pd_count | awk '{print $1"/"$1+$2}') 块"
    done
    wait
    if [ -f "$pd_parts/.write_error" ]; then log "磁盘写入失败, 中止(已下的块保留在 $pd_parts)"; return 2; fi
    stats=$(pd_count); before_ok=${stats% *}; after_miss=${stats#* }
    [ "$after_miss" -eq 0 ] && break
    after=$(pd_bytes)
    if [ "$after" -gt "$before" ]; then wasted=0; else wasted=$((wasted+1)); fi
    log "第${round}轮结束: 已完成 ${before_ok} 块, 还差 ${after_miss} 块$([ $wasted -gt 0 ] && echo ' (本轮没有进展)')"
    [ $wasted -ge 3 ] && { log "连续 3 轮没有进展, 放弃并行(已下的块保留在 $pd_parts)"; return 1; }
  done

  # ---- 收尾: 按顺序把块追加到文件末尾, 追加成功的块随即删除 ----
  log "全部块齐, 按顺序追加到文件末尾..."
  local committed=$pd_s0
  for (( k=0; k<pd_total; k++ )); do
    pd_bounds "$k"; [ "$pd_want" -gt 0 ] || continue
    p="$pd_parts/part_$(printf '%04d' $k)"
    if ! cat "$p" >> "$pd_file" || [ "$(fsize "$pd_file")" -ne $(( committed + pd_want )) ]; then
      log "❌ 追加块$k 失败(多半是磁盘已满), 把文件截回 $committed 字节; 分块保留在 $pd_parts"
      pd_truncate "$pd_file" "$committed"
      return 2
    fi
    committed=$(( committed + pd_want ))
    rm -f "$p"
  done
  rm -rf "$pd_parts"
  return 0
}

rotate_edge() { # $1=原因: 换到下一个优选节点(edges/ei/stall 是调用方的全局变量)
  [ "${#edges[@]}" -gt 1 ] || return 0
  ei=$(( (ei+1) % ${#edges[@]} ))
  log "$1, 切换节点 → ${edges[$ei]} (第${stall}次)"
}

cmd_download() { # download <产品> <平台> [保存目录] [--no-probe|--probe] [--parallel[=N]]
  local key=$1 plat=$2 outdir="." noprobe=false forceprobe=false parallel=false workers=5 a
  shift 2
  for a in "$@"; do
    case "$a" in
      --no-probe) noprobe=true ;;
      --probe) forceprobe=true ;;
      --parallel) parallel=true ;;
      --parallel=*) parallel=true; workers="${a#--parallel=}" ;;
      -*) log "未知选项: $a"; usage >&2; return 1 ;;
      *) outdir="$a" ;;
    esac
  done
  case "$workers" in ''|*[!0-9]*|0) log "--parallel=N 的 N 必须是正整数"; return 1 ;; esac
  # Git Bash 下 "D:/中文目录" 风格路径: MSYS stat 可能拿不到大小, 续传判断失效会从0重写文件
  # (实测踩坑)。统一转成 /d/... MSYS 风格, stat 与 原生curl(经MSYS参数转换) 都能正确处理。
  case "$outdir" in [A-Za-z]:[/\\]*) command -v cygpath >/dev/null 2>&1 && outdir=$(cygpath -u "$outdir") ;; esac
  mkdir -p "$outdir" || return 1
  local url; url=$(get_link "$key" "$plat") || return 1
  warn_http
  local fname; fname=$(basename "${url%%\?*}")
  local expected; expected=$(curl -sI --noproxy '*' --connect-timeout 15 -A "$UA" "$url" | tr -d '\r' | awk 'tolower($1)=="content-length:"{print $2}')
  [ -n "${BMD_LIMIT:-}" ] && expected=$BMD_LIMIT   # 测试模式: 只下前N字节
  [ -n "$expected" ] || { log "HEAD 获取大小失败"; return 1; }
  log "文件: $fname  大小: $expected 字节  保存到: $outdir"

  # 磁盘空间: 至少要有"还没下的字节数"(并行模式另需一个块的余量, 进入并行时再查)
  local have free
  have=$(fsize "$outdir/$fname"); free=$(free_bytes "$outdir")
  if [ -z "$free" ]; then log "ℹ️ 取不到磁盘剩余空间, 跳过空间检查"
  elif [ "$free" -lt $(( expected - have )) ]; then
    log "❌ 磁盘空间不足: 还需 $(( (expected-have)/1024/1024 ))MB, 该磁盘只剩 $(( free/1024/1024 ))MB"; return 1
  fi

  if ! $noprobe; then
    local route; route=$(current_route)   # get_link 刚刷新过的 API 路由
    if $forceprobe; then
      probe || log "测速失败, 回退默认DNS"
    elif [ "$route" = "direct" ]; then
      log "API 可 https 直达(海外型网络), 跳过前置优选; 默认DNS不佳时会在断流后自动触发测速"
    elif edges_fresh; then
      log "用近期优选缓存, 最快节点: $(awk 'NR==2{print $1" ("int($2/1048576*100)/100" MB/s)"}' "$CACHE/ips.txt")"
    else
      log "无近期(<12h)优选结果, 先两段并行测速(约1-3分钟)..."
      probe || log "测速失败, 回退默认DNS"
    fi
  fi
  local edges=(); load_edges edges
  local ei=0 tries=0 stall=0 fails=0 min_gain=$((1<<20)) prc
  while :; do
    local size; size=$(fsize "$outdir/$fname")
    if [ "$size" -ge "$expected" ]; then
      log "下载完成: $size 字节"
      finish_download "$outdir/$fname" || return 1
      rm -rf "$outdir/.parts_$fname"   # 单线程下完时, 清掉并行模式可能留下的分块
      return 0
    fi
    # 强制并行模式: 优选节点>=2个时直接进入
    if $parallel && [ ${#edges[@]} -ge 2 ]; then
      [ "$workers" -gt ${#edges[@]} ] && workers=${#edges[@]}   # worker 数不超过可用节点数
      parallel_download "$key" "$plat" "$url" "$outdir" "$fname" "$expected" "$workers"; prc=$?
      [ $prc -eq 2 ] && return 1     # 收尾失败(如磁盘满): 文件仍是有效前缀, 分块保留, 直接停
      [ $prc -eq 0 ] && continue     # 已拼完 → 回到循环顶部核对大小并校验
      log "并行模式未成功, 回退单线程续传"; parallel=false
    fi
    tries=$((tries+1)); [ $tries -gt 2000 ] && { log "重试次数用尽, 重跑本命令可续传"; return 1; }
    local res=() range=(-C -)
    [ -n "${BMD_LIMIT:-}" ] && range=(-r 0-$((expected-1)))   # 测试模式: 只要前N字节
    [ ${#edges[@]} -gt 0 ] && res=(--resolve "$DLHOST:443:${edges[$ei]}" --resolve "$DLHOST:80:${edges[$ei]}")  # 双端口: http直链也钉得住
    log "try=$tries 已下 $((size/1024/1024))MB/$((expected/1024/1024))MB ($(awk "BEGIN{printf \"%.1f%%\", $size*100/$expected}")) 节点=${edges[$ei]:-默认DNS}"
    local http; http=$(curl -sfL --noproxy '*' "${range[@]}" -o "$outdir/$fname" --connect-timeout 15 \
        --speed-time 45 --speed-limit 102400 -A "$UA" ${res[@]+"${res[@]}"} \
        -w '%{http_code}' "$url" 2>/dev/null)
    local rc=$? nsz gain
    nsz=$(fsize "$outdir/$fname"); gain=$(( nsz - size ))
    [ "$nsz" -ge "$expected" ] && continue
    if [ $rc -eq 22 ] && [ "$http" = "403" ]; then
      log "链接过期, 自动换新..."; url=$(get_link "$key" "$plat") || return 1; sleep 2; continue
    fi
    case $rc in
      23|37) log "❌ 写入失败(rc=$rc): 磁盘已满或没有写权限, 中止(已下的进度保留)"; return 1 ;;
      28|7|6|5|35|52)   # 卡速 / 连不上 / 解析失败 / 握手失败 / 空响应: 这个节点不行
        stall=$((stall+1)); rotate_edge "断流(rc=$rc)" ;;
      56|55|18|92|16|29|32)   # 连接中途断开: 本轮几乎没拿到数据才算这个节点不行
        if [ "$gain" -lt "$min_gain" ]; then stall=$((stall+1)); rotate_edge "断线且本轮没拿到数据(rc=$rc)"
        else log "连接中断 rc=$rc, 本轮已下 $((gain/1024/1024))MB, 2秒后原节点续传"; fi ;;
      *) log "断开 rc=$rc http=$http, 本轮+$((gain/1024/1024))MB, 2秒后续传" ;;
    esac
    fails=$((fails+1))
    # 自动降级: 连续 3 次没能一口气下完(断线或卡速)且节点>=3 → 分块并行(已下部分原样保留)
    if [ "$parallel" = false ] && [ $fails -ge 3 ] && [ ${#edges[@]} -ge 3 ]; then
      log "连续${fails}次没能下完, 切换分块并行模式"
      parallel_download "$key" "$plat" "$url" "$outdir" "$fname" "$expected" "$(( ${#edges[@]} > 5 ? 5 : ${#edges[@]} ))"; prc=$?
      [ $prc -eq 2 ] && return 1
      [ $prc -eq 0 ] && continue
      log "并行模式未成功, 继续单线程轮换"; parallel=true; stall=0; fails=0; continue
    fi
    local rth=6; [ ${#edges[@]} -eq 0 ] && rth=2   # 手里没有优选节点时更早触发重测
    if [ $stall -ge $rth ]; then
      log "连续${stall}次断流, 重测优选..."
      probe && load_edges edges
      ei=0; stall=0
    fi
    sleep 2
  done
}

cmd_link() { # link <产品> <平台>
  local url; url=$(get_link "$1" "$2") || return 1
  warn_http
  local exp; exp=$(echo "$url" | sed 's/.*Expires=//' | tr -dc '0-9')
  local len; len=$(curl -sI --noproxy '*' --connect-timeout 15 -A "$UA" "$url" | tr -d '\r' | awk 'tolower($1)=="content-length:"{print $2}')
  echo "文件: $(basename "${url%%\?*}")"
  echo "大小: ${len:-?} 字节"
  echo "有效期至: $("$PY" -c "import time;print(time.strftime('%F %T', time.localtime($exp)))") (剩 $(( (exp-$(date +%s))/60 )) 分钟)"
  echo
  echo "$url"
  echo
  echo "提示: 链接寿命约2小时50分, 过期重新跑本命令即可; 可粘到浏览器/IDM立即下载"
}

case "${1:-}" in
  link)     shift; cmd_link "${1:-studio}" "${2:-windows}" ;;
  download) shift; cmd_download "${1:-studio}" "${2:-windows}" "${@:3}" ;;
  probe)    shift; probe "${1:-}" ;;
  list)     cmd_list ;;
  versions) shift; cmd_versions "${1:?用法: versions <产品键> [平台]}" "${2:-}" ;;
  help|-h|--help) usage ;;
  *) usage >&2; exit 1 ;;
esac

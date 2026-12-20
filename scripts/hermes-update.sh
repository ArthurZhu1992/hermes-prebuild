#!/usr/bin/env bash
# hermes-update.sh — Linux 端预编译产物同步器
#
# 探测本机 Hermes 安装 → 按渠道取目标版本 → 下载 hermes-prebuild 的产物 →
# 校验 manifest / 烘焙 stamp / receipt → 备份并覆盖 → 可选运行 hermes update。
#
# 校验不过什么都不改；覆盖失败自动回滚。永远不碰 HERMES_HOME 里的数据。
#
# 用法：
#   ./hermes-update.sh                      # 交互菜单
#   ./hermes-update.sh --diagnose           # 只看状态
#   ./hermes-update.sh --ref v0.23.1 --yes  # 非交互直接干
#   ./hermes-update.sh --check              # 只报有没有产物/差多少，不下载（菜单里的 1）
#   ./hermes-update.sh --dry-run            # 下载并全部校验通过但不落地
#   ./hermes-update.sh --skip-update        # 只覆盖，不跑 hermes update
#   ./hermes-update.sh --rollback           # 回滚上一次覆盖
#   ./hermes-update.sh --proxy 127.0.0.1:7890        # 指定代理（ip:port 默认 http）
#   ./hermes-update.sh --proxy socks5://10.0.0.2:1080
#   ./hermes-update.sh --no-proxy           # 忽略系统代理，强制直连
#   ./hermes-update.sh --source release     # auto(默认) | artifact | release
#   ./hermes-update.sh --flavor cli         # auto(默认) | desktop | cli —— 纯 CLI 机器/桌面机显式指定
#
#
# 代理来源优先级：--proxy > 环境变量(HTTPS_PROXY/ALL_PROXY/HTTP_PROXY) > GNOME 系统代理 > 直连
set -uo pipefail

BUILDER_REPO="${BUILDER_REPO:-ArthurZhu1992/hermes-prebuild}"
UPSTREAM="${UPSTREAM:-NousResearch/hermes-agent}"
REF=""; DIAGNOSE=0; DRY_RUN=0; CHECK_ONLY=0; YES=0; SKIP_UPDATE=0; ROLLBACK=0; FLAVOR=auto; KILL_DESKTOP=0; SKIP_SOURCE=0
PROXY_URL="${PROXY_URL:-}"; SKIP_PROXY=0
SOURCE="${SOURCE:-auto}"   # auto | artifact | release
STAMP_TS=$(date +%Y%m%d-%H%M%S)

while [ $# -gt 0 ]; do
  case "$1" in
    --ref) REF="$2"; shift 2;;
    --ref=*) REF="${1#*=}"; shift;;
    --proxy) PROXY_URL="$2"; shift 2;;
    --proxy=*) PROXY_URL="${1#*=}"; shift;;
    --no-proxy) SKIP_PROXY=1; shift;;
    --source) SOURCE="$2"; shift 2;;
    --source=*) SOURCE="${1#*=}"; shift;;
    --diagnose) DIAGNOSE=1; shift;;
    --check) CHECK_ONLY=1; shift;;
    --kill-desktop) KILL_DESKTOP=1; shift;;
    --skip-source) SKIP_SOURCE=1; shift;;
    --flavor) FLAVOR="$2"; shift 2;;
    --dry-run) DRY_RUN=1; shift;;
    -y|--yes) YES=1; shift;;
    --skip-update) SKIP_UPDATE=1; shift;;
    --rollback) ROLLBACK=1; shift;;
    -h|--help) sed -n '2,26p' "$0"; exit 0;;
    *) echo "未知参数: $1" >&2; exit 2;;
  esac
done

c() { printf '\033[%sm%s\033[0m\n' "$1" "$2"; }
say() { c '0;37' "$1"; }
ok()  { c '0;32' "  OK   $1"; }
warn(){ c '0;33' "  !!   $1"; }
die() { c '0;31' "  XX   $1"; exit 1; }
head_() { c '0;36' "$1"; }

ARCH=$(uname -m); case "$ARCH" in x86_64) ARCH=x64;; aarch64) ARCH=arm64;; esac

# ─── 0. 代理 ────────────────────────────────────────────────────────────────
PX=""; PX_SRC="无（直连）"
detect_proxy() {
  if [ "$SKIP_PROXY" = 1 ]; then PX=""; PX_SRC="已禁用(--no-proxy)"; return; fi
  if [ -n "$PROXY_URL" ]; then
    case "$PROXY_URL" in *://*) PX="$PROXY_URL";; *) PX="http://$PROXY_URL";; esac
    PX_SRC="命令行 --proxy"; return
  fi
  # 1) 环境变量
  local v
  for v in "${HTTPS_PROXY:-}" "${https_proxy:-}" "${ALL_PROXY:-}" "${all_proxy:-}" "${HTTP_PROXY:-}" "${http_proxy:-}"; do
    if [ -n "$v" ]; then
      # 环境变量的值和 --proxy 一样可能是裸 host:port，补齐协议头（curl -x 缺协议会按 http 猜，
      # 但显示与后续拼接会错乱）
      case "$v" in *://*) PX="$v";; *) PX="http://$v";; esac
      PX_SRC="环境变量"; return
    fi
  done
  # 2) GNOME 系统代理（Linux 桌面）
  if command -v gsettings >/dev/null 2>&1; then
    local mode h p sch
    mode=$(gsettings get org.gnome.system.proxy mode 2>/dev/null | tr -d "'")
    if [ "$mode" = "manual" ]; then
      for sch in http https socks; do
        h=$(gsettings get "org.gnome.system.proxy.$sch" host 2>/dev/null | tr -d "'")
        p=$(gsettings get "org.gnome.system.proxy.$sch" port 2>/dev/null)
        if [ -n "$h" ] && [ "${p:-0}" != "0" ]; then
          if [ "$sch" = socks ]; then PX="socks5://$h:$p"; else PX="http://$h:$p"; fi
          PX_SRC="GNOME 系统代理($sch)"; return
        fi
      done
    fi
  fi
}

apply_proxy() {
  if [ -n "$PX" ]; then
    export HTTPS_PROXY="$PX" HTTP_PROXY="$PX" ALL_PROXY="$PX"
    export https_proxy="$PX" http_proxy="$PX" all_proxy="$PX"
    export NO_PROXY="localhost,127.0.0.1,::1"
  fi
}

test_proxy() {
  [ -z "$PX" ] && return 0
  say "  探测代理 $PX ..."
  local code
  code=$(curl -sS -o /dev/null -w '%{http_code}' -x "$PX" --connect-timeout 10 --max-time 20 https://api.github.com/ 2>/dev/null)
  if [ "$code" = "200" ]; then ok '代理可用（api.github.com → 200）'; return 0; fi
  warn "代理没通（返回 '$code'）：用 --proxy 换一个，或 --no-proxy 直连"
  return 1
}

# ─── 1. 探测 ────────────────────────────────────────────────────────────────
HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
INSTALL_DIR="$HERMES_HOME/hermes-agent"

probe() {
  python3 - "$HERMES_HOME" "$INSTALL_DIR" <<'PY'
import json, os, shutil, subprocess, sys
home, d = sys.argv[1], sys.argv[2]
out = {"home": home, "dir": d, "exists": os.path.isdir(d), "version": "unknown",
       "commit": "unknown", "channel": "unknown", "payload": "unknown", "mech": "unknown",
       "desktop": False, "node": "unknown", "cli": shutil.which("hermes") or ""}
st = os.path.join(d, "install-stamp.json")
if os.path.isfile(st):
    try:
        s = json.load(open(st, encoding="utf-8-sig"))
        out.update(version=s.get("displayVersion") or "unknown", commit=s.get("commit") or "unknown",
                   payload=s.get("payload") or "unknown", mech=s.get("updateMechanism") or "unknown")
        if s.get("branch"): out["channel"] = s["branch"]
        # 没记录渠道时按 stamp 推：distance=0 = 停在 release tag 上（stable），否则在 tag 之后（main）
        if out["channel"] == "unknown" and s.get("distance") is not None:
            out["channel"] = "stable" if int(s["distance"]) == 0 else "main"
    except Exception: pass
else:
    out["payload"] = "legacy"
cfg = os.path.join(home, "config.yaml")
if os.path.isfile(cfg):
    import re
    m = re.search(r"^\s+channel:\s*(\S+)", open(cfg, encoding="utf-8", errors="replace").read(), re.M)
    if m: out["channel"] = m.group(1).strip("\"'")
lk = os.path.join(d, "pm/lock.json")
if os.path.isfile(lk):
    try: out["node"] = json.load(open(lk, encoding="utf-8"))["packages"]["node"]["version"]
    except Exception: pass
for p in ("apps/desktop/release/linux-unpacked/Hermes", "apps/desktop/release/linux-unpacked/hermes"):
    if os.path.isfile(os.path.join(d, p)): out["desktop"] = True
out["free_gb"] = round(shutil.disk_usage(home if os.path.isdir(home) else "/").free / 2**30, 1)
print(json.dumps(out))
PY
}

jget() { printf '%s' "$PROBE" | python3 -c "import json,sys;print(json.load(sys.stdin)['$1'])"; }
# 装的是桌面版还是纯 CLI 版：--flavor auto|desktop|cli（auto = 看本地有没有 linux-unpacked）
is_desktop() {
  case "${FLAVOR:-auto}" in
    desktop) return 0 ;;
    cli) return 1 ;;
  esac
  [ "$(jget desktop)" = "True" ]
}

show_install() {
  head_ ''
  head_ '── 本机 Hermes 安装 ─────────────────────────────────────────────'
  printf '  HERMES_HOME : %s\n' "$(jget home)"
  printf '  安装目录    : %s\n' "$(jget dir)"
  printf '  版本        : %s\n' "$(jget version)"
  printf '  commit      : %s\n' "$(jget commit)"
  printf '  渠道        : %s\n' "$(jget channel)"
  printf '  形态        : payload=%s  updateMechanism=%s\n' "$(jget payload)" "$(jget mech)"
  if is_desktop; then printf '  桌面壳      : 有 (apps/desktop/release/linux-unpacked)\n'
  else printf '  桌面壳      : 无（纯 CLI）\n'; fi
  printf '  Node 版本   : %s\n' "$(jget node)"
  printf '  磁盘余量    : %s GB\n' "$(jget free_gb)"
  head_ '-----------------------------------------------------------------'
}

[ -d "$INSTALL_DIR" ] || warn "安装目录不存在：$INSTALL_DIR（下面会照常显示，但覆盖会失败）"
PROBE=$(probe)

# ─── 2. 目标版本 ────────────────────────────────────────────────────────────
API_MODE=""; TOKEN=""
init_api() {
  TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
  if command -v gh >/dev/null 2>&1; then
    API_MODE=gh
    [ -n "$TOKEN" ] || { gh auth status >/dev/null 2>&1 && TOKEN=$(gh auth token); }
  else
    API_MODE=curl
    command -v jq >/dev/null 2>&1 || die '这台没有 gh 也没有 jq；装其中任一个即可'
    # 无 token 也能读公开仓库（匿名 60 次/小时），release 通道全程不需要认证
  fi
}

# api_get <path> <jq-filter>；两种后端输出一致
api_get() {
  local path="$1" jqf="$2"
  if [ "$API_MODE" = gh ]; then
    gh api "$path" --jq "$jqf"
  else
    local px=() auth=()
    [ -n "$PX" ] && px=(-x "$PX")
    [ -n "$TOKEN" ] && auth=(-H "Authorization: token $TOKEN")
    curl -fsSL ${px[@]+"${px[@]}"} ${auth[@]+"${auth[@]}"}          -H 'Accept: application/vnd.github+json' -H 'User-Agent: hermes-prebuild'          --retry 2 --connect-timeout 20 "https://api.github.com/$path" | jq -r "$jqf"
  fi
}

resolve_target() {
  init_api
  if [ -n "$REF" ]; then
    T_SHA=$(api_get "repos/$UPSTREAM/commits/$REF" '.sha' 2>/dev/null) || die "解析不了 ref '$REF'"
    T_REF="$REF"; return
  fi
  if [ "$(jget channel)" = "stable" ]; then
    T_REF=$(api_get "repos/$UPSTREAM/releases/latest" '.tag_name')
    T_SHA=$(api_get "repos/$UPSTREAM/commits/$T_REF" '.sha')
  else
    T_REF="main"; T_SHA=$(api_get "repos/$UPSTREAM/commits/main" '.sha')
  fi
}

payload_name() {
  local short="${T_SHA:0:12}"
  if is_desktop; then echo "hermes-linux-$ARCH-$short"; else echo "hermes-cli-linux-$short"; fi
}

find_artifact() {
  short="${T_SHA:0:12}"
  want=$(payload_name)
  ART=$(api_get "repos/$BUILDER_REPO/actions/artifacts?per_page=100" \
        ".artifacts[] | select(.name==\"$want\" and .expired==false) | \"\(.id) \(.size_in_bytes)\"" \
        | sort -k1 -n | tail -1)
  [ -n "${ART:-}" ] || return 1
  ART_ID=${ART%% *}; ART_SIZE=${ART##* }; ART_NAME="$want"; PAYLOAD_KIND=artifact
}

# release 通道：资产名 = <artifact 名>.zip
# 发布结构：只有稳定版一条线 —— tag = 版本号本身（v0.23.1），永久保留，回退锚点
#           main / 分支的滚动产物已停出，main 渠道没有预编译可命中
release_asset() {   # <release-tag> <asset-name>  →  "id size url"
  api_get "repos/$BUILDER_REPO/releases/tags/$1" \
    ".assets[] | select(.name==\"$2\") | \"\(.id) \(.size) \(.browser_download_url)\"" 2>/dev/null
}

find_release_asset() {
  want=$(payload_name)
  local want_zip="$want.zip" line slug slugs=()
  if [ -n "${T_REF:-}" ]; then case "$T_REF" in v*) slugs+=("$T_REF");; esac; fi
  if [ ${#slugs[@]} -eq 0 ]; then
    say "  目标 ref「${T_REF:-?}」不是正式版 tag —— 预编译只出稳定版，这条渠道没有产物（改用 stable 渠道或让 update 本地编译）"
    return 1
  fi
  for slug in "${slugs[@]}"; do
    if line=$(release_asset "$slug" "$want_zip") && [ -n "${line:-}" ]; then
      ART_ID=${line%% *}; line=${line#* }
      ART_SIZE=${line%% *}; ART_URL=${line#* }
      ART_NAME="$want_zip"; PAYLOAD_KIND=release
      say "  命中 release「$slug」"
      return 0
    fi
  done
  return 1
}

locate_payload() {
  case "$SOURCE" in
    artifact) find_artifact ;;
    release)  find_release_asset ;;
    *)        find_release_asset || find_artifact ;;
  esac
}

# ─── 3. 下载 + 校验 ─────────────────────────────────────────────────────────
download() {
  TMP=$(mktemp -d "/tmp/hermes-prebuild.XXXXXX")
  local px=() auth=()
  [ -n "$PX" ] && px=(-x "$PX")
  [ -n "${TOKEN:-}" ] && auth=(-H "Authorization: token $TOKEN")
  say "  下载 $ART_NAME（$((ART_SIZE/1024/1024)) MB，通道=$PAYLOAD_KIND）${PX:+（经代理 $PX）}..."
  if [ "$PAYLOAD_KIND" = release ]; then
    # 优先 api.github.com（资产 id → 302 到 release-assets.githubusercontent.com）：
    # github.com 在国内常被整段 RST，browser_download_url 直接 0 B/s，而 api 域名一般可达。
    local got=0
    if [ -n "${ART_ID:-}" ]; then
      curl -fsSL ${px[@]+"${px[@]}"} ${auth[@]+"${auth[@]}"} -H 'Accept: application/octet-stream' \
           --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 20 \
           -o "$TMP/payload.zip" "https://api.github.com/repos/$BUILDER_REPO/releases/assets/$ART_ID" \
           && got=1
    fi
    if [ "$got" = 0 ]; then
      curl -fsSL ${px[@]+"${px[@]}"} --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 20 \
           -o "$TMP/payload.zip" "$ART_URL" \
           || die 'release 资产下载失败（api 与 github.com 都不通，加 --proxy 再试）'
    fi
  else
    [ -n "$TOKEN" ] || die 'artifact 通道需要 GitHub token；改用 --source release（匿名可下）'
    curl -fsSL ${px[@]+"${px[@]}"} -H "Authorization: token $TOKEN" -H "Accept: application/zip" \
         --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 20 \
         -o "$TMP/payload.zip" "https://api.github.com/repos/$BUILDER_REPO/actions/artifacts/$ART_ID/zip" \
         || die '下载失败（换个 --proxy 或检查 gh auth）'
  fi
  mkdir -p "$TMP/x"
  if command -v unzip >/dev/null; then unzip -q "$TMP/payload.zip" -d "$TMP/x"
  else python3 -c "import zipfile,sys;zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$TMP/payload.zip" "$TMP/x"; fi
  ROOT="$TMP/x"
  # 产物 zip 顶层带一层目录（artifact 名 / release 资产名），manifest.json 因此不在根上 → 降一层。
  # 少了这段，release / artifact 两条通道的 verify 都会判 manifest.json 缺失，覆盖永远不执行。
  if [ ! -f "$ROOT/manifest.json" ]; then
    mj=$(find "$ROOT" -maxdepth 3 -name manifest.json -print -quit 2>/dev/null)
    [ -n "${mj:-}" ] && ROOT=$(dirname "$mj")
  fi
  ok "已解包到 ${ROOT#$TMP/x/}"
}

verify() {
  local bad=() want_node
  [ -f "$ROOT/manifest.json" ] || bad+=('manifest.json 缺失')
  if [ -f "$ROOT/manifest.json" ]; then
    m=$(python3 -c "import json;d=json.load(open('$ROOT/manifest.json'));print(d['sha'],d['platform'],d['arch'],d['node'])")
    set -- $m
    [ "$1" = "$T_SHA" ] || bad+=("manifest.sha=$1 != 目标 $T_SHA")
    [ "$2" = linux ]    || bad+=("manifest.platform=$2 不是 linux")
    [ "$3" = "$ARCH" ]  || bad+=("manifest.arch=$3 不是 $ARCH")
    if [ -n "${4:-}" ] && [ "$4" != unknown ]; then
      want_node=$(target_node_pin)
      if [ "$want_node" != unknown ]; then
        if [ "$4" != "$want_node" ]; then
          bad+=("manifest.node=$4 != 目标 $T_REF 的 node pin $want_node（产物不是给这个版本编的）")
        elif [ "$(jget node)" != unknown ] && [ "$4" != "$(jget node)" ]; then
          ok "  manifest.node=$4 == 目标 $T_REF 的 pin；本机当前 pin $(jget node)（覆盖前会先预装目标 node）"
        fi
      elif [ "$(jget node)" != unknown ] && [ "$4" != "$(jget node)" ]; then
        warn "  取不到目标 $T_REF 的 node pin；manifest.node=$4 != 本机 pin $(jget node) —— 不据此拦截"
      fi
    fi
  fi
  if is_desktop; then
    st="$ROOT/apps/desktop/release/linux-unpacked/resources/install-stamp.json"
    if [ ! -f "$st" ]; then bad+=('linux-unpacked/resources/install-stamp.json 缺失')
    else
      sc=$(python3 -c "import json;print(json.load(open('$st',encoding='utf-8-sig')).get('commit',''))")
      [ "$sc" = "$T_SHA" ] || bad+=("烘焙 stamp.commit=$sc != 目标 $T_SHA（覆盖也不会命中）")
    fi
  fi
  for r in hermes_cli/web_dist/hermes-build.json ui-tui/dist/hermes-build.json; do
    [ -f "$ROOT/$r" ] || bad+=("$r 缺失")
  done
  if is_desktop && [ ! -f "$ROOT/apps/desktop/dist/hermes-build.json" ]; then
    bad+=('apps/desktop/dist/hermes-build.json 缺失（桌面版产物不完整）')
  fi
  if [ ${#bad[@]} -gt 0 ]; then
    c '0;31' '  校验未通过：'; printf '    - %s\n' "${bad[@]}"
    return 1
  fi
  ok '校验通过：manifest / 烘焙 stamp / receipts 全部匹配'
}

# 菜单里的「只检查」：显示当前版本 → 目标版本，不下载
show_plan() {
  resolve_target
  head_ ''
  c '0;36' "  当前版本：v$(jget version)    HEAD $(jget commit | cut -c1-12)"
  c '0;36' "  目标版本：$T_REF    SHA  ${T_SHA:0:12}"
  if ! locate_payload; then
    warn '  没有可用产物（CI 还没编这个版本，或资产已过期）'
    say "  可手动触发：gh workflow run prebuild.yml -R $BUILDER_REPO -f ref=$T_REF"
    head_ ''
    return 0
  fi
  ok "  产物：$ART_NAME（$((ART_SIZE/1048576)) MB，$PAYLOAD_KIND 通道）"
  if [ "$(jget commit)" = "$T_SHA" ]; then
    ok '  已是目标版本：覆盖产物 + 重签约 2 分钟，build 段 0 秒'
  else
    warn '  落后于目标：脚本会并行取对象包，index-pack 入库后 checkout（多 1–2 分钟）'
  fi
  head_ ''
}

# ─── 4. 备份 / 覆盖 / 回滚 ─────────────────────────────────────────────────
ITEMS=(apps/desktop/release/linux-unpacked apps/desktop/dist apps/desktop/build/install-stamp.json \
       apps/desktop/build/native-deps apps/desktop/build/native-deps.prepared.json \
       hermes_cli/web_dist ui-tui/dist)

backup() {
  BK="$INSTALL_DIR/.hermes-prebuild-backup-$STAMP_TS"
  mkdir -p "$BK"
  local n=0
  for rel in "${ITEMS[@]}"; do
    [ -e "$INSTALL_DIR/$rel" ] || continue
    mkdir -p "$BK/$(dirname "$rel")"
    mv "$INSTALL_DIR/$rel" "$BK/$rel"; n=$((n+1))
  done
  ok "旧产物已备份到 $BK（$n 项）"
}

apply_payload() {
  for rel in "${ITEMS[@]}"; do
    [ -e "$ROOT/$rel" ] || continue
    mkdir -p "$INSTALL_DIR/$(dirname "$rel")"
    cp -a "$ROOT/$rel" "$INSTALL_DIR/$rel" || return 1
    ok "覆盖 $rel"
  done
}

# CI 烘焙的 receipt 里 prepared[].path 记的是构建机的绝对路径（…/src/…）。
# freshness.mjs 拿这些 path 重算内容 hash 并逐字段比对，路径在目标机不存在就判「产物过期」→ 桌面壳白编一遍。
# hash 是内容 hash（与路径无关），所以只把 "/src/" 之前的前缀换成本机安装目录即可。
# CI 的 receipt 里 hash 是构建机算的：sourceHash 覆盖 .npmrc/源码树（构建过程自己会改 .npmrc），
# prepared.nativeDeps 甚至与 CI 自己上传的目录都对不上 —— 跨机器永远为 false，桌面壳会白编一遍。
# 所以覆盖后按本机源码树重签（hash 全部本地实算）；安全性由前面的 manifest.sha / 烘焙 stamp / HEAD 三重校验兜着。
# 产物是按「目标 ref 的 pm/lock.json node pin」编的（跨版本升级时本机当前 pin 必然旧，
# 实测 v1.0.6→v1.0.8 = 26.12.1→26.15.1）。用本机 pin 比 manifest.node 会假阴性。
target_node_pin() {
  local pin='unknown' tmp="$TMP/target-lock.json" u d x=()
  [ -n "${TMP:-}" ] || tmp="${TMPDIR:-$HOME/.cache}/target-lock.json"
  [ -n "$PX" ] && x=(-x "$PX")
  d=$(git -C "$INSTALL_DIR" show "$T_SHA:pm/lock.json" 2>/dev/null || true)
  if [ -n "$d" ]; then
    pin=$(printf '%s' "$d" | python3 -c "import json,sys;print(json.load(sys.stdin)['packages']['node']['version'])" 2>/dev/null || echo unknown)
  fi
  if [ "$pin" = unknown ] || [ -z "${pin:-}" ]; then
    for u in "https://raw.githubusercontent.com/$UPSTREAM/$T_SHA/pm/lock.json" \
             "https://cdn.jsdelivr.net/gh/$UPSTREAM@$T_SHA/pm/lock.json"; do
      rm -f "$tmp"
      if curl -fsSL ${x[@]+"${x[@]}"} --connect-timeout 20 --retry 2 --retry-delay 2 -o "$tmp" "$u" 2>/dev/null; then
        pin=$(python3 -c "import json;print(json.load(open('$tmp'))['packages']['node']['version'])" 2>/dev/null || echo unknown)
      fi
      [ -n "${pin:-}" ] && [ "$pin" != unknown ] && break
      pin=unknown
    done
    rm -f "$tmp"
  fi
  printf '%s' "${pin:-unknown}"
}

find_node() {
  local c pin
  # 实时读 pm/lock.json：源码树 checkout 到目标后 pin 已是目标版本的，探测时的旧值不可用
  pin=$(python3 -c "import json;print(json.load(open('$INSTALL_DIR/pm/lock.json'))['packages']['node']['version'])" 2>/dev/null || true)
  if [ -n "${pin:-}" ]; then
    for c in "$HERMES_HOME"/tools/node-"$pin"-linux-*/bin/node; do
      [ -x "$c" ] && { printf '%s' "$c"; return 0; }
    done
  fi
  # 按版本号数值倒序（字典序会把 26.9 排在 26.15 前面）
  for c in $(ls -d "$HERMES_HOME"/tools/node-*-linux-*/bin/node 2>/dev/null | sort -Vr); do
    [ -x "$c" ] && { printf '%s' "$c"; return 0; }
  done
  command -v node 2>/dev/null || true
}

# 目标 node 必须先于重签就位：receipt 绑 process.versions.node，
# 旧 node 签完再被 hermes update 升上去 → hostReceipt 不匹配 → build 段白编。
ensure_tools_node() {
  local pin exe lock_pin py
  pin=$(target_node_pin)
  [ "$pin" = unknown ] && { warn '  取不到目标 node pin → 跳过预装 node'; return 0; }
  exe=$(ls "$HERMES_HOME"/tools/node-"$pin"-linux-*/bin/node 2>/dev/null | head -1)
  if [ -n "${exe:-}" ] && [ -x "$exe" ]; then ok "  目标 node $pin 已在位"; return 0; fi
  lock_pin=$(python3 -c "import json;print(json.load(open('$INSTALL_DIR/pm/lock.json'))['packages']['node']['version'])" 2>/dev/null || echo unknown)
  if [ "$lock_pin" != "$pin" ]; then
    warn "  源码树 pm/lock.json pin=$lock_pin != 目标 $pin → 跳过预装 node（hermes update 会升）"
    return 0
  fi
  py=$(command -v python3 2>/dev/null || true)
  [ -n "${py:-}" ] || { warn '  找不到 python3 → 跳过预装 node（重签会用旧 node）'; return 0; }
  say "  预装目标 node $pin（pm install --tools-only）..."
  ( cd "$INSTALL_DIR" && "$py" -m pm.cli install --tools-only ) >/dev/null 2>&1 || warn '  pm install 退出码非 0'
  exe=$(ls "$HERMES_HOME"/tools/node-"$pin"-linux-*/bin/node 2>/dev/null | head -1)
  if [ -n "${exe:-}" ] && [ -x "$exe" ]; then ok "  node $pin 已就位"; else warn "  目标 node $pin 仍未就位 → 重签会用旧 node，build 段可能重编"; fi
}

invoke_sign_receipts() {
  local signer node
  signer="$(dirname "$(readlink -f "$0")")/sign-receipts.mjs"
  [ -f "$signer" ] || { warn '  找不到 sign-receipts.mjs → 跳过重签，build 段会照常本地编译'; return 0; }
  node=$(find_node)
  [ -n "${node:-}" ] || { warn '  找不到 node → 跳过 receipt 重签，build 段会照常本地编译'; return 0; }
  c '0;90' "  用 $(basename "$node") 重签 receipt..."
  "$node" "$signer" "$INSTALL_DIR" || warn '  receipt 重签有失败项：build 段可能仍会本地编译（产物本身没问题）'
}

download_asset() {   # <release-tag> <asset-name> <out-file>
  local url
  url=$(api_get "repos/$BUILDER_REPO/releases/tags/$1" \
        ".assets[] | select(.name==\"$2\") | .browser_download_url" 2>/dev/null | head -1)
  [ -n "${url:-}" ] || return 1
  curl -fsSL ${px[@]+"${px[@]}"} --retry 3 --retry-delay 2 --retry-all-errors \
       --connect-timeout 20 -o "$3" "$url"
}

# 换版本要 checkout 到目标 commit，而 partial clone（[blob:none]）缺 blob、bootstrap 安装常常
# 连 commit/tree 都没有 —— 于是必须补「对象」，不是补「文件」。
#
# 历史教训：早期 release 发的是 hermes-src-<tag>.tar.gz（只有文件内容）。tar 只能造出 blob，
# tree 要靠目录结构+mode+子对象 OID、commit 要靠 tree+parent+作者时间戳，都反推不出来，
# 实测灌完仍 checkout 失败（107 MB 白下 + 十几分钟灌对象）。现在改发 .pack：
# 构建端 `git pack-objects --stdout --revs` 把 commit+tree+全部 blob 打成一份，目标机
# `git index-pack --stdin` 直接入库 —— 语义正确、幂等、不用连通性检查，之后 checkout 秒过。
#
# 拆成两段是为了并行：取包（~124 MB）能和产物下载（165-205 MB）同时跑；
# 入库 + checkout 必须留在覆盖之前照原顺序做。后台子进程回传不了变量，
# 所以落点 $SRC_TMP 由父进程先算好，这里只管往里填文件。
prefetch_source_snapshot() {          # 后台：只下载，不碰安装目录
  local tag x=()
  [ -n "$PX" ] && x=(-x "$PX")
  case "${T_REF:-}" in v*) ;; *) return 2 ;; esac
  [ -d "${SRC_TMP:-}" ] || return 2
  tag="$T_REF"
  # 新格式优先；tar.gz 只是老 release 的回退
  if download_asset "$tag" "hermes-src-$tag.pack" "$SRC_TMP/hermes-src-$tag.pack" >/dev/null 2>&1 \
     && [ -s "$SRC_TMP/hermes-src-$tag.pack" ]; then return 0; fi
  if download_asset "$tag" "hermes-src-$tag.tar.gz" "$SRC_TMP/hermes-src-$tag.tar.gz" >/dev/null 2>&1 \
     && [ -s "$SRC_TMP/hermes-src-$tag.tar.gz" ]; then return 0; fi
  curl -fsSL ${x[@]+"${x[@]}"} --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 20 \
       -o "$SRC_TMP/hermes-src-$tag.tar.gz" \
       "https://codeload.github.com/$UPSTREAM/tar.gz/refs/tags/$tag" >/dev/null 2>&1 && return 0
  rm -f "$SRC_TMP/hermes-src-$tag.pack" "$SRC_TMP/hermes-src-$tag.tar.gz"
  return 1
}

consume_source_snapshot() {           # 前台：入库/灌对象 → checkout
  local head tag pack pkg tmp src x=()
  [ -n "$PX" ] && x=(-x "$PX")
  head=$(git -C "$INSTALL_DIR" rev-parse HEAD 2>/dev/null || true)
  if [ "$head" = "$T_SHA" ]; then ok '  源码树已在目标 commit（不用补 git 对象）'; return 0; fi
  warn "  源码树 HEAD ${head:0:12} != 目标 ${T_SHA:0:12} → 需要补 git 对象"
  case "${T_REF:-}" in
    v*) ;;
    *) warn '  目标不是正式版 tag，定位不到源码快照；这条路径请自己 git fetch/checkout'; return 1 ;;
  esac
  tag="$T_REF"
  [ -d "${SRC_TMP:-}" ] || SRC_TMP="${TMPDIR:-/tmp}/hermes-prebuild-src-$STAMP_TS"
  mkdir -p "$SRC_TMP"
  pack="$SRC_TMP/hermes-src-$tag.pack"
  pkg="$SRC_TMP/hermes-src-$tag.tar.gz"

  # ── 首选：对象 pack（commit + tree + blob 全都在里面）──────────────────────
  if [ ! -s "$pack" ]; then
    head_ "  取对象包 hermes-src-$tag.pack ..."
    download_asset "$tag" "hermes-src-$tag.pack" "$pack" >/dev/null 2>&1 || true
  fi
  if [ -s "$pack" ]; then
    ok "  对象包 $(( $(stat -c%s "$pack") / 1048576 )) MB"
    git -C "$INSTALL_DIR" index-pack --stdin --keep < "$pack" >/dev/null 2>&1 \
      || warn '  index-pack 报了错（继续，以 checkout 结果为准）'
    if git -C "$INSTALL_DIR" checkout -f "$T_SHA" >/dev/null 2>&1 \
       && [ "$(git -C "$INSTALL_DIR" rev-parse HEAD)" = "$T_SHA" ]; then
      rm -rf "$SRC_TMP"; ok '  源码树已对齐目标 commit（全程离线）'; return 0
    fi
    warn '  对象 pack 入库后 checkout 仍失败（pack 与目标 SHA 不匹配？）'
    return 1
  fi

  # ── 回退：老 release / 上游 archive 的 tar.gz（只能补 blob，通常补不齐 commit/tree）──
  if [ ! -s "$pkg" ]; then
    head_ "  取源码快照 hermes-src-$tag.tar.gz ..."
    if ! download_asset "$tag" "hermes-src-$tag.tar.gz" "$pkg" >/dev/null 2>&1; then
      say "  release 里没有 hermes-src-$tag.tar.gz，回退上游官方 archive"
      if ! curl -fsSL ${x[@]+"${x[@]}"} --retry 3 --retry-delay 2 --retry-all-errors --connect-timeout 20 \
           -o "$pkg" "https://codeload.github.com/$UPSTREAM/tar.gz/refs/tags/$tag"; then
        warn '  取不到源码快照（release 与上游 archive 都失败）；本次跳过源码补齐'
        return 1
      fi
    fi
  fi
  ok "  源码快照 $(( $(stat -c%s "$pkg") / 1048576 )) MB（旧格式：只能补 blob）"
  tmp="$SRC_TMP/unpack"; rm -rf "$tmp"; mkdir -p "$tmp" || return 1
  tar -xzf "$pkg" -C "$tmp" || { warn '  tar 解包失败'; return 1; }
  src=$(find "$tmp" -maxdepth 1 -type d -name 'hermes-agent-*' | head -1)
  [ -n "${src:-}" ] || src=$(find "$tmp" -maxdepth 1 -mindepth 1 -type d | head -1)
  [ -n "${src:-}" ] || { warn '  解包后找不到源码目录'; rm -rf "$tmp"; return 1; }

  # 两遍都要跑，幂等：① 带 filter 让 .gitattributes 生效（`*.ps1 text eol=crlf` 这类规则会把
  # 归档里的 CRLF 规范回库内的 LF）；② --no-filters 兜底（归档已是库内字节时同样能补）。
  ( cd "$src" && find . \( -type f -o -type l \) -printf '%P\n' \
      | git --git-dir="$INSTALL_DIR/.git" hash-object -w --stdin-paths >/dev/null ) \
    || warn '  灌对象（带 filter）有失败项'
  ( cd "$src" && find . \( -type f -o -type l \) -printf '%P\n' \
      | git --git-dir="$INSTALL_DIR/.git" hash-object -w --no-filters --stdin-paths >/dev/null ) \
    || warn '  灌对象（--no-filters）有失败项'

  if git -C "$INSTALL_DIR" checkout -f "$T_SHA" >/dev/null 2>&1; then
    if [ "$(git -C "$INSTALL_DIR" rev-parse HEAD)" = "$T_SHA" ]; then
      rm -rf "$SRC_TMP"; ok '  源码树已对齐目标 commit（全程离线）'; return 0
    fi
  fi
  warn '  checkout 没成功：tar 只有文件内容，补不出 commit/tree。等这个版本重发 .pack 版快照，或手动 git fetch'
  rm -rf "$SRC_TMP"; return 1
}

rollback() {
  local bk
  bk=$(ls -1d "$INSTALL_DIR"/.hermes-prebuild-backup-* 2>/dev/null | sort | tail -1)
  [ -n "${bk:-}" ] || die '没有可回滚的备份'
  warn "回滚到 $bk"
  for rel in "${ITEMS[@]}"; do
    [ -e "$bk/$rel" ] || continue
    rm -rf "$INSTALL_DIR/$rel"
    mkdir -p "$INSTALL_DIR/$(dirname "$rel")"
    mv "$bk/$rel" "$INSTALL_DIR/$rel"
    ok "恢复 $rel"
  done
}

assert_closed() {
  is_desktop || return 0
  local pids ans
  pids=$(pgrep -f 'linux-unpacked/Hermes' | tr '\n' ' ')
  [ -n "${pids:-}" ] || return 0
  warn "Hermes 桌面正在运行（pid $pids）—— 它锁着 linux-unpacked"
  if [ "$KILL_DESKTOP" = 1 ]; then
    say '  按 --kill-desktop 结束这些进程...'
    pkill -f 'linux-unpacked/Hermes' 2>/dev/null || true
    sleep 2
    pgrep -f 'linux-unpacked/Hermes' >/dev/null 2>&1 && die '仍有桌面进程没退出，请手动结束'
    ok '已结束桌面进程'; return 0
  fi
  if [ "$YES" = 1 ]; then
    warn '  Linux unlink 语义：运行中的进程持旧 inode，覆盖不会杀掉它 → 继续覆盖（完成后必须重启桌面才生效；--kill-desktop 仍可用）'
    return 0
  fi
  say '    1) 我自己去关（脚本退出，关好再重跑）'
  say '    2) 现在结束这些进程（未保存的内容会丢）'
  say '    0) 取消'
  read -r -p '选择: ' ans || die '已取消'
  case "$ans" in
    2)
      pkill -f 'linux-unpacked/Hermes' 2>/dev/null || true
      sleep 2
      pgrep -f 'linux-unpacked/Hermes' >/dev/null 2>&1 && die '仍有桌面进程没退出，请手动结束'
      ok '已结束桌面进程，继续' ;;
    *) die '已取消（退出桌面后重跑即可）' ;;
  esac
}

# ─── 主流程 ────────────────────────────────────────────────────────────────
show_install
if [ "$(jget payload)" = "legacy" ]; then
  warn '这台是老安装（没有 install-stamp.json）：产物可能对不上，建议先正常跑一次 hermes update 再回来用本脚本'
fi

detect_proxy
apply_proxy
head_ ''
c '0;36' "代理        : ${PX:-直连}  [$PX_SRC]"
if [ -n "$PX" ] && ! test_proxy; then
  if [ "$DIAGNOSE" = 1 ]; then
    warn '诊断模式：不提示，本次按直连继续'
    PX=""; unset HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy
  elif [ "$YES" = 1 ]; then
    die '代理不可用且处于 --yes 模式；换 --proxy 或加 --no-proxy'
  else
    read -r -p '代理不通，改用直连继续？(y/N) ' q
    if [[ "$q" =~ ^[Yy] ]]; then PX=""; unset HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy; warn '改为直连'
    else exit 1; fi
  fi
fi

[ "$ROLLBACK" = 1 ] && { rollback; exit 0; }

if [ "$DIAGNOSE" = 1 ] || { [ -z "$REF" ] && [ "$YES" = 0 ]; }; then
  # 菜单循环：1（只检查）/ 6（代理）执行完回到菜单，2/3/4 才进主流程
  while :; do
    head_ ''; head_ '--- actions -----------------------------------------------------'
    cat <<'MENU'
  1) 只检查：当前版本 vs 目标版本，看有没有对应产物（不下载、不落地）
  2) 下载并覆盖产物（不跑 hermes update）
  3) 下载覆盖 + 运行 hermes update（推荐）
  4) 选一个具体 tag/SHA 再执行
  5) 回滚到上一次备份
  6) 手动指定代理（ip:端口 / http://… / socks5://…，留空=直连）
  0) 退出
MENU
    head_ '-----------------------------------------------------------------'
    [ "$DIAGNOSE" = 1 ] && exit 0
    read -r -p '选择: ' choice || exit 0
    case "$choice" in
      1) show_plan ;;
      2) SKIP_UPDATE=1; break ;;
      3) break ;;
      4)
        read -r -p '  输入 tag / 分支 / SHA（如 v0.23.3）: ' k
        if [ -n "${k:-}" ]; then REF="$k"; break; else warn '  没输入，回到菜单'; fi ;;
      5) rollback; exit 0 ;;
      6)
        read -r -p '  输入代理（留空=直连）: ' p
        if [ -n "${p:-}" ]; then
          case "$p" in *://*) PX="$p";; *) PX="http://$p";; esac
          apply_proxy; test_proxy || warn '代理不通，仍会尝试（下载失败会报错）'
        else
          PX=""; unset HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy; warn '已改为直连'
        fi ;;
      0|"") exit 0 ;;
      *) warn '  无效选择' ;;
    esac
  done
fi

resolve_target
head_ ''
c '0;36' "目标：$T_REF @ ${T_SHA:0:12}"
[ "$(jget commit)" = "$T_SHA" ] && warn '本机已经在这个 commit 上，覆盖没有意义（除非产物丢了）'

# 把「桌面还开着」挡在下载之前，否则白下 200 MB 才被断言拦下
if [ "$DRY_RUN" = 0 ] && [ "$CHECK_ONLY" = 0 ]; then assert_closed; fi

if ! locate_payload; then
  warn "找不到产物 ${T_SHA:0:12}（CI 还没编这个 SHA，或已过期）"
  say "  处理：gh workflow run prebuild.yml -R $BUILDER_REPO -f ref=$T_REF"
  exit 1
fi
ok "找到产物 $ART_NAME（$((ART_SIZE/1024/1024)) MB，通道=$PAYLOAD_KIND）"

if [ "$CHECK_ONLY" = 1 ]; then
  local_sha=$(jget commit)
  head_ ''
  if [ "$local_sha" = "$T_SHA" ]; then
    c '0;36' "  本机 HEAD ${local_sha:0:12}   目标 ${T_SHA:0:12}   → 已对齐，覆盖产物即可"
    ok '  结论：可以升级，覆盖 + 重签约 2 分钟，build 段 0 秒'
  else
    c '0;36' "  本机 HEAD ${local_sha:0:12}   目标 ${T_SHA:0:12}   → 落后，需先补对象包再 checkout"
    ok '  结论：可以升级，多一步补对象包（与产物并行，约 1–2 分钟）'
  fi
  head_ ''
  warn '  真正升级：重跑并选 3（覆盖 + hermes update）；只下载校验不落地：加 --dry-run'
  exit 0
fi

# 产物（165-205 MB）与源码快照（90-107 MB，只在 HEAD 落后时需要）并行下来：
# 原先第二份要等第一份下完 + 解包 + 校验完才起，白等一整轮（实测 3-6 分钟）。
# 这里在 download 之前就把取源码的进程挂到后台，用户在「确认覆盖？(y/N)」上停顿时它已经在跑。
SRC_TMP="${TMPDIR:-/tmp}/hermes-prebuild-src-$STAMP_TS"
SRC_JOB=""
HEAD_NOW=$(git -C "$INSTALL_DIR" rev-parse HEAD 2>/dev/null || true)
if [ "$SKIP_SOURCE" = 0 ] && [ "$DRY_RUN" = 0 ] && [ "$HEAD_NOW" != "$T_SHA" ]; then
  mkdir -p "$SRC_TMP" && {
    c '0;90' "  并行预取源码快照（HEAD ${HEAD_NOW:0:12} != ${T_SHA:0:12}）"
    ( prefetch_source_snapshot ) & SRC_JOB=$!
  }
fi
abort_src_job() { [ -n "${SRC_JOB:-}" ] && { kill "$SRC_JOB" 2>/dev/null; wait "$SRC_JOB" 2>/dev/null; SRC_JOB=""; }; rm -rf "${SRC_TMP:-}"; }
trap 'abort_src_job' EXIT

download
verify || { abort_src_job; warn '产物校验不过 → 不覆盖，保持现状（下次 hermes update 会本地全量编译）'; exit 1; }
# 版本号从产物自带的 manifest.json 读：一条 release 一份，不依赖任何滚动覆盖的文件
ver=$(python3 -c "import json;print(json.load(open('$ROOT/manifest.json')).get('version',''))" 2>/dev/null || true)
[ -n "${ver:-}" ] && ok "对应版本：$ver" 
[ "$DRY_RUN" = 1 ] && { abort_src_job; head_ ''; c '0;36' '[DryRun] 检查全部通过，未改动任何文件'; exit 0; }

if [ "$YES" = 0 ]; then read -r -p '确认覆盖？(y/N) ' go; [[ "$go" =~ ^[Yy] ]] || { abort_src_job; warn '已取消'; exit 0; }; fi

if [ "$SKIP_SOURCE" = 1 ]; then
  abort_src_job
  warn '  按 --skip-source 跳过源码快照，交给 hermes update 自己 git fetch（需要能连 GitHub）'
else
  # 等后台取包；取不到就由 consume_source_snapshot 自己再试一次（release → codeload）
  if [ -n "${SRC_JOB:-}" ]; then
    wait "$SRC_JOB" 2>/dev/null || warn '  源码快照预取失败，改为顺序重试一次'
    SRC_JOB=""
  fi
  consume_source_snapshot || warn '  源码树没对齐：产物照常覆盖，随后由 hermes update 自己 fetch（需要能连 GitHub）'
fi

backup
if ! apply_payload; then
  warn '覆盖失败，正在回滚...'; rollback; die '已回滚到覆盖前状态'
fi
ensure_tools_node
invoke_sign_receipts
ok '覆盖完成'

if [ "$SKIP_UPDATE" = 0 ]; then
  head_ ''
  # stable 渠道解析要 git ls-remote；Hermes 内部把 core.sshCommand 钉成 `ssh -o BatchMode=yes`，
  # 会丢掉全局配置里的 -i <key>，origin 是 SSH 时必然 exit 128。GIT_SSH_COMMAND 优先级更高。
  if [ -z "${GIT_SSH_COMMAND:-}" ] && command -v git >/dev/null 2>&1; then
    sc=$(git config --get core.sshCommand 2>/dev/null || true)
    if [ -z "${sc:-}" ] && [ -f "$HOME/.ssh/hermes-updater" ]; then
      # 只放了专用私钥、没写 core.sshCommand 的机器（实测很常见）
      sc="ssh -i $HOME/.ssh/hermes-updater"
      c '0;90' "  没配 core.sshCommand，改用专用密钥 $HOME/.ssh/hermes-updater"
    fi
    if [ -n "${sc:-}" ]; then
      case "$sc" in *BatchMode*) ;; *) sc="$sc -o BatchMode=yes";; esac
      export GIT_SSH_COMMAND="$sc"
      c '0;90' "  已把 SSH 身份传给 hermes update：$GIT_SSH_COMMAND"
    else
      warn '  没找到 core.sshCommand，也没找到 ~/.ssh/hermes-updater'
      warn '  → hermes update 报 ls-remote 128 就是这里；先 git config --global core.sshCommand "ssh -i <key>"'
    fi
  fi
  head_ '── 运行 hermes update（build 段应命中 receipt 直接跳过）────────────'
  cli=$(jget cli); [ -n "$cli" ] || cli=hermes
  "$cli" update || warn "hermes update 退出码非 0；产物备份在 $BK，需要时 --rollback"
else
  head_ ''; ok '已跳过 hermes update。之后手动跑：hermes update'
fi
head_ ''; c '0;36' "完成。备份目录：$BK"

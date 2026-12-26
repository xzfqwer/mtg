#!/usr/bin/env bash
# ==============================================================================
#  MTG 一键部署脚本（优化版）· MTProto Proxy (FakeTLS + Domain Fronting)
#  ---------------------------------------------------------------
#  · 支持 Debian/Ubuntu (systemd) 与 Alpine (OpenRC)
#  · 交互式配置 / 全自动部署 / 开机自启 / 进程保活（看护定时器）
#  · 重装默认保留原端口、域名与 secret，客户端链接不用换
#  · 自动安装管理面板: tg（tg diagnose 诊断 / tg doctor 体检）
#
#  用法:
#    bash deploy-mtg-optimized.sh                 # 交互安装（已安装则进菜单）
#    bash deploy-mtg-optimized.sh -y -p 443 -d www.bing.com
#    bash deploy-mtg-optimized.sh --uninstall
#
#  相对原版的主要修复（针对“有时自动停止、客户端连不上”）:
#    1. systemd 关闭启动频率限制（StartLimitIntervalSec=0），崩溃后一直拉起，
#       不再出现 start-limit-hit 后永久停摆；另加每 2 分钟看护定时器，
#       服务 failed 或端口不监听时自动重启（手动 tg stop 不会被拉起）。
#    2. OpenRC 改用 supervise-daemon 无限次 respawn（原版进程死了只能等
#       5 分钟看护，且看护用 start 撞上残留 pidfile 时拉不起来）。
#    3. 安装/重启后实测“服务 active + 端口监听”才报成功，失败直接打印日志，
#       不再假报“部署完成”。
#    4. 重装保留 secret（原版每次重装都换 secret，旧链接直接失效，
#       看起来就是“连不上”）；--rotate-secret 才强制更换。
#    5. 绑定地址自适应：IPv6 不可用或 bindv6only=1 时改绑 0.0.0.0，
#       避免 [::] 在部分 VPS 上绑不上或只听 IPv6、IPv4 客户端连不进来；
#       无 IPv6 出口时 prefer-ip 改 only-ipv4，避免先试 IPv6 超时。
#    6. 黑名单默认换 firehol_abusers_1d（原 level1 含内网/保留段，
#       NAT/LAN 客户端会被直接掐断）；TCP 连接超时 5s→10s；
#       时间偏差容忍 5s→10s 并检查 NTP 同步（FakeTLS 对时钟敏感）；
#       allow-fallback-on-unknown-dc 打开，新 DC 不再被拒。
#    7. 并发默认按内存缩放（小内存机器原默认 2048 易被 OOM 杀）；
#       OpenRC 日志加轮转（原版日志无限增长，磁盘写满服务就停）。
#    8. 面板新增 tg update（更新失败自动回滚）/ tg backup / tg restore
#       （安装脚本 --restore 可换机恢复）/ tg stats（连接与流量统计，
#       Prometheus 指标只绑 127.0.0.1，不对外暴露）。
#    9. 安全：去掉在线二维码（原版把含 secret 的链接发给第三方网站）；
#       面板改端口/域名/并发做校验并自动放行防火墙；state 文件安全引用；
#       二进制版本默认锁定 2.3.0（--latest 才追新），下载后先验可运行再装。
# ==============================================================================
set -Eeuo pipefail
umask 022

# ---------------------------------------------------------------- 基础常量
VERSION_PIN="2.3.0"
INSTALL_DIR="${MTG_HOME:-/opt/mtg}"
CONF="${MTG_CONF:-/etc/mtg.toml}"
STATE="${MTG_STATE:-$INSTALL_DIR/state.env}"
BIN="${MTG_BIN:-$INSTALL_DIR/mtg}"
TG_CLI="${MTG_TG:-/usr/local/bin/tg}"
SERVICE="mtg"
LOG_FILE="${MTG_LOG:-/var/log/mtg-install.log}"
STOP_FLAG="$INSTALL_DIR/.stopped"

# ---------------------------------------------------------------- 颜色
if [ -t 1 ]; then
  R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; BL=$'\033[34m'
  M=$'\033[35m'; C=$'\033[36m'; W=$'\033[97m'; DIM=$'\033[2m'; NC=$'\033[0m'
  BOLD=$'\033[1m'
else
  R=""; G=""; Y=""; BL=""; M=""; C=""; W=""; DIM=""; NC=""; BOLD=""
fi

# ---------------------------------------------------------------- 日志
# 只追加、不截断（原版每次运行清空日志，出问题时没法回溯）；权限 600。
init_log() {
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
  touch "$LOG_FILE" 2>/dev/null || true
  chmod 600 "$LOG_FILE" 2>/dev/null || true
  _log "==== $(date '+%F %T') deploy-mtg-optimized $* ===="
}
_log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG_FILE" 2>/dev/null || true; }
info() { printf '  %s›%s %s\n' "$C" "$NC" "$*"; _log "INFO $*"; }
ok()   { printf '  %s✔%s %s\n' "$G" "$NC" "$*"; _log "OK   $*"; }
warn() { printf '  %s!%s %s\n' "$Y" "$NC" "$*"; _log "WARN $*"; }
err()  { printf '  %s✘%s %s\n' "$R" "$NC" "$*" >&2; _log "ERR  $*"; }
die()  { err "$*"; printf '\n  %s安装中止%s  日志: %s\n\n' "$R" "$NC" "$LOG_FILE"; exit 1; }

trap 'die "脚本在第 ${LINENO} 行出错（命令: ${BASH_COMMAND}）"' ERR

# ---------------------------------------------------------------- 小组件
BANNER='
   ███╗   ███╗████████╗ ██████╗
   ████╗ ████║╚══██╔══╝██╔════╝
   ██╔████╔██║   ██║   ██║  ███╗
   ██║╚██╔╝██║   ██║   ██║   ██║
   ██║ ╚═╝ ██║   ██║   ╚██████╔╝
   ╚═╝     ╚═╝   ╚═╝    ╚═════╝ '

term_width() { # 终端列数：手机网页终端常只有 40 多列，排版需自适应
  local w=""
  w="$(stty size </dev/tty 2>/dev/null | awk '{print $2}')"
  case "$w" in ''|*[!0-9]*|0) w="${COLUMNS:-}" ;; esac
  case "$w" in ''|*[!0-9]*) w="$(tput cols 2>/dev/null || echo 80)" ;; esac
  case "$w" in ''|*[!0-9]*) w=80 ;; esac
  [ "$w" -lt 30 ] && w=30
  printf '%s' "$w"
}

hr() {
  local w n line=""
  w="$(term_width)"; n=$((w - 6)); [ "$n" -gt 58 ] && n=58; [ "$n" -lt 10 ] && n=10
  local i=0; while [ "$i" -lt "$n" ]; do line="${line}─"; i=$((i + 1)); done
  printf '   %s%s%s\n' "$DIM" "$line" "$NC"
}

banner() {
  printf '%s%s%s\n' "$M" "$BANNER" "$NC"
  printf '   %sMTProto Proxy · FakeTLS 一键部署（优化版）%s\n' "$DIM" "$NC"
  hr; printf '\n'
}

step() { # step 序号 标题
  printf '\n %s[%s]%s %s%s%s\n' "$C" "$1" "$NC" "$BOLD" "$2" "$NC"
}

kv() { # 标签按显示宽度补齐（中文占 2 列，%-12s 按字符数算会对不齐）
  local label="$1" chars bytes cont width pad=""
  bytes="$(printf '%s' "$label" | wc -c)"
  cont="$(printf '%s' "$label" | tr -cd '\200-\277' | wc -c)"
  chars=$((bytes - cont))
  width=$((chars + (bytes - chars) / 2))
  while [ $((width + ${#pad})) -lt 14 ]; do pad="${pad} "; done
  printf '   %s%s%s%s %s\n' "$DIM" "$label" "$NC" "$pad" "$2"
}

# ---------------------------------------------------------------- 校验
is_uint() { case "$1" in ''|*[!0-9]*) return 1;; *) return 0;; esac; }

valid_port() { # 1-65535，且限制位数防整数溢出绕过
  is_uint "$1" && [ "${#1}" -le 5 ] && [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le 65535 ]
}

valid_conc() {
  is_uint "$1" && [ "${#1}" -le 6 ] && [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le 65535 ]
}

valid_domain() { # 小写化后校验：标签由字母数字连字符组成，不以连字符/点开头结尾
  local d="$1"
  [ -n "$d" ] && [ "${#d}" -le 253 ] || return 1
  case "$d" in .*|*.|*..*|-*|*-) return 1;; esac
  printf '%s' "$d" | grep -qE '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'
}

valid_ipv4() {
  local ip="$1" o1 o2 o3 o4 rest
  printf '%s' "$ip" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$' || return 1
  IFS=. read -r o1 o2 o3 o4 rest <<<"$ip"
  [ -z "${rest:-}" ] || return 1
  local o
  for o in "$o1" "$o2" "$o3" "$o4"; do
    [ "$((10#$o))" -le 255 ] || return 1
  done
  return 0
}

valid_ipv6() {
  case "$1" in *:*) ;; *) return 1;; esac
  printf '%s' "$1" | grep -qE '^[0-9a-fA-F:]+$'
}

normalize_yn() { # 任意 y/Y/yes/1/true -> y，其余 -> n（原版输入 Y 会被当成关闭）
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    y|yes|1|true|on) echo y ;;
    *) echo n ;;
  esac
}

strip_ws() { printf '%s' "$1" | tr -d '\r\n\t '; }

# ---------------------------------------------------------------- 参数
PORT=""; DOMAIN=""; CONC=""; BLOCK=""; DOPPEL=""; PUBLIC_IP=""
YES=0; DRY=0; UNINSTALL=0; BBR=""; ROTATE_SECRET=0
REQ_VERSION=""; WANT_LATEST=0; BIND_MODE="auto"; RESTORE_FILE=""

usage() {
  cat <<EOF
${BOLD}用法${NC}: bash deploy-mtg-optimized.sh [选项]

  -p, --port N          监听端口（重装默认沿用原端口，否则 443）
  -d, --domain HOST     FakeTLS 伪装域名（重装默认沿用，否则 www.bing.com）
  -c, --concurrency N   最大并发连接（默认按内存缩放）
      --ip ADDR         指定公网 IPv4
      --bind MODE       绑定方式 auto|ipv4|dual（默认 auto 自适应）
      --no-blocklist    不启用 IP 黑名单
      --no-doppelganger 不启用流量模仿
      --no-bbr          不启用 BBR
      --rotate-secret   强制更换 secret（旧客户端链接失效）
      --version X.Y.Z   指定 mtg 版本（默认锁定 $VERSION_PIN）
      --latest          安装 GitHub 最新版（默认锁定已知可用版本）
      --restore FILE    从 tg backup 的备份恢复（保留端口/域名/secret，换机用）
  -y, --yes             全部默认值，非交互
      --dry-run         只生成配置/链接/服务文件预览，不装服务不启动
      --uninstall       卸载
  -h, --help            帮助

部署完成后输入 ${BOLD}tg${NC} 打开管理面板；${BOLD}tg diagnose${NC} 排查自动停止。
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -p|--port) PORT="${2:-}"; shift 2 ;;
    -d|--domain) DOMAIN="${2:-}"; shift 2 ;;
    -c|--concurrency) CONC="${2:-}"; shift 2 ;;
    --ip) PUBLIC_IP="${2:-}"; shift 2 ;;
    --bind) BIND_MODE="${2:-}"; shift 2 ;;
    --no-blocklist) BLOCK="n"; shift ;;
    --no-doppelganger) DOPPEL="n"; shift ;;
    --no-bbr) BBR="n"; shift ;;
    --rotate-secret) ROTATE_SECRET=1; shift ;;
    --version) REQ_VERSION="${2:-}"; shift 2 ;;
    --latest) WANT_LATEST=1; shift ;;
    --restore) RESTORE_FILE="${2:-}"; shift 2 ;;
    -y|--yes) YES=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) err "未知参数: $1（--help 查看用法）"; exit 1 ;;
  esac
done

case "$BIND_MODE" in auto|ipv4|dual) ;; *) err "--bind 只能是 auto|ipv4|dual"; exit 1 ;; esac
if [ -n "$REQ_VERSION" ]; then
  printf '%s' "$REQ_VERSION" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' \
    || { err "--version 格式应为 X.Y.Z"; exit 1; }
fi
if [ -n "$PUBLIC_IP" ] && ! valid_ipv4 "$PUBLIC_IP"; then
  err "--ip 不是合法 IPv4: $PUBLIC_IP"; exit 1
fi

if [ -n "$RESTORE_FILE" ] && [ "$UNINSTALL" = 1 ]; then
  err "--restore 不能和 --uninstall 一起用"; exit 1
fi
[ "$(id -u)" -eq 0 ] || die "请用 root 运行（sudo -i 或 sudo bash $0）"
init_log "$@"

# ---------------------------------------------------------------- 系统探测
detect_init() {
  if [ -f /etc/alpine-release ]; then echo openrc
  elif [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then echo systemd
  elif command -v rc-service >/dev/null 2>&1; then echo openrc
  else echo none; fi
}
detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64) echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    armv7l) echo armv7 ;;
    armv6l) echo armv6 ;;
    i386|i686) echo 386 ;;
    *) die "不支持的架构: $(uname -m)" ;;
  esac
}
INIT="${MTG_INIT:-$(detect_init)}"
case "$INIT" in systemd|openrc|none) ;; *) die "MTG_INIT 不合法: $INIT" ;; esac
ARCH="$(detect_arch)"

sysinfo() {
  local os kern cpu cores mem disk virt
  os="$( (. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}") )"
  kern="$(uname -r)"
  cpu="$(grep -m1 -E 'model name|Processor' /proc/cpuinfo 2>/dev/null | sed 's/.*: //' | cut -c1-40 || true)"
  cores="$(nproc 2>/dev/null || echo '?')"
  mem="$(free -h 2>/dev/null | awk '/^Mem:/{print $3" / "$2}' || true)"
  disk="$(df -hP / 2>/dev/null | awk 'NR==2{print $3" / "$2" ("$5")"}' || true)"
  [ -z "$disk" ] && disk="$(df -h / 2>/dev/null | awk 'NR==2{print $3" / "$2" ("$5")"}' || true)"
  virt="$(systemd-detect-virt 2>/dev/null || echo '-')"
  [ "$virt" = "none" ] && virt="物理机"

  printf '\n'
  if [ "$(term_width)" -ge 76 ]; then
    printf '   %s系统%s  %-28s %s内核%s  %s\n' "$DIM" "$NC" "$os" "$DIM" "$NC" "$kern"
    printf '   %s架构%s  %-28s %s虚拟%s  %s\n' "$DIM" "$NC" "$(uname -m) / $ARCH" "$DIM" "$NC" "$virt"
    printf '   %sCPU %s  %-28s %s内存%s  %s\n' "$DIM" "$NC" "${cpu:-未知} x${cores}" "$DIM" "$NC" "${mem:-?}"
    printf '   %s磁盘%s  %-28s %s初始化%s %s\n' "$DIM" "$NC" "${disk:-?}" "$DIM" "$NC" "$INIT"
  else
    # 窄屏（手机终端）单列，避免双列被折行打乱
    kv "系统" "$os"; kv "内核" "$kern"; kv "架构" "$(uname -m) / $ARCH"
    kv "CPU" "${cpu:-未知} x${cores}"; kv "内存" "${mem:-?}"
    kv "磁盘" "${disk:-?}"; kv "初始化" "$INIT"
  fi
}

mem_total_mb() {
  awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0
}

default_concurrency() { # 按内存缩放，避免小机器被并发连接撑爆内存（OOM 是自动停止常见原因）
  local mb; mb="$(mem_total_mb)"
  if   [ "$mb" -gt 0 ] && [ "$mb" -lt 600 ];  then echo 512
  elif [ "$mb" -gt 0 ] && [ "$mb" -lt 1500 ]; then echo 1024
  else echo 2048; fi
}

# ---------------------------------------------------------------- 旧状态
# 只解析、不 source，避免状态文件被污染时以 root 执行任意内容；逐项校验后才用作默认值。
OLD_PORT=""; OLD_DOMAIN=""; OLD_CONC=""; OLD_BLOCK=""; OLD_DOPPEL=""
OLD_PUBLIC_IP=""; OLD_SECRET=""; OLD_BBR=""; OLD_VERSION=""
OLD_PREV_VERSION=""; OLD_PREV_MG_BIN=""; OLD_STATS_PORT=""
state_get() { # state_get KEY [FILE]
  local f="${2:-$STATE}"
  [ -f "$f" ] || return 0
  sed -n "s/^$1=//p" "$f" 2>/dev/null | head -1 | sed "s/^'//; s/'\$//; s/^\"//; s/\"\$//"
}
load_old_state() { # load_old_state [FILE]
  local f="${1:-$STATE}"
  [ -f "$f" ] || return 0
  local v
  v="$(state_get PORT "$f")";        valid_port "$v" && OLD_PORT="$((10#$v))"
  v="$(state_get DOMAIN "$f")";      v="$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')"
                                valid_domain "$v" && OLD_DOMAIN="$v"
  v="$(state_get CONCURRENCY "$f")"; valid_conc "$v" && OLD_CONC="$((10#$v))"
  v="$(state_get BLOCKLIST "$f")";   [ -n "$v" ] && OLD_BLOCK="$(normalize_yn "$v")"
  v="$(state_get DOPPELGANGER "$f")"; [ -n "$v" ] && OLD_DOPPEL="$(normalize_yn "$v")"
  v="$(state_get BBR "$f")";         [ -n "$v" ] && OLD_BBR="$(normalize_yn "$v")"
  v="$(state_get PUBLIC_IP "$f")";   valid_ipv4 "$v" && OLD_PUBLIC_IP="$v"
  v="$(state_get SECRET "$f")"
  if printf '%s' "$v" | grep -qE '^ee[0-9a-f]{32,}$'; then OLD_SECRET="$v"; fi
  v="$(state_get VERSION "$f")"
  if printf '%s' "$v" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then OLD_VERSION="$v"; fi
  v="$(state_get PREV_VERSION "$f")"
  if printf '%s' "$v" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then OLD_PREV_VERSION="$v"; fi
  OLD_PREV_MG_BIN="$(state_get PREV_MG_BIN "$f")"
  v="$(state_get STATS_PORT "$f")"; valid_port "$v" && OLD_STATS_PORT="$((10#$v))"
  return 0
}

# 从 tg backup 备份读取旧配置（只认 state.env/mtg.toml/manifest.txt 三个条目，防路径穿越）
load_restore_backup() {
  [ -f "$RESTORE_FILE" ] || die "备份文件不存在: $RESTORE_FILE"
  local tmp entry
  tmp="$(mktemp -d)"
  if ! tar -tzf "$RESTORE_FILE" > "$tmp/entries" 2>/dev/null; then
    rm -rf "$tmp"; die "备份文件不是有效的 tar.gz: $RESTORE_FILE"
  fi
  while IFS= read -r entry; do
    case "$entry" in
      state.env|mtg.toml|manifest.txt|./state.env|./mtg.toml|./manifest.txt) ;;
      *) rm -rf "$tmp"; die "备份文件包含意外条目，已拒绝: $entry" ;;
    esac
  done < "$tmp/entries"
  tar -xzf "$RESTORE_FILE" -C "$tmp" 2>/dev/null || { rm -rf "$tmp"; die "备份解压失败"; }
  [ -f "$tmp/state.env" ] || { rm -rf "$tmp"; die "备份里没有 state.env，不是 tg backup 生成的备份"; }
  load_old_state "$tmp/state.env"
  rm -rf "$tmp"
  if [ -z "$OLD_SECRET" ] || [ -z "$OLD_DOMAIN" ] || [ -z "$OLD_PORT" ]; then
    die "备份内容不完整（缺端口/域名/secret），已中止"
  fi
  # 换机恢复：公网 IP 重新探测，不沿用旧机器的
  OLD_PUBLIC_IP=""
  if [ -z "$REQ_VERSION" ] && [ -n "$OLD_VERSION" ]; then REQ_VERSION="$OLD_VERSION"; fi
  info "已读取备份 $RESTORE_FILE：将恢复端口 $OLD_PORT、域名 $OLD_DOMAIN 与原 secret"
}

# ---------------------------------------------------------------- 卸载
guard_rm_path() { # 防误删：拒绝空、根目录和系统关键目录
  case "$1" in
    ""|"/"|"/opt"|"/etc"|"/usr"|"/usr/local"|"/usr/local/bin"|"/var"|"/home"|"/root")
      die "拒绝删除危险路径: $1" ;;
  esac
}

remove_service_files() {
  case "$INIT" in
    systemd)
      systemctl disable --now mtg-watchdog.timer >/dev/null 2>&1 || true
      systemctl disable --now "$SERVICE" >/dev/null 2>&1 || true
      rm -f /etc/systemd/system/${SERVICE}.service \
            /etc/systemd/system/mtg-watchdog.service \
            /etc/systemd/system/mtg-watchdog.timer
      systemctl daemon-reload >/dev/null 2>&1 || true
      systemctl reset-failed "$SERVICE" >/dev/null 2>&1 || true
      ;;
    openrc)
      rc-service "$SERVICE" stop >/dev/null 2>&1 || true
      rc-update del "$SERVICE" default >/dev/null 2>&1 || true
      rm -f /etc/init.d/$SERVICE
      ;;
  esac
  rm -f /etc/periodic/5min/mtg-watchdog /etc/logrotate.d/mtg 2>/dev/null || true
}

do_uninstall() {
  banner
  step "卸载" "移除 mtg 及其服务"
  printf '   将删除: 服务 / 看护定时器 / 配置 / 二进制 / 面板命令\n'
  printf '   保留: mtg 系统用户、BBR 内核参数（/etc/sysctl.d/99-bbr.conf）、防火墙放行规则\n\n'
  printf '   确认卸载? (yes/no): '
  local yn=""; read -r yn < /dev/tty 2>/dev/null || read -r yn || true
  yn="$(strip_ws "$yn")"
  [ "$yn" = "yes" ] || { echo "   已取消"; exit 0; }
  guard_rm_path "$INSTALL_DIR"; guard_rm_path "$CONF"; guard_rm_path "$TG_CLI"
  remove_service_files
  rm -rf "$INSTALL_DIR" "$CONF" "$TG_CLI"
  ok "卸载完成"
  exit 0
}
[ "$UNINSTALL" = 1 ] && do_uninstall

# ---------------------------------------------------------------- 交互
ask() { # ask 变量 提示 默认
  local __v="$1" __p="$2" __d="$3" __i=""
  if [ "$YES" = 1 ]; then printf -v "$__v" '%s' "$__d"; return; fi
  printf '   %s%s%s [%s%s%s]: ' "$W" "$__p" "$NC" "$G" "$__d" "$NC"
  if [ -r /dev/tty ]; then
    read -r __i < /dev/tty || true
  elif [ -t 0 ]; then
    read -r __i || true
  else
    __i="" # 非交互环境（如 curl | bash）不读 stdin，避免把脚本文本当输入
  fi
  __i="$(strip_ws "$__i")"
  [ -z "$__i" ] && __i="$__d"
  printf -v "$__v" '%s' "$__i"
}

# 端口是否被监听：0=被占 1=空闲 2=无工具无法判断
port_listening() {
  local p="$1"
  if command -v ss >/dev/null 2>&1; then
    if ss -lnt 2>/dev/null | awk 'NR>1{print $4}' | grep -qE "[:.]${p}$"; then return 0; else return 1; fi
  elif command -v netstat >/dev/null 2>&1; then
    if netstat -lnt 2>/dev/null | awk 'NR>2{print $4}' | grep -qE "[:.]${p}$"; then return 0; else return 1; fi
  else
    return 2
  fi
}

mtg_running() { pgrep -f "mtg run" >/dev/null 2>&1; }

service_active() {
  case "$INIT" in
    systemd) systemctl is-active --quiet "$SERVICE" 2>/dev/null ;;
    openrc)  rc-service "$SERVICE" status >/dev/null 2>&1 || mtg_running ;;
    *)       mtg_running ;;
  esac
}

dump_service_logs() {
  printf '\n   %s---- 最近日志 ----%s\n' "$DIM" "$NC"
  case "$INIT" in
    systemd) journalctl -u "$SERVICE" -n 60 --no-pager 2>/dev/null | sed 's/^/   /' || true ;;
    openrc)  tail -n 60 /var/log/${SERVICE}.log 2>/dev/null | sed 's/^/   /' || true ;;
    *)       echo "   （无 init 系统，无服务日志）" ;;
  esac
  printf '   %s------------------%s\n\n' "$DIM" "$NC"
}

# 实测服务真的在监听才算成功（原版 sleep 1 就报完成，服务其实没起来也看不出来）
verify_running() { # verify_running 端口
  local p="$1" i st
  for i in $(seq 1 15); do
    if service_active; then
      st=0; port_listening "$p" || st=$?
      # st=0 监听中；st=2 无 ss/netstat 无法判断，以 active 为准
      if [ "$st" = 0 ] || [ "$st" = 2 ]; then return 0; fi
    fi
    sleep 1
  done
  return 1
}

# ---------------------------------------------------------------- 主流程
banner
sysinfo
if [ -n "$RESTORE_FILE" ]; then load_restore_backup; else load_old_state; fi

# 已安装 -> 菜单
if [ -x "$TG_CLI" ] && [ -f "$STATE" ] && [ "$DRY" = 0 ] && [ "$YES" = 0 ] \
   && [ -z "$PORT$DOMAIN$CONC" ] && [ "$ROTATE_SECRET" = 0 ] && [ -z "$RESTORE_FILE" ]; then
  hr
  printf '   %s已检测到已安装的 mtg%s\n\n' "$Y" "$NC"
  printf '   1) 打开管理面板 (tg)\n'
  printf '   2) 重新安装 / 覆盖配置（保留端口、域名与 secret）\n'
  printf '   3) 查看当前代理链接\n'
  printf '   4) 诊断（自动停止排查）\n'
  printf '   5) 卸载\n'
  printf '   0) 退出\n\n'
  while :; do
    printf '   请选择 [0]: '
    sel=""; read -r sel < /dev/tty 2>/dev/null || read -r sel || true
    # 网页终端可能带 \r 或其它控制字符，只取第一个数字
    sel="$(printf '%s' "$sel" | tr -cd '0-9' | cut -c1)"
    case "${sel:-0}" in
      1) exec "$TG_CLI" ;;
      2) break ;;
      3) exec "$TG_CLI" link ;;
      4) exec "$TG_CLI" diagnose ;;
      5) do_uninstall ;;
      0) exit 0 ;;
      *) warn "无效选择，请输入 0-5" ;;
    esac
  done
fi

# ---- 1. 依赖
step "1/7" "环境与依赖"
need_deps=0
for c in curl tar; do command -v "$c" >/dev/null 2>&1 || need_deps=1; done
# ss 用于端口占用/监听检测与看护；pgrep 用于进程检测。缺了不致命，但尽量装上。
command -v ss >/dev/null 2>&1 || command -v netstat >/dev/null 2>&1 || need_deps=1
command -v pgrep >/dev/null 2>&1 || need_deps=1
if [ "$need_deps" = 1 ]; then
  info "安装基础依赖 curl tar ca-certificates iproute procps ..."
  if command -v apk >/dev/null 2>&1; then
    apk add --no-cache curl tar ca-certificates iproute2 procps >/dev/null 2>&1 \
      || apk add --no-cache curl tar ca-certificates >/dev/null 2>&1 \
      || die "apk 安装依赖失败"
  elif command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl tar ca-certificates iproute2 procps >/dev/null 2>&1 \
      || die "apt 安装依赖失败"
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q curl tar ca-certificates iproute procps-ng >/dev/null 2>&1 || die "dnf 安装依赖失败"
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q curl tar ca-certificates iproute procps-ng >/dev/null 2>&1 || die "yum 安装依赖失败"
  else
    die "无法自动安装依赖，请手动安装 curl tar"
  fi
fi
ok "curl $(curl --version 2>/dev/null | head -1 | awk '{print $2}') / tar 就绪"

if [ "${MTG_SKIP_QR:-0}" != 1 ] && ! command -v qrencode >/dev/null 2>&1; then
  printf '   %s可选依赖 qrencode 未安装，将尝试安装（失败则不显示二维码）...%s\n' "$DIM" "$NC"
  if command -v apk >/dev/null 2>&1; then apk add --no-cache qrencode >/dev/null 2>&1 || true
  elif command -v apt-get >/dev/null 2>&1; then DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qrencode >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then dnf install -y -q qrencode >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then yum install -y -q qrencode >/dev/null 2>&1 || true
  fi
fi
if command -v qrencode >/dev/null 2>&1; then ok "qrencode 就绪（可生成终端二维码）"; fi

# ---- 2. 参数（重装默认沿用旧配置）
step "2/7" "代理配置"
ask PORT "监听端口" "${PORT:-${OLD_PORT:-443}}"
while ! valid_port "$PORT"; do
  warn "端口必须是 1-65535 之间的整数（例如 443、8443、45666）"
  [ "$YES" = 1 ] && die "端口非法: $PORT"
  ask PORT "监听端口" "443"
done
PORT="$((10#$PORT))"
while :; do
  st=0; port_listening "$PORT" || st=$?
  [ "$st" != 0 ] && break
  # 端口被自己正在运行的 mtg 占用（重装同端口）不算冲突，原版会逼你换端口
  if [ "$PORT" = "${OLD_PORT:-}" ] && mtg_running; then
    info "端口 $PORT 正由现有 mtg 使用，重装将原地重启"
    break
  fi
  warn "端口 $PORT 已被其它程序占用"
  [ "$YES" = 1 ] && die "端口 $PORT 被占用，请用 -p 换一个"
  ask PORT "监听端口" "$((PORT + 1))"
  valid_port "$PORT" || PORT=443
  PORT="$((10#$PORT))"
done
ok "端口 $PORT 可用"

ask DOMAIN "FakeTLS 伪装域名" "${DOMAIN:-${OLD_DOMAIN:-www.bing.com}}"
DOMAIN="$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]')"
valid_domain "$DOMAIN" || die "域名格式不正确: $DOMAIN"

MEM_CONC="$(default_concurrency)"
CONC_DEFAULT="${OLD_CONC:-$MEM_CONC}"
if [ -z "$CONC" ] && [ -n "$OLD_CONC" ] && valid_conc "$OLD_CONC" && [ "$OLD_CONC" -gt "$MEM_CONC" ]; then
  warn "旧并发 $OLD_CONC 超过本机内存建议值 $MEM_CONC（小内存易被 OOM 杀停），默认改为 $MEM_CONC"
  CONC_DEFAULT="$MEM_CONC"
fi
ask CONC "最大并发连接" "${CONC:-$CONC_DEFAULT}"
valid_conc "$CONC" || die "并发数必须是 1-65535 的整数"
CONC="$((10#$CONC))"

[ -z "$BLOCK" ]  && ask BLOCK  "启用 IP 黑名单(拦扫描器) y/n" "${OLD_BLOCK:-y}"
[ -z "$DOPPEL" ] && ask DOPPEL "启用流量模仿(doppelganger) y/n" "${OLD_DOPPEL:-y}"
[ -z "$BBR" ]    && ask BBR    "启用 BBR 拥塞控制加速 y/n" "${OLD_BBR:-y}"
BLOCK="$(normalize_yn "$BLOCK")"
DOPPEL="$(normalize_yn "$DOPPEL")"
BBR="$(normalize_yn "$BBR")"

# secret 是否沿用：域名没变且未要求轮换时沿用，客户端链接不变
REUSE_SECRET=0
if [ -n "$OLD_SECRET" ] && [ "$DOMAIN" = "${OLD_DOMAIN:-}" ] && [ "$ROTATE_SECRET" = 0 ]; then
  REUSE_SECRET=1
fi

# ---- 3. 预检
step "3/7" "连通性预检"
if [ -z "$PUBLIC_IP" ]; then
  for u in https://api.ipify.org https://ip.sb https://ifconfig.me; do
    v="$(curl -4 -fsS --max-time 6 "$u" 2>/dev/null | tr -d '\r\n\t ' || true)"
    if valid_ipv4 "$v"; then PUBLIC_IP="$v"; break; fi
  done
  # 探测失败时沿用旧 IP 写配置（原版会把探测到的垃圾内容原样写进配置导致起不来）
  [ -z "$PUBLIC_IP" ] && PUBLIC_IP="$OLD_PUBLIC_IP"
fi
if [ -n "$PUBLIC_IP" ]; then ok "公网 IPv4: $PUBLIC_IP"
else warn "公网 IPv4 探测失败（链接中服务器地址可能为空，可用 --ip 指定）"; fi

IPV6="$(curl -6 -fsS --max-time 5 https://api64.ipify.org 2>/dev/null | tr -d '\r\n\t ' || true)"
valid_ipv6 "$IPV6" || IPV6=""
[ -n "$IPV6" ] && info "公网 IPv6: $IPV6"

if getent hosts "$DOMAIN" >/dev/null 2>&1; then
  ok "伪装域名解析正常: $DOMAIN"
else
  warn "伪装域名 $DOMAIN 解析失败，客户端可能无法连接（mtg 用 DoH 解析，系统解析失败不一定致命）"
fi

if curl -sI --max-time 8 "https://$DOMAIN/" >/dev/null 2>&1; then
  ok "伪装域名 HTTPS 可达（TLS 伪装可用）"
else
  warn "伪装域名 HTTPS 探测失败，建议换一个域名（如 www.apple.com）"
fi

# 时钟：FakeTLS 握手带时间戳，服务器时钟偏几秒客户端就连不上，看起来像服务停了
check_time_sync() {
  if command -v timedatectl >/dev/null 2>&1; then
    local synced
    synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
    if [ "$synced" = "yes" ]; then ok "系统时钟已 NTP 同步"; return 0; fi
    warn "系统时钟未 NTP 同步，尝试开启（FakeTLS 对时钟偏差敏感）..."
    timedatectl set-ntp true >/dev/null 2>&1 || true
    sleep 2
    synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
    if [ "$synced" = "yes" ]; then ok "NTP 同步已开启"
    else warn "NTP 仍未同步：请确认 chrony/systemd-timesyncd 正常，或手动校时，否则客户端可能连不上"; fi
  elif command -v rc-service >/dev/null 2>&1; then
    local s
    for s in chronyd ntpd; do
      if [ -x "/etc/init.d/$s" ]; then
        rc-update add "$s" default >/dev/null 2>&1 || true
        rc-service "$s" start >/dev/null 2>&1 || true
        ok "已启动时间同步服务 $s"; return 0
      fi
    done
    warn "未检测到 chronyd/ntpd：Alpine 建议 apk add chrony 并启用，否则时钟漂移会导致客户端连不上"
  else
    warn "无法检测时间同步状态，请自行确认服务器时钟准确（FakeTLS 对时钟偏差敏感）"
  fi
}
check_time_sync

# 绑定地址与 IP 偏好自适应
# [::] 在禁用 IPv6 的机器上绑不上；bindv6only=1 时只听 IPv6、IPv4 客户端进不来。
BIND_ADDR="0.0.0.0"
case "$BIND_MODE" in
  ipv4) BIND_ADDR="0.0.0.0" ;;
  dual) BIND_ADDR="[::]" ;;
  auto)
    bindv6only="$(sysctl -n net.ipv6.conf.all.bindv6only 2>/dev/null || echo 1)"
    if [ -e /proc/net/if_inet6 ] && [ "$bindv6only" = "0" ]; then
      BIND_ADDR="[::]"
    else
      BIND_ADDR="0.0.0.0"
    fi
    ;;
esac
if [ -n "$IPV6" ]; then PREFER_IP="prefer-ipv4"; else PREFER_IP="only-ipv4"; fi
info "绑定地址 ${BIND_ADDR}:${PORT}，上游 IP 偏好 $PREFER_IP"

# ---- 4. 汇总确认
step "4/7" "确认配置"
printf '\n'
kv "监听端口" "$PORT"
kv "伪装域名" "$DOMAIN"
kv "并发上限" "$CONC"
kv "IP 黑名单" "$BLOCK"
kv "流量模仿" "$DOPPEL"
kv "BBR 加速" "$BBR"
kv "公网 IP" "${PUBLIC_IP:-未探测到}"
kv "绑定地址" "${BIND_ADDR}:${PORT}"
[ -n "$RESTORE_FILE" ] && kv "恢复备份" "$RESTORE_FILE"
if [ "$REUSE_SECRET" = 1 ]; then
  kv "secret" "沿用原 secret（客户端链接不变）"
elif [ -n "$OLD_SECRET" ]; then
  kv "secret" "重新生成（旧客户端链接将失效）"
else
  kv "secret" "新生成"
fi
printf '\n'
if [ "$YES" = 0 ]; then
  printf '   开始部署? (Y/n): '
  _yn=""; read -r _yn < /dev/tty 2>/dev/null || read -r _yn || true
  _yn="$(strip_ws "$_yn")"
  case "${_yn:-y}" in y|Y|yes|YES) : ;; *) echo "   已取消"; exit 0 ;; esac
fi

# ---- 5. 安装二进制
step "5/7" "安装 mtg"
mkdir -p "$INSTALL_DIR"
chmod 755 "$INSTALL_DIR" 2>/dev/null || true

VER="${REQ_VERSION:-$VERSION_PIN}"
if [ "$WANT_LATEST" = 1 ]; then
  _latest="$(curl -fsSL --max-time 10 https://api.github.com/repos/9seconds/mtg/releases/latest 2>/dev/null \
            | grep -o '"tag_name": *"[^"]*"' | head -1 | sed 's/.*"v\?//; s/"$//' || true)"
  if ! printf '%s' "${_latest:-}" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    _latest="$(curl -sI --max-time 10 https://github.com/9seconds/mtg/releases/latest 2>/dev/null \
              | grep -i '^location:' | head -1 | sed -E 's|.*/tag/v?([0-9]+\.[0-9]+\.[0-9]+).*|\1|' | tr -d '\r' || true)"
  fi
  if printf '%s' "${_latest:-}" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    VER="$_latest"
  else
    warn "最新版查询失败，使用锁定版本 $VERSION_PIN"
  fi
fi
info "mtg 版本 $VER（$ARCH）"

MG_BIN="$INSTALL_DIR/mtg-$VER-linux-$ARCH/mtg"
bin_works() { [ -x "$1" ] && { "$1" --version >/dev/null 2>&1 || "$1" -v >/dev/null 2>&1; }; }

if bin_works "$MG_BIN"; then
  ok "已存在可用的 mtg $VER，跳过下载"
else
  # armv7 资产在部分版本不存在时回退 armv6（armv7 可运行 armv6 二进制）
  case "$ARCH" in
    armv7) CANDIDATES="armv7 armv6" ;;
    *) CANDIDATES="$ARCH" ;;
  esac
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  DOWNLOADED=0
  for cand in $CANDIDATES; do
    URL="https://github.com/9seconds/mtg/releases/download/v${VER}/mtg-${VER}-linux-${cand}.tar.gz"
    info "下载 $URL"
    if curl -fL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 \
         --connect-timeout 15 --max-time 300 -o "$TMP/mtg.tar.gz" "$URL" 2>>"$LOG_FILE"; then
      DOWNLOADED=1; break
    fi
    warn "下载失败: $URL"
  done
  [ "$DOWNLOADED" = 1 ] || die "mtg 下载失败（检查服务器能否访问 GitHub，或用 --version 换版本）"
  if command -v sha256sum >/dev/null 2>&1; then
    info "安装包 sha256: $(sha256sum "$TMP/mtg.tar.gz" | awk '{print $1}')"
  fi
  mkdir -p "$TMP/extract"
  # 先解到临时目录、只取 mtg 二进制，避免以 root 把压缩包内容直接解进安装目录
  tar -xzf "$TMP/mtg.tar.gz" -C "$TMP/extract" || die "解压失败"
  FOUND_BIN="$(find "$TMP/extract" -type f -name mtg | head -1)"
  [ -n "$FOUND_BIN" ] || die "安装包里没找到 mtg 二进制"
  chmod +x "$FOUND_BIN"
  bin_works "$FOUND_BIN" || die "下载的 mtg 二进制无法运行（架构不匹配或文件损坏）"
  mkdir -p "$(dirname "$MG_BIN")"
  install -m 0755 "$FOUND_BIN" "$MG_BIN.tmp"
  mv -f "$MG_BIN.tmp" "$MG_BIN"
  rm -rf "$TMP"; trap - EXIT
  ok "下载并安装 mtg $VER ($ARCH)"
fi
bin_works "$MG_BIN" || die "二进制不可用: $MG_BIN"
# 原子切换软链，避免运行中的服务读到半截路径
ln -sfn "$MG_BIN" "$BIN.tmp" && mv -Tf "$BIN.tmp" "$BIN" 2>/dev/null || ln -sf "$MG_BIN" "$BIN"
ok "二进制: $BIN"

# 运行用户：建不出来就明确报错，不再装一个注定起不来的服务（原版警告后照样写 User=mtg）
if ! id mtg >/dev/null 2>&1; then
  if command -v adduser >/dev/null 2>&1 && [ "$INIT" = openrc ]; then
    addgroup -S mtg 2>/dev/null || true
    adduser -S -D -H -s /sbin/nologin -G mtg mtg 2>/dev/null || true
  elif command -v useradd >/dev/null 2>&1; then
    useradd -r -s /usr/sbin/nologin -M mtg 2>/dev/null \
      || useradd -r -s /bin/false -M mtg 2>/dev/null || true
  elif command -v adduser >/dev/null 2>&1; then
    adduser --system --no-create-home --shell /usr/sbin/nologin --group mtg 2>/dev/null || true
  fi
fi
if id mtg >/dev/null 2>&1; then
  ok "运行用户: mtg"
elif [ "$INIT" = openrc ]; then
  warn "无法创建 mtg 用户，OpenRC 将以 root 运行"
else
  die "无法创建 mtg 运行用户，请手动创建后重试: useradd -r -s /usr/sbin/nologin -M mtg"
fi
# 确保 mtg 组存在，否则配置 640 root:mtg 的属组设置会失败、服务读不到配置
if id mtg >/dev/null 2>&1 && ! getent group mtg >/dev/null 2>&1; then
  groupadd -r mtg 2>/dev/null || addgroup -S mtg 2>/dev/null || true
  usermod -aG mtg mtg 2>/dev/null || true
fi

if [ "$REUSE_SECRET" = 1 ]; then
  SECRET="$OLD_SECRET"
  ok "沿用原 FakeTLS secret（客户端链接不变）"
else
  SECRET="$("$MG_BIN" generate-secret --hex "$DOMAIN")"
  printf '%s' "$SECRET" | grep -qE '^ee[0-9a-f]{32,}$' || die "生成 FakeTLS secret 失败"
  ok "FakeTLS secret 已生成"
  [ -n "$OLD_SECRET" ] && warn "secret 已更换，旧客户端链接失效，请用新链接重新添加代理"
fi

# ---- 6. 配置
step "6/7" "写入配置"

# 统计指标端口（只绑 127.0.0.1）：默认 3129，被占用或与代理端口冲突时顺延；
# 重装时沿用旧统计端口（旧 mtg 还在监听它，不算冲突）
STATS_PORT="${OLD_STATS_PORT:-3129}"
if [ "$STATS_PORT" = "$PORT" ]; then STATS_PORT=$((PORT + 1)); fi
_tries=0
while [ "$_tries" -lt 20 ]; do
  st=0; port_listening "$STATS_PORT" || st=$?
  [ "$st" != 0 ] && break
  if [ "$STATS_PORT" = "${OLD_STATS_PORT:-}" ] && mtg_running; then break; fi
  STATS_PORT=$((STATS_PORT + 1))
  [ "$STATS_PORT" = "$PORT" ] && STATS_PORT=$((STATS_PORT + 1))
  _tries=$((_tries + 1))
done
PREV_VERSION="$OLD_PREV_VERSION"
PREV_MG_BIN="$OLD_PREV_MG_BIN"

# 注意：tg 面板里有一份相同的 gen_config，改这里时两边一起改。
gen_config() {
  local tmp="${CONF}.tmp.$$"
  mkdir -p "$(dirname "$CONF")"
  {
    echo "# mtg v2 configuration"
    echo "# generated by deploy-mtg-optimized.sh  $(date '+%F %T')"
    echo "debug = false"
    echo "secret = \"$SECRET\""
    echo "bind-to = \"${BIND_ADDR}:${PORT}\""
    echo "concurrency = $CONC"
    echo "prefer-ip = \"$PREFER_IP\""
    [ -n "$PUBLIC_IP" ] && echo "public-ipv4 = \"$PUBLIC_IP\""
    if [ -n "$IPV6" ] && [ "$BIND_ADDR" = "[::]" ]; then echo "public-ipv6 = \"$IPV6\""; fi
    echo "auto-update = false"
    # 上游默认 3s；放宽到 10s 容忍 VPS 时钟漂移，防重放由 anti-replay 缓存兜底
    echo "tolerate-time-skewness = \"10s\""
    # Telegram 新增 DC 时不拒绝连接（原版未开，遇到未知 DC 直接连不上）
    echo "allow-fallback-on-unknown-dc = true"
    echo
    echo "[domain-fronting]"
    echo "port = 443"
    echo
    echo "[network]"
    echo "dns = \"https://1.1.1.1\""
    echo
    echo "[network.timeout]"
    echo "tcp = \"10s\""
    echo "http = \"15s\""
    echo "idle = \"5m\""
    echo "handshake = \"10s\""
    if [ "$DOPPEL" = "y" ]; then
      echo
      echo "[defense.doppelganger]"
      echo "urls = ["
      echo "    \"https://$DOMAIN/\","
      echo "]"
      echo "repeats-per-raid = 5"
      echo "raid-each = \"6h\""
    fi
    echo
    echo "[defense.anti-replay]"
    echo "enabled = true"
    echo "max-size = \"4mib\""
    echo "error-rate = 0.001"
    if [ "$BLOCK" = "y" ]; then
      echo
      echo "[defense.blocklist]"
      echo "enabled = true"
      echo "download-concurrency = 2"
      echo "urls = ["
      # abusers_1d 不含内网/保留段；原 level1 会把 NAT/LAN 客户端直接掐断。
      # 黑名单是异步下载的，下载失败不影响 mtg 启动。
      echo "    \"https://iplists.firehol.org/files/firehol_abusers_1d.netset\","
      echo "]"
      echo "update-each = \"24h\""
    else
      echo
      echo "[defense.blocklist]"
      echo "enabled = false"
    fi
    echo
    echo "[stats.prometheus]"
    echo "enabled = true"
    # 只绑本机回环，tg stats 从本机读取，不对外暴露
    echo "bind-to = \"127.0.0.1:${STATS_PORT}\""
    echo "http-path = \"/\""
    echo "metric-prefix = \"mtg\""
  } > "$tmp"
  chmod 640 "$tmp"
  if ! chown root:mtg "$tmp" 2>/dev/null; then
    # 属组设置失败时宁可放宽权限也要保证服务能读到配置，否则必然起不来
    chmod 644 "$tmp"
    warn "无法设置配置属组 mtg，已放宽为 644 以保证服务可读"
  fi
  mv -f "$tmp" "$CONF"
}

gen_config
ok "配置: $CONF"

write_state() {
  local tmp="${STATE}.tmp.$$"
  mkdir -p "$(dirname "$STATE")"
  {
    printf 'PORT=%q\n' "$PORT"
    printf 'DOMAIN=%q\n' "$DOMAIN"
    printf 'CONCURRENCY=%q\n' "$CONC"
    printf 'BLOCKLIST=%q\n' "$BLOCK"
    printf 'DOPPELGANGER=%q\n' "$DOPPEL"
    printf 'BBR=%q\n' "$BBR"
    printf 'PUBLIC_IP=%q\n' "$PUBLIC_IP"
    printf 'IPV6=%q\n' "$IPV6"
    printf 'BIND_ADDR=%q\n' "$BIND_ADDR"
    printf 'PREFER_IP=%q\n' "$PREFER_IP"
    printf 'VERSION=%q\n' "$VER"
    printf 'SECRET=%q\n' "$SECRET"
    printf 'INIT=%q\n' "$INIT"
    printf 'CONF=%q\n' "$CONF"
    printf 'BIN=%q\n' "$BIN"
    printf 'MG_BIN=%q\n' "$MG_BIN"
    printf 'STATS_PORT=%q\n' "$STATS_PORT"
    printf 'PREV_VERSION=%q\n' "$PREV_VERSION"
    printf 'PREV_MG_BIN=%q\n' "$PREV_MG_BIN"
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$STATE"
}
write_state
rm -f "$STOP_FLAG"
ok "状态: $STATE"

# ---- 7. 服务 / 保活 / 面板
step "7/7" "注册服务与面板"

# 看护脚本（POSIX sh，systemd 定时器与 OpenRC periodic 共用）
# 逻辑：手动 tg stop（有 .stopped 标记）或 systemd 下手动 stop（inactive）时不拉起；
# 服务 failed / 进程没了 / 端口不监听时自动重启并记日志。
install_watchdog_script() { # install_watchdog_script 目标路径
  cat > "$1" <<'EOS'
#!/bin/sh
# mtg-watchdog - 由 deploy-mtg-optimized.sh 生成
STATE="${1:-/opt/mtg/state.env}"
[ -f "$STATE" ] || exit 0
STOP_FLAG="$(dirname "$STATE")/.stopped"
[ -f "$STOP_FLAG" ] && exit 0

get() { sed -n "s/^$1=//p" "$STATE" 2>/dev/null | head -1 | sed "s/^'//; s/'\$//; s/^\"//; s/\"\$//"; }
PORT="$(get PORT)"; INIT="$(get INIT)"
[ -n "$PORT" ] || exit 0

log() {
  msg="$(date '+%F %T') mtg-watchdog: $*"
  echo "$msg"
  echo "$msg" >> /var/log/mtg-watchdog.log 2>/dev/null || true
}

# 0=监听中 1=未监听 2=无工具无法判断
listening() {
  if command -v ss >/dev/null 2>&1; then
    ss -lnt 2>/dev/null | awk 'NR>1{print $4}' | grep -qE "[:.]${PORT}$"
  elif command -v netstat >/dev/null 2>&1; then
    netstat -lnt 2>/dev/null | awk 'NR>2{print $4}' | grep -qE "[:.]${PORT}$"
  else
    return 2
  fi
}

case "$INIT" in
  systemd)
    if systemctl is-active --quiet mtg 2>/dev/null; then
      listening; st=$?
      if [ "$st" = 1 ]; then
        log "进程在但端口 $PORT 未监听，重启 mtg"
        systemctl restart mtg >/dev/null 2>&1 || true
      fi
    elif systemctl is-failed --quiet mtg 2>/dev/null; then
      log "mtg 处于 failed 状态，重置并重启"
      systemctl reset-failed mtg >/dev/null 2>&1 || true
      systemctl restart mtg >/dev/null 2>&1 || true
    fi
    # inactive = 人工停止，尊重人工操作不拉起
    ;;
  openrc)
    if pgrep -f "mtg run" >/dev/null 2>&1; then
      listening; st=$?
      if [ "$st" = 1 ]; then
        log "进程在但端口 $PORT 未监听，重启 mtg"
        rc-service mtg restart >/dev/null 2>&1 || true
      fi
    else
      log "mtg 进程不存在，重启拉起"
      # 用 restart 而不是 start：进程异常死亡后 OpenRC 可能残留 started 状态，
      # start 会报 already started 而拒绝拉起（原版看护失效的原因之一）
      rc-service mtg restart >/dev/null 2>&1 || {
        rc-service mtg zap >/dev/null 2>&1 || true
        rc-service mtg start >/dev/null 2>&1 || true
      }
    fi
    ;;
esac
exit 0
EOS
  chmod +x "$1"
}

install_systemd() {
  command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ] \
    || die "当前环境无 systemd（容器/非 PID1），无法注册服务"
  # 自定义路径在 /home 或 /root 下时 ProtectHome 会挡住二进制/配置，自动放宽
  local protect_home="true"
  case "$BIN:$CONF" in /home/*|/root/*|*:/home/*|*:/root/*) protect_home="read-only" ;; esac
  cat > /etc/systemd/system/${SERVICE}.service <<EOF
[Unit]
Description=MTProto Proxy (mtg)
Documentation=https://github.com/9seconds/mtg
After=network-online.target
Wants=network-online.target
# 关闭启动频率限制：原版没设这一行，崩溃稍快就会触发 start-limit-hit，
# systemd 放弃重试、服务永久停摆（“自动停止”的主因之一）
StartLimitIntervalSec=0

[Service]
Type=simple
User=mtg
Group=mtg
ExecStart=${BIN} run ${CONF}
Restart=always
RestartSec=5
LimitNOFILE=65536
# 内存紧张时尽量别先杀 mtg（小内存 VPS 上 OOM 是自动停止的另一主因）
OOMScoreAdjust=-500
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=${protect_home}
ProtectHostname=true
ProtectClock=true
RestrictSUIDSGID=true
LockPersonality=true
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
  install_watchdog_script "$INSTALL_DIR/mtg-watchdog.sh"
  cat > /etc/systemd/system/mtg-watchdog.service <<EOF
[Unit]
Description=mtg watchdog (restart mtg if failed or not listening)
After=network.target

[Service]
Type=oneshot
ExecStart=${INSTALL_DIR}/mtg-watchdog.sh ${STATE}
EOF
  cat > /etc/systemd/system/mtg-watchdog.timer <<'EOF'
[Unit]
Description=Run mtg watchdog every 2 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=2min
AccuracySec=30s
Unit=mtg-watchdog.service

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable "$SERVICE" >/dev/null 2>&1 || true
  systemctl enable --now mtg-watchdog.timer >/dev/null 2>&1 || true
  systemctl reset-failed "$SERVICE" >/dev/null 2>&1 || true
  # 必须 restart 而不是 enable --now：重装时旧进程还在跑的话，
  # enable --now 不会应用新配置/新二进制（原版问题）
  systemctl restart "$SERVICE" || die "systemd 启动 mtg 失败，运行 tg diagnose 查看原因"
  ok "systemd 服务已启用（开机自启 + 崩溃自动重启 + 2 分钟看护）"
}

install_openrc() {
  command -v rc-service >/dev/null 2>&1 || die "未找到 OpenRC，无法注册服务"
  local user="mtg:mtg"
  if ! id mtg >/dev/null 2>&1; then
    user="root:root"
  elif [ "$PORT" -lt 1024 ]; then
    if command -v setcap >/dev/null 2>&1 && setcap cap_net_bind_service=+ep "$MG_BIN" 2>/dev/null; then
      ok "已授予低端口绑定能力 (setcap)"
    else
      user="root:root"
      warn "无法 setcap，低端口 $PORT 将以 root 运行"
    fi
  fi
  cat > /etc/init.d/$SERVICE <<EOF
#!/sbin/openrc-run
name="mtg"
description="MTProto proxy service"
# supervise-daemon 负责保活：进程一死 5 秒后拉起，无限次（原版无监督，
# 死了只能等 5 分钟看护，且看护还可能拉不起来）
supervisor="supervise-daemon"
command="${BIN}"
command_args="run ${CONF}"
command_user="${user}"
respawn_delay=5
respawn_max=0
pidfile="/run/${SERVICE}.pid"
output_log="/var/log/${SERVICE}.log"
error_log="/var/log/${SERVICE}.log"

depend() {
    need net
    after firewall
}
EOF
  chmod +x /etc/init.d/$SERVICE
  touch /var/log/${SERVICE}.log
  chown "${user%%:*}" /var/log/${SERVICE}.log 2>/dev/null || true
  # 日志轮转：原版 /var/log/mtg.log 无限增长，磁盘写满后服务与系统一起停摆
  if [ -d /etc/logrotate.d ]; then
    cat > /etc/logrotate.d/mtg <<'EOF'
/var/log/mtg.log /var/log/mtg-watchdog.log {
    size 10M
    rotate 4
    missingok
    notifempty
    compress
    copytruncate
}
EOF
  fi
  rc-update add "$SERVICE" default >/dev/null 2>&1 || true
  rc-service "$SERVICE" restart >/dev/null 2>&1 || rc-service "$SERVICE" start \
    || die "OpenRC 启动 mtg 失败，运行 tg diagnose 查看原因"
  ok "OpenRC 服务已启用（开机自启 + supervise-daemon 无限次保活）"
}

install_watchdog_openrc() {
  [ "$INIT" = openrc ] || return 0
  install_watchdog_script "$INSTALL_DIR/mtg-watchdog.sh"
  mkdir -p /etc/periodic/5min
  cat > /etc/periodic/5min/mtg-watchdog <<EOF
#!/bin/sh
exec ${INSTALL_DIR}/mtg-watchdog.sh ${STATE}
EOF
  chmod +x /etc/periodic/5min/mtg-watchdog
  mkdir -p /etc/crontabs
  touch /etc/crontabs/root
  grep -q "run-parts /etc/periodic/5min" /etc/crontabs/root 2>/dev/null || \
    printf '*/5\t*\t*\t*\t*\trun-parts /etc/periodic/5min\n' >> /etc/crontabs/root
  rc-update add crond default >/dev/null 2>&1 || true
  rc-service crond restart >/dev/null 2>&1 || rc-service crond start >/dev/null 2>&1 || true
  ok "看护已启用（每 5 分钟自检端口监听，异常自动拉起）"
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "$PORT"/tcp >/dev/null 2>&1 && ok "ufw 已放行 $PORT/tcp"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="$PORT"/tcp >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 && ok "firewalld 已放行 $PORT/tcp"
  else
    info "未检测到本机防火墙（ufw/firewalld），请确认云厂商安全组已放行 TCP $PORT"
  fi
}

enable_bbr() {
  [ "$BBR" = "y" ] || return 0
  local virt avail now
  virt="$(systemd-detect-virt 2>/dev/null || echo unknown)"
  case "$virt" in
    docker|lxc|lxc-libvirt|openvz|podman|systemd-nspawn|wsl)
      warn "容器环境（$virt）通常无权改内核参数，跳过 BBR"; return 0 ;;
  esac
  modprobe tcp_bbr 2>/dev/null || true
  avail="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
  if echo "$avail" | grep -qw bbr; then
    mkdir -p /etc/sysctl.d
    cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
    sysctl -p /etc/sysctl.d/99-bbr.conf >/dev/null 2>&1 || true
    now="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
    if [ "$now" = "bbr" ]; then ok "BBR 已启用并验证生效"
    else warn "BBR 配置已写入但当前未生效（当前: ${now:-未知}），重启后或检查内核支持"; fi
  else
    warn "内核不支持 BBR，已跳过"
  fi
}

# ---------------------------------------------------------------- tg 面板
install_tg_cli() { # install_tg_cli 目标路径
  {
    printf '#!/usr/bin/env bash\n'
    printf '# tg - mtg 管理面板 (由 deploy-mtg-optimized.sh 生成)\n'
    printf 'STATE="${MTG_STATE:-%s}"\n' "$STATE"
    cat <<'EOS'
set -uo pipefail
[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行（sudo tg）"; exit 1; }
[ -f "$STATE" ] || { echo "未找到 $STATE，请先运行部署脚本"; exit 1; }
# shellcheck disable=SC1090
. "$STATE"
BIN="${BIN:-/opt/mtg/mtg}"
CONF="${CONF:-/etc/mtg.toml}"
INIT="${INIT:-systemd}"
BIND_ADDR="${BIND_ADDR:-[::]}"
PREFER_IP="${PREFER_IP:-prefer-ipv4}"
IPV6="${IPV6:-}"
BBR="${BBR:-y}"
STATS_PORT="${STATS_PORT:-3129}"
[ "$STATS_PORT" = "$PORT" ] && STATS_PORT=$((PORT + 1))
PREV_VERSION="${PREV_VERSION:-}"
PREV_MG_BIN="${PREV_MG_BIN:-}"
STOP_FLAG="$(dirname "$STATE")/.stopped"

G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; C=$'\033[36m'; D=$'\033[2m'; B=$'\033[1m'; N=$'\033[0m'

valid_port() { case "$1" in ''|*[!0-9]*) return 1;; esac; [ "${#1}" -le 5 ] && [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le 65535 ]; }
valid_conc() { case "$1" in ''|*[!0-9]*) return 1;; esac; [ "${#1}" -le 6 ] && [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le 65535 ]; }
valid_domain() {
  local d="$1"
  [ -n "$d" ] && [ "${#d}" -le 253 ] || return 1
  case "$d" in .*|*.|*..*|-*|*-) return 1;; esac
  printf '%s' "$d" | grep -qE '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'
}
strip_ws() { printf '%s' "$1" | tr -d '\r\n\t '; }
term_width() {
  local w=""
  w="$(stty size </dev/tty 2>/dev/null | awk '{print $2}')"
  case "$w" in ''|*[!0-9]*|0) w="${COLUMNS:-}" ;; esac
  case "$w" in ''|*[!0-9]*) w="$(tput cols 2>/dev/null || echo 80)" ;; esac
  case "$w" in ''|*[!0-9]*) w=80 ;; esac
  [ "$w" -lt 30 ] && w=30
  printf '%s' "$w"
}
menu_hr() {
  local w n line=""
  w="$(term_width)"; n=$((w - 6)); [ "$n" -gt 36 ] && n=36; [ "$n" -lt 10 ] && n=10
  local i=0; while [ "$i" -lt "$n" ]; do line="${line}─"; i=$((i + 1)); done
  printf '   %s%s%s\n' "$D" "$line" "$N"
}

save_state() {
  local tmp="${STATE}.tmp.$$"
  {
    printf 'PORT=%q\n' "$PORT"
    printf 'DOMAIN=%q\n' "$DOMAIN"
    printf 'CONCURRENCY=%q\n' "$CONCURRENCY"
    printf 'BLOCKLIST=%q\n' "$BLOCKLIST"
    printf 'DOPPELGANGER=%q\n' "$DOPPELGANGER"
    printf 'BBR=%q\n' "$BBR"
    printf 'PUBLIC_IP=%q\n' "$PUBLIC_IP"
    printf 'IPV6=%q\n' "$IPV6"
    printf 'BIND_ADDR=%q\n' "$BIND_ADDR"
    printf 'PREFER_IP=%q\n' "$PREFER_IP"
    printf 'VERSION=%q\n' "$VERSION"
    printf 'SECRET=%q\n' "$SECRET"
    printf 'INIT=%q\n' "$INIT"
    printf 'CONF=%q\n' "$CONF"
    printf 'BIN=%q\n' "$BIN"
    printf 'MG_BIN=%q\n' "$MG_BIN"
    printf 'STATS_PORT=%q\n' "$STATS_PORT"
    printf 'PREV_VERSION=%q\n' "$PREV_VERSION"
    printf 'PREV_MG_BIN=%q\n' "$PREV_MG_BIN"
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$STATE"
}

# 与安装脚本 gen_config 保持一致，改一处改两处
gen_config() {
  local tmp="${CONF}.tmp.$$"
  mkdir -p "$(dirname "$CONF")"
  {
    echo "# mtg v2 configuration"
    echo "# generated by deploy-mtg-optimized.sh (tg panel)  $(date '+%F %T')"
    echo "debug = false"
    echo "secret = \"$SECRET\""
    echo "bind-to = \"${BIND_ADDR}:${PORT}\""
    echo "concurrency = $CONCURRENCY"
    echo "prefer-ip = \"$PREFER_IP\""
    [ -n "$PUBLIC_IP" ] && echo "public-ipv4 = \"$PUBLIC_IP\""
    if [ -n "$IPV6" ] && [ "$BIND_ADDR" = "[::]" ]; then echo "public-ipv6 = \"$IPV6\""; fi
    echo "auto-update = false"
    echo "tolerate-time-skewness = \"10s\""
    echo "allow-fallback-on-unknown-dc = true"
    echo
    echo "[domain-fronting]"
    echo "port = 443"
    echo
    echo "[network]"
    echo "dns = \"https://1.1.1.1\""
    echo
    echo "[network.timeout]"
    echo "tcp = \"10s\""
    echo "http = \"15s\""
    echo "idle = \"5m\""
    echo "handshake = \"10s\""
    if [ "$DOPPELGANGER" = "y" ]; then
      echo
      echo "[defense.doppelganger]"
      echo "urls = ["
      echo "    \"https://$DOMAIN/\","
      echo "]"
      echo "repeats-per-raid = 5"
      echo "raid-each = \"6h\""
    fi
    echo
    echo "[defense.anti-replay]"
    echo "enabled = true"
    echo "max-size = \"4mib\""
    echo "error-rate = 0.001"
    if [ "$BLOCKLIST" = "y" ]; then
      echo
      echo "[defense.blocklist]"
      echo "enabled = true"
      echo "download-concurrency = 2"
      echo "urls = ["
      echo "    \"https://iplists.firehol.org/files/firehol_abusers_1d.netset\","
      echo "]"
      echo "update-each = \"24h\""
    else
      echo
      echo "[defense.blocklist]"
      echo "enabled = false"
    fi
    echo
    echo "[stats.prometheus]"
    echo "enabled = true"
    # 只绑本机回环，tg stats 从本机读取，不对外暴露
    echo "bind-to = \"127.0.0.1:${STATS_PORT}\""
    echo "http-path = \"/\""
    echo "metric-prefix = \"mtg\""
  } > "$tmp"
  chmod 640 "$tmp"
  chown root:mtg "$tmp" 2>/dev/null || chmod 644 "$tmp"
  mv -f "$tmp" "$CONF"
}

svc() {
  case "$INIT" in
    systemd) systemctl "$@" mtg ;;
    openrc)  case "$1" in
               start|stop|restart|status) rc-service mtg "$1" ;;
               *) return 1 ;;
             esac ;;
    *) return 1 ;;
  esac
}

# 0=监听中 1=未监听 2=无工具无法判断
port_listening() {
  if command -v ss >/dev/null 2>&1; then
    ss -lnt 2>/dev/null | awk 'NR>1{print $4}' | grep -qE "[:.]${PORT}$"
  elif command -v netstat >/dev/null 2>&1; then
    netstat -lnt 2>/dev/null | awk 'NR>2{print $4}' | grep -qE "[:.]${PORT}$"
  else
    return 2
  fi
}

is_running() {
  case "$INIT" in
    systemd) systemctl is-active --quiet mtg 2>/dev/null ;;
    openrc)  rc-service mtg status >/dev/null 2>&1 || pgrep -f "mtg run" >/dev/null 2>&1 ;;
    *)       pgrep -f "mtg run" >/dev/null 2>&1 ;;
  esac
}

verify_running() {
  local i st
  for i in $(seq 1 15); do
    if is_running; then
      st=0; port_listening || st=$?
      if [ "$st" = 0 ] || [ "$st" = 2 ]; then return 0; fi
    fi
    sleep 1
  done
  return 1
}

show_logs() { # show_logs 行数
  case "$INIT" in
    systemd) journalctl -u mtg -n "${1:-50}" --no-pager 2>/dev/null || true ;;
    openrc)  tail -n "${1:-50}" /var/log/mtg.log 2>/dev/null || true ;;
    *)       echo "（无 init 系统，无服务日志）" ;;
  esac
}

status_line() {
  local st=0; port_listening || st=$?
  if [ "$(term_width)" -lt 58 ]; then
    if is_running && [ "$st" != 1 ]; then
      printf '   %s● 运行中%s  端口 %s  并发 %s\n' "$G" "$N" "$PORT" "$CONCURRENCY"
      printf '   域名 %s\n' "$DOMAIN"
    elif is_running; then
      printf '   %s● 进程在但端口未监听%s  端口 %s\n' "$Y" "$N" "$PORT"
      printf '   运行 tg diagnose 排查\n'
    else
      printf '   %s● 未运行%s  端口 %s  域名 %s\n' "$R" "$N" "$PORT" "$DOMAIN"
      printf '   tg start 启动 / tg diagnose 排查\n'
    fi
    return 0
  fi
  if is_running && [ "$st" != 1 ]; then
    printf '   %s● 运行中%s   端口 %s   域名 %s   并发 %s\n' "$G" "$N" "$PORT" "$DOMAIN" "$CONCURRENCY"
  elif is_running; then
    printf '   %s● 进程在但端口未监听%s   端口 %s（异常，运行 tg diagnose）\n' "$Y" "$N" "$PORT"
  else
    printf '   %s● 未运行%s   端口 %s   域名 %s（tg start 启动 / tg diagnose 排查）\n' "$R" "$N" "$PORT" "$DOMAIN"
  fi
}

refresh_public_ip() {
  if [ -z "${PUBLIC_IP:-}" ]; then
    local v u
    for u in https://api.ipify.org https://ip.sb https://ifconfig.me; do
      v="$(curl -4 -fsS --max-time 6 "$u" 2>/dev/null | tr -d '\r\n\t ' || true)"
      if printf '%s' "$v" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; then
        PUBLIC_IP="$v"; save_state; break
      fi
    done
  fi
}

links() {
  refresh_public_ip
  local out tg tme
  if [ -n "${PUBLIC_IP:-}" ]; then
    out=$("$BIN" access "$CONF" -i "$PUBLIC_IP" -p "$PORT" 2>/dev/null) || { echo "读取配置失败"; return 1; }
  else
    out=$("$BIN" access "$CONF" 2>/dev/null) || { echo "读取配置失败（公网 IP 未探测到，可重跑安装脚本 --ip 指定）"; return 1; }
  fi
  tg=$(printf '%s' "$out" | grep -o '"tg_url": "[^"]*"' | head -1 | sed 's/.*: "//; s/"$//')
  tme=$(printf '%s' "$out" | grep -o '"tme_url": "[^"]*"' | head -1 | sed 's/.*: "//; s/"$//')
  echo
  printf '   %s代理链接%s\n   %s\n\n' "$B" "$N" "$tg"
  printf '   %s网页链接%s\n   %s\n' "$B" "$N" "$tme"
  if command -v qrencode >/dev/null 2>&1; then
    echo
    qrencode -t ANSIUTF8 "$tg" 2>/dev/null | sed 's/^/   /'
  fi
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "$PORT"/tcp >/dev/null 2>&1 && printf '   %s✔ ufw 已放行 %s/tcp%s\n' "$G" "$PORT" "$N"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="$PORT"/tcp >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 && printf '   %s✔ firewalld 已放行 %s/tcp%s\n' "$G" "$PORT" "$N"
  else
    printf '   %s! 请确认云厂商安全组已放行 TCP %s%s\n' "$Y" "$PORT" "$N"
  fi
}

restart_svc() {
  rm -f "$STOP_FLAG"
  if [ "$INIT" = systemd ]; then systemctl reset-failed mtg >/dev/null 2>&1 || true; fi
  if svc restart >/dev/null 2>&1 && verify_running; then
    printf '   %s✔ 已重启并确认端口 %s 监听中%s\n' "$G" "$PORT" "$N"
    return 0
  fi
  printf '   %s✘ 重启后未确认监听，最近日志:%s\n' "$R" "$N"
  show_logs 30 | sed 's/^/   /'
  return 1
}

start_svc() {
  rm -f "$STOP_FLAG"
  if [ "$INIT" = systemd ]; then systemctl reset-failed mtg >/dev/null 2>&1 || true; fi
  if svc start >/dev/null 2>&1 && verify_running; then
    printf '   %s✔ 已启动并确认端口 %s 监听中%s\n' "$G" "$PORT" "$N"
  else
    printf '   %s✘ 启动未确认监听，最近日志:%s\n' "$R" "$N"
    show_logs 30 | sed 's/^/   /'
  fi
}

stop_svc() {
  # 先打标记，看护定时器看到标记就不会把手动停止的服务又拉起来
  touch "$STOP_FLAG" 2>/dev/null || true
  if svc stop >/dev/null 2>&1; then
    printf '   %s✔ 已停止（看护不会自动拉起，tg start 恢复）%s\n' "$G" "$N"
  else
    printf '   %s✘ 停止失败%s\n' "$R" "$N"
  fi
}

# ---------------------------------------------------------------- 更新 / 备份 / 统计
detect_arch_panel() {
  case "$(uname -m)" in
    x86_64|amd64) echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    armv7l) echo armv7 ;;
    armv6l) echo armv6 ;;
    i386|i686) echo 386 ;;
    *) echo unknown ;;
  esac
}

install_root() {
  local d
  d="$(dirname "$(dirname "$MG_BIN")")"
  if [ -n "$d" ] && [ "$d" != "/" ] && [ "$d" != "." ]; then echo "$d"
  else dirname "$STATE"; fi
}

bin_works() { [ -x "$1" ] && { "$1" --version >/dev/null 2>&1 || "$1" -v >/dev/null 2>&1; }; }

DL_MG_BIN=""
download_version() { # download_version X.Y.Z，成功后 DL_MG_BIN 为二进制路径
  local ver="$1" arch root cand url tmp found candidates
  arch="$(detect_arch_panel)"
  [ "$arch" != unknown ] || { echo "   不支持的架构: $(uname -m)"; return 1; }
  root="$(install_root)"
  DL_MG_BIN="$root/mtg-$ver-linux-$arch/mtg"
  if bin_works "$DL_MG_BIN"; then return 0; fi
  case "$arch" in armv7) candidates="armv7 armv6" ;; *) candidates="$arch" ;; esac
  tmp="$(mktemp -d)" || return 1
  local downloaded=0
  for cand in $candidates; do
    url="https://github.com/9seconds/mtg/releases/download/v${ver}/mtg-${ver}-linux-${cand}.tar.gz"
    echo "   下载 $url"
    if curl -fL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 \
         --connect-timeout 15 --max-time 300 -o "$tmp/mtg.tar.gz" "$url"; then
      downloaded=1; break
    fi
    echo "   下载失败: $url"
  done
  if [ "$downloaded" != 1 ]; then rm -rf "$tmp"; return 1; fi
  if command -v sha256sum >/dev/null 2>&1; then
    echo "   安装包 sha256: $(sha256sum "$tmp/mtg.tar.gz" | awk '{print $1}')"
  fi
  mkdir -p "$tmp/extract"
  tar -xzf "$tmp/mtg.tar.gz" -C "$tmp/extract" 2>/dev/null || { rm -rf "$tmp"; echo "   解压失败"; return 1; }
  found="$(find "$tmp/extract" -type f -name mtg | head -1)"
  [ -n "$found" ] || { rm -rf "$tmp"; echo "   安装包里没找到 mtg 二进制"; return 1; }
  chmod +x "$found"
  bin_works "$found" || { rm -rf "$tmp"; echo "   下载的二进制无法运行（架构不匹配或文件损坏）"; return 1; }
  mkdir -p "$(dirname "$DL_MG_BIN")"
  install -m 0755 "$found" "$DL_MG_BIN.tmp" && mv -f "$DL_MG_BIN.tmp" "$DL_MG_BIN"
  rm -rf "$tmp"
  # OpenRC 低端口靠文件能力绑端口，新二进制要重新授予
  if [ "$INIT" = openrc ] && [ "$PORT" -lt 1024 ] && command -v setcap >/dev/null 2>&1; then
    setcap cap_net_bind_service=+ep "$DL_MG_BIN" 2>/dev/null || true
  fi
  bin_works "$DL_MG_BIN"
}

switch_binary() { # switch_binary 目标二进制路径
  ln -sfn "$1" "$BIN.tmp" && mv -Tf "$BIN.tmp" "$BIN" 2>/dev/null || ln -sf "$1" "$BIN"
}

update_mtg() { # update_mtg [X.Y.Z|--latest]，无参数查最新版
  local target="${1:-}" explicit=1
  if [ -z "$target" ] || [ "$target" = "--latest" ]; then
    explicit=0
    echo "   正在查询 GitHub 最新版..."
    target="$(curl -fsSL --max-time 10 https://api.github.com/repos/9seconds/mtg/releases/latest 2>/dev/null \
      | grep -o '"tag_name": *"[^"]*"' | head -1 | sed 's/.*"v\?//; s/"$//' || true)"
    if ! printf '%s' "$target" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
      target="$(curl -sI --max-time 10 https://github.com/9seconds/mtg/releases/latest 2>/dev/null \
        | grep -i '^location:' | head -1 | sed -E 's|.*/tag/v?([0-9]+\.[0-9]+\.[0-9]+).*|\1|' | tr -d '\r' || true)"
    fi
    if ! printf '%s' "$target" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
      echo "   查询最新版失败（GitHub API 不可达或限流），可指定版本: tg update 2.3.0"
      return 1
    fi
  fi
  printf '%s' "$target" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' \
    || { echo "   版本格式应为 X.Y.Z"; return 1; }
  if [ "$target" = "$VERSION" ] && [ "$explicit" = 0 ]; then
    printf '   %s✔ 已是最新版 %s%s\n' "$G" "$VERSION" "$N"
    return 0
  fi
  echo "   当前版本 $VERSION -> 目标版本 $target（secret 与链接不变）"
  download_version "$target" || { echo "   更新中止：下载失败，现有服务未受影响"; return 1; }
  local prev_version="$VERSION" prev_mg="$MG_BIN"
  switch_binary "$DL_MG_BIN"
  PREV_VERSION="$prev_version"; PREV_MG_BIN="$prev_mg"
  VERSION="$target"; MG_BIN="$DL_MG_BIN"
  gen_config; save_state
  if restart_svc; then
    printf '   %s✔ 已更新到 %s（旧版 %s 已保留，tg rollback 可退回）%s\n' "$G" "$target" "$prev_version" "$N"
    return 0
  fi
  echo "   新版启动未确认监听，自动回滚到 $prev_version ..."
  switch_binary "$prev_mg"
  VERSION="$prev_version"; MG_BIN="$prev_mg"
  PREV_VERSION="$target"; PREV_MG_BIN="$DL_MG_BIN"
  gen_config; save_state
  if restart_svc; then
    printf '   %s✔ 已回滚到 %s 并确认监听%s\n' "$G" "$prev_version" "$N"
  else
    printf '   %s✘ 回滚后仍未确认监听，运行 tg diagnose 排查%s\n' "$R" "$N"
  fi
  return 1
}

rollback_mtg() {
  if [ -z "${PREV_MG_BIN:-}" ] || ! bin_works "$PREV_MG_BIN"; then
    echo "   没有可回滚的旧版本（先 tg update 一次才会保留旧版）"
    return 1
  fi
  echo "   回滚: $VERSION -> $PREV_VERSION"
  local cur_version="$VERSION" cur_mg="$MG_BIN"
  switch_binary "$PREV_MG_BIN"
  VERSION="$PREV_VERSION"; MG_BIN="$PREV_MG_BIN"
  PREV_VERSION="$cur_version"; PREV_MG_BIN="$cur_mg"
  gen_config; save_state
  if restart_svc; then
    printf '   %s✔ 已回滚到 %s（再运行 tg rollback 可切回 %s）%s\n' "$G" "$VERSION" "$PREV_VERSION" "$N"
    return 0
  fi
  echo "   回滚版未确认监听，切回 $cur_version ..."
  switch_binary "$cur_mg"
  VERSION="$cur_version"; MG_BIN="$cur_mg"
  PREV_VERSION="$VERSION"; PREV_MG_BIN="$MG_BIN"
  gen_config; save_state; restart_svc || true
  return 1
}

backup_mtg() { # backup_mtg [输出路径]
  local out="${1:-${HOME:-/root}/mtg-backup-$(date +%Y%m%d-%H%M%S).tar.gz}"
  local tmp
  tmp="$(mktemp -d)" || return 1
  cp "$STATE" "$tmp/state.env" && cp "$CONF" "$tmp/mtg.toml" || { rm -rf "$tmp"; echo "   备份失败：读不到状态或配置文件"; return 1; }
  {
    echo "created=$(date '+%F %T')"
    echo "version=$VERSION"
    echo "port=$PORT"
    echo "domain=$DOMAIN"
    echo "init=$INIT"
  } > "$tmp/manifest.txt"
  mkdir -p "$(dirname "$out")" || { rm -rf "$tmp"; return 1; }
  if tar -czf "$out.tmp" -C "$tmp" state.env mtg.toml manifest.txt 2>/dev/null; then
    chmod 600 "$out.tmp" && mv -f "$out.tmp" "$out"
    rm -rf "$tmp"
    printf '   %s✔ 备份完成: %s（%s）%s\n' "$G" "$out" "$(du -h "$out" 2>/dev/null | awk '{print $1}')" "$N"
    printf '   %s! 备份含 secret，等同代理密码：妥善保管，不要发给别人或传到公开网盘%s\n' "$Y" "$N"
    echo "   换机恢复: 先在新机器运行安装脚本 --restore 该文件，或装好后 tg restore 该文件"
    return 0
  fi
  rm -rf "$tmp" "$out.tmp"
  echo "   备份失败"
  return 1
}

state_get_file() { # state_get_file KEY FILE
  sed -n "s/^$1=//p" "$2" 2>/dev/null | head -1 | sed "s/^'//; s/'\$//; s/^\"//; s/\"\$//"
}

restore_mtg() { # restore_mtg 备份文件
  local file="${1:-}"
  [ -n "$file" ] && [ -f "$file" ] || { echo "   用法: tg restore <备份文件>"; return 1; }
  local tmp entry
  tmp="$(mktemp -d)" || return 1
  if ! tar -tzf "$file" > "$tmp/entries" 2>/dev/null; then
    rm -rf "$tmp"; echo "   不是有效的 tar.gz 备份文件"; return 1
  fi
  while IFS= read -r entry; do
    case "$entry" in
      state.env|mtg.toml|manifest.txt|./state.env|./mtg.toml|./manifest.txt) ;;
      *) rm -rf "$tmp"; echo "   备份包含意外条目，已拒绝: $entry"; return 1 ;;
    esac
  done < "$tmp/entries"
  tar -xzf "$file" -C "$tmp" 2>/dev/null || { rm -rf "$tmp"; echo "   备份解压失败"; return 1; }
  [ -f "$tmp/state.env" ] || { rm -rf "$tmp"; echo "   备份里没有 state.env，不是 tg backup 生成的备份"; return 1; }

  local r_port r_domain r_secret r_version
  r_port="$(state_get_file PORT "$tmp/state.env")"
  r_domain="$(printf '%s' "$(state_get_file DOMAIN "$tmp/state.env")" | tr '[:upper:]' '[:lower:]')"
  r_secret="$(state_get_file SECRET "$tmp/state.env")"
  r_version="$(state_get_file VERSION "$tmp/state.env")"
  if ! valid_port "$r_port" || ! valid_domain "$r_domain" \
     || ! printf '%s' "$r_secret" | grep -qE '^ee[0-9a-f]{32,}$'; then
    rm -rf "$tmp"; echo "   备份内容不完整（端口/域名/secret 不合法），已中止"; return 1
  fi
  echo "   将恢复: 端口 $r_port，域名 $r_domain，版本 ${r_version:-未知}，secret 沿用备份（链接不变，服务器 IP 以本机为准）"
  if [ "${TG_YES:-0}" != 1 ]; then
    printf '   确认覆盖当前配置? (yes/no): '
    local yn=""; read -r yn < /dev/tty 2>/dev/null || read -r yn || true
    yn="$(strip_ws "$yn")"
    [ "$yn" = "yes" ] || { rm -rf "$tmp"; echo "   已取消"; return 0; }
  fi

  # 先把备份版本的二进制准备好，失败就不动现有配置
  local new_mg="$MG_BIN"
  if printf '%s' "$r_version" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    if download_version "$r_version"; then new_mg="$DL_MG_BIN"
    else rm -rf "$tmp"; echo "   备份版本 $r_version 二进制下载失败，已中止（现有配置未动）"; return 1; fi
  fi

  # 恢复前先留一份当前配置，失败可退回
  local stamp pre_state pre_conf
  stamp="$(date +%Y%m%d%H%M%S)"
  pre_state="${STATE}.pre-restore.$stamp"; pre_conf="${CONF}.pre-restore.$stamp"
  cp "$STATE" "$pre_state" 2>/dev/null || true
  cp "$CONF" "$pre_conf" 2>/dev/null || true
  chmod 600 "$pre_state" 2>/dev/null || true

  local old_version="$VERSION" old_mg="$MG_BIN" v
  PORT="$((10#$r_port))"; DOMAIN="$r_domain"; SECRET="$r_secret"
  [ -n "$r_version" ] && VERSION="$r_version"
  v="$(state_get_file CONCURRENCY "$tmp/state.env")"; valid_conc "$v" && CONCURRENCY="$((10#$v))"
  v="$(state_get_file BLOCKLIST "$tmp/state.env")"; [ "$v" = "n" ] && BLOCKLIST=n || BLOCKLIST=y
  v="$(state_get_file DOPPELGANGER "$tmp/state.env")"; [ "$v" = "n" ] && DOPPELGANGER=n || DOPPELGANGER=y
  v="$(state_get_file BIND_ADDR "$tmp/state.env")"
  case "$v" in "0.0.0.0"|"[::]") BIND_ADDR="$v" ;; esac
  v="$(state_get_file PREFER_IP "$tmp/state.env")"
  case "$v" in prefer-ipv4|prefer-ipv6|only-ipv4|only-ipv6) PREFER_IP="$v" ;; esac
  v="$(state_get_file STATS_PORT "$tmp/state.env")"
  if valid_port "$v" && [ "$((10#$v))" != "$PORT" ]; then STATS_PORT="$((10#$v))"; fi
  [ "$STATS_PORT" = "$PORT" ] && STATS_PORT=$((PORT + 1))
  # 公网 IP 不沿用备份（可能是旧机器的），清空后由 links 重新探测
  PUBLIC_IP=""; IPV6=""
  PREV_VERSION="$old_version"; PREV_MG_BIN="$old_mg"
  MG_BIN="$new_mg"
  rm -rf "$tmp"

  switch_binary "$MG_BIN"
  gen_config; save_state; open_firewall
  if restart_svc; then
    printf '   %s✔ 恢复完成（恢复前配置留在 %s）%s\n' "$G" "$pre_state" "$N"
    links
    return 0
  fi
  echo "   恢复后未确认监听，退回恢复前配置..."
  [ -f "$pre_state" ] && cp "$pre_state" "$STATE" && chmod 600 "$STATE"
  [ -f "$pre_conf" ] && cp "$pre_conf" "$CONF"
  switch_binary "$old_mg"
  svc restart >/dev/null 2>&1 || true
  printf '   %s✘ 已退回恢复前配置，运行 tg diagnose 排查%s\n' "$R" "$N"
  return 1
}

human_bytes() {
  awk -v b="${1:-0}" 'BEGIN{
    split("B KiB MiB GiB TiB", u, " "); i=1;
    while (b >= 1024 && i < 5) { b/=1024; i++ }
    if (i==1) printf "%d %s", b, u[i]; else printf "%.2f %s", b, u[i]
  }'
}

metric_sum() { # metric_sum 文件 指标名 [标签子串]
  if [ -n "${3:-}" ]; then
    grep -F "$3" "$1" 2>/dev/null | awk -v m="$2" '$1 ~ "^"m"(\\{|$)" {s+=$NF} END{printf "%.0f", s}'
  else
    awk -v m="$2" '$1 ~ "^"m"(\\{|$)" {s+=$NF} END{printf "%.0f", s}' "$1" 2>/dev/null
  fi
}

stats() {
  echo
  printf '   %sMTG 统计%s\n' "$B" "$N"
  printf '   %s────────────────────────────────────%s\n' "$D" "$N"
  status_line
  local tmp; tmp="$(mktemp)"
  if curl -fsS --max-time 3 "http://127.0.0.1:${STATS_PORT}/" -o "$tmp" 2>/dev/null \
     && grep -q '^mtg_' "$tmp"; then
    local client telegram fronting to_client from_client blocked replay limited iplist
    client="$(metric_sum "$tmp" mtg_client_connections)"
    telegram="$(metric_sum "$tmp" mtg_telegram_connections)"
    fronting="$(metric_sum "$tmp" mtg_domain_fronting_connections)"
    to_client="$(metric_sum "$tmp" mtg_telegram_traffic 'direction="to_client"')"
    from_client="$(metric_sum "$tmp" mtg_telegram_traffic 'direction="from_client"')"
    blocked="$(metric_sum "$tmp" mtg_ip_blocklisted)"
    replay="$(metric_sum "$tmp" mtg_replay_attacks)"
    limited="$(metric_sum "$tmp" mtg_concurrency_limited)"
    iplist="$(metric_sum "$tmp" mtg_iplist_size)"
    printf '   当前客户端连接   %s\n' "${client:-0}"
    printf '   当前上游连接     %s（到 Telegram DC）\n' "${telegram:-0}"
    printf '   当前伪装连接     %s（域名前置）\n' "${fronting:-0}"
    printf '   流量（本次启动累计） 下载 %s / 上传 %s / 合计 %s\n' \
      "$(human_bytes "${to_client:-0}")" "$(human_bytes "${from_client:-0}")" \
      "$(human_bytes "$(( ${to_client:-0} + ${from_client:-0} ))")"
    printf '   黑名单拦截 %s 次   重放拦截 %s 次   并发超限拒绝 %s 次   黑名单条目 %s\n' \
      "${blocked:-0}" "${replay:-0}" "${limited:-0}" "${iplist:-0}"
  else
    printf '   %s! 统计端点 127.0.0.1:%s 无响应（服务未运行，或旧配置未启用统计：重跑安装脚本或 tg restart）%s\n' "$Y" "$STATS_PORT" "$N"
    if command -v ss >/dev/null 2>&1; then
      local est
      est="$(ss -tn state established 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$" {c++} END{print c+0}')"
      printf '   当前已建立连接（ss 估算） %s\n' "$est"
    fi
  fi
  rm -f "$tmp"
  local pid
  pid="$(pgrep -f "mtg run" 2>/dev/null | head -1 || true)"
  if [ -n "$pid" ]; then
    printf '   进程 PID %s   已运行 %s   CPU %s%%   内存 %s\n' "$pid" \
      "$(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ')" \
      "$(ps -o %cpu= -p "$pid" 2>/dev/null | tr -d ' ')" \
      "$(human_bytes "$(( $(ps -o rss= -p "$pid" 2>/dev/null | tr -d ' ') * 1024 ))")"
  fi
  if [ "$INIT" = systemd ]; then
    printf '   服务启动于 %s   累计自动重启 %s 次\n' \
      "$(systemctl show mtg -p ActiveEnterTimestamp --value 2>/dev/null || echo 未知)" \
      "$(systemctl show mtg -p NRestarts --value 2>/dev/null || echo '?')"
  fi
  echo "   提示: 流量与拦截计数在服务重启后清零；统计端点只绑本机，不对外暴露。"
}

diagnose() {
  echo
  printf '   %sMTG 诊断%s\n' "$B" "$N"
  printf '   %s────────────────────────────────────%s\n' "$D" "$N"
  status_line
  printf '   版本 %s   绑定 %s:%s   上游偏好 %s   init %s\n' "$VERSION" "$BIND_ADDR" "$PORT" "$PREFER_IP" "$INIT"
  printf '   内存 %s   磁盘 %s\n' \
    "$(free -h 2>/dev/null | awk '/^Mem:/{print $3" / "$2}')" \
    "$(df -h / 2>/dev/null | awk 'NR==2{print $3" / "$2" ("$5")"}')"
  printf '   当前时间 %s\n' "$(date '+%F %T %Z')"
  if command -v timedatectl >/dev/null 2>&1; then
    printf '   NTP 同步: %s\n' "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo 未知)"
  fi
  echo
  printf '   %s服务状态%s\n' "$B" "$N"
  case "$INIT" in
    systemd)
      systemctl status mtg --no-pager -l 2>/dev/null | head -15 | sed 's/^/   /' || true
      local wd; wd="$(systemctl is-active mtg-watchdog.timer 2>/dev/null || true)"
      printf '   看护定时器: %s\n' "${wd:-未启用}"
      printf '   近 7 天重启次数(NRestarts): %s\n' "$(systemctl show mtg -p NRestarts --value 2>/dev/null || echo '?')"
      ;;
    openrc)
      rc-service mtg status 2>&1 | sed 's/^/   /' || true
      [ -f /etc/periodic/5min/mtg-watchdog ] && echo "   看护: 已启用（5 分钟自检）" || echo "   看护: 未启用"
      ;;
    *) echo "   无 init 系统" ;;
  esac
  echo
  printf '   %s端口监听%s\n' "$B" "$N"
  if command -v ss >/dev/null 2>&1; then
    ss -lntp 2>/dev/null | grep -E "[:.]${PORT}[[:space:]]" | sed 's/^/   /' || echo "   端口 $PORT 无监听！"
  else
    echo "   无 ss 命令，无法检查"
  fi
  echo
  printf '   %sOOM 检查（近 7 天内核日志）%s\n' "$B" "$N"
  local oom=""
  if command -v journalctl >/dev/null 2>&1; then
    oom="$(journalctl -k --since '-7 days' --no-pager 2>/dev/null | grep -iE 'oom-kill|killed process|out of memory' | tail -5 || true)"
  fi
  [ -z "$oom" ] && oom="$(dmesg 2>/dev/null | grep -iE 'oom-kill|killed process|out of memory' | tail -5 || true)"
  if [ -n "$oom" ]; then printf '%s\n' "$oom" | sed 's/^/   /'
  else echo "   未发现 OOM 记录"; fi
  echo
  printf '   %s被黑名单拦截的连接（日志中 blacklisted 条数）%s\n' "$B" "$N"
  local cnt=0
  case "$INIT" in
    systemd) cnt="$(journalctl -u mtg --since '-1 day' --no-pager 2>/dev/null | grep -c blacklisted || true)" ;;
    openrc)  cnt="$(grep -c blacklisted /var/log/mtg.log 2>/dev/null || true)" ;;
  esac
  echo "   ${cnt:-0} 条（很多说明有扫描器，或客户端 IP 被黑名单误伤）"
  echo
  printf '   %s最近日志（50 行）%s\n' "$B" "$N"
  show_logs 50 | sed 's/^/   /'
  if [ -f /var/log/mtg-watchdog.log ]; then
    echo
    printf '   %s看护记录（最近 10 条）%s\n' "$B" "$N"
    tail -n 10 /var/log/mtg-watchdog.log | sed 's/^/   /'
  fi
  echo
  printf '   %s提示:%s 服务反复重启看日志里的报错；时钟未同步先修 NTP；\n' "$Y" "$N"
  echo "   出现 OOM 就降并发（tg concurrency 512）或加内存/swap；"
  echo "   运行 tg doctor 可做上游 DC 与伪装域名连通性体检。"
}

doctor() {
  echo "   正在体检（检查时钟偏差、上游 DC、伪装域名连通性，约需数秒到一分钟）..."
  if command -v timeout >/dev/null 2>&1; then
    timeout 90 "$BIN" doctor "$CONF" || echo "   doctor 未通过或超时（旧版本 mtg 可能不支持 doctor，重跑安装脚本升级）"
  else
    "$BIN" doctor "$CONF" || echo "   doctor 未通过（旧版本 mtg 可能不支持 doctor）"
  fi
}

set_port() {
  local v; v="$(strip_ws "$1")"
  valid_port "$v" || { echo "   端口必须是 1-65535 的整数"; return 1; }
  PORT="$((10#$v))"
  gen_config; save_state; open_firewall; restart_svc; links
}

set_domain() {
  local v; v="$(printf '%s' "$(strip_ws "$1")" | tr '[:upper:]' '[:lower:]')"
  valid_domain "$v" || { echo "   域名格式不正确: $v"; return 1; }
  if [ "$v" = "$DOMAIN" ]; then echo "   域名未变化"; return 0; fi
  DOMAIN="$v"
  SECRET="$("$BIN" generate-secret --hex "$DOMAIN")" || { echo "   生成 secret 失败"; return 1; }
  gen_config; save_state; restart_svc
  printf '   %s! secret 已重新生成，旧链接失效，请用新链接%s\n' "$Y" "$N"
  links
}

set_concurrency() {
  local v; v="$(strip_ws "$1")"
  valid_conc "$v" || { echo "   并发数必须是 1-65535 的整数"; return 1; }
  CONCURRENCY="$((10#$v))"
  gen_config; save_state; restart_svc
}

do_uninstall_panel() {
  printf '   确认卸载? (yes/no): '
  local yn=""; read -r yn < /dev/tty 2>/dev/null || read -r yn || true
  yn="$(strip_ws "$yn")"
  [ "$yn" = "yes" ] || { echo "   已取消"; return 0; }
  case "$INIT" in
    systemd)
      systemctl disable --now mtg-watchdog.timer >/dev/null 2>&1 || true
      systemctl disable --now mtg >/dev/null 2>&1 || true
      rm -f /etc/systemd/system/mtg.service /etc/systemd/system/mtg-watchdog.service /etc/systemd/system/mtg-watchdog.timer
      systemctl daemon-reload >/dev/null 2>&1 || true
      ;;
    openrc)
      rc-service mtg stop >/dev/null 2>&1 || true
      rc-update del mtg default >/dev/null 2>&1 || true
      rm -f /etc/init.d/mtg
      ;;
  esac
  rm -f /etc/periodic/5min/mtg-watchdog /etc/logrotate.d/mtg
  local install_dir; install_dir="$(dirname "$STATE")"
  case "$install_dir" in ""|"/"|"/opt"|"/etc"|"/usr"|"/home"|"/root") echo "   路径异常，拒绝删除: $install_dir"; return 1;; esac
  rm -rf "$install_dir" "$CONF" "$0"
  echo "   已卸载（保留 mtg 用户与 BBR 配置）"
  exit 0
}

pause() { printf '\n   回车继续...'; read -r _ < /dev/tty 2>/dev/null || true; }

menu() {
  while true; do
    clear 2>/dev/null || true
    printf '\n   %sMTG 管理面板%s\n' "$B" "$N"
    menu_hr
    status_line
    menu_hr
    if [ "$(term_width)" -ge 58 ]; then
      printf '   1) 代理链接 / 二维码      7) 查看日志\n'
      printf '   2) 修改监听端口           8) 统计（连接/流量）\n'
      printf '   3) 修改伪装域名           9) 诊断（自动停止排查）\n'
      printf '   4) 修改并发数            10) 体检 doctor\n'
      printf '   5) 重启服务              11) 更新 mtg\n'
      printf '   6) 启动 / 停止           12) 备份 / 恢复\n'
      printf '                            13) 卸载\n'
    else
      printf '   1) 代理链接 / 二维码\n   2) 修改监听端口\n   3) 修改伪装域名\n'
      printf '   4) 修改并发数\n   5) 重启服务\n   6) 启动 / 停止\n'
      printf '   7) 查看日志\n   8) 统计（连接/流量）\n   9) 诊断（自动停止排查）\n'
      printf '   10) 体检 doctor\n   11) 更新 mtg\n   12) 备份 / 恢复\n   13) 卸载\n'
    fi
    printf '   0) 退出\n'
    printf '   %s────────────────────────────────────%s\n' "$D" "$N"
    printf '   选择: '
    local c="" v="" op=""
    read -r c < /dev/tty 2>/dev/null || read -r c || true
    c="$(strip_ws "$c")"
    case "$c" in
      1) links; pause ;;
      2) printf '   新端口 [%s]: ' "$PORT"; read -r v < /dev/tty 2>/dev/null || read -r v || true
         v="$(strip_ws "${v:-}")"; [ -n "$v" ] && set_port "$v"
         pause ;;
      3) printf '   新伪装域名 [%s]（改域名会换 secret、旧链接失效）: ' "$DOMAIN"
         read -r v < /dev/tty 2>/dev/null || read -r v || true
         v="$(strip_ws "${v:-}")"; [ -n "$v" ] && set_domain "$v"
         pause ;;
      4) printf '   新并发数 [%s]: ' "$CONCURRENCY"; read -r v < /dev/tty 2>/dev/null || read -r v || true
         v="$(strip_ws "${v:-}")"; [ -n "$v" ] && set_concurrency "$v"
         pause ;;
      5) restart_svc; pause ;;
      6) printf '   1) 启动  2) 停止 : '; read -r op < /dev/tty 2>/dev/null || read -r op || true
         op="$(strip_ws "$op")"
         case "$op" in 1) start_svc;; 2) stop_svc;; esac
         pause ;;
      7) case "$INIT" in
           systemd) journalctl -u mtg -n 80 -f --no-pager ;;
           openrc)  tail -n 80 -f /var/log/mtg.log ;;
           *) echo "   无服务日志" ;;
         esac ;;
      8) stats; pause ;;
      9) diagnose; pause ;;
      10) doctor; pause ;;
      11) update_mtg; pause ;;
      12) printf '   1) 备份  2) 恢复 : '; read -r op < /dev/tty 2>/dev/null || read -r op || true
          op="$(strip_ws "$op")"
          case "$op" in
            1) backup_mtg ;;
            2) printf '   备份文件路径: '; read -r v < /dev/tty 2>/dev/null || read -r v || true
               v="$(strip_ws "${v:-}")"
               if [ -n "$v" ]; then restore_mtg "$v" && exec "$0"; fi ;;
          esac
          pause ;;
      13) do_uninstall_panel ;;
      0|"") exit 0 ;;
    esac
  done
}

case "${1:-}" in
  status)  status_line ;;
  link)    links ;;
  start)   start_svc ;;
  stop)    stop_svc ;;
  restart) restart_svc ;;
  port)    set_port "${2:?用法: tg port 443}" ;;
  domain)  set_domain "${2:?用法: tg domain www.bing.com}" ;;
  concurrency) set_concurrency "${2:?用法: tg concurrency 1024}" ;;
  log)     show_logs 100 ;;
  stats)   stats ;;
  update)  update_mtg "${2:-}" ;;
  rollback) rollback_mtg ;;
  backup)  backup_mtg "${2:-}" ;;
  restore) restore_mtg "${2:-}" ;;
  diagnose) diagnose ;;
  doctor)  doctor ;;
  uninstall) do_uninstall_panel ;;
  "")      menu ;;
  *)       echo "用法: tg [status|link|start|stop|restart|port N|domain HOST|concurrency N|log|stats|update [版本]|rollback|backup [路径]|restore 文件|diagnose|doctor|uninstall]" ;;
esac
EOS
  } > "$1"
  chmod +x "$1"
}

# ---------------------------------------------------------------- 执行安装
SERVICE_STARTED=0
if [ "$DRY" = 1 ]; then
  warn "dry-run：只生成配置、状态、面板与服务文件预览，不注册服务、不启动"
  PREVIEW="$INSTALL_DIR/preview"
  mkdir -p "$PREVIEW"
  install_tg_cli "$INSTALL_DIR/tg.dryrun"
  install_watchdog_script "$PREVIEW/mtg-watchdog.sh"
  # 预览 systemd unit（与正式安装内容一致，仅写到 preview 目录）
  protect_home="true"
  case "$BIN:$CONF" in /home/*|/root/*|*:/home/*|*:/root/*) protect_home="read-only" ;; esac
  cat > "$PREVIEW/mtg.service" <<EOF
[Unit]
Description=MTProto Proxy (mtg)
Documentation=https://github.com/9seconds/mtg
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=mtg
Group=mtg
ExecStart=${BIN} run ${CONF}
Restart=always
RestartSec=5
LimitNOFILE=65536
OOMScoreAdjust=-500
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=${protect_home}
ProtectHostname=true
ProtectClock=true
RestrictSUIDSGID=true
LockPersonality=true
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
  info "预览文件: $PREVIEW/（mtg.service、mtg-watchdog.sh）"
else
  case "$INIT" in
    systemd)
      install_systemd
      SERVICE_STARTED=1
      ;;
    openrc)
      install_openrc
      install_watchdog_openrc
      SERVICE_STARTED=1
      ;;
    none)
      warn "未检测到 systemd/OpenRC（多半是容器环境）：配置已生成但服务未启动"
      warn "手动运行: $BIN run $CONF（需自行保活，如用容器 restart 策略）"
      ;;
  esac
  open_firewall
  enable_bbr
  install_tg_cli "$TG_CLI"
  ok "管理面板: $TG_CLI（输入 tg 打开）"

  if [ "$SERVICE_STARTED" = 1 ]; then
    if verify_running "$PORT"; then
      ok "已实测：服务运行中，端口 $PORT 监听正常"
    else
      dump_service_logs
      die "服务未成功监听端口 $PORT（配置与面板已保留，运行 tg diagnose 排查后 tg restart）"
    fi
  fi
fi

# ---------------------------------------------------------------- 结果
TG_URL=""; TME_URL=""
if [ -x "$BIN" ] && [ -f "$CONF" ] && [ -n "$PUBLIC_IP" ]; then
  OUT="$("$BIN" access "$CONF" -i "$PUBLIC_IP" -p "$PORT" 2>/dev/null || true)"
  TG_URL="$(printf '%s' "$OUT" | grep -o '"tg_url": "[^"]*"' | head -1 | sed 's/.*: "//; s/"$//')"
  TME_URL="$(printf '%s' "$OUT" | grep -o '"tme_url": "[^"]*"' | head -1 | sed 's/.*: "//; s/"$//')"
fi

echo
printf '   %s╭──────────────────────────────────────────────────%s\n' "$G" "$NC"
if [ "$DRY" = 1 ]; then
  printf '   %s│%s  %sdry-run 完成 · 配置已生成（服务未启动）%s\n' "$G" "$NC" "$BOLD" "$NC"
elif [ "$SERVICE_STARTED" = 1 ]; then
  printf '   %s│%s  %s部署完成 · mtg 已就绪并实测监听%s\n' "$G" "$NC" "$BOLD" "$NC"
else
  printf '   %s│%s  %s配置已生成 · 服务未启动（无 init 系统）%s\n' "$Y" "$NC" "$BOLD" "$NC"
fi
printf '   %s├──────────────────────────────────────────────────%s\n' "$G" "$NC"
printf '   %s│%s  服务器    %s\n' "$G" "$NC" "${PUBLIC_IP:-未探测到}"
printf '   %s│%s  端口      %s（绑定 %s）\n' "$G" "$NC" "$PORT" "$BIND_ADDR"
printf '   %s│%s  伪装域名  %s\n' "$G" "$NC" "$DOMAIN"
printf '   %s│%s  配置文件  %s\n' "$G" "$NC" "$CONF"
printf '   %s╰──────────────────────────────────────────────────%s\n' "$G" "$NC"

if [ -n "$TG_URL" ]; then
  echo
  printf '   %s代理链接%s\n' "$BOLD" "$NC"
  printf '   %s\n' "$TG_URL"
  echo
  printf '   %s网页链接%s\n' "$BOLD" "$NC"
  printf '   %s\n' "$TME_URL"
  echo
  printf '   %s分享给朋友（复制后直接在 Telegram 里发送即可）%s\n' "$DIM" "$NC"
  printf '   我的 Telegram 代理：%s\n' "$TME_URL"
  if command -v qrencode >/dev/null 2>&1; then
    echo
    qrencode -t ANSIUTF8 "$TG_URL" 2>/dev/null | sed 's/^/   /'
  else
    # 不再用在线二维码服务：那会把含 secret 的链接发给第三方网站
    warn "未安装 qrencode，不显示二维码（链接含 secret，不要用在线二维码网站生成）"
  fi
elif [ -z "$PUBLIC_IP" ]; then
  warn "公网 IP 未探测到，链接未生成；确认 IP 后运行: $BIN access $CONF -i <公网IP> -p $PORT"
else
  warn "链接生成失败，请手动执行: $BIN access $CONF -i $PUBLIC_IP -p $PORT"
fi

echo
hr
printf '   管理面板：输入 %stg%s 查看状态 / 改端口 / 改域名 / 取链接 / 日志 / 卸载\n' "$BOLD" "$NC"
printf '   自动停止排查：%stg diagnose%s（看重启次数、OOM、时钟、看护记录）\n' "$BOLD" "$NC"
printf '   统计/更新/备份：%stg stats%s / %stg update%s / %stg backup%s（换机恢复: 安装脚本 --restore 备份文件）\n' "$BOLD" "$NC" "$BOLD" "$NC" "$BOLD" "$NC"
printf '   上游体检：%stg doctor%s；手动停服请用 %stg stop%s（看护不会拉起）\n' "$BOLD" "$NC" "$BOLD" "$NC"
printf '   请确认云厂商安全组已放行 TCP %s；安装日志：%s\n' "$PORT" "$LOG_FILE"
hr
echo

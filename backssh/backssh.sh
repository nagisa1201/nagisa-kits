#!/usr/bin/env bash
# A standalone OpenSSH reverse-forwarding helper for Linux. No root required.
set -uo pipefail
umask 077

# ==================== 可直接编辑的默认配置 ====================
# 优先级：命令行参数 > 本配置区 > SSH 自身配置（对应值留空时）。
# 已填入你当前使用的连接；换服务器时修改这里，或用命令行覆盖。
PROFILE="server"                 # 隧道名称；status / stop / logs 默认使用此名称
SSH_HOST="10.3.8.30"              # 服务器地址或 ~/.ssh/config 中的 Host 别名
SSH_USER="tianlinfei"             # 留空则按 SSH 原有配置选择用户
SSH_PORT="22"                    # 留空则按 SSH 原有配置选择端口
SSH_IDENTITY=""                  # 可填 "$HOME/.ssh/id_ed25519"；不要写密码
SSH_JUMP=""                      # 可填 "user@jump-host:22"

LOCAL_HOST="127.0.0.1"           # 本机代理地址
LOCAL_PORT="7897"                # 本机 HTTP/Mixed/SOCKS 服务端口
REMOTE_BIND="127.0.0.1"          # 远端只监听回环地址
REMOTE_PORT="7897"              # 服务器上的代理入口端口

BACKGROUND=false                 # false 前台；true 后台（需非交互 SSH 认证）
RETRY_DELAY=5                    # 首次断线重试间隔，秒
MAX_RETRY_DELAY=60               # 最大重试间隔，秒
# ============================================================

usage() {
    cat <<'HELP'
用法：
  ./backssh.sh                         使用文件顶部配置启动
  ./backssh.sh start                   同上
  ./backssh.sh start --host HOST --local-port PORT --remote-port PORT [选项]
  ./backssh.sh status [--name NAME]
  ./backssh.sh stop   [--name NAME]
  ./backssh.sh logs   [--name NAME]

此脚本在有代理/外网的本机运行，不是在远端服务器运行。
可以直接修改文件顶部配置，也可以传参；命令行参数覆盖文件中的同名配置。
前台运行可以输入 SSH 密码；Ctrl+C 只关闭本工具的隧道。

连接参数：
  --host HOST           SSH 主机地址，或 ~/.ssh/config 中的 Host 别名
  --user USER           覆盖文件中的 SSH 用户名
  --ssh-port PORT       覆盖文件中的 SSH 服务端口
  --local-host HOST     覆盖本机目标服务地址
  --local-port PORT     覆盖本机代理或其他 TCP 服务端口
  --remote-bind ADDR    覆盖远端监听地址
  --remote-port PORT    覆盖远端转发入口端口
  --identity FILE       覆盖 SSH 私钥路径
  --jump HOST           跳板机，例如 user@bastion:22；也可在 SSH 配置中设置

运行参数：
  --name NAME           覆盖文件中的隧道名称；不同名称可管理不同隧道
  --background          后台运行。要求 SSH 密钥/agent 等非交互认证可用
  --foreground          前台运行，可覆盖文件中的 BACKGROUND=true
  --retry-delay SEC     覆盖断线后首次重试间隔
  --max-retry-delay SEC 覆盖重试间隔上限
  --dry-run             只显示最终配置，不建隧道、不写运行状态
  --help                显示帮助

示例（请替换占位值）：
  ./backssh.sh start --name proxy --host SERVER --user USER \
    --local-port LOCAL_PROXY_PORT --remote-port REMOTE_LISTEN_PORT
  ./backssh.sh status --name proxy
  ./backssh.sh stop --name proxy

SSH 保活使用 30 秒间隔、连续 3 次无响应后断开并重试。
认证失败、主机密钥不匹配或远端端口无法绑定时停止，不无限重试。
密码登录断线后可能需要再次输入密码；后台重连需要免交互认证。
本机睡眠、断网或代理故障期间无法提供服务；SSH 通不等于代理出口通。
服务器程序仍需自行配置代理。本工具不修改 Git、Docker、服务器配置，
不写入密码，也不会停止其他 SSH 会话。SSH 服务必须允许反向端口转发。
远端绑定非回环地址还受服务器 GatewayPorts 设置约束。
运行状态和日志位于 XDG_RUNTIME_DIR（无此变量时使用 /tmp），不放在项目或 .cache。
HELP
}

die() { printf 'backssh: %s\n' "$*" >&2; exit 1; }
need_value() { [[ $# -ge 2 && -n "$2" ]] || die "$1 缺少参数值"; }
valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
valid_seconds() { [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1)); }
valid_address() {
    local value=$1
    if [[ ${value:0:1} == '[' && ${value: -1} == ']' ]]; then
        value=${value:1:${#value}-2}
    fi
    [[ -n $value && $value != -* && $value =~ ^[a-zA-Z0-9_.:%-]+$ ]]
}

ACTION=start
if (($#)) && [[ $1 != -* ]]; then ACTION=$1; shift; fi
RAW_ARGS=("$@")
DRY_RUN=false
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --host) need_value "$@"; SSH_HOST=$2; shift 2 ;;
        --user) need_value "$@"; SSH_USER=$2; shift 2 ;;
        --ssh-port) need_value "$@"; SSH_PORT=$2; shift 2 ;;
        --local-host) need_value "$@"; LOCAL_HOST=$2; shift 2 ;;
        --local-port) need_value "$@"; LOCAL_PORT=$2; shift 2 ;;
        --remote-bind) need_value "$@"; REMOTE_BIND=$2; shift 2 ;;
        --remote-port) need_value "$@"; REMOTE_PORT=$2; shift 2 ;;
        --identity) need_value "$@"; SSH_IDENTITY=$2; shift 2 ;;
        --jump) need_value "$@"; SSH_JUMP=$2; shift 2 ;;
        --name) need_value "$@"; PROFILE=$2; shift 2 ;;
        --background) BACKGROUND=true; shift ;;
        --foreground) BACKGROUND=false; shift ;;
        --dry-run) DRY_RUN=true; shift ;;
        --retry-delay) need_value "$@"; RETRY_DELAY=$2; shift 2 ;;
        --max-retry-delay) need_value "$@"; MAX_RETRY_DELAY=$2; shift 2 ;;
        *) die "未知参数：$1；用 --help 查看用法" ;;
    esac
done
case "$ACTION" in start|_run|stop|status|logs) ;; *) die "未知操作：$ACTION" ;; esac
case "$BACKGROUND" in true|false) ;; *) die 'BACKGROUND 必须是 true 或 false' ;; esac
[[ $PROFILE =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,23}$ ]] || die '名称限 1–24 个字母、数字、下划线或连字符'
for program in ssh flock awk readlink; do command -v "$program" >/dev/null || die "缺少命令：$program"; done

if [[ $ACTION == start || $ACTION == _run ]]; then
    [[ -n $SSH_HOST && $SSH_HOST != -* && $SSH_HOST != *[[:space:]]* ]] || die '请指定有效 --host'
    [[ $SSH_USER != *[[:space:]]* ]] || die '用户名不能包含空白字符'
    valid_port "$LOCAL_PORT" || die '--local-port 必须为 1–65535'
    valid_port "$REMOTE_PORT" || die '--remote-port 必须为 1–65535'
    [[ -z $SSH_PORT ]] || valid_port "$SSH_PORT" || die '--ssh-port 必须为 1–65535'
    valid_seconds "$RETRY_DELAY" && valid_seconds "$MAX_RETRY_DELAY" || die '重试间隔必须为正整数'
    RETRY_DELAY=$((10#$RETRY_DELAY)); MAX_RETRY_DELAY=$((10#$MAX_RETRY_DELAY))
    ((MAX_RETRY_DELAY >= RETRY_DELAY)) || die '最大重试间隔不能小于首次间隔'
    [[ -z $SSH_IDENTITY || -r $SSH_IDENTITY ]] || die '无法读取指定私钥'
    valid_address "$LOCAL_HOST" && valid_address "$REMOTE_BIND" || die '目标地址或监听地址不合法'
fi

if [[ $DRY_RUN == true ]]; then
    [[ $ACTION == start || $ACTION == _run ]] || die '--dry-run 仅用于预览启动配置'
    printf '%s\n' '最终配置（命令行已覆盖文件默认值；未启动连接）：'
    printf 'PROFILE=%s\nSSH_HOST=%s\nSSH_USER=%s\nSSH_PORT=%s\n' \
        "$PROFILE" "$SSH_HOST" "${SSH_USER:-使用 SSH 配置}" "${SSH_PORT:-使用 SSH 配置}"
    printf 'SSH_IDENTITY=%s\nSSH_JUMP=%s\n' "${SSH_IDENTITY:-使用 SSH 配置}" "${SSH_JUMP:-使用 SSH 配置}"
    printf 'LOCAL_HOST=%s\nLOCAL_PORT=%s\nREMOTE_BIND=%s\nREMOTE_PORT=%s\n' \
        "$LOCAL_HOST" "$LOCAL_PORT" "$REMOTE_BIND" "$REMOTE_PORT"
    printf 'BACKGROUND=%s\nRETRY_DELAY=%s\nMAX_RETRY_DELAY=%s\n' \
        "$BACKGROUND" "$RETRY_DELAY" "$MAX_RETRY_DELAY"
    exit 0
fi

STATE_BASE="${XDG_RUNTIME_DIR:-/tmp}/backssh-$(id -u)"
STATE="$STATE_BASE/$PROFILE"
for directory in "$STATE_BASE" "$STATE"; do
    [[ ! -L $directory ]] || die "状态路径不能是符号链接：$directory"
    if [[ -e $directory ]]; then
        [[ -d $directory && -O $directory ]] || die "状态目录不属于当前用户：$directory"
    else
        mkdir -p -m 700 -- "$directory" || die '无法创建状态目录'
    fi
    [[ ! -L $directory && -d $directory && -O $directory ]] || die '状态目录检查失败'
    chmod 700 -- "$directory" || die '无法限制状态目录权限'
done
SOCKET="$STATE/ctl"
PIDFILE="$STATE/pid"
INFOFILE="$STATE/info"
LOGFILE="$STATE/background.log"
ERRFILE="$STATE/last-ssh.log"
[[ ${#SOCKET} -lt 100 ]] || die '状态目录路径过长，无法创建 SSH 控制套接字'

# Check Linux process start time as well as PID, so a recycled PID is not killed.
supervisor_alive() {
    local actual
    SUPERVISOR_PID='' SUPERVISOR_START=''
    [[ -f $PIDFILE ]] || return 1
    read -r SUPERVISOR_PID SUPERVISOR_START < "$PIDFILE" || return 1
    [[ $SUPERVISOR_PID =~ ^[0-9]+$ && $SUPERVISOR_START =~ ^[0-9]+$ ]] || return 1
    actual=$(awk '{print $22}' "/proc/$SUPERVISOR_PID/stat" 2>/dev/null) || return 1
    [[ $actual == "$SUPERVISOR_START" ]] && kill -0 "$SUPERVISOR_PID" 2>/dev/null
}
control_check() {
    local saved_host
    [[ -f $INFOFILE && -e $SOCKET ]] || return 1
    IFS= read -r saved_host < "$INFOFILE" || return 1
    ssh -S "$SOCKET" -o ControlMaster=no -O check "$saved_host" >/dev/null 2>&1
}

case "$ACTION" in
    status)
        if supervisor_alive; then
            if control_check; then printf '[%s] SSH 隧道已连接\n' "$PROFILE"
            else printf '[%s] 监控进程运行中，正在连接、认证或等待重试\n' "$PROFILE"; fi
            [[ ! -f $INFOFILE ]] || tail -n +2 "$INFOFILE"
        else printf '[%s] 未运行\n' "$PROFILE"; fi
        printf '日志目录：%s\n' "$STATE"
        exit 0 ;;
    stop)
        if supervisor_alive; then
            kill -TERM "$SUPERVISOR_PID" || die '无法停止本工具进程'
            for _ in {1..30}; do supervisor_alive || break; sleep 0.1; done
            if supervisor_alive; then printf '[%s] 已请求停止，等待 SSH 退出\n' "$PROFILE"
            else printf '[%s] 已停止\n' "$PROFILE"; fi
        else printf '[%s] 未运行；没有停止其他 SSH 连接\n' "$PROFILE"; fi
        exit 0 ;;
    logs)
        if [[ -f $LOGFILE ]]; then tail -n 80 -- "$LOGFILE"
        elif [[ -f $ERRFILE ]]; then cat -- "$ERRFILE"
        else printf '暂无日志\n'; fi
        exit 0 ;;
esac

if [[ $ACTION == start && $BACKGROUND == true ]]; then
    supervisor_alive && die "名称 $PROFILE 已运行；先 status 检查，改参数需先 stop"
    SELF=$(readlink -f -- "${BASH_SOURCE[0]}")
    nohup bash "$SELF" _run "${RAW_ARGS[@]}" </dev/null >>"$LOGFILE" 2>&1 &
    worker=$!
    for _ in {1..20}; do
        supervisor_alive && break
        kill -0 "$worker" 2>/dev/null || { tail -n 15 -- "$LOGFILE"; exit 1; }
        sleep 0.1
    done
    printf '[%s] 已请求后台启动；请用 status 确认连接，logs 查看报错。\n' "$PROFILE"
    printf '后台需要非交互 SSH 认证，不能自动填写登录密码。\n'
    exit 0
fi

exec 9>"$STATE/lock"
flock -n 9 || die "名称 $PROFILE 已在运行；本次没有建立重复隧道"
control_check && die '已有本名称的 SSH 控制连接，请先确认旧进程状态'
rm -f -- "$SOCKET"
printf '%s %s\n' "$$" "$(awk '{print $22}' "/proc/$$/stat")" > "$PIDFILE"
printf '%s\n' "$SSH_HOST" "SSH：${SSH_USER:+$SSH_USER@}$SSH_HOST，端口 ${SSH_PORT:-使用 SSH 配置}" \
    "转发：远端 $REMOTE_BIND:$REMOTE_PORT → 本机 $LOCAL_HOST:$LOCAL_PORT" > "$INFOFILE"

CHILD_PID=''
cleanup() {
    trap - EXIT INT TERM HUP
    if [[ -n $CHILD_PID ]]; then
        kill -TERM "$CHILD_PID" 2>/dev/null || true
        wait "$CHILD_PID" 2>/dev/null || true
    fi
    rm -f -- "$PIDFILE" "$SOCKET"
    printf '[%s] 隧道监控已退出\n' "$PROFILE"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# Bracket IPv6 addresses in the -R specification.
FORWARD_LOCAL=$LOCAL_HOST
FORWARD_BIND=$REMOTE_BIND
[[ $LOCAL_HOST != *:* || $LOCAL_HOST == \[*\] ]] || FORWARD_LOCAL="[$LOCAL_HOST]"
[[ $REMOTE_BIND != *:* || $REMOTE_BIND == \[*\] ]] || FORWARD_BIND="[$REMOTE_BIND]"
SSH_ARGS=(-N -T -S "$SOCKET" -o ControlMaster=yes -o ControlPersist=no
    -o ExitOnForwardFailure=yes -o ConnectTimeout=10 -o ConnectionAttempts=1
    -o ServerAliveInterval=30 -o ServerAliveCountMax=3
    -R "$FORWARD_BIND:$REMOTE_PORT:$FORWARD_LOCAL:$LOCAL_PORT")
[[ -z $SSH_USER ]] || SSH_ARGS+=(-l "$SSH_USER")
[[ -z $SSH_PORT ]] || SSH_ARGS+=(-p "$SSH_PORT")
[[ -z $SSH_IDENTITY ]] || SSH_ARGS+=(-i "$SSH_IDENTITY")
[[ -z $SSH_JUMP ]] || SSH_ARGS+=(-J "$SSH_JUMP")
[[ $BACKGROUND == false ]] || SSH_ARGS+=(-o BatchMode=yes)

delay=$RETRY_DELAY
while true; do
    printf '[%s] %s 正在连接；前台按 Ctrl+C 停止\n' "$PROFILE" "$(date '+%F %T')"
    started=$SECONDS
    : > "$ERRFILE"
    exec {error_fd}> >(tee "$ERRFILE" >&2)
    error_reader=$!
    ssh "${SSH_ARGS[@]}" "$SSH_HOST" 2>&"$error_fd" &
    CHILD_PID=$!
    wait "$CHILD_PID"
    code=$?
    CHILD_PID=''
    exec {error_fd}>&-
    wait "$error_reader" || true
    error_text=$(<"$ERRFILE")
    case "$error_text" in
        *'Permission denied'*|*'Host key verification failed'*|*'REMOTE HOST IDENTIFICATION HAS CHANGED'*|*'remote port forwarding failed'*|*'Bad configuration option'*)
            printf '连接配置、认证或远端端口失败，已停止重试。请查看上面的 SSH 报错。\n' >&2
            exit 1 ;;
    esac
    ((SECONDS - started < 60)) || delay=$RETRY_DELAY
    printf '[%s] SSH 退出码 %s，%s 秒后重新连接\n' "$PROFILE" "$code" "$delay"
    sleep "$delay" &
    CHILD_PID=$!
    wait "$CHILD_PID" || true
    CHILD_PID=''
    delay=$((delay * 2))
    ((delay <= MAX_RETRY_DELAY)) || delay=$MAX_RETRY_DELAY
done

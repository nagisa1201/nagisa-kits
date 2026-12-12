#!/usr/bin/env bash
# Linux 客户端 → OpenSSH 远端转发。详情见 --help。
set -uo pipefail
umask 077

PROFILE="server"
SSH_HOST="10.3.8.30"
SSH_USER="tianlinfei"
SSH_PORT="22"
SSH_IDENTITY=""
SSH_JUMP=""
LOCAL_HOST="127.0.0.1"
LOCAL_PORT="7897"
REMOTE_BIND="127.0.0.1"
REMOTE_PORT="7897"
BACKGROUND=false
RETRY_DELAY=5
MAX_RETRY_DELAY=60

usage() {
    cat <<'HELP'
用法（在运行 HTTP/Mixed 代理的 Linux 电脑上执行）
  bash backssh.sh setup                    启动隧道并持久设置远端账号的 Bash 环境
  bash backssh.sh setup --docker            另写 Docker Engine 的 systemd 配置，等待重启
  bash backssh.sh setup --system --docker   再为系统登录 shell 和 APT 配置代理（需要管理员权限）
  bash backssh.sh setup --docker --restart-docker   立即使 Docker 设置生效（可能中断容器）
  bash backssh.sh check [--docker] [--system]      检查 Git、HF、registry 和选择的配置
  bash backssh.sh docker-activate          在维护时间重启并核对本机 Docker Engine
  bash backssh.sh remove [--docker] [--system]    移除所选托管配置（Docker 下次重启时生效）
  bash backssh.sh start                    仅启动、监控隧道，不写服务器配置
  bash backssh.sh status | logs | stop     查看隧道、最近日志或关闭隧道
  bash backssh.sh docker-admin install|activate|remove|check http://127.0.0.1:7897
  bash backssh.sh system-admin install|remove|check http://127.0.0.1:7897

参数
  --host HOST --user USER --ssh-port PORT --identity FILE --jump USER@HOST
  --name PROFILE --local-host HOST --local-port PORT --remote-bind ADDR --remote-port PORT
  --foreground | --background      默认前台，前台可输 SSH 密码，后台需要密钥或 ssh-agent
  --retry-delay SECONDS --max-retry-delay SECONDS
  --probe-url URL                 用自己的可用 HTTP(S) 网址验证代理出口
  --dry-run                       打印有效配置，不连接或写文件

默认运行 setup。已有相同转发的托管会话可直接复用，包括旧版脚本创建的会话。
首次 setup 在隧道建立并验证代理后写入配置。用户配置对新 Bash 会话生效，当前已打开
的远端终端可执行 . ~/.config/backssh-proxy/env.sh 。原来手动写入的配置仍由你管理。
--docker 适用 Linux 系统级 Docker Engine + systemd；docker pull / compose pull 由它发起。
--system 涉及其他登录账号和 APT。任意 systemd 服务、自定义下载后端以及容器有自己
的网络与启动环境。Docker 桥接容器的 127.0.0.1 指向容器自身。
后台模式不安装本机开机服务。代理程序和本机 SSH 进程需要持续在线；重启电脑后重新运行。
stop 只停止隧道。remove 可在隧道断开后通过正常 SSH 执行，保留用户手工设置。
docker-admin / system-admin 在当前机器上执行，供服务器管理员审阅本文件后使用。
HELP
}
emit_user_script() {
cat <<'REMOTE_USER'
#!/usr/bin/env bash
set -eu
action=${1:?install/remove/check}
proxy=${2:?proxy URL}
profile=${3:?profile name}
envfile="$HOME/.config/backssh-proxy/env.sh"
[[ $profile =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,23}$ && $proxy =~ ^http://(127\.0\.0\.1|localhost|\[::1\]):[0-9]{1,5}$ ]] || { echo '用户名配置参数无效（请使用 HTTP 回环代理）' >&2; exit 2; }
case "$action" in install|remove|check) ;; *) exit 2 ;; esac

git_proxy_note() {
  command -v git >/dev/null || return 0
  local value
  if value=$(git config --get-urlmatch http.proxy https://github.com/git/git.git) && [[ ${value%/} != "$proxy" ]]; then
    echo '提示：已有 Git http.proxy（可能按 GitHub URL 设置），优先于环境变量。可用 git config --show-origin --get-urlmatch http.proxy https://github.com 在服务器自行查看。'
  fi
}

if [[ $action == check ]]; then
  [[ -r $envfile ]] || { echo '请先安装用户代理配置。' >&2; exit 1; }
  set +u
  . "$envfile"
  set -u
  [[ $https_proxy == "$proxy" ]] || { echo '已安装的端口与本次隧道参数不同。' >&2; exit 1; }
  command -v curl >/dev/null || { echo '服务器缺少 curl。' >&2; exit 1; }
  git_proxy_note
  failures=0
  probe() {
    local label=$1 url=$2 expected=$3 code
    shift 3
    if code=$(curl -q -sSL --connect-timeout 5 --max-time 25 -o /dev/null -w '%{http_code}' "$@" "$url") && [[ $code == "$expected" ]]; then
      printf '%s  HTTP %s  OK\n' "$label" "$code"
    else
      printf '%s  HTTP %s  预期 %s\n' "$label" "${code:-000}" "$expected" >&2
      failures=1
    fi
  }
  probe 'HTTP 代理 CONNECT / GitHub' 'https://github.com/' 200 --proxy "$proxy" --noproxy ''
  probe 'Hugging Face 数据集 README' 'https://huggingface.co/datasets/stanfordnlp/imdb/resolve/main/README.md' 200
  probe 'Docker Hub registry（匿名请求）' 'https://registry-1.docker.io/v2/' 401
  if command -v git >/dev/null && command -v timeout >/dev/null; then
    if GIT_TERMINAL_PROMPT=0 timeout 25s git ls-remote --exit-code https://github.com/git/git.git HEAD >/dev/null; then
      echo 'Git HTTPS 读取 HEAD 成功'
    else
      echo 'Git HTTPS 读取 HEAD 失败' >&2
      failures=1
    fi
  else
    echo '跳过 Git 检查（缺少 git 或 timeout）'
  fi
  exit "$failures"
fi

python3 - "$action" "$proxy" "$profile" <<'PY_REMOTE_USER'
import fcntl
import os
import stat
import sys
import tempfile
from contextlib import suppress
from pathlib import Path

action, proxy, profile = sys.argv[1:]
home = Path.home()
base = home / ".config/backssh-proxy"
if action == "remove" and not base.exists():
    print("当前用户没有本工具的代理配置。")
    sys.exit(0)
base.mkdir(mode=0o700, parents=True, exist_ok=True)
if base.is_symlink() or base.stat().st_uid != os.getuid():
    sys.exit("用户代理目录必须由当前用户管理。")

# Lock the directory itself, so uninstall needs no persistent lock file.
lock = os.open(base, os.O_RDONLY | os.O_DIRECTORY)
fcntl.flock(lock, fcntl.LOCK_EX)
env = base / "env.sh"
marker = ("# backssh-proxy owner=" + profile + "\n").encode()
if env.is_symlink() or (env.exists() and not env.read_bytes().startswith(marker)):
    sys.exit("env.sh 已被其他配置占用，请先核对对应 profile。")

source = b'if [ -r "$HOME/.config/backssh-proxy/env.sh" ]; then . "$HOME/.config/backssh-proxy/env.sh"; fi'
early = b"# backssh-proxy: Bash SSH commands\n" + source + b"\n"
late = b"\n# backssh-proxy: login and interactive shells\n" + source + b"\n"
created = b"# backssh-proxy: created startup file\n"
new_env = marker + (
    f"export http_proxy='{proxy}' https_proxy='{proxy}'\n"
    'export HTTP_PROXY="$http_proxy" HTTPS_PROXY="$https_proxy"\n'
    'no_proxy=${no_proxy:-${NO_PROXY:-}}\n'
    'for _backssh_local in localhost 127.0.0.1 ::1; do\n'
    '  case ",$no_proxy," in *,"$_backssh_local",*) ;; *) no_proxy="${no_proxy:+$no_proxy,}$_backssh_local" ;; esac\n'
    'done\n'
    'unset _backssh_local\n'
    'export no_proxy NO_PROXY="$no_proxy"\n'
).encode()

logins = [home / file for file in (".bash_profile", ".bash_login", ".profile")]
login = next((path for path in logins if path.is_file()), logins[-1])
bashrc = home / ".bashrc"
files = [bashrc, *logins]
changes = {}
def stage(path, data):
    old = path.read_bytes() if path.exists() else None
    if old != data:
        changes[path] = (old, data, stat.S_IMODE(path.stat().st_mode) if old is not None else 0o600)
def write(path, data, mode):
    if data is None:
        path.unlink()
        return
    fd, tmp = tempfile.mkstemp(prefix=".backssh-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as out:
            out.write(data)
            os.fchmod(out.fileno(), mode)
        os.replace(tmp, path)
    finally:
        with suppress(FileNotFoundError):
            os.unlink(tmp)

stage(env, new_env if action == "install" else None)
# Multiple startup names can point to the same file in a dotfiles repository.
targets = {}
for path in files:
    if path.is_symlink() and not path.is_file():
        sys.exit(f"请先检查失效的启动文件链接：{path}")
    dest = path.resolve()
    if dest == env.resolve():
        sys.exit(f"启动文件指向代理环境文件：{path}")
    targets.setdefault(dest, set()).add(path)
for path, aliases in targets.items():
    exists = path.exists()
    if exists and (not path.is_file() or path.stat().st_uid != os.getuid()):
        sys.exit(f"请先检查文件类型和所有者：{path}")
    raw = path.read_bytes() if exists else b""
    own_new = raw.startswith(created)
    body = raw[len(created):] if own_new else raw
    body = body.replace(early, b"").replace(late, b"")
    if action == "install" and (bashrc in aliases or login in aliases):
        prefix = created if not exists or own_new else b""
        stage(path, prefix + (early if bashrc in aliases else b"") + body + late)
    elif exists and body != raw:
        stage(path, None if own_new and not body and not any(a.is_symlink() for a in aliases) else body)

applied = []
try:
    for path, (old, desired, mode) in changes.items():
        write(path, desired, mode)
        applied.append(path)
except BaseException:
    for path in reversed(applied):
        old, _, mode = changes[path]
        write(path, old, mode)
    raise
print("用户代理配置已写入；重新登录或在现有终端执行 . ~/.config/backssh-proxy/env.sh" if action == "install" else
      "已移除当前用户的托管配置；新登录的终端将使用原来的环境。")
PY_REMOTE_USER
if [[ $action == install ]]; then git_proxy_note; fi
REMOTE_USER
}
emit_docker_script() {
    cat <<'BACKSSH_DOCKER'
#!/usr/bin/env bash
set -euo pipefail

action=${1:?Expected install, activate, check, or remove}
proxy=${2:?Expected an HTTP loopback proxy URL}
dir=/etc/systemd/system/docker.service.d
target=$dir/95-backssh-proxy.conf
marker='# Managed by backssh (Docker Engine proxy)'
fail() { printf 'backssh/docker: %s\n' "$*" >&2; exit 1; }
[[ $proxy =~ ^http://(127\.0\.0\.1|localhost|\[::1\]):([0-9]{1,5})$ ]] &&
    ((10#${BASH_REMATCH[2]} >= 1 && 10#${BASH_REMATCH[2]} <= 65535)) ||
    fail 'Docker 需要回环 HTTP/Mixed 代理，例如 http://127.0.0.1:7897。'

check_live() {
    local reported
    reported=$(timeout 12s env -u DOCKER_CONTEXT -u DOCKER_TLS_VERIFY -u DOCKER_CERT_PATH docker --host unix:///var/run/docker.sock info --format '{{.HTTPProxy}} {{.HTTPSProxy}}' 2>/dev/null) ||
        { printf '%s\n' '无法读取本机 Docker Engine 信息，请检查 docker.service、/var/run/docker.sock 和当前权限。' >&2; return 1; }
    [[ $reported == "$proxy $proxy" ]]
}
if [[ $action == check ]]; then
    if [[ -r $target ]] && grep -Fqx "Environment=\"HTTPS_PROXY=$proxy\"" "$target"; then
        printf '%s\n' 'Docker 持久配置与目标端口匹配。'
    else
        printf '%s\n' '未找到与目标端口匹配的 Docker 持久配置。'
    fi
    check_live || fail '当前 Docker Engine 尚未确认使用该代理。'
    printf 'Docker Engine 正在使用 %s。\n' "$proxy"
    exit 0
fi
case "$action" in install|activate|remove) ;; *) fail "未知操作 $action";; esac
(( EUID == 0 )) || fail '管理系统级 docker.service 需要服务器管理员权限。'
[[ $(systemctl show docker.service -p LoadState --value) == loaded ]] ||
    fail '未找到已加载的系统级 Docker Engine docker.service。'
exec 8>/run/backssh-docker.lock
flock 8

[[ ! -L $dir && ! -L $target ]] || fail 'Docker 配置路径是符号链接，请由管理员检查。'
if [[ -e $target ]]; then
    [[ -f $target && $(stat -c %u "$target") == 0 && $(head -n 1 "$target") == "$marker" ]] ||
        fail '目标文件已有其他配置，已保留原文件。'
fi

if [[ $action == remove ]]; then
    if [[ -e $target ]]; then rm -- "$target"; fi
    systemctl daemon-reload
    printf '%s\n' '已移除本脚本的 Docker 配置。运行中的守护进程会在管理员下次重启 Docker 后读取其余配置。'
    exit 0
fi

# Docker daemon flags and daemon.json have higher priority than its environment.
# Inspect both the unit and live process, including a custom --config-file.
python3 - "$proxy" <<'CHECK_DOCKER_OPTIONS'
import json
import os
import re
import shlex
import subprocess
import sys

wanted = sys.argv[1]

def field(name):
    return subprocess.check_output(
        ["systemctl", "show", "docker.service", "-p", name, "--value"], text=True
    ).strip()

def check(value):
    if value != wanted:
        sys.exit("dockerd 的命令行或 daemon.json 已显式设置其他代理。请管理员先统一现有配置。")

def inspect(args):
    config = "/etc/docker/daemon.json"
    for i, arg in enumerate(args):
        key, sep, value = arg.partition("=")
        if key not in ("--config-file", "--http-proxy", "--https-proxy"):
            continue
        if not sep:
            if i + 1 >= len(args):
                sys.exit("无法解析 dockerd 启动参数。")
            value = args[i + 1]
        if key == "--config-file":
            config = value
        else:
            check(value)
    if os.path.isfile(config):
        try:
            with open(config, encoding="utf-8") as f:
                proxies = json.load(f).get("proxies", {})
            for key in ("http-proxy", "https-proxy"):
                if key in proxies:
                    check(proxies[key])
        except (OSError, ValueError, TypeError, AttributeError):
            sys.exit("无法读取 dockerd 使用的 JSON 配置，请管理员检查。")

unit_argv = re.search(r"argv\[\]=(.*?) ;", field("ExecStart"))
if unit_argv:
    inspect(shlex.split(unit_argv.group(1)))
else:
    inspect([])
pid = field("MainPID")
if pid.isdigit() and int(pid):
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            inspect([os.fsdecode(a) for a in f.read().split(b"\0") if a])
    except FileNotFoundError:
        pass
CHECK_DOCKER_OPTIONS

if [[ $action == install ]]; then
    if [[ ! -d $dir ]]; then install -d -m 0755 -- "$dir"; fi
    tmp=$(mktemp "$dir/.backssh.XXXXXXXX")
    trap 'rm -f -- "$tmp"' EXIT
    {
        printf '%s\n[Service]\n' "$marker"
        for name in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
            printf 'Environment="%s=%s"\n' "$name" "$proxy"
        done
    } > "$tmp"
    if ! cmp -s -- "$tmp" "$target"; then chmod 0644 "$tmp"; mv -fT -- "$tmp" "$target"; fi
    systemctl daemon-reload
    if check_live; then printf '%s\n' 'Docker 持久配置和生效代理均已确认。'
    else printf '%s\n' '已保存 Docker 代理。管理员可在维护时执行 activate，使守护进程读取新配置。'; fi
    exit 0
fi

[[ -f $target ]] && grep -Fqx "Environment=\"HTTPS_PROXY=$proxy\"" "$target" ||
    fail '请先对同一代理地址执行 install。'
if ! check_live; then
    command -v docker >/dev/null || fail '缺少 docker CLI，无法检查守护进程状态。'
    systemctl daemon-reload
    systemctl restart docker.service
    check_live || fail 'Docker 已重启，但生效代理未匹配。请检查其他 systemd drop-in、EnvironmentFile 或 dockerd 的配置。'
fi
printf 'Docker Engine 已使用 %s。\n' "$proxy"
BACKSSH_DOCKER
}
emit_system_script() {
    cat <<'BACKSSH_SYSTEM'
#!/usr/bin/env bash
set -euo pipefail
action=${1:?Expected install, remove, or check}
proxy=${2:?Expected a loopback HTTP proxy URL}
case "$action" in install|remove|check) ;; *) printf '%s\n' '未知系统代理操作。' >&2; exit 1;; esac
die() { printf 'backssh/system: %s\n' "$*" >&2; exit 1; }
[[ $proxy =~ ^http://(127\.0\.0\.1|localhost|\[::1\]):([0-9]{1,5})$ ]] &&
    ((10#${BASH_REMATCH[2]} > 0 && 10#${BASH_REMATCH[2]} <= 65535)) || die '需要有效的回环 HTTP 代理。'

targets=(/etc/profile.d/95-backssh-proxy.sh /etc/apt/apt.conf.d/95backssh-proxy)
markers=('# Managed by backssh (login proxy)' '// Managed by backssh (APT proxy)')
render() {
    if [[ $1 == 0 ]]; then
        printf '%s\n' "${markers[0]}" "export http_proxy='$proxy' https_proxy='$proxy'" 'export HTTP_PROXY="$http_proxy" HTTPS_PROXY="$https_proxy"'
        cat <<'LOGIN_ENV'
if [ -z "${no_proxy:-}" ] && [ -z "${NO_PROXY:-}" ]; then
    no_proxy=localhost,127.0.0.1,::1
fi
export no_proxy="${no_proxy:-${NO_PROXY:-}}" NO_PROXY="${NO_PROXY:-${no_proxy:-}}"
LOGIN_ENV
    else
        printf '%s\n' "${markers[1]}" "Acquire::http::Proxy \"$proxy\";" "Acquire::https::Proxy \"$proxy\";"
    fi
}
apt_matches() {
    local kind
    for kind in http https; do
        apt-config shell p "Acquire::$kind::Proxy" | grep -Fxq "p='$proxy'" || return 1
    done
}

if [[ $action == check ]]; then
    for i in 0 1; do
        cmp -s "${targets[i]}" <(render "$i") || die "文件缺失或未匹配：${targets[i]}"
    done
    apt_matches || die 'APT 生效的默认代理不同。请检查排序更靠后的 APT 配置。'
    printf '%s\n' '系统登录 Shell 配置和 APT 生效的默认代理均匹配。APT 仍会执行已有的逐主机规则。'
    exit 0
fi
(( EUID == 0 )) || die '管理 /etc/profile.d 和 /etc/apt/apt.conf.d 需要服务器管理员权限。'
for i in 0 1; do
    dir=${targets[i]%/*}
    [[ -d $dir && ! -L $dir ]] || die "需要真实目录 $dir（适用于 Ubuntu/Debian）。"
done
if [[ $action == install ]]; then command -v apt-config >/dev/null || die '缺少 apt-config。'; fi
exec 8>/run/backssh-system.lock
flock 8

# Stage both files and their backups beside the destinations before replacing either.
staged=('' '')
backup=('' '')
touched=(0 0)
done_ok=false
finish() {
    local rc=$? i path
    trap - EXIT HUP INT TERM
    set +e
    for i in 1 0; do
        if [[ $done_ok == false && ${touched[i]} == 1 ]]; then
            if [[ -n ${backup[i]} ]]; then
                if ! mv -fT -- "${backup[i]}" "${targets[i]}"; then
                    printf '回滚失败。备份已保留在 %s\n' "${backup[i]}" >&2
                    backup[i]=''
                    rc=1
                fi
            else
                rm -f -- "${targets[i]}" || rc=1
            fi
        fi
        for path in "${staged[i]}" "${backup[i]}"; do
            [[ -z $path ]] || rm -f -- "$path"
        done
    done
    exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
for i in 0 1; do
    path=${targets[i]}
    dir=${path%/*}
    [[ ! -L $path ]] || die "已保留符号链接 $path"
    if [[ -e $path ]]; then
        [[ -f $path && $(stat -c %u "$path") == 0 && $(head -n 1 "$path") == "${markers[i]}" ]] ||
            die "已有其他配置，已保留 $path"
        if [[ $action == install ]] && cmp -s -- "$path" <(render "$i"); then continue; fi
        backup[i]=$(mktemp "$dir/.backssh-save.XXXXXXXX")
        cp --preserve=all -- "$path" "${backup[i]}"
    fi
    if [[ $action == install ]]; then
        staged[i]=$(mktemp "$dir/.backssh-new.XXXXXXXX")
        render "$i" > "${staged[i]}"
        chmod 0644 "${staged[i]}"
    fi
done
for i in 0 1; do
    if [[ -n ${staged[i]} ]]; then
        touched[i]=1
        mv -fT -- "${staged[i]}" "${targets[i]}"
    elif [[ $action == remove && -n ${backup[i]} ]]; then
        touched[i]=1
        rm -- "${targets[i]}"
    fi
done
if [[ $action == install ]]; then
    apt_matches || die 'APT 有优先级更高的配置。已要求回滚本次写入，请由管理员核对。'
fi
done_ok=true
if [[ $action == install ]]; then
    printf '%s\n' '已为读取 /etc/profile 的新登录 Shell 和服务器 APT 设置代理。现有登录 Shell 可执行 . /etc/profile.d/95-backssh-proxy.sh'
else
    printf '%s\n' '已移除本脚本写入的系统登录 Shell 和 APT 配置。重新登录后读取其余环境设置。'
fi
BACKSSH_SYSTEM
}
die() { printf 'backssh: %s\n' "$*" >&2; exit 1; }
case "${1:-}" in
    docker-admin|system-admin)
        [[ $# == 3 ]] || die '用法见 --help。'
        if [[ $1 == docker-admin ]]; then emit_docker_script | bash -s -- "$2" "$3"
        else emit_system_script | bash -s -- "$2" "$3"; fi
        exit $?
        ;;
esac
ACTION=setup
if (($#)) && [[ $1 != -* ]]; then ACTION=$1; shift; fi
RAW_ARGS=("$@")
DO_DOCKER=false
DO_SYSTEM=false
RESTART_DOCKER=false
DRY_RUN=false
PROBE_URL=""
need_value() { [[ $# -ge 2 && -n "$2" ]] || die "$1 缺少参数"; }
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --host|--user|--ssh-port|--identity|--jump|--name|--local-host|--local-port|--remote-bind|--remote-port|--retry-delay|--max-retry-delay|--probe-url)
            need_value "$@"
            case "$1" in
                --host) SSH_HOST=$2 ;; --user) SSH_USER=$2 ;; --ssh-port) SSH_PORT=$2 ;;
                --identity) SSH_IDENTITY=$2 ;; --jump) SSH_JUMP=$2 ;; --name) PROFILE=$2 ;;
                --local-host) LOCAL_HOST=$2 ;; --local-port) LOCAL_PORT=$2 ;;
                --remote-bind) REMOTE_BIND=$2 ;; --remote-port) REMOTE_PORT=$2 ;;
                --retry-delay) RETRY_DELAY=$2 ;; --max-retry-delay) MAX_RETRY_DELAY=$2 ;;
                --probe-url) PROBE_URL=$2 ;;
            esac
            shift 2; continue ;;
        --foreground) BACKGROUND=false ;; --background) BACKGROUND=true ;;
        --docker) DO_DOCKER=true ;; --system) DO_SYSTEM=true ;;
        --restart-docker) DO_DOCKER=true; RESTART_DOCKER=true ;;
        --dry-run) DRY_RUN=true ;;
        *) die "未知参数 $1" ;;
    esac
    shift
done
case "$ACTION" in setup|start|_run|check|remove|docker-activate|status|stop|logs) ;; *) die "未知操作 $ACTION" ;; esac
if [[ $RESTART_DOCKER == true && $ACTION != setup && $ACTION != _run ]]; then die '--restart-docker 用于 setup。'; fi
if [[ $ACTION == start && ( $DO_DOCKER == true || $DO_SYSTEM == true ) ]]; then die '需要写入配置时用 setup。'; fi
[[ $PROFILE =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,23}$ ]] || die '隧道名称无效'
valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 > 0 && 10#$1 <= 65535)); }
valid_seconds() { [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 > 0)); }
valid_address() {
    local addr=$1
    if [[ $addr == \[*\] ]]; then addr=${addr:1:${#addr}-2}; fi
    [[ $addr =~ ^[a-zA-Z0-9_.:%-]+$ && $addr != -* ]]
}
[[ $BACKGROUND == true || $BACKGROUND == false ]] || die 'BACKGROUND 应为 true 或 false'
[[ -n $SSH_HOST && $SSH_HOST != -* && $SSH_HOST != *[[:space:]]* ]] || die '无效 SSH Host'
[[ $SSH_USER != *[[:space:]]* ]] || die 'SSH 用户名不能包含空白字符'
valid_port "$LOCAL_PORT" && valid_port "$REMOTE_PORT" || die '代理端口无效'
[[ -z $SSH_PORT ]] || valid_port "$SSH_PORT" || die 'SSH 端口无效'
valid_seconds "$RETRY_DELAY" && valid_seconds "$MAX_RETRY_DELAY" || die '重试时间无效'
RETRY_DELAY=$((10#$RETRY_DELAY))
MAX_RETRY_DELAY=$((10#$MAX_RETRY_DELAY))
((MAX_RETRY_DELAY >= RETRY_DELAY)) || die '最大重试间隔太小'
valid_address "$LOCAL_HOST" && valid_address "$REMOTE_BIND" || die '代理地址无效'
[[ -z $PROBE_URL || $PROBE_URL =~ ^https?://[^[:space:]]+$ ]] || die '探测地址必须是 HTTP(S) URL'
case "$ACTION" in
    setup|check|remove|docker-activate)
        case "$REMOTE_BIND" in 127.0.0.1|localhost|'[::1]'|'::1') ;; *) die '持久配置需要回环代理地址。' ;; esac ;;
esac
bracket_host() {
    if [[ $1 == *:* && $1 != \[* ]]; then printf '[%s]' "$1"; else printf '%s' "$1"; fi
}
REMOTE_PROXY="http://$(bracket_host "$REMOTE_BIND"):$REMOTE_PORT"
FORWARD="$(bracket_host "$REMOTE_BIND"):$REMOTE_PORT:$(bracket_host "$LOCAL_HOST"):$LOCAL_PORT"
SSH_DESC="SSH：${SSH_USER:+$SSH_USER@}$SSH_HOST，端口 ${SSH_PORT:-使用 SSH 配置}"
FWD_DESC="转发：远端 $REMOTE_BIND:$REMOTE_PORT → 本机 $LOCAL_HOST:$LOCAL_PORT"
if [[ $DRY_RUN == true ]]; then
    printf '%s\n' "$SSH_DESC" "$FWD_DESC" "ACTION=$ACTION PROFILE=$PROFILE" "REMOTE_PROXY=$REMOTE_PROXY" \
        "BACKGROUND=$BACKGROUND DOCKER=$DO_DOCKER SYSTEM=$DO_SYSTEM RESTART_DOCKER=$RESTART_DOCKER"
    exit 0
fi

for program in ssh flock awk readlink; do command -v "$program" >/dev/null || die "缺少 $program"; done
STATE_BASE="${XDG_RUNTIME_DIR:-/tmp}/backssh-$(id -u)"
STATE="$STATE_BASE/$PROFILE"
for directory in "$STATE_BASE" "$STATE"; do
    [[ ! -L $directory ]] || die "状态路径为符号链接：$directory"
    mkdir -p -m 700 -- "$directory" || die '无法创建状态目录'
    [[ -d $directory && -O $directory && ! -L $directory ]] || die '状态目录归属异常'
    chmod 700 -- "$directory" || die '无法限制状态目录权限'
done
SOCKET="$STATE/ctl"
PIDFILE="$STATE/pid"
INFOFILE="$STATE/info"
LOGFILE="$STATE/background.log"
ERRFILE="$STATE/last-ssh.log"
[[ ${#SOCKET} -lt 100 ]] || die '状态目录过长，无法创建 SSH 控制套接字'

supervisor_alive() {
    local actual
    [[ -f $PIDFILE ]] && read -r SUPERVISOR_PID SUPERVISOR_START < "$PIDFILE" || return 1
    [[ $SUPERVISOR_PID =~ ^[0-9]+$ && $SUPERVISOR_START =~ ^[0-9]+$ ]] || return 1
    actual=$(awk '{print $22}' "/proc/$SUPERVISOR_PID/stat" 2>/dev/null) || return 1
    [[ $actual == "$SUPERVISOR_START" ]] && kill -0 "$SUPERVISOR_PID" 2>/dev/null
}
control_check() {
    local saved_host
    [[ -f $INFOFILE && -e $SOCKET ]] && IFS= read -r saved_host < "$INFOFILE" || return 1
    ssh -S "$SOCKET" -o ControlMaster=no -O check "$saved_host" >/dev/null 2>&1
}
match_info() {
    [[ -f $INFOFILE ]] && grep -Fxq -- "$SSH_DESC" "$INFOFILE" &&
        grep -Fxq -- "$FWD_DESC" "$INFOFILE" || die '同名隧道的主机或转发参数不同。请核对 status 或指定其他 --name。'
}

case "$ACTION" in
    status)
        if control_check; then echo "[$PROFILE] SSH 隧道已连接"
        elif supervisor_alive; then echo "[$PROFILE] 正在认证或等待重连"
        else echo "[$PROFILE] 未运行"; fi
        [[ ! -f $INFOFILE ]] || tail -n +2 -- "$INFOFILE"
        printf '日志目录 %s\n' "$STATE"; exit 0 ;;
    logs)
        [[ ! -s $LOGFILE ]] || tail -n 60 -- "$LOGFILE"
        [[ ! -s $ERRFILE ]] || tail -n 20 -- "$ERRFILE"
        exit 0 ;;
    stop)
        if supervisor_alive; then
            kill -TERM "$SUPERVISOR_PID" || die '无法停止隧道'
            for _ in {1..40}; do supervisor_alive || break; sleep 0.1; done
            if supervisor_alive; then echo '已请求停止，监控进程仍在退出。'; else echo '隧道已停止。'; fi
        else echo '隧道监控未运行。'; fi
        exit 0 ;;
esac

SSH_OPTS=(-o ConnectTimeout=10)
[[ -z $SSH_USER ]] || SSH_OPTS+=(-l "$SSH_USER")
[[ -z $SSH_PORT ]] || SSH_OPTS+=(-p "$SSH_PORT")
[[ -z $SSH_IDENTITY ]] || SSH_OPTS+=(-i "$SSH_IDENTITY")
[[ -z $SSH_JUMP ]] || SSH_OPTS+=(-J "$SSH_JUMP")
USE_MASTER=false
remote_exec() {
    local tty=$1 cmd=$2
    local -a opts=("${SSH_OPTS[@]}" -o ClearAllForwardings=yes)
    if [[ $USE_MASTER == true ]]; then
        # If the control master disappears, never open a second connection to
        # a potentially different destination to install configuration.
        opts+=(-S "$SOCKET" -o ControlMaster=no -o BatchMode=yes -o ProxyCommand=false)
    else
        opts+=(-S none -o ControlMaster=no)
    fi
    if [[ $tty == true ]]; then opts+=(-t); else opts+=(-T); fi
    ssh "${opts[@]}" -- "$SSH_HOST" "$cmd"
}

# ssh passes the command as a string to the remote login shell. Single-quote
# each argument for POSIX shells (Bash's printf %q is not portable here).
shq() { local v=$1; printf "'%s'" "${v//\'/\'\\\'\'}"; }
remote_module() {
    local module=$1 action=$2 code cmd tty=false
    code=$("emit_${module}_script") || return 1
    cmd="bash -c $(shq "$code") backssh $(shq "$action") $(shq "$REMOTE_PROXY") $(shq "$PROFILE")"
    if [[ $module != user && $action != check ]]; then
        local sudo_cmd='sudo -n --'
        if [[ -t 0 && -t 1 ]]; then tty=true; sudo_cmd='sudo --'; fi
        cmd="if [ \"\$(id -u)\" = 0 ]; then exec $cmd; else exec $sudo_cmd $cmd; fi"
    fi
    if ! remote_exec "$tty" "$cmd"; then
        if [[ $module != user && $action != check ]]; then
            printf '若缺少服务器 sudo，请管理员审阅此文件后在服务器运行：sudo bash backssh.sh %s-admin %s %s\n' \
                "$module" "$action" "$REMOTE_PROXY" >&2
        fi
        return 1
    fi
}

probe_proxy() {
    local cmd url
    local -a urls=(https://github.com/robots.txt https://huggingface.co/robots.txt https://registry-1.docker.io/v2/)
    [[ -z $PROBE_URL ]] || urls=("$PROBE_URL")
    cmd='command -v curl >/dev/null || { echo "远端缺少 curl" >&2; exit 1; }; '
    cmd+='for u in'
    for url in "${urls[@]}"; do cmd+=" $(shq "$url")"; done
    cmd+='; do code=$(curl -q --noproxy "" --connect-timeout 5 --max-time 12 --proxy '
    cmd+="$(shq "$REMOTE_PROXY")"
    cmd+=' -sS -o /dev/null -w "%{http_code}" "$u") || continue; case "$code" in 2??|3??|401|403) printf "代理连通 %s (HTTP %s)\\n" "$u" "$code"; exit 0;; esac; done; echo "请检查本机 HTTP/Mixed 代理、转发端口，或使用 --probe-url 指定可访问的网址。" >&2; exit 1'
    remote_exec false "$cmd"
}

apply_setup() {
    local failed=0
    probe_proxy || return 1
    remote_module user install || return 1
    if [[ $DO_SYSTEM == true ]]; then remote_module system install || failed=1; fi
    if [[ $DO_DOCKER == true ]]; then
        if remote_module docker install; then
            if [[ $RESTART_DOCKER == true ]]; then remote_module docker activate || failed=1; fi
        else failed=1; fi
    fi
    return "$failed"
}

if [[ $ACTION == check || $ACTION == remove || $ACTION == docker-activate ]]; then
    if control_check; then match_info; USE_MASTER=true; fi
    if [[ $ACTION == docker-activate ]]; then
        probe_proxy && remote_module docker activate
        exit $?
    fi
    failed=0
    remote_module user "$ACTION" || failed=1
    if [[ $DO_SYSTEM == true ]]; then remote_module system "$ACTION" || failed=1; fi
    if [[ $DO_DOCKER == true ]]; then remote_module docker "$ACTION" || failed=1; fi
    exit "$failed"
fi

wait_connected() {
    local pid=$1 max_wait=$2 begin=$SECONDS
    while ! control_check; do
        kill -0 "$pid" 2>/dev/null || return 1
        ((max_wait == 0 || SECONDS - begin < max_wait)) || return 1
        sleep 0.2
    done
}

if [[ $ACTION != _run ]] && { control_check || supervisor_alive; }; then
    if ! control_check; then
        supervisor_alive && wait_connected "$SUPERVISOR_PID" 20 || die '隧道正在认证或重连，请查看 logs 后重试。'
    fi
    match_info
    USE_MASTER=true
    if [[ $ACTION == setup ]]; then apply_setup; exit $?; fi
    echo '相同的隧道已经连接。'
    exit 0
fi

if [[ $ACTION != _run && $BACKGROUND == true ]]; then
    SELF=$(readlink -f -- "${BASH_SOURCE[0]}")
    nohup bash "$SELF" _run "${RAW_ARGS[@]}" </dev/null >>"$LOGFILE" 2>&1 &
    worker=$!
    if ! wait_connected "$worker" 20; then
        tail -n 8 -- "$LOGFILE" >&2
        die '后台隧道尚未连接，使用 status 和 logs 查看认证和重试状态。'
    fi
    match_info
    USE_MASTER=true
    printf '后台隧道已连接。%s\n' "$FWD_DESC"
    if [[ $ACTION == setup ]]; then apply_setup; exit $?; fi
    exit 0
fi

exec 9>"$STATE/lock"
flock -n 9 || die '另一进程已在维护同名隧道'
control_check && die '此名称的控制连接已存在，请先查看 status'
rm -f -- "$SOCKET"
printf '%s %s\n' "$$" "$(awk '{print $22}' "/proc/$$/stat")" > "$PIDFILE"
printf '%s\n' "$SSH_HOST" "$SSH_DESC" "$FWD_DESC" > "$INFOFILE"
CHILD_PID=''
cleanup() {
    trap - EXIT INT TERM HUP
    if [[ -n $CHILD_PID ]]; then kill -TERM "$CHILD_PID" 2>/dev/null || true; wait "$CHILD_PID" 2>/dev/null || true; fi
    rm -f -- "$PIDFILE" "$SOCKET"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
SSH_ARGS=("${SSH_OPTS[@]}" -N -T -S "$SOCKET" -o ControlMaster=yes -o ControlPersist=no
    -o ExitOnForwardFailure=yes -o ConnectionAttempts=1 -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -R "$FORWARD")
[[ $BACKGROUND != true ]] || SSH_ARGS+=(-o BatchMode=yes)
delay=$RETRY_DELAY
connected_before=false
needs_setup=false
[[ $ACTION != setup ]] || needs_setup=true
while true; do
    printf '[%s] %s SSH %s\n' "$PROFILE" "$(date '+%F %T')" "$FWD_DESC"
    started=$SECONDS
    : > "$ERRFILE"
    exec {error_fd}> >(tee "$ERRFILE" >&2)
    error_reader=$!
    ssh "${SSH_ARGS[@]}" -- "$SSH_HOST" 2>&"$error_fd" &
    CHILD_PID=$!
    if [[ $connected_before == false || $needs_setup == true ]]; then
        if wait_connected "$CHILD_PID" 0; then connected_before=true; fi
    fi
    if [[ $needs_setup == true && $connected_before == true ]]; then
        USE_MASTER=true
        if apply_setup; then
            echo '配置已完成，前台保持隧道中。新开服务器终端即可使用。'
        else
            echo '配置没有全部完成。隧道仍在前台运行，可在本机另一终端再次运行 setup。' >&2
        fi
        needs_setup=false
    fi
    wait "$CHILD_PID"; code=$?
    CHILD_PID=''
    exec {error_fd}>&-
    wait "$error_reader" || true
    case "$(<"$ERRFILE")" in
        *'Permission denied'*|*'Host key verification failed'*|*'REMOTE HOST IDENTIFICATION HAS CHANGED'*|*'Bad configuration option'*)
            die 'SSH 认证、主机密钥或选项有误，请查看上述信息。' ;;
        *'remote port forwarding failed'*)
            if [[ $connected_before == false ]]; then die '服务器无法绑定端口，请核对监听者或 sshd 转发权限。'; fi
            echo '重连时远端端口仍被占用，将退避后重试。' >&2 ;;
    esac
    ((SECONDS - started < 60)) || delay=$RETRY_DELAY
    printf 'SSH 退出码 %s，%s 秒后重连。\n' "$code" "$delay"
    sleep "$delay" & CHILD_PID=$!
    wait "$CHILD_PID" || true; CHILD_PID=''
    delay=$((delay * 2))
    ((delay <= MAX_RETRY_DELAY)) || delay=$MAX_RETRY_DELAY
done

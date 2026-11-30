#!/usr/bin/env bash
set -Eeuo pipefail

# 默认配置：可以直接修改这里
SSH_TARGET="tianlinfei@10.3.8.30"  # 也可以填写 ~/.ssh/config 中的 Host 别名
RDP_USER="tianlinfei"
LOCAL_PORT="13390"
RDP_HOST="127.0.0.1"
RDP_PORT="3389"
TITLE="server"
SIZE="1440x900"

# 命令行参数覆盖默认配置
while (($#)); do
    case "$1" in
        --target|--user|--local-port|--rdp-host|--rdp-port|--title|--size)
            (($# >= 2)) || {
                echo "参数 $1 缺少值" >&2
                exit 2
            }
            case "$1" in
                --target)     SSH_TARGET="$2" ;;
                --user)       RDP_USER="$2" ;;
                --local-port) LOCAL_PORT="$2" ;;
                --rdp-host)   RDP_HOST="$2" ;;
                --rdp-port)   RDP_PORT="$2" ;;
                --title)      TITLE="$2" ;;
                --size)       SIZE="$2" ;;
            esac
            shift 2
            ;;
        -h|--help)
            echo "用法：$0 [--target 用户@主机] [--user 桌面用户]"
            echo "           [--local-port 13389] [--rdp-host 127.0.0.1]"
            echo "           [--rdp-port 3389] [--title server] [--size 1440x900]"
            exit 0
            ;;
        *)
            echo "未知参数：$1" >&2
            exit 2
            ;;
    esac
done

for port in "$LOCAL_PORT" "$RDP_PORT"; do
    [[ "$port" =~ ^[0-9]{1,5}$ ]] &&
        ((10#$port >= 1 && 10#$port <= 65535)) || {
        echo "端口必须是 1–65535：$port" >&2
        exit 2
    }
done

command -v ssh >/dev/null || {
    echo "请先安装 OpenSSH 客户端" >&2
    exit 1
}

# 不同系统中的 FreeRDP 程序名可能不同
if command -v xfreerdp3 >/dev/null; then
    RDP_CLIENT="xfreerdp3"
elif command -v xfreerdp >/dev/null; then
    RDP_CLIENT="xfreerdp"
else
    echo "请先安装 FreeRDP 客户端" >&2
    exit 1
fi

# 每次使用独立 socket，退出时只关闭本脚本创建的隧道
STATE_DIR="$(mktemp -d /tmp/remoterdp.XXXXXXXX)"
SOCKET="$STATE_DIR/ssh"

cleanup() {
    ssh -S "$SOCKET" -O exit "$SSH_TARGET" >/dev/null 2>&1 || true
    rm -rf -- "$STATE_DIR"
}
trap cleanup EXIT

ssh -fNT -M -S "$SOCKET" \
    -o ControlMaster=yes \
    -o ControlPersist=no \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -L "127.0.0.1:${LOCAL_PORT}:${RDP_HOST}:${RDP_PORT}" \
    "$SSH_TARGET"

# 不把密码写进文件或命令参数，由客户端交互询问
"$RDP_CLIENT" \
    "/v:127.0.0.1:${LOCAL_PORT}" \
    "/u:${RDP_USER}" \
    "/title:${TITLE}" \
    "/size:${SIZE}" \
    /dynamic-resolution \
    /cert:tofu
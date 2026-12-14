#!/bin/sh
# 透传式入口：首参为 PATH 中可执行程序（sleep/bash/node/ss…）则原样 exec，
# 否则视为 dsh 子命令（web/--version/任务…）。见 Dockerfile 头部说明。
set -eu
if [ "$#" -gt 0 ] && command -v "$1" >/dev/null 2>&1; then
    exec "$@"
fi
exec dsh "$@"

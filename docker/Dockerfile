# ============================================================
# dsh (DeepSeek Harness) 自建镜像 — 供 rootless docker 使用
#
# 构建（在本目录下）:
#   docker build -t dsh:0.3.0-rc.2 -t dsh:pin .
#
# 运行（承接既定方案：不发布端口，容器内 root 经 rootless uid 映射
# 即宿主机本用户；web 端口只存在于容器 netns 内，全局不可探测）:
#   docker run -d --name dsh --init --user 0:0 \
#     --gpus all \
#     -e HOME="$HOME" -e DSH_HOME="$HOME/.dsh" \
#     -v "$HOME":"$HOME" -w "$HOME" \
#     dsh:pin
#
#   GPU 授权（本服务器 8 卡共享，全部可用）依赖宿主机 rootless NVIDIA 配置
#   （daemon.json 注册 nvidia runtime + config.toml 中 no-cgroups = true），
#   详见 docker/README.md §3.1.1。
#
#   默认 CMD 是 sleep infinity（空闲常驻，配合 exec 使用）:
#     docker exec -it dsh dsh                    # CLI 模式
#     docker exec -it dsh dsh web --port 3080    # web 模式（仅容器内可见）
#     docker exec dsh ss -tln                    # 验证端口隔离
#
#   也可直接以 web 服务为前台进程常驻（配合 --restart unless-stopped）:
#     docker run -d --name dsh-web ... dsh:pin web
#
# 入口为透传式：`docker run dsh:pin <args>` 的首参若是可执行程序
# （sleep/bash/node/ss/npm…）则原样 exec，否则视为 dsh 子命令。
# 这修正了 `ENTRYPOINT ["dsh"]` + `sleep infinity` 会把参数误当作
# dsh 任务的问题。
# ============================================================

# dsh 0.3.0-rc.2 的 engines 要求 node ^24.22.3 || >=26.13.1。
# 固定到具体小版本（而非浮动 node:24-slim）保证构建可复现、版本可追溯。
FROM node:24.22.3-slim

ARG DSH_VERSION=0.3.0-rc.2
ARG PNPM_VERSION=10
# registry.npmjs.org 从本服务器直连很慢（TTFB ~7s），npmmirror 已同步全部
# dsh 版本。该 ENV 同时作用于运行期（dsh plugin 安装等），可 docker run -e 覆盖。
ARG NPM_REGISTRY=https://registry.npmmirror.com
# apt 换清华源（deb.debian.org 直连慢）；要换 aliyun 等，--build-arg APT_MIRROR=... 覆盖
ARG APT_MIRROR=mirrors.tuna.tsinghua.edu.cn

ENV NPM_CONFIG_REGISTRY=${NPM_REGISTRY} \
    DSH_TELEMETRY_DISABLED=1

# 透传式入口脚本（见文件头注释）
COPY --chmod=0755 entrypoint.sh /usr/local/bin/dsh-entrypoint

RUN set -eux; \
    # 换 apt 清华源：bookworm 起为 deb822 格式，配置在 debian.sources；
    # 只替换 deb.debian.org 一处，即同时覆盖 debian 与 debian-security 两个仓库
    sed -i "s@deb.debian.org@${APT_MIRROR}@g" /etc/apt/sources.list.d/debian.sources; \
    apt-get update; \
    # 常驻工具最小集：agent 工作与既定验证流程所需
    # (git 仓库操作 / curl 调试 / jq JSON 处理 / iproute2 提供 ss 用于端口隔离验证
    #  / openssh-client 供容器内 git push via SSH)
    apt-get install -y --no-install-recommends \
        ca-certificates curl git jq less iproute2 procps ripgrep socat unzip openssh-client; \
    # node-pty 等原生模块构建期可能需编译链；装完即清，不进最终层
    apt-get install -y --no-install-recommends python3 make g++; \
    npm install -g "@deepseek-ai/dsh@${DSH_VERSION}" "pnpm@${PNPM_VERSION}"; \
    apt-get purge -y --auto-remove python3 make g++; \
    rm -rf /var/lib/apt/lists/* /root/.npm /tmp/*; \
    dsh --version

ENTRYPOINT ["dsh-entrypoint"]
# 空闲常驻，配合 docker exec 使用；换成其他首参可切换用途
CMD ["sleep", "infinity"]

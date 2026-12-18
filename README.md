# dsh-on-shared-server

在**多人共享的实验室/科研服务器**上，以 rootless Docker 安全运行 [DeepSeek Harness (dsh)](https://github.com/deepseek-ai/deepseek-harness) 的完整方案。

解决的问题：共享服务器上没有 sudo、家目录在 NFS 上、web UI 端口不能暴露给同机其他用户——本方案通过 rootless Docker + Unix socket 中继 + SSH 隧道，实现**宿主机零端口暴露**的 dsh 服务。

## 特性

- **零端口暴露**：dsh web 只监听容器网络命名空间内的 `127.0.0.1:3080`，宿主机上任何用户都探测不到
- **rootless uid 映射**：容器内 root 即宿主机本用户，bind mount 文件属主正确，安全边界不扩大
- **配置/会话共享**：整个家目录按原路径挂载，容器内外共用同一份 `~/.dsh`（凭证、profiles、会话）
- **版本钉死**：dsh 版本构建期烧入镜像，双 tag（版本 tag 不可变 + `pin` 别名）支持审计与回滚
- **国内网络友好**：apt 走清华源、npm 走 npmmirror、Docker Hub 走国内 mirror 的完整绕行记录
- **GPU 全量直通**：`--gpus all` 授权宿主机全部 8 张共享 RTX 4090；rootless 前置配置与验证见 [docker/README.md §3.1.1](docker/README.md#311-gpu-授权与-rootless-docker-前置配置)

## 目录结构

```
├── docker/
│   ├── Dockerfile       # 镜像定义（node:24.22.3-slim + dsh@<pinned> + pnpm + 工具链）
│   ├── entrypoint.sh    # 透传式入口：可执行程序原样 exec，否则视为 dsh 子命令
│   └── README.md        # 完整文档：构建 / 运行 / Windows 隧道访问 / 维护 / 安全模型
├── .gitignore
└── .gitattributes
```

## 快速开始

完整步骤见 **[docker/README.md](docker/README.md)**，概览：

```bash
# 1. 构建镜像（国内网络先按 docker/README.md §2.1 处理基础镜像源）
cd docker && docker build -t dsh:<version> -t dsh:pin .

# 2. 启动持久容器（空闲常驻，无任何端口发布；授权全部 8 张共享 GPU）
docker run -d --name dsh --init --user 0:0 \
  --gpus all \
  -e HOME="$HOME" -e DSH_HOME="$HOME/.dsh" \
  -v "$HOME":"$HOME" -w "$HOME" \
  dsh:pin

# 3. 容器内启动 web + socat Unix socket 中继（见 docker/README.md §3.3）

# 4. Windows 笔记本经 SSH 隧道访问（见 docker/README.md §4；一键脚本见 windows/tunnel.bat.example）
ssh -N -L 3080:/home/<user>/.dsh/dsh.sock -p <SSH端口> <user>@server
```

## 为什么不用社区镜像

调研过 smanx / moelin / runzhliu 三个社区 dsh 镜像：它们的定位（暴露 web UI 到局域网/公网 + 内置认证层）与本场景（rootless、零端口暴露、配置共享）相反，且存在 uid 1000 映射冲突与 `/data` 目录布局冲突。详细对比结论见 [docker/README.md §1](docker/README.md#1-为什么自建而非拉社区镜像)；其有价值的部分（pnpm、工具链、loopback 中继思想）已吸收进本方案。

## 环境假设

- 共享 Linux 服务器，无（或不使用）root 权限，已配置 rootless docker（[安装指南](https://docs.docker.com/engine/security/rootless/)）
- 宿主机已安装 NVIDIA 驱动与 NVIDIA Container Toolkit；rootless Docker 已注册 `nvidia` runtime，且 `/etc/nvidia-container-runtime/config.toml` 中 `no-cgroups = true`（检查与配置步骤见 [docker/README.md §3.1.1](docker/README.md#311-gpu-授权与-rootless-docker-前置配置)）
- GPU 为共享资源：容器可见全部 8 张卡，没有显存/算力隔离，使用前请自行查看占用并与其他用户协调
- 家目录在 NFS 上：docker data-root 已指向本地盘（overlay2 无法在 NFS 上运行），且**本方案实测 NFS 支持 unix socket**（中继 socket 存放于 `~/.dsh`）
- 客户端为 Windows 10+（自带 OpenSSH），亦适用任何有 ssh 的环境

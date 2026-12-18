# dsh (DeepSeek Harness) Docker 服务

本目录包含 dsh 的自建 Docker 镜像定义（`Dockerfile` + `entrypoint.sh`）及完整使用说明。
运行环境为共享服务器上的 **rootless docker**（每个用户运行自己的 daemon，数据根目录建在本地盘 `/docker/<user>`，ext4；家目录在 NFS 上）。

> 约定：`<user>` 代表你在服务器上的用户名；可复制的命令里出现的 `$HOME` 在服务器 shell 中展开即你的家目录。

```
Windows 笔记本                      服务器 (rootless docker)                 容器 netns
┌──────────────┐   SSH 隧道    ┌──────────────────────┐   bind mount   ┌─────────────────┐
│ 浏览器        │◄─(ssh -L)────│ sshd ──► ~/.dsh/dsh.sock─(NFS,mode600)─►│ socat ──► dsh   │
│ 127.0.0.1:3080│              │  宿主机: 无任何监听端口            │                │  127.0.0.1:3080 │
└──────────────┘              └──────────────────────┘                └─────────────────┘
```

核心设计（详见 [安全模型](#6-安全模型速查)）：

- **不发布任何端口**：web UI 只监听容器网络命名空间内的 `127.0.0.1:3080`，同机其他用户不可见。
- **唯一对外通道**是 Unix socket（`~/.dsh/dsh.sock`，权限 600）+ 你自己的 SSH 登录。
- **容器 root = 宿主机本用户**（rootless uid 映射），容器写入家目录的文件属主就是你自己。
- **配置/凭证/会话共享**：整个家目录按原路径挂载，容器内外读写同一个 `~/.dsh`。
- **GPU 全量直通**：`--gpus all` 把宿主机 8 张共享 RTX 4090 全部授权给容器（rootless 前置配置见 [§3.1.1](#311-gpu-授权与-rootless-docker-前置配置)）。

---

## 1. 为什么自建而非拉社区镜像

调研过三个社区镜像（`smanx/deepseek-harness`、`moelin/deepseek-harness`、`runzhliu/deepseek-harness-docker`），**结论：不适合本环境**：

1. **部署模型相反**——它们的核心价值是把 web UI 暴露给局域网/公网（内置反代 + Basic Auth/Caddy 登录层）；本方案恰恰是不发布端口、SSH 隧道访问，那些层全是死重。
2. **uid 映射冲突**——moelin/runzhliu 以 `node`(1000) 运行，rootless 下容器 uid 1000 映射为宿主机不存在的 `100999`，bind mount 里创建的文件宿主机无法操作，破坏配置共享。
3. **目录布局冲突**——moelin 强制 `/data`（DSH 状态在 `/data/dsh` 而非 `~/.dsh`）；runzhliu 把 `HOME` 指到 `/workspace`。
4. **供应链**——约 20 行可审计的 Dockerfile（官方 node 基底 + 官方 npm 包 + 版本钉死）优于来路不明的第三方镜像。

它们做得好的、本镜像已吸收的：`pnpm`（`dsh plugin`/插件市场硬依赖）、常用 CLI 工具链、以及"loopback 中继"思想——dsh 官方拒绝 `--host 0.0.0.0`，社区镜像用 relay 脚本绕过，本方案用 socat Unix socket 中继，且不牺牲端口隔离。

---

## 2. 构建步骤

### 2.1 前置：镜像源绕行（一次性背景）

本服务器网络环境：`registry-1.docker.io` 直连被墙；daemon 配置的两个国内 mirror 中，`docker.xuanyuan.me` 免费节点已限流（403 "免费节点当前繁忙"），`docker.1ms.run` 可用。**不要直接 `docker pull node:...`**（会走已限流的 mirror 挂起），显式带 mirror 前缀拉取：

```bash
# 基础镜像（node 版本须满足 dsh 的 engines: ^24.22.3 || >=26.13.1）
docker pull docker.1ms.run/library/node:24.22.3-slim
docker tag  docker.1ms.run/library/node:24.22.3-slim node:24.22.3-slim
# 若 1ms.run 也慢，备选：
#   docker pull docker.m.daocloud.io/library/node:24.22.3-slim
#   docker tag  docker.m.daocloud.io/library/node:24.22.3-slim node:24.22.3-slim
```

Dockerfile 里的 `FROM node:24.22.3-slim` 保持标准写法，本地 retag 后即可命中。

### 2.2 构建

```bash
cd ~/WorkStation/Deepseek-Harness/docker
docker build -t dsh:0.3.0-rc.2 -t dsh:pin .
```

**双 tag 语义**：版本 tag（`0.3.0-rc.2`）不可变，作审计与回滚锚点；`pin` 是可移动别名，指向"当前钉住的版本"，让所有运行命令升级时零改动。升级 dsh 必须**重建镜像**（dsh 构建期烧入，保证容器内外版本一致），不支持容器内原地升级。

```bash
# 升级示例（未来版本号替换之）：
docker build --build-arg DSH_VERSION=0.3.1 -t dsh:0.3.1 -t dsh:pin .
docker stop dsh && docker rm dsh        # 重建容器（容器锁定的是旧镜像 ID）
docker run -d --name dsh ... dsh:pin    # 命令原封不动
# 回滚：docker tag dsh:0.3.0-rc.2 dsh:pin
```

重建同 tag 时旧镜像不会删除，只是变成悬空镜像（`<none>`），`docker image prune` 可清理；正在运行的容器不受 tag 移动影响。

### 2.3 Dockerfile 要点

| 设计 | 说明 |
|---|---|
| `FROM node:24.22.3-slim` | 固定小版本（非浮动 `24-slim`），可复现；bookworm 基底 |
| `sed` 换清华 apt 源 | `deb.debian.org` 直连慢；bookworm 起源文件为 deb822 格式（`/etc/apt/sources.list.d/debian.sources`），一条 sed 同时覆盖 debian 与 debian-security |
| `NPM_CONFIG_REGISTRY` = npmmirror | 构建期与运行期（`dsh plugin` 安装等）都用国内源；可 `docker run -e` 覆盖 |
| 编译链装完即清 | `python3 make g++` 在同一 RUN 层内随 node-pty 等原生模块编译需要而存在，装完 purge，不进最终层 |
| 常驻工具 | git / curl / jq / less / iproute2(ss) / procps / ripgrep / **socat**（中继依赖）/ unzip / **openssh-client**（容器内 git push via SSH）+ pnpm |
| `entrypoint.sh` 透传式入口 | `docker run dsh:pin <参数>`：首参是可执行程序（sleep/bash/node…）则原样 exec，否则视为 dsh 子命令（如 `dsh:pin web`）。修正了 `ENTRYPOINT ["dsh"]` 下 `sleep infinity` 被误当作 dsh 任务的问题 |
| `DSH_TELEMETRY_DISABLED=1` | 关闭遥测 |

### 2.4 构建后冒烟测试

```bash
docker run --rm dsh:pin --version          # 应输出 0.3.0-rc.2
docker run --rm dsh:pin bash -c 'command -v git jq rg socat ss curl ssh pnpm; node -v; pnpm -v'

# GPU 冒烟测试（需先满足 §3.1.1 的 rootless NVIDIA 前置条件；应列出 8 张 GPU）
docker run --rm --gpus all dsh:pin nvidia-smi -L
```

---

## 3. 运行 dsh

### 3.1 启动持久容器（空闲常驻，配合 exec 使用）

```bash
export DOCKER_HOST=unix://$XDG_RUNTIME_DIR/docker.sock   # ~/.bashrc 已有，保险起见

docker run -d --name dsh --init --user 0:0 \
  --gpus all \
  -e HOME="$HOME" -e DSH_HOME="$HOME/.dsh" \
  -v "$HOME":"$HOME" -w "$HOME" \
  dsh:pin
```

参数解释：

| 参数 | 意义 |
|---|---|
| `--user 0:0` | 容器内 root；rootless 映射后就是宿主机的本用户，写入家目录的文件属主正确。**切勿保留镜像非 root 用户**（会变成宿主机不存在的 100999） |
| `-e HOME/DSH_HOME` | 指向挂载进来的真实家目录，配置/凭证/会话与宿主机共用同一份 `~/.dsh` |
| `-v "$HOME":"$HOME"` | 整个家目录按**原路径**挂载——容器内外路径完全一致，agent 访问任意目录无需逐个挂载 |
| `--init` | tini 作为 PID 1，正确转发信号、回收僵尸进程 |
| `--gpus all` | 把宿主机全部 8 张共享 GPU 的设备节点与驱动库注入容器（本服务器 8 卡全员共用）。**必须在创建容器时指定**，`docker update`/`docker exec` 不能追加；修改后需删除重建容器 |
| 无 `-p` | 不发布端口（关键），web 端口只存在于容器 netns 内 |

### 3.1.1 GPU 授权与 rootless Docker 前置配置

本服务器 8 张 RTX 4090 为共享资源，所有用户均可使用，因此启动命令使用 `--gpus all` 授权全部显卡。GPU 设备节点与驱动库由 NVIDIA Container Toolkit 在创建容器时注入，不烧进镜像。

**宿主机前置条件**（rootless Docker；换机或首次启用 GPU 时确认）：

1. rootless daemon 必须注册 `nvidia` runtime。本服务器 `~/.config/docker/daemon.json` 已配置 `"default-runtime": "nvidia"`；若缺失可执行：
   ```bash
   nvidia-ctk runtime configure --runtime=docker --config=$HOME/.config/docker/daemon.json
   systemctl --user restart docker
   ```
2. rootless 模式无法管理 cgroup 设备权限，Toolkit 配置需关闭 cgroup。检查：
   ```bash
   grep -n 'no-cgroups' /etc/nvidia-container-runtime/config.toml
   # 期望: no-cgroups = true
   ```
   若未设置，需管理员在宿主机执行（该设置对本机所有容器生效）：
   ```bash
   sudo nvidia-ctk config --set nvidia-container-cli.no-cgroups --in-place
   systemctl --user restart docker
   ```
3. 运行 rootless dockerd 的宿主机用户需有权限访问 `/dev/nvidia*`（可在宿主机以该用户执行 `nvidia-smi -L` 确认；无权限则找管理员调整设备权限/用户组）。

**验证**（容器启动后）：

```bash
docker exec dsh nvidia-smi -L        # 期望列出 8 张 RTX 4090
docker exec dsh ls -l /dev/nvidia*   # 期望存在 /dev/nvidia0..7、nvidiactl 等设备节点
docker inspect dsh --format '{{json .HostConfig.DeviceRequests}}'   # 应为非 null 的 GPU 请求
```

`nvidia-smi` 由 Toolkit 注入（`utility` 驱动能力）；`--gpus all` 默认授予 `compute,utility`。如需 OpenGL/Vulkan 渲染或视频编解码，可改为 `--gpus 'all,"capabilities=compute,utility,graphics,video"'` 或在容器内设置 `NVIDIA_DRIVER_CAPABILITIES`。

**关于镜像与 CUDA 用户态**：本镜像基于 `node:24.22.3-slim`，不含 Python/CUDA toolkit；GPU 授权只注入宿主机驱动库和设备节点。使用 PyTorch 等框架时可直接使用家目录中的 Python/conda 环境（其 wheel 自带 CUDA 运行时）；需要 `nvcc` 编译或系统级 CUDA toolkit 时须另行扩展镜像。另，本次改动前创建的容器没有 `--gpus`，必须按下文命令删除重建后才能获得 GPU。

> 若 `--gpus all` 报 `could not select device driver ... with capabilities: [[gpu]]`，先确认 daemon.json 的 `nvidia` runtime 已注册并重启了 rootless daemon，且已设置 `no-cgroups = true`；也可用等价写法 `--runtime=nvidia -e NVIDIA_VISIBLE_DEVICES=all` 显式授权。

> **注意（DSH 进程沙箱）**：DSH 的 bash/子进程工具默认在 `workspace-write` 权限下运行，Landlock 仅允许写工作区/临时目录，因此会拒绝以读写方式打开 `/dev/nvidia*`，表现为 agent 内执行 `nvidia-smi`/CUDA 时报 `Failed to initialize NVML: Unknown Error`；而容器本身（如宿主机 `docker exec dsh nvidia-smi -L`）不受此限制。需要在 dsh 会话内跑 GPU 任务时，请把该会话的权限预设切到 `danger-full-access`，或批准命令提权后重试；不建议把整个 `/dev` 加入额外可写目录。

### 3.2 日常使用

```bash
docker exec -it dsh dsh                       # CLI 模式
docker exec -it dsh bash                      # 容器内 shell
```

### 3.3 启动 web 服务（容器内）

在 tmux / MobaXterm 标签页 / 任何保持打开的终端里执行（或用 `-d` 后台化，见下）：

```bash
# 一键：起 web（输出落日志）+ 起 socat 中继
docker exec -d dsh sh -c 'dsh web --port 3080 --no-open > ~/.dsh/web.log 2>&1 && chmod 600 ~/.dsh/web.log'
sleep 15   # 首次启动较慢（含 NFS 读写），耐心等
docker exec -d dsh socat "UNIX-LISTEN:$HOME/.dsh/dsh.sock,fork,mode=600,unlink-early" TCP:127.0.0.1:3080

# 取带 token 的访问 URL（token 每次启动打印一次）
chmod 600 ~/.dsh/web.log; cat ~/.dsh/web.log
#   dsh web: http://127.0.0.1:3080/?token=xxxxxxxx
```

要点：

- `--no-open`：容器里没浏览器，禁止 dsh 尝试打开默认浏览器。
- **socket 必须经 `~/.dsh`（NFS）中转**：已实测本服务器 NFS 支持 unix socket（bind/listen/connect 全通）；`mode=600` 确保只有你（及 sshd 转发）能用。
- `unlink-early`：自动清掉上次残留的 socket 文件，避免重启时报 "address in use"。
- `web.log` 权限 600：token 属敏感信息，家目录在共享 NFS 上，别给其他用户可读。
- 停止 web：`docker exec dsh pkill -f "dsh web"`（socat 会在 socket 收到连接失败后自然退出，或 `docker exec dsh pkill socat`）。

### 3.4 验证端口隔离

```bash
ss -tln | grep 3080            # 宿主机：应无输出（其他用户不可见）
docker exec dsh ss -tln        # 容器内：应看到 127.0.0.1:3080 LISTEN
```

### 3.5 停止 / 重启

```bash
docker stop dsh     # 优雅停止（--init 转发信号给 web/socat）
docker start dsh    # 容器保留，重新拉起后需重跑 3.3 的 web + socat
docker rm -f dsh    # 彻底删除容器（~/.dsh 数据在宿主机，不受影响）
```

---

## 4. 从 Windows 访问（终端 SSH 隧道）

原理：Windows 的 ssh 客户端把本地 3080 端口经 SSH 连到服务器，sshd 连接 `~/.dsh/dsh.sock` 这个 Unix socket，socat（容器内）再转发给容器里的 dsh web。**全程不在服务器上占用任何 TCP 端口**，这是唯一推荐的访问方式。

### 4.1 前提（服务器侧，每次要用 web UI 时）

确认容器在跑、web + socat 已启动（见 3.3）。快速自检：

```bash
ls -la ~/.dsh/dsh.sock && docker exec dsh ss -tln | grep 3080
```

### 4.2 Windows 侧：建立隧道

**一键脚本（推荐）**：仓库提供模板 [`windows/tunnel.bat.example`](../windows/tunnel.bat.example)——复制为 `tunnel.bat`（已被 .gitignore 忽略，真实 IP/token 不会进入公开仓库），填好服务器 IP/SSH 端口/用户名后双击运行：自动建立**含断线重连**的隧道，并打开带 token 的浏览器页面；之后每次仅需按提示更新脚本里的 `DSH_TOKEN` 一行。

手动方式：Windows 10+ 自带 OpenSSH 客户端，任意终端（PowerShell / Windows Terminal / MobaXterm 本地终端均可）执行：

```powershell
ssh -N -L 3080:/home/<user>/.dsh/dsh.sock -p <SSH端口> <user>@服务器地址
```

> 注意：关闭终端窗口会断开隧道（前台 ssh 进程随窗口终止）；要"关窗口仍保活"可加 `-f` 放后台（停止用 `Get-Process ssh | Stop-Process`），或用上面的脚本（隧道在独立最小化窗口中，带自动重连）。

- `-N`：只做端口转发，不打开远程 shell。
- `-L 3080:<socket路径>`：本地 3080 ↔ 服务器上的 Unix socket。**socket 路径是服务器上的路径**（本方案中即 NFS 家目录内的 `~/.dsh/dsh.sock`）。
- 窗口保持打开即隧道保持；断开后重跑同一条命令即可。加 `-o ServerAliveInterval=30` 可抗 NAT 超时断连。
- 若提示本地 3080 被占，换 `-L 13080:...` 并相应改访问地址为 `127.0.0.1:13080`。

### 4.3 浏览器访问

打开（**必须用 `127.0.0.1`，不要写 localhost**）：

```
http://127.0.0.1:3080/?token=<web.log 里的 token>
```

- token 从服务器 `~/.dsh/web.log` 的 `dsh web:` 行获取。
- 首次访问由 token 换取认证 cookie（30 天有效），之后浏览器直接访问 `http://127.0.0.1:3080/` 即可。
- **为什么必须 127.0.0.1**：dsh 的认证 cookie 绑定 Host（authority 记录为 `127.0.0.1:3080`），并带 "Connect to this Host" 信任栅栏——用 `localhost:3080` 访问会因 Host 不匹配被拦（401）。若确实想用 localhost，需在启动 web 时追加 `--trusted-host localhost:3080`。
- CLI 不受以上影响，隧道只服务于浏览器。

### 4.4 链路自检（可选）

服务器上验证 socket 链路通不通（Windows 侧到服务器之间是标准 SSH，无需额外验证）：

```bash
curl -sS --max-time 5 --unix-socket ~/.dsh/dsh.sock http://127.0.0.1:3080/ -o /dev/null -w "HTTP %{http_code}\n"
# 期望 303 或 401（都说明 dsh 有响应、socket 链路通）
```

---

## 5. 维护

| 事项 | 操作 |
|---|---|
| web 运行日志 | 服务器 `~/.dsh/web.log`（600） |
| 容器 stdout | `docker logs dsh`（持久容器只有 sleep，基本为空；web 输出在 web.log） |
| dsh 配置/会话/凭证 | `~/.dsh`（NFS，容器内外共享同一份） |
| 镜像与容器层 | `/docker/<user>`（本地 ext4，管理员为本机各用户建的 docker data-root） |
| 悬空镜像清理 | `docker image prune` |
| GPU 状态/授权 | 宿主机 `nvidia-smi -L`；容器内 `docker exec dsh nvidia-smi -L`（应 8 卡）。GPU 授权只能在 `docker run` 时通过 `--gpus` 指定，修改需重建容器 |
| **内外版本一致性** | 若宿主机还用 `npx @deepseek-ai/dsh` 跑 CLI，版本需与容器 `dsh --version` 一致——早期版本先升级会做 storage schema 迁移，可能把另一边的会话/配置搞坏。建议统一以容器版为准 |
| 并发写注意 | 不要在容器内外**同时操作同一个 session**（`~/.dsh/storages`、`sessions` 无并发保护）；不同 session 并行无碍 |
| 旧方案 | 仓库根目录 `dsh-manage.sh`（宿主机 unshare+socat 方案）已被本容器方案取代，仅留作参考 |

---

## 6. 安全模型速查

1. **rootless docker**：daemon 以你自己的用户运行；容器内 root (uid 0) 经 userns 映射即宿主机本用户——容器进程能碰的只有你自己本来就能碰的文件，安全边界不因容器而扩大。
2. **端口零暴露**：web 的 3080 只存在于容器 netns；宿主机上任何用户 `ss -tln` 都看不到。容器里插件生态开的其他本地服务（如 subagent bridge）同样被关在 netns 里。
3. **唯一入口**：`~/.dsh/dsh.sock`（600，属主本人）+ SSH 登录。拿到 token 的前提是先能连上 SSH。
4. **token + Host 栅栏**：token 只换一次 cookie（30 天），cookie 绑定 `127.0.0.1:3080` authority，跨 Host 访问被 401 拦截。
5. **不发布端口的代价**：临时需要局域网直接访问 web UI 时不适用本方案（那需要 `-p` 发布 + 额外认证层，即社区镜像解决的问题）——如真有此需求再单独评估，默认坚持隧道。
6. **GPU 共享**：容器被授予全部 8 张 GPU，与其他用户/容器共用同一套显卡；显存、算力与驱动故障均无隔离，使用前请用 `nvidia-smi` 查看占用并做好协作。

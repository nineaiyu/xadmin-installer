# xadmin 安装管理包

## 环境依赖

- Linux x86_64
- Kernel 大于 4.0

## 安装部署

```bash
# 安装，版本是在 static.env 指定的
$ ./xadmin.sh install
```

一键脚本 `quick_start.sh` 会下载安装包并校验同 Release 的 `.md5`；校验缺失或不匹配会拒绝安装。

## 管理

| 命令 | 说明 |
|------|------|
| `./xadmin.sh install` | 安装（版本取 `static.env`） |
| `./xadmin.sh upgrade [vX.Y.Z]` | 升级（版本缺省取 `static.env`；流程见下） |
| `./xadmin.sh check_update` | 检查最新版本并发起升级 |
| `./xadmin.sh config <ntp\|init\|port\|ssl\|env\|profile\|package-profile\|plugin-isolation>` | 配置工具（NTP / 初始化 / 端口 / 证书 / 环境变量 / 模块预设 / 包级 profile / 插件隔离） |
| `./xadmin.sh config profile [core\|standard\|full]` | 查看或设置模块预设 `MODULE_PRESET`（写入 `config.txt`，重启生效） |
| `./xadmin.sh config package-profile [full\|standard\|minimal]` | 查看或设置包级 profile `PACKAGE_PROFILE`（写入 `config.txt`，重启生效；打印 `PACKAGE_DISABLE` / `VITE_PACKAGE_DISABLE` 与前端重建命令） |
| `./xadmin.sh config plugin-isolation [0\|1\|2]` | 查看或设置 `PLUGIN_ISOLATION`（给 server/celery 加 bwrap 所需的 compose `security_opt`；1=seccomp+systempaths，2=再加 apparmor=unconfined 适配 Ubuntu 24.04；默认 0，重启生效） |
| `./xadmin.sh package <verify\|list\|distro\|install\|upgrade\|remove>` | 离线 `.xadminpkg` 包与 Distro 命令（在 `xadmin-server` 容器内执行服务端 `xadmin` CLI） |
| `./xadmin.sh reconfig` | 按当前配置重建容器（`down -v` + 配置初始化） |
| `./xadmin.sh start` / `restart` / `stop` / `close` / `down` | 启停：`stop` = 全量下线（删网络，保留 bind mount 数据）；`close` 只停业务容器 |
| `./xadmin.sh status` | 查看容器状态 |
| `./xadmin.sh uninstall` | 卸载 |
| `./xadmin.sh backup_db` | 备份数据库到 `${VOLUME_DIR}/db_backup` |
| `./xadmin.sh restore_db <备份文件>` | 恢复数据库（需确认；会先停 server / celery，恢复后手动 `start`） |
| `./xadmin.sh load_image` | 从安装包加载镜像 |
| `./xadmin.sh pull_images` | 从镜像仓拉取镜像 |
| `./xadmin.sh pull [服务名]` | 拉取单个服务镜像 |
| `./xadmin.sh cmd` | 打印当前使用的 compose 命令 |
| `./xadmin.sh tail [服务名]` | 查看日志 |
| `./xadmin.sh show_services` | 列出 compose 服务 |
| `./xadmin.sh init_db` | 执行数据库迁移 |
| `./xadmin.sh raw <compose 参数>` | 透传原始 docker compose 参数 |
| `./xadmin.sh version` | 打印当前版本 |

升级脚本在迁移前先做**数据库体检**：判定为 `legacy-inplace-capable`（按域分表之前的旧库但结构可自动对齐）
时会打印完整预演并询问是否执行**原地对齐**——表改名 / 补列 / 补表 / 内容类型与存量引用重指 / 账本重写，
数据、主键、附件与自有 app 的表都保留，不需要清库重建。跳过用 `SKIP_INPLACE_ALIGN=1`（旧行为，
对按域分表之前的库会失败）；无人值守升级（CI / 演练）用 `INPLACE_ALIGN=1 ./xadmin.sh upgrade vX.Y.Z < /dev/null`
（显式开关同时跳过主确认，交互态主确认默认仍为 `n`）；二开 app 的旧引用改写见
`python manage.py legacy_rewrite_app_refs --app-path <你的 app> --tag <旧版本 tag>`。
原地对齐由目标镜像的 `legacy_align` 执行：**5.0.1 及更早镜像没有该命令**，探询会判为「无法判定」
并降级为标准路径（切分前旧库会失败），请升级到 5.0.2+（或按文档清库重建 + 回灌）。

升级末尾脚本会自动启动服务并等待容器 healthy，健康通过后才询问是否清理旧镜像（**默认保留**，
离线回滚依赖旧镜像）；健康校验失败时保留旧镜像并打印带本次备份路径的回滚指引。

> 复跑 4.2.5 → 5.x 的目标机升级还需要旧版基础镜像（`postgres:16.8` / `redis:7.4.3`）与
> `xadmin-web:4.2.5` 已同步到镜像仓；基础镜像清单见 `utils/base-images.yml`，
> web 镜像用 `gh workflow run sync-image-mirror.yml -f version=4.2.5` 补同步。

### 离线包与模块预设

`package` 子命令通过运行中的 `xadmin-server` 容器执行服务端统一 CLI（需要服务已启动；
容器未运行会给出启动指引并非零退出）：

| 子命令 | 说明 |
|--------|------|
| `./xadmin.sh package verify <file.xadminpkg> [--key <pub>]` | 校验归档完整性 / checksums / sbom / 可选 Ed25519 签名，退出码透传 |
| `./xadmin.sh package list [ARGS...]` | 列出容器内可发现的包与模块（透传服务端参数，如 `--json`） |
| `./xadmin.sh package distro <plan\|build\|verify> [ARGS...]` | 委托 `xadmin distro`；`build --output <host路径>` 与 `verify <host锁文件>` 自动在宿主与容器间搬运锁文件 |
| `./xadmin.sh package install <file.xadminpkg> [--key <pub>]` | 校验 → 解包到 `${VOLUME_DIR}/server/plugins/<id>/`（`manifest.json` 写为 `xadmin.json`，归档备份到 `server/plugins_archive`）→ 幂等追加 `XADMIN_APPS` → 重建容器并等待健康 → 容器内执行 `xadmin package install <目录> --no-install --no-enable`（migrate / load_init_json / 权限点缺口扫描 / doctor） |
| `./xadmin.sh package upgrade <file.xadminpkg> [--key <pub>]` | 同上；升级前先备份数据库（`${VOLUME_DIR}/db_backup`）与配置（`${VOLUME_DIR}/config_backup`），旧插件目录备份到 `${VOLUME_DIR}/server/plugins_backup/<id>-<时间戳>/`；失败时打印回滚指引（恢复 DB / 配置 / 插件目录 / 重启） |
| `./xadmin.sh package remove <package_id>` | 备份并移除插件目录、从 `XADMIN_APPS` 摘除对应 app，数据库表与数据保留；需清数据时按提示显式执行 `xadmin package purge <id>` |

`./xadmin.sh config profile [core|standard|full]` 读写 `config.txt` 的 `MODULE_PRESET`（默认 `full`），
与服务端 `xadmin distro --preset` 的预设名称一致；修改后重启服务生效。运行时插件宿主归 `plugin_runtime`
模块（`standard` 预设含）；前端镜像默认 `full`，裁剪需 `VITE_MODULE_PRESET=<preset>` 重建客户端镜像。

`./xadmin.sh config package-profile [full|standard|minimal]` 读写 `config.txt` 的 `PACKAGE_PROFILE`（默认空 = `full`）：
`full` 全部官方包启用；`standard` 摘除 `open_platform`、`integrations`；`minimal` 摘除全部 6 个可摘官方包
（`open_platform`、`integrations`、`message`、`dataset`、`ai`、`approval`）。服务端启动时展开为 `PACKAGE_DISABLE`
并与显式 `PACKAGE_DISABLE` 取并集；命令输出会给出对应 `VITE_PACKAGE_DISABLE=<csv>` 与客户端镜像重建命令。
注意 `demo` 依赖 `approval`、`demo-seed` 依赖全部可摘包，使用 `standard` / `minimal` 前需确保 `XADMIN_APPS` 不含 `demo`。

`./xadmin.sh config plugin-isolation [0|1|2]` 读写 `config.txt` 的 `PLUGIN_ISOLATION`（默认 `0`，不改变默认部署）：
置 `1` 后 `server` / `celery` 容器追加 `seccomp=unconfined` 与 `systempaths=unconfined` 两项 `security_opt`
（**不使用 `--privileged`、不增加 capability**），使镜像内置 `bwrap` 能在非特权容器内创建
user/mount/pid namespace 并挂载 `/proc`（适用于无 AppArmor 挂载/userns 限制的宿主，如 OrbStack）。
置 `2` 在 `1` 的基础上再追加 `apparmor=unconfined`：Ubuntu 24.04 的 Docker 默认 AppArmor 配置会拒绝
bwrap 的挂载传播（`Failed to make / slave`），即使宿主机已允许非特权 user namespace；仍不使用
`--privileged`、不增加 capability。目标机仍需允许非特权 user namespace（Ubuntu 24.04 需
`kernel.apparmor_restrict_unprivileged_userns=0` 或等价 AppArmor bwrap profile，且
`kernel.unprivileged_userns_clone=1`）；修改后 `./xadmin.sh restart` 生效。
安装、升级与 `config plugin-isolation` 时安装器会只读核查宿主上述 sysctl 并打印中文告警（不修改宿主机
配置）；未放开时 bwrap 探测失败、严格模式 fail-closed 拒绝第三方 subprocess 属预期，仍可外部提供
`XADMIN_PLUGIN_WORKER_WRAPPER`。
开启后可用容器内 `bwrap --ro-bind / / --dev /dev --proc /proc --unshare-all --die-with-parent /bin/true`
或服务端 `verify_worker_bwrap_linux.py` 复测。

## 季度镜像核对（维护流程）

本包是离线安装包形态，**没有 renovate**——第三方基础镜像（`compose/*.yml` 的
`mariadb` / `postgres` / `redis`，以及构建期的 `node` / `python` / `nginx`）版本全部手工固定，
`utils/base-images.yml` 维护「上游镜像 → 私有仓库镜像」映射。每季度按下列三步核对一次：

```bash
# 1. 生成核对表（贴进季度记录；--online 追加 registry digest，需联网与 docker）
bash scripts/check_images.sh
bash scripts/check_images.sh --online

# 2. 对照上游发布说明检查安全更新（Docker Hub / 上游 release note），
#    有更新则：改 compose 固定版本 → 同步 utils/base-images.yml → 重打私有镜像 → 安装回归

# 3. 映射完整性校验（发版前必须通过；缺映射 = 离线安装拉不到镜像）
#    CI scripts-check 已自动校验映射（每次 push / PR 跑），本地改动镜像后请再自查一次
bash scripts/check_images.sh --check-mapping
```

核对记录模板（追加到季度维护记录）：

```markdown
### 镜像核对 YYYY-QN

| 镜像 | 当前固定 | 上游最新 | 结论 |
|---|---|---|---|
| pgvector:pg17 | pg17 | pg17.x | 2026-10 F4 起替换 postgres:17.11（知识库向量检索需 vector 扩展；上游 `docker.io/pgvector/pgvector:pg17`，同 PG17 大版本数据目录兼容） |
| redis:8.10.4 | 8.10.4 | 8.10.4 | 2026-12 由 8.10.2 升级（8.10.4 修复 TLS 握手挂起、listpack 跨版本兼容与 ZRANGESTORE UAF，更新紧急度 HIGH） |
| mariadb:11.8.10 | 11.8.10 | 11.8.10 | 2026-12 由 11.8.9 升级（11.8 LTS 补丁线，2026-11-16 发布） |

- digest 记录：见 `scripts/check_images.sh --online` 输出
- 回归：安装 → 升级 → `xadmin.sh status` 全 healthy → 抽测登录与列表页
```

> 服务端仓库（xadmin-server）的镜像版本由 renovate 覆盖（`renovate.json` 的
> `config:recommended` 含 docker / docker-compose manager），本流程只针对本包。

## deploy/web：前端托管反代栈（本地构建形态）

`deploy/web/` 是自包含的前端托管 + API 反代 + acme.sh 自动签发 TLS 栈
（自 xadmin-client 仓库迁入，第三方脚本不再混入前端源码仓）。安装器主路径使用
预发布镜像 `nineaiyu/xadmin-web`（`compose/web.yml`）；需要 DOMAIN/EMAIL 自动
签发证书或前端独立部署时，进 `deploy/web/` 设 `DIST_DIR` 指向前端 `dist/` 后
`docker compose up -d --build`，用法见其 [README.md](deploy/web/README.md)。

## 配置文件说明

配置文件将会放在 /opt/xadmin/config 中

```
[root@localhost config]# tree .
.
├── config.txt       # 主配置文件
|── mariadb
|   └── mariadb.cnf  # mariadb 配置文件
├── nginx            # nginx 配置文件
│   ├── cert         # 证书目录（空；HTTPS 需先 ./xadmin.sh config ssl 导入）
│   └── lb_http_server.conf
├── README.md
└── redis
    └── redis.conf  # redis 配置文件

```

### config.txt 说明

config.txt 文件是环境变量式配置文件，会挂在到各个容器中，这样可以不必为每个容器单独设置配置文件


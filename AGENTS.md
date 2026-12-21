# AGENTS.md — xadmin-installer（离线安装器）

> 继承 [工作区根](../AGENTS.md)；优先级：用户当前指令 > 本文件 > 工作区根。
> 本仓是面向客户的交付入口，脚本出错会卡在安装 / 升级中途；改动必须过「语法门禁 + 真实流程复跑」。
> 施工前读 [playbook](../xadmin-server/docs/ai-dev-playbook.md)，按任务从
> [.agents/skills/README.md](../xadmin-server/.agents/skills/README.md) 加载 `xadmin-deploy` /
> `xadmin-installer-release`，发布顺序以 [release-channels](../xadmin-server/docs/ops/release-channels.md) 为准。

## 一、仓库地图

- `xadmin.sh`：唯一入口，`case` 共 23 个命令（install / upgrade / backup_db / restore_db / pull /
  status / down / uninstall / config / …）；**新增命令三处同步**：case、usage 帮助、README 命令表。
- `quick_start.sh`：下载 release tarball 并校验同 Release 的 `.md5`；`scripts/0_prepare.sh` ~
  `8_uninstall.sh` 为分步流程（load images → install → backup → restore → upgrade）。
- `scripts/utils.sh`：配置读写、容器健康、`perform_db_migrations`、`init_default_data`、
  `preflight_migration_check`、`ensure_pg_data_version`、`inplace_align_if_needed`、`pull_image` 等公共函数。
- `compose/`：server / celery / web / init-db / postgres / mariadb / redis / lb / network；`lb.yml`
  是 HTTPS 443 TLS 终止，`config_init/nginx/lb_http_server.conf` 是上游模板（`web:51980`）。
- `scripts/check_images.sh --check-mapping`（发版门禁）与 `utils/base-images.yml` 核对第三方镜像映射；
  `static.env` 的 `VERSION` 由 release tarball 注入（仓内 dev）；`config_init/` 是配置模板。
- `bash -n`、shellcheck、`set-u-guard.sh`（23 组 set -u / 版本 / 回滚回归）、`https-cert-guard.sh`
  的安全约定与执行命令见 [ci-gates](../xadmin-server/docs/ci-gates.md)；`.env` / `compose/.env`
  是指向 `config.txt` 的软链接，配置唯一来源为 `config.txt`。

## 二、改动红线

1. **Bash 4.2 兼容**：`*.sh` 必须通过 `bash -n` 与 `shellcheck`（warning 级）；`set -euo pipefail`；
   不用 Bash 4.4+ 构造；`set -u` 下展开空数组前先判 `${#arr[@]}`；交互确认用 `read_from_input`，
   不用裸 `read`；可选环境开关一律 `${VAR:-默认值}`，否则未设置会中止安装 / 升级；版本号入参
   必须归一化 `v` 前缀（tag 无 v，文档 `upgrade vX.Y.Z`）。
2. **配置与凭据**：配置读写只走 `get_config` / `set_config`（写回 config.txt），不硬编码路径 / 密码；
   数据库与 Redis 密码的权威定义在应用 `config.yml`，安装器只透传与兜底。`prepare_config` 收敛
   权限（config.txt 600、CONFIG_DIR 700、redis.conf / mariadb.cnf 644）；超管初始密码由
   `init_default_data` 回写 `XADMIN_ADMIN_PASSWORD`，这是唯一权威来源。
3. **镜像清单**：改第三方镜像版本要五处同步：`compose/*.yml`、`scripts/utils.sh`
   （`get_images` / `get_db_info`）、`utils/base-images.yml`、`check_images.sh --check-mapping`、
   `scripts/utils.sh` 的 `third_party_image_source`（短名 → 上游名）；漏一处就是离线安装拉不到镜像。
   `pull_image` 按三种形态拼前缀：已带 registry 原样拉、有镜像加速 / 自定义前缀拼
   `前缀/nineaiyu/...`、无前缀直连时第三方短名换上游名；`IMAGE_PULL_POLICY=Always` 强制重拉，
   拉后 retag 回本地短名。
4. **升级链路不可跳步**：`verify_upgrade_version`（当前版本 ≥ 4.2.5，非 x.y.z 如 dev 有意放行）→
   preflight（磁盘 / 容器健康 / 备份目录）→ 配置迁移 → load images → 备份 DB + 配置 → 停服 →
   `upgrade_ledger --apply` → migrate → post_upgrade → Docker 工具升级 → **启动并健康校验** →
   清镜像 → 版本落账。启动校验失败必须保留旧镜像并打印回滚指引（自动带本次 DB / 配置备份路径）；
   改这段保持幂等与「失败可回滚」。附带 `ensure_pg_data_version`（`OLD_PG_IMAGE` /
   `SKIP_PG_DATA_MIGRATION=1`）与 `inplace_align_if_needed`（不能只看退出码；`SKIP_INPLACE_ALIGN=1` /
   `INPLACE_ALIGN=1`），细节与存量库矩阵在 [upgrade-stock](../xadmin-server/docs/ops/upgrade-stock.md)。
5. **5.0 运行期约束**：`DEBUG=false` 缺 `SECRET_KEY` / `ALLOWED_HOSTS` / `CAPTCHA_TICKET_SECRET`
   即拒绝启动，安装与升级路径都由 `prepare_config` 补齐（旧配置同样要补）；镜像 `USER 1001`，
   `${VOLUME_DIR}/server/data` 属主须匹配（`ensure_data_dir_owner`）；健康检查脚本在镜像 `ops/`；
   全新库经 `is_fresh_database` 判空跳过升级前体检。`WITH_DEMO_DATA=1` 追加 `--with-demo`
   （演示账号 admin/admin123，**不是**超管 xadmin），生产默认关闭。备份分别落
   `${VOLUME_DIR}/db_backup` 与 `config_backup`。
6. **文档命令要能原样跑**：只读入口 `./xadmin.sh version` 可冒烟；该仓在 Darwin / MINGW 上直接
   拒绝执行，不要在 macOS 上假装验证了安装。发布、兼容矩阵与回滚判据见
   [upgrade-stock](../xadmin-server/docs/ops/upgrade-stock.md) 与 [release-checklist](../xadmin-server/docs/ops/release-checklist.md)。

## 三、验证与收工

- 静态：`for f in $(find . -name '*.sh' -type f); do bash -n "$f" || echo "FAIL $f"; done`；
  `bash .github/scripts/set-u-guard.sh`、`bash .github/scripts/https-cert-guard.sh`；
  `shellcheck -S warning xadmin.sh quick_start.sh scripts/*.sh .github/scripts/*.sh`；`./xadmin.sh version`；
  `bash scripts/check_images.sh --check-mapping`；合并 compose `config -q`（需给
  `VERSION` / `CONFIG_FILE` / `VOLUME_DIR` / `CONFIG_DIR`，示例见 [README](README.md)）。
- **真实流程才算完**：起干净机器跑 `install` / `upgrade` 全流程，并单独验证 HTTPS 形态
  （`HTTPS_PORT` + `curl -k https://<host>:<HTTPS_PORT>/web/health/` → `{"status": "ok"}`）。
  无环境时明确写「未做端到端验证」，不能只凭 bash -n / 单测说已通过。
- 改后端运行时代码按 server AGENTS 重载；改种子 / 数据库后按 release-checklist 做真实升级验证。
  跨仓门禁见 [ci-gates](../xadmin-server/docs/ci-gates.md)；提交 / 发版需用户明确授权。

## 四、发布通道事实卡

- **平台 / installer 交付通道**：平台 `vX.Y.Z` tag 由 `release-drafter` 生成
  `xadmin-installer-vX.Y.Z.tar.gz` + `.md5`，tarball 注入 `static.env` 的 `VERSION`；
  按 `release-channels` 的 tag 顺序与 `sync-image-mirror.yml`（server / web → docs → installer）
  同步阿里云镜像，失败用 `workflow_dispatch` 补跑，**不 rerun tag 上的旧 workflow**。
- `installer` 不做 `v*` 镜像；它的交付物是 tarball 与基础镜像 / 自有镜像映射。`static.env`
  保持 `dev`，不要手改版本。发布 / 补跑 / 清洁机验收由 `xadmin-installer-release` 负责，
  实际安装 / 升级 / 回滚由 `xadmin-deploy` 负责；**唯一矩阵**是
  [release-channels](../xadmin-server/docs/ops/release-channels.md)。未明确授权不发布。

#!/usr/bin/env bash
# 失败即退：离线安装器不允许"半装"状态继续执行（目标机 CentOS 7 自带 bash 4.2，
# 勿用 4.4 才支持的构造：set -u 下展开空数组会报 unbound，须先判 ${#arr[@]}）
set -euo pipefail
#
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

. "${BASE_DIR}/utils.sh"
. "${BASE_DIR}/2_install_docker.sh"

# ${1-}：直接执行本脚本（不经 xadmin.sh 的 install/upgrade 分支传参）时裸 $1 会在
# set -u 下以 unbound 中止，主流程的「版本确认」提示永远走不到
target=${1-}
# 版本号归一化：文档形态是 `./xadmin.sh upgrade v5.0.1`，而镜像 tag 不含 v 前缀
# （`nineaiyu/xadmin-server:5.0.1`）。不归一化会去拉 `xadmin-server:v5.0.1` 并以
# manifest unknown 失败（实测）。
target="${target#[vV]}"

# 回滚指引要引用本次升级的真实备份路径（由备份脚本回填，见 backup_db）
db_backup_file=""
backup_config_file=""

function verify_upgrade_version() {
  # 版本门槛：低于 4.2.5 的库不在原地升级范围内，需「备份 + 清库重建 + 数据回灌」。
  # 6.0.0 起旧库（4.x / 5.x）与当前迁移链不兼容，由下方大版本门禁阻断；
  # 口径见 xadmin-server docs/ops/upgrade-stock.md
  required_version="4.2.5"
  current_version=$(get_config CURRENT_VERSION)
  # 两侧都归一化 v 前缀：CURRENT_VERSION 由 set_current_version 写入（不带 v），
  # 早期写法用 ^v 匹配会让本函数恒早退（门禁形同不存在）
  current_version="${current_version#[vV]}"

  if [[ -z "${current_version}" ]]; then
    log_error "The current version is not detected, please check"
    exit 1
  fi

  if ! [[ "${current_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    log_warn "当前版本号 '${current_version}' 非 x.y.z 形态，跳过升级基线校验"
    return
  fi

  if [ "$(printf '%s\n' "$required_version" "$current_version" | sort -V | head -n1)" != "$required_version" ]; then
    log_error "Your current version does not meet the minimum requirements. Please upgrade to ${required_version}"
    log_error "Older databases cannot be upgraded in place: see xadmin-server docs/ops/upgrade-stock.md"
    exit 1
  fi

  # 6.0.0 大版本（ADR-113）：ldap / ops_monitor / datamask 模型与表迁入官方源码插件包
  # （ldap_ldapuserbinding / ops_monitor_monitor* / datamask_datamaskrule），不兼容旧表名 / 旧数据。
  # 目标 >= 6.0.0 且当前 < 6.0.0 时不支持原地升级，统一引导备份 + 清库重建 + 回灌。
  local target_version="${to_version:-${VERSION:-}}"
  target_version="${target_version#[vV]}"
  if [[ "${target_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] &&
    [ "$(printf '%s\n' "6.0.0" "${target_version}" | sort -V | head -n1)" = "6.0.0" ] &&
    [ "$(printf '%s\n' "${current_version}" "6.0.0" | sort -V | head -n1)" != "6.0.0" ]; then
    log_error "6.0.0 is a breaking major release: ldap / ops_monitor / datamask models and tables moved into official source plugin packages, and old table names / data are not compatible (ADR-113)."
    log_error "In-place upgrade is not supported. Back up, then clean rebuild + re-import (xadmin-server docs/ops/upgrade-stock.md §3/§5)."
    exit 1
  fi
}

function preflight_check() {
  warn_plugin_isolation_host_restrictions || true
  echo_yellow "\nPreflight checks"
  # 1) 磁盘空间：镜像加载 + 数据库体积余量（低于 5 GiB 中止）
  local volume_dir
  volume_dir=$(get_config VOLUME_DIR)
  local check_path="${volume_dir:-/}"
  local avail_kb
  avail_kb=$(df -Pk "${check_path}" 2>/dev/null | awk 'NR==2 {print $4}')
  if [[ -n "${avail_kb}" && "${avail_kb}" -lt 5242880 ]]; then
    log_error "Insufficient disk space at ${check_path} (need >= 5 GiB). Free space before upgrading."
    exit 1
  fi
  echo "  - disk space ok (>= 5 GiB at ${check_path})"
  # 2) 关键容器健康（unhealthy 时人工确认；未运行视为冷升级放行）
  local name status
  for name in xadmin-postgresql xadmin-redis; do
    status=$(docker inspect -f '{{.State.Health.Status}}' "${name}" 2>/dev/null || true)
    if [[ -n "${status}" && "${status}" != "healthy" ]]; then
      confirm="n"
      read_from_input confirm "Container ${name} is '${status}'. Continue anyway?" "y/n" "${confirm}"
      [[ "${confirm}" == "y" ]] || exit 1
    fi
  done
  echo "  - key containers healthy (or confirmed)"
  # 3) 备份目录可写（升级流程依赖数据库备份产物）
  local backup_dir="${volume_dir}/db_backup"
  mkdir -p "${backup_dir}" 2>/dev/null || {
    log_error "Backup directory is not writable: ${backup_dir}"
    exit 1
  }
  echo "  - backup dir writable: ${backup_dir}"
}

function check_and_set_config() {
  local config_key=$1
  local default_value=$2
  local current_value
  current_value=$(get_config "${config_key}")
  if [ -z "${current_value}" ]; then
    set_config ${config_key} "${default_value}"
  fi
}

function upgrade_config() {
  if check_root; then
    check_docker_start
  fi
  if ! docker ps &>/dev/null; then
    log_error "Docker is not running, please install and start"
    exit 1
  fi
  local containers=("xadmin-nginx" "xadmin-lb")
  for container in "${containers[@]}"; do
    if docker ps -a | grep ${container} &>/dev/null; then
      docker stop ${container} &>/dev/null
      docker rm ${container} &>/dev/null
    fi
  done

  check_and_set_config "CURRENT_VERSION" "${VERSION}"
  check_and_set_config "CLIENT_MAX_BODY_SIZE" "4096m"
  check_and_set_config "SERVER_HOSTNAME" "${HOSTNAME}"
  check_and_set_config "USE_LB" "1"
}

function clean_file() {
  volume_dir=$(get_config VOLUME_DIR)
  if [[ -f "${volume_dir}/server/data/flower" ]]; then
    rm -f "${volume_dir}/server/data/flower"
  fi
  if [[ -f "${volume_dir}/server/data/flower.db" ]]; then
    rm -f "${volume_dir}/server/data/flower.db"
  fi
}


function migrate_config() {
  prepare_config
}

function update_config_if_need() {
  migrate_config
  upgrade_config
  clean_file
}

function backup_config() {
  VOLUME_DIR=$(get_config VOLUME_DIR)
  BACKUP_DIR="${VOLUME_DIR}/db_backup"
  CURRENT_VERSION=$(get_config CURRENT_VERSION)
  backup_config_file="${BACKUP_DIR}/config-${CURRENT_VERSION}-$(date +%F_%T).conf"
  if [[ ! -d ${BACKUP_DIR} ]]; then
    mkdir -p ${BACKUP_DIR}
  fi
  cp "${CONFIG_FILE}" "${backup_config_file}"
  echo "Back up to ${backup_config_file}"
}

function backup_db() {
  # 可选环境开关必须带默认值：脚本以 set -u 运行，未设置时直接引用会中止升级
  # （实测：`./xadmin.sh upgrade 5.0.1` 走到「3. Backup database」即 unbound 退出）
  if [[ "${SKIP_BACKUP_DB:-0}" != "1" ]]; then
    local backup_out
    backup_out=$(mktemp)
    if ! DB_BACKUP_FILE_OUT="${backup_out}" bash "${SCRIPT_DIR}/5_db_backup.sh"; then
      rm -f "${backup_out}"
      confirm="n"
      read_from_input confirm "Failed to backup the database. Continue to upgrade?" "y/n" "${confirm}"
      if [[ "${confirm}" == "n" ]]; then
        exit 1
      fi
      return
    fi
    db_backup_file=$(cat "${backup_out}" 2>/dev/null || true)
    rm -f "${backup_out}"
  else
    echo "SKIP_BACKUP_DB=${SKIP_BACKUP_DB:-0}, Skip database backup"
  fi
}

function db_migrations() {
  if docker ps | grep -E "server"&>/dev/null; then
    confirm="y"
    read_from_input confirm "Detected that the xAdmin container is running. Do you want to close the container and continue to upgrade?" "y/n" "${confirm}"
    if [[ "${confirm}" == "y" ]]; then
      echo
      cd "${PROJECT_DIR}" || exit 1
      # 停服会删除容器：先记下运行中的 PG 镜像，供大版本数据目录迁移用作导出源（如 4.x 的 PG16）
      OLD_PG_IMAGE=$(docker inspect -f '{{.Config.Image}}' xadmin-postgresql 2> /dev/null || true)
      export OLD_PG_IMAGE
      bash ./xadmin.sh stop
      sleep 2s
      # 大版本（pg16 → pg17）的数据目录不兼容：先导出 → 新目录初始化 → 恢复，再走迁移
      ensure_pg_data_version
      echo
    else
      exit 1
    fi
  fi
  if ! perform_db_migrations; then
    log_error "Failed to change the table structure!"
    confirm="n"
    read_from_input confirm "Failed to change the table structure. Continue to upgrade?" "y/n" "${confirm}"
    if [[ "${confirm}" != "y" ]]; then
      exit 1
    fi
  fi

  # 升级后数据补全（种子/权限点/语言包/配置缓存，幂等）：漏做会出现「新入口 403 / 文案回退英文」
  if ! docker exec -i xadmin-server bash -c 'python manage.py post_upgrade'; then
    log_warn "Post-upgrade tasks failed; run manually: docker exec -i xadmin-server python manage.py post_upgrade"
  fi
}

function clean_images() {
  current_version=$(get_config CURRENT_VERSION)
  if [[ "${current_version}" != "${to_version}" ]]; then
    # 无匹配镜像时 grep 返回 1；脚本以 set -e 运行，不兜底会让升级在此静默中止
    old_images=$(docker images --format "{{.Repository}}:{{.Tag}}" | grep "nineaiyu/" | grep "${current_version}" || true)
    if [[ -n "${old_images}" ]]; then
      # 旧镜像是离线现场唯一的回滚路径，必须在新版本通过启动验证之后由用户
      # 显式确认；默认 n，回车不会删除。
      confirm="n"
      read_from_input confirm "Old images are kept for rollback. Clean them up now?" "y/n" "${confirm}"
      if [[ "${confirm}" == "y" ]]; then
        echo "${old_images}" | xargs docker rmi -f
      else
        echo "Old images kept: ${old_images}"
      fi
    fi
  fi
}

# wait_container_healthy 已上移 utils.sh：备份/恢复/迁移等脚本同样需要有界健康等待，
# 7_upgrade.sh 经 source utils.sh 继续可用

# 有限重试探测应用健康端点：容器 healthy 后 celery_status 仍可能短暂为 false（启动抖动），
# 核心依赖（status / db / redis）必须为 true；celery 未裁剪（CELERY_ENABLED != 0）时同时
# 要求 celery_status 为 true。超时返回 1，由 verify_app_health 触发回滚指引，不无限阻塞。
function wait_app_health_api() {
  local attempts=${1:-12} interval=${2:-5} waited=0 body celery_required=1 enabled
  enabled=$(get_config CELERY_ENABLED)
  if [[ "${enabled}" == "0" ]]; then
    celery_required=0
  fi
  while (( waited < attempts )); do
    body=$(docker exec xadmin-server curl -fsL --max-time 10 http://localhost:8896/api/common/api/health 2>/dev/null || true)
    if grep -Eq '"status"[[:space:]]*:[[:space:]]*true' <<<"${body}" \
      && grep -Eq '"db_status"[[:space:]]*:[[:space:]]*true' <<<"${body}" \
      && grep -Eq '"redis_status"[[:space:]]*:[[:space:]]*true' <<<"${body}" \
      && { [[ "${celery_required}" == "0" ]] || grep -Eq '"celery_status"[[:space:]]*:[[:space:]]*true' <<<"${body}"; }; then
      return 0
    fi
    waited=$((waited + 1))
    if (( waited < attempts )); then
      sleep "${interval}"
    fi
  done
  log_error "API health check did not become ready (status / db_status / redis_status / celery_status)"
  return 1
}

function verify_app_health() {
  local name enabled celery_found=0
  # server 是硬性要求：升级后不在运行列表即失败
  if ! docker ps --format '{{.Names}}' | grep -qx "xadmin-server"; then
    log_error "xadmin-server is not running after upgrade"
    return 1
  fi
  wait_container_healthy xadmin-server 300 || return 1

  # celery 是否「应当运行」按 CELERY_ENABLED 配置判定（=0 为模块裁剪），容器名按
  # 候选名单适配单容器（xadmin-celery）与拆分（worker/heavy/beat）两种形态。
  # 此前写死三个开发栈容器名，安装器形态下一个都匹配不到——celery 挂死也会被
  # 当「被裁剪」静默跳过，升级可绿灯结束而 celery 已死。
  for name in $(celery_container_candidates); do
    if docker ps --format '{{.Names}}' | grep -qx "${name}"; then
      celery_found=1
      wait_container_healthy "${name}" 300 || return 1
    fi
  done
  enabled=$(get_config CELERY_ENABLED)
  if [[ "${celery_found}" != "1" && "${enabled}" != "0" ]]; then
    log_error "celery is enabled but no celery container is running after upgrade"
    return 1
  fi

  # web 与 celery 同口径：WEB_ENABLED=0 视为裁剪，否则不在运行列表即失败
  if docker ps --format '{{.Names}}' | grep -qx "xadmin-web"; then
    wait_container_healthy xadmin-web 300 || return 1
  else
    enabled=$(get_config WEB_ENABLED)
    if [[ "${enabled}" != "0" ]]; then
      log_error "web is enabled but xadmin-web is not running after upgrade"
      return 1
    fi
  fi
  echo "  - containers are healthy"
  wait_app_health_api || return 1
  echo "  - API health verified (status / db / redis / celery)"
}

function start_and_verify() {
  echo_yellow "\n7. Start and verify"
  cd "${PROJECT_DIR}" || exit 1
  if ! bash ./xadmin.sh start; then
    log_error "Unable to start services after upgrade"
    return 1
  fi
  if ! verify_app_health; then
    log_error "The new version failed health verification; old images are kept for rollback."
    return 1
  fi
}

function print_rollback_guide() {
  echo_yellow "Rollback (if the new version is abnormal):"
  echo "  1) Stop services:  bash ./xadmin.sh stop"
  if [[ -n "${db_backup_file}" ]]; then
    echo "  2) Restore database: bash ${BASE_DIR}/6_db_restore.sh ${db_backup_file}"
  else
    echo "  2) Restore database: bash ${BASE_DIR}/6_db_restore.sh <this-upgrade DB backup in ${VOLUME_DIR}/db_backup>"
  fi
  if [[ -n "${backup_config_file}" ]]; then
    echo "  3) Restore config:  cp ${backup_config_file} ${CONFIG_FILE}"
  else
    echo "  3) Restore config:  cp <config backup printed above> ${CONFIG_FILE}"
  fi
  echo "  4) Revert VERSION in static.env and re-run ${BASE_DIR}/3_load_images.sh, then ./xadmin.sh start"
  echo "  Note: old images are kept unless you explicitly cleaned them; offline rollback needs them."
  echo -e "\n"
}

function upgrade_docker() {
  if check_root && [[ -f "/usr/local/bin/docker" ]]; then
    if ! /usr/local/bin/docker -v | grep ${DOCKER_VERSION} &>/dev/null; then
      echo -e "$(docker -v) \033[33m-->\033[0m Docker version \033[32m${DOCKER_VERSION}\033[0m"
      confirm="n"
      read_from_input confirm "Do you need upgrade Docker binaries?" "y/n" "${confirm}"
      if [[ "${confirm}" == "y" ]]; then
        echo
        cd "${PROJECT_DIR}" || exit 1
        bash ./xadmin.sh down
        sleep 2s
        echo
        systemctl stop docker
        cd "${BASE_DIR}" || exit 1
        install_docker
        check_docker_install
        check_docker_start
      fi
    fi
  fi
}

function upgrade_compose() {
  if check_root && [[ -f "/usr/local/libexec/docker/cli-plugins/docker-compose" || -f "${HOME:-/root}/.docker/cli-plugins/docker-compose" ]]; then
    if ! docker compose version | grep ${DOCKER_COMPOSE_VERSION} &>/dev/null; then
      echo
      echo -e "$(docker compose version) \033[33m-->\033[0m Docker Compose version \033[32m${DOCKER_COMPOSE_VERSION}\033[0m"
      confirm="n"
      read_from_input confirm "Do you need upgrade Docker Compose?" "y/n" "${confirm}"
      if [[ "${confirm}" == "y" ]]; then
        echo
        cd "${BASE_DIR}" || exit 1
        check_compose_install
        check_docker_compose
      fi
    fi
  fi
}

function confirm_upgrade() {
  local to_version=$1 confirm="n"
  if [[ -z "${to_version}" ]]; then
    return 1
  fi
  # 无人值守（CI / 演练 / 灾备脚本）显式设置 UPGRADE_UNATTENDED=1 时跳过主确认：
  # 与文档「UPGRADE_UNATTENDED=1 ./xadmin.sh upgrade vX.Y.Z 直接执行」口径一致，
  # 否则 stdin 关闭（/dev/null）会按默认 n 退出 3，无人值守永远走不到预检。
  if [[ "${UPGRADE_UNATTENDED:-0}" == "1" ]]; then
    return 0
  fi
  read_from_input confirm "Are you sure you want to update the current version to ${to_version} ?" "y/n" "${confirm}"
  [[ "${confirm}" == "y" ]]
}

function main() {
  # 升级是停服+迁移的重操作：主确认默认 n（回车不升级），与 clean_images /
  # preflight 的确认口径一致；无人值守自动化走 UPGRADE_UNATTENDED=1 等显式开关（跳过主确认）
  to_version="${VERSION}"
  if [[ -n "${target}" ]]; then
    to_version="${target}"
  fi

  if ! confirm_upgrade "${to_version}"; then
    exit 3
  fi

  if [[ "${to_version}" && "${to_version}" != "${VERSION}" ]]; then
    sed -i "s@VERSION=.*@VERSION=${to_version}@g" "${PROJECT_DIR}/static.env"
    export VERSION=${to_version}
  fi
  echo
  verify_upgrade_version
  preflight_check
  update_config_if_need
  echo
  check_compose_install

  echo_yellow "\n2. Loading Docker Image"
  bash "${BASE_DIR}/3_load_images.sh"

  echo_yellow "\n3. Backup database"
  backup_db

  echo_yellow "\n4. Backup Configuration File"
  backup_config

  echo_yellow "\n5. Apply database changes"
  echo "Changing database schema may take a while, please wait patiently"
  db_migrations

  echo_yellow "\n6. Upgrade Docker"
  upgrade_docker
  upgrade_compose

  # 启动并校验健康：失败时旧镜像仍在，按下方指引可完整回滚；健康通过后才询问清理
  if ! start_and_verify; then
    print_rollback_guide
    exit 1
  fi

  echo_yellow "\n8. Cleanup Image"
  clean_images

  installation_log "upgrade"

  echo_yellow "\n9. Upgrade successfully. The new version is running and healthy"
  echo "Manage services: cd ${PROJECT_DIR} && ./xadmin.sh status"
  echo
  print_rollback_guide
  set_current_version
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
  main
fi

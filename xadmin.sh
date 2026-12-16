#!/usr/bin/env bash
# 失败即退：离线安装器不允许"半装"状态继续执行（目标机 CentOS 7 自带 bash 4.2，
# 勿用 4.4 才支持的构造：set -u 下展开空数组会报 unbound，须先判 ${#arr[@]}）
set -euo pipefail
#
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

cd "${PROJECT_DIR}" || exit 1

. "${PROJECT_DIR}/scripts/utils.sh"

action=${1-}
target=${2-}
args=("$@")

function check_config_file() {
  if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "未找到配置文件: ${CONFIG_FILE}"
    return 3
  fi
  if [[ -f .env ]]; then
    if [[ "$(readlink .env 2>/dev/null)" != "${CONFIG_FILE}" ]]; then
      echo ".env 软连接存在问题, 重新更新"
      rm -f .env
    fi
  fi

  if [[ ! -f ".env" ]]; then
    ln -s "${CONFIG_FILE}" .env
  fi

  if [[ ! -f "./compose/.env" ]]; then
    ln -s "${CONFIG_FILE}" ./compose/.env
  fi
}

function pre_check() {
  check_config_file || return 3
}

function usage() {
  echo "xAdmin Deployment Management Script"
  echo
  echo "Usage: "
  echo "  ./xadmin.sh [COMMAND] [ARGS...]"
  echo "  ./xadmin.sh --help"
  echo
  echo "Installation Commands: "
  echo "  install           Install xAdmin"
  echo "  upgrade           Upgrade xAdmin"
  echo
  echo "Management Commands: "
  echo "  config            Configuration  Tools"
  echo "  package           Offline package tools (verify|list|distro|install|upgrade|remove)"
  echo "  reconfig          Recreate containers with current configuration"
  echo "  start             Start     xAdmin"
  echo "  stop              Stop      xAdmin"
  echo "  restart           Restart   xAdmin"
  echo "  status            Check     xAdmin"
  echo "  down              Offline   xAdmin"
  echo "  uninstall         Uninstall xAdmin"
  echo
  echo "More Commands: "
  echo "  check_update      Check latest version"
  echo "  load_image        Loading docker image"
  echo "  pull_images       Pull docker image from registry"
  echo "  pull [service]    Pull single service image"
  echo "  close [service]   Stop services (keep containers)"
  echo "  backup_db         Backup database"
  echo "  restore_db [file] Data recovery through database backup file"
  echo "  raw               Execute the original docker compose command"
  echo "  tail [service]    View log"
  echo "  cmd               Print the docker compose command in use"
  echo "  show_services     List compose services"
  echo "  init_db           Initialize database data"
  echo "  version           Print current version"
  echo
  echo "Note: stop (no args) = down (stop containers, remove networks; volumes/bind mounts kept)."
  echo "      use close for a plain stop (keep containers); uninstall for full cleanup."
  echo
}

function service_to_docker_name() {
  service=$1
  # 本产品容器名恒为 xadmin- 前缀（历史上游项目的 jms 特判已随迁移删除）
  echo "xadmin-${service}"
}

EXE=""

function start() {
  ${EXE} up -d
}

function stop() {
  if [[ -n "${target}" ]]; then
    ${EXE} stop "${target}" && ${EXE} rm -f "${target}"
    return
  fi
  # 停容器 + 删网络即可全量下线（restart 依赖本路径）；数据全在 bind mount，
  # 不需要 -v 删卷——「stop」不应带销毁性语义（要彻底清理走 down / uninstall）
  ${EXE} down
}

function close() {
  if [[ -n "${target}" ]]; then
    ${EXE} stop "${target}"
    return
  fi
  services=$(get_docker_compose_services ignore_db)
  for i in ${services}; do
    ${EXE} stop "${i}"
  done
}

function pull() {
   if [[ -n "${target}" ]]; then
    ${EXE} pull "${target}"
    return
  fi
  ${EXE} pull
}

function restart() {
  stop
  echo -e "\n"
  start
}

function check_update() {
  current_version=$(get_current_version)
  # 离线目标机（本安装包的主场景）上 get_latest_version 的 curl/grep 管道必然非零，
  # 赋值语句会把该退出码放大成 set -e 中止：用户只看到裸退出码、没有任何原因说明
  tmp_version=$(get_latest_version || true)
  if [[ -z "${tmp_version}" ]]; then
    log_error "Failed to fetch the latest version; check access to api.github.com (or upgrade manually)"
    exit 1
  fi
  latest_version=${tmp_version/v/}
  if [[ "${current_version}" == "${latest_version}" ]]; then
    echo_green "The current version is up to date: ${latest_version}"
    echo
    return
  fi
  if [[ -n "${latest_version}" ]] && [[ ${tmp_version} =~ v.* ]]; then
    echo_yellow "The current version is : ${current_version}"
    echo_green  "The latest  version is : ${latest_version}"
    echo
    bash "${SCRIPT_DIR}/7_upgrade.sh" "${latest_version}"
  else
    exit 1
  fi
}

function main() {
  # 平台不支持必须以非零退出：exit 0 会被脚本化调用（curl|bash 的守护脚本、
  # 自动化等）误判为「执行成功/已装好」；退出码 0 只属于真正的成功
  if [[ "${OS}" == 'Darwin' ]]; then
    echo
    echo "Unsupported Operating System Error"
    exit 1
  fi
  if [[ "${OS}" =~ MINGW.* ]]; then
    echo
    echo "Unsupported Operating System Error"
    exit 1
  fi

  if [[ "${action}" == "help" || "${action}" == "h" || "${action}" == "-h" || "${action}" == "--help" ]]; then
    echo ""
  elif [[ "${action}" == "install" || "${action}" == "config" ]]; then
    # 只有「不需要已有部署」的两条命令走这里。reconfig 要用 ${EXE} 下线旧编排，
    # 必须进下面的分支取值：留在本组会让 ${EXE} 保持空串，`${EXE} down -v` 退化成
    # 执行命令 `down`（command not found，退出码 127），reconfig 恒失败
    echo ""
  else
    pre_check || return 3
    EXE=$(get_docker_compose_cmd_line)
  fi
  case "${action}" in
  install)
    bash "${SCRIPT_DIR}/4_install_xadmin.sh"
    ;;
  upgrade)
    bash "${SCRIPT_DIR}/7_upgrade.sh" "$target"
    ;;
  check_update)
    check_update
    ;;
  config)
    if [[ ${#args[@]} -gt 1 ]]; then
      bash "${SCRIPT_DIR}/config.sh" "${args[@]:1}"
    else
      bash "${SCRIPT_DIR}/config.sh" "$target"
    fi
    ;;
  package)
    if [[ ${#args[@]} -gt 1 ]]; then
      bash "${SCRIPT_DIR}/9_package.sh" "${args[@]:1}"
    else
      bash "${SCRIPT_DIR}/9_package.sh"
    fi
    ;;
  reconfig)
    ${EXE} down -v
    bash "${SCRIPT_DIR}/1_config_xadmin.sh"
    ;;
  start)
    start
    ;;
  restart)
    restart
    ;;
  stop)
    stop
    ;;
  pull)
    pull
    ;;
  close)
    close
    ;;
  status)
    ${EXE} ps
    ;;
  down)
    if [[ -z "${target}" ]]; then
      ${EXE} down -v
    else
      ${EXE} stop "${target}" && ${EXE} rm -f "${target}"
    fi
    ;;
  uninstall)
    bash "${SCRIPT_DIR}/8_uninstall.sh"
    ;;
  backup_db)
    bash "${SCRIPT_DIR}/5_db_backup.sh"
    ;;
  restore_db)
    bash "${SCRIPT_DIR}/6_db_restore.sh" "$target"
    ;;
  load_image)
    bash "${SCRIPT_DIR}/3_load_images.sh"
    ;;
  pull_images)
    pull_images
    ;;
  cmd)
    echo "${EXE}"
    ;;
  tail)
    if [[ -z "${target}" ]]; then
      ${EXE} logs --tail 100 -f
    else
      docker_name=$(service_to_docker_name "${target}")
      docker logs -f "${docker_name}" --tail 100
    fi
    ;;
  show_services)
    get_docker_compose_services
    ;;
  init_db)
    perform_db_migrations
    ;;
  raw)
    ${EXE} "${args[@]:1}"
    ;;
  version)
    get_current_version
    ;;
  help)
    usage
    ;;
  --help)
    usage
    ;;
  -h)
    usage
    ;;
  *)
    echo "No such command: ${action}"
    usage
    ;;
  esac
}

main "$@"

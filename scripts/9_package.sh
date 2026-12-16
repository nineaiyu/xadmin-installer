#!/usr/bin/env bash
# 失败即退：离线安装器不允许"半装"状态继续执行（目标机 CentOS 7 自带 bash 4.2，
# 勿用 4.4 才支持的构造：set -u 下展开空数组会报 unbound，须先判 ${#arr[@]}）
set -euo pipefail
#
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

. "${BASE_DIR}/utils.sh"

CONTAINER_NAME="xadmin-server"
CONTAINER_PLUGIN_ROOT="/data/xadmin-server/plugins"

STAGE_DIRS=()
STAGE_DIR=""
STAGE_ARCHIVE=""
STAGE_KEY=""
ARCHIVE=""
PUBKEY=""
PACKAGE_ID=""
PACKAGE_VERSION=""
PACKAGE_APPS=""
VOLUME_DIR_PATH=""
PLUGINS_ROOT=""
PLUGINS_BACKUP_ROOT=""
PLUGINS_ARCHIVE_ROOT=""
RUNTIME_USER=""
ARCHIVE_BACKUP_FILE=""
PLUGIN_BACKUP_DIR=""
CONFIG_BACKUP_FILE=""
DB_BACKUP_FILE=""

function usage() {
  echo "Usage:"
  echo "  ./xadmin.sh package verify <file.xadminpkg> [--key <pubkey>]"
  echo "  ./xadmin.sh package list [ARGS...]"
  echo "  ./xadmin.sh package distro <plan|build|verify> [ARGS...]"
  echo "  ./xadmin.sh package install <file.xadminpkg> [--key <pubkey>]"
  echo "  ./xadmin.sh package upgrade <file.xadminpkg> [--key <pubkey>]"
  echo "  ./xadmin.sh package remove <package_id>"
}

function cleanup_stage_dirs() {
  local dir
  if [[ ${#STAGE_DIRS[@]} -eq 0 ]]; then
    return 0
  fi
  for dir in "${STAGE_DIRS[@]}"; do
    docker exec "${CONTAINER_NAME}" rm -rf "${dir}" >/dev/null 2>&1 || true
  done
}

trap cleanup_stage_dirs EXIT

function ensure_server_running() {
  if ! command -v docker >/dev/null 2>&1; then
    log_error "docker is not installed or not found in PATH"
    return 1
  fi
  if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "${CONTAINER_NAME}"; then
    log_error "Container ${CONTAINER_NAME} is not running; package commands run inside it"
    log_error "Start xadmin first: cd ${PROJECT_DIR} && ./xadmin.sh start"
    log_error "If it failed to start, check: docker logs ${CONTAINER_NAME}"
    return 1
  fi
}

function absolute_path() {
  local path=$1 dir base
  if [[ -d "${path}" ]]; then
    (cd "${path}" && pwd)
    return
  fi
  dir="$(dirname "${path}")"
  base="$(basename "${path}")"
  if [[ -d "${dir}" ]]; then
    printf '%s/%s\n' "$(cd "${dir}" && pwd)" "${base}"
  else
    printf '%s\n' "${path}"
  fi
}

function parse_archive_args() {
  ARCHIVE=""
  PUBKEY=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --key)
      shift
      if [[ $# -eq 0 || -z "${1:-}" ]]; then
        log_error "--key requires a public key file path"
        exit 1
      fi
      PUBKEY=$1
      ;;
    --key=*)
      PUBKEY="${1#--key=}"
      if [[ -z "${PUBKEY}" ]]; then
        log_error "--key requires a public key file path"
        exit 1
      fi
      ;;
    -*)
      log_error "Unknown option: $1"
      exit 1
      ;;
    *)
      if [[ -n "${ARCHIVE}" ]]; then
        log_error "Unexpected argument: $1"
        exit 1
      fi
      ARCHIVE=$1
      ;;
    esac
    shift
  done
  if [[ -z "${ARCHIVE}" ]]; then
    log_error "Missing .xadminpkg archive path"
    usage
    exit 1
  fi
  if [[ ! -f "${ARCHIVE}" ]]; then
    log_error "Package archive not found: ${ARCHIVE}"
    exit 1
  fi
  ARCHIVE="$(absolute_path "${ARCHIVE}")"
  if [[ -n "${PUBKEY}" ]]; then
    if [[ ! -f "${PUBKEY}" ]]; then
      log_error "Public key file not found: ${PUBKEY}"
      exit 1
    fi
    PUBKEY="$(absolute_path "${PUBKEY}")"
  fi
}

function stage_package_files() {
  local archive=$1 key=${2-} suffix dir
  suffix="$(random_str 8)"
  dir="/tmp/xadmin-package-${suffix}"
  if ! docker exec "${CONTAINER_NAME}" mkdir -p "${dir}"; then
    log_error "Failed to create temporary directory in ${CONTAINER_NAME}"
    return 1
  fi
  STAGE_DIRS+=("${dir}")
  STAGE_ARCHIVE="${dir}/package.xadminpkg"
  STAGE_KEY=""
  if ! docker cp "${archive}" "${CONTAINER_NAME}:${STAGE_ARCHIVE}"; then
    log_error "Failed to copy archive into ${CONTAINER_NAME}: ${archive}"
    return 1
  fi
  if [[ -n "${key}" ]]; then
    STAGE_KEY="${dir}/public_key.ed25519"
    if ! docker cp "${key}" "${CONTAINER_NAME}:${STAGE_KEY}"; then
      log_error "Failed to copy public key into ${CONTAINER_NAME}: ${key}"
      return 1
    fi
  fi
}

function run_xadmin_cli() {
  docker exec -i "${CONTAINER_NAME}" python manage.py xadmin "$@"
}

function verify_staged_archive() {
  local -a cli_args=(package verify "${STAGE_ARCHIVE}")
  if [[ -n "${STAGE_KEY}" ]]; then
    cli_args+=(--key "${STAGE_KEY}")
  fi
  run_xadmin_cli "${cli_args[@]}"
}

function read_archive_manifest() {
  local output
  if ! output=$(docker exec -i "${CONTAINER_NAME}" python - "${STAGE_ARCHIVE}" <<'PY'
import json
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as archive:
    data = json.loads(archive.read("manifest.json").decode("utf-8"))
backend = data.get("backend") or {}
apps = backend.get("apps") or []
print(data.get("id") or "")
print(data.get("version") or "")
print(",".join(str(app) for app in apps))
PY
  ); then
    log_error "Failed to read manifest.json from the package archive"
    return 1
  fi
  PACKAGE_ID=$(printf '%s\n' "${output}" | sed -n '1p')
  PACKAGE_VERSION=$(printf '%s\n' "${output}" | sed -n '2p')
  PACKAGE_APPS=$(printf '%s\n' "${output}" | sed -n '3p')
  if [[ -z "${PACKAGE_ID}" || ! "${PACKAGE_ID}" =~ ^[a-z][a-z0-9_-]*$ ]]; then
    log_error "Invalid package id in manifest.json: '${PACKAGE_ID}'"
    return 1
  fi
  if [[ -n "${PACKAGE_APPS}" && ! "${PACKAGE_APPS}" =~ ^[a-z][a-z0-9_]*(,[a-z][a-z0-9_]*)*$ ]]; then
    log_error "Invalid app labels in manifest.json: '${PACKAGE_APPS}'"
    return 1
  fi
}

function verify_and_inspect_package() {
  ensure_server_running || return 1
  stage_package_files "${ARCHIVE}" "${PUBKEY}" || return 1
  local rc=0
  verify_staged_archive || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    log_error "Package verification failed: ${ARCHIVE}"
    return "${rc}"
  fi
  read_archive_manifest || return 1
}

function ensure_runtime_user() {
  local image user
  RUNTIME_USER="1001:1001"
  for image in "nineaiyu/xadmin-server:$(get_current_version)" "nineaiyu/xadmin-server:${VERSION}"; do
    if docker image inspect "${image}" >/dev/null 2>&1; then
      user=$(docker image inspect -f '{{.Config.User}}' "${image}" 2>/dev/null || true)
      if [[ -n "${user}" ]]; then
        if [[ "${user}" != *:* ]]; then
          user="${user}:${user}"
        fi
        RUNTIME_USER="${user}"
        break
      fi
    fi
  done
}

function chown_to_runtime_user() {
  local path=$1 current_owner
  if [[ -z "${RUNTIME_USER}" ]]; then
    ensure_runtime_user
  fi
  current_owner=$(stat -c '%u:%g' "${path}" 2>/dev/null || true)
  if [[ "${current_owner}" == "${RUNTIME_USER}" ]]; then
    return 0
  fi
  if ! chown -R "${RUNTIME_USER}" "${path}" 2>/dev/null; then
    log_warn "Failed to change owner of ${path} to ${RUNTIME_USER}; container (uid 1001) may be unable to write plugins"
  fi
}

function prepare_plugin_storage() {
  local volume_dir
  volume_dir=$(get_config VOLUME_DIR)
  if [[ -z "${volume_dir}" ]]; then
    log_error "VOLUME_DIR is not configured in ${CONFIG_FILE}"
    return 1
  fi
  VOLUME_DIR_PATH="${volume_dir}"
  PLUGINS_ROOT="${volume_dir}/server/plugins"
  PLUGINS_BACKUP_ROOT="${volume_dir}/server/plugins_backup"
  PLUGINS_ARCHIVE_ROOT="${volume_dir}/server/plugins_archive"
  if ! mkdir -p "${PLUGINS_ROOT}" "${PLUGINS_BACKUP_ROOT}" "${PLUGINS_ARCHIVE_ROOT}"; then
    log_error "Failed to create plugin storage directories under ${volume_dir}/server"
    return 1
  fi
  chmod 755 "${PLUGINS_ROOT}" "${PLUGINS_BACKUP_ROOT}" "${PLUGINS_ARCHIVE_ROOT}" 2>/dev/null || true
  ensure_runtime_user
  chown_to_runtime_user "${PLUGINS_ROOT}"
}

function prepare_plugin_target_dir() {
  local target_dir=$1
  if ! mkdir -p "${target_dir}"; then
    log_error "Failed to create plugin directory: ${target_dir}"
    return 1
  fi
  chmod 755 "${target_dir}" 2>/dev/null || true
  chown_to_runtime_user "${target_dir}"
}

function backup_archive_file() {
  local archive=$1 timestamp safe_version target
  timestamp=$(date +%F_%T)
  safe_version=$(printf '%s' "${PACKAGE_VERSION}" | tr -c 'A-Za-z0-9._-' '_')
  target="${PLUGINS_ARCHIVE_ROOT}/${PACKAGE_ID}-${safe_version}-${timestamp}.xadminpkg"
  if [[ -e "${target}" ]]; then
    target="${PLUGINS_ARCHIVE_ROOT}/${PACKAGE_ID}-${safe_version}-${timestamp}-$(random_str 4).xadminpkg"
  fi
  if ! cp -f "${archive}" "${target}"; then
    log_error "Failed to back up package archive to ${target}"
    return 1
  fi
  ARCHIVE_BACKUP_FILE="${target}"
  echo "Package archive backed up to ${ARCHIVE_BACKUP_FILE}"
}

function backup_xadmin_config() {
  local backup_dir
  backup_dir="${VOLUME_DIR_PATH}/config_backup"
  if ! mkdir -p "${backup_dir}"; then
    log_error "Failed to create configuration backup directory: ${backup_dir}"
    return 1
  fi
  CONFIG_BACKUP_FILE="${backup_dir}/config.conf-$(date +%F_%T)"
  if ! cp -f "${CONFIG_FILE}" "${CONFIG_BACKUP_FILE}"; then
    log_error "Failed to back up configuration file: ${CONFIG_FILE}"
    return 1
  fi
  echo "Configuration backed up to ${CONFIG_BACKUP_FILE}"
}

function backup_database() {
  if [[ "${SKIP_BACKUP_DB:-0}" == "1" ]]; then
    echo "SKIP_BACKUP_DB=1, skip database backup"
    return 0
  fi
  local out
  out=$(mktemp)
  if ! DB_BACKUP_FILE_OUT="${out}" bash "${SCRIPT_DIR}/5_db_backup.sh"; then
    rm -f "${out}"
    log_error "Database backup failed; aborting package upgrade"
    return 1
  fi
  DB_BACKUP_FILE=$(cat "${out}" 2>/dev/null || true)
  rm -f "${out}"
  if [[ -z "${DB_BACKUP_FILE}" ]]; then
    log_error "Database backup did not report a backup file path; aborting package upgrade"
    return 1
  fi
}

function backup_plugin_dir_if_exists() {
  local plugin_dir=$1 timestamp backup_dir
  PLUGIN_BACKUP_DIR=""
  if [[ ! -d "${plugin_dir}" ]]; then
    return 0
  fi
  timestamp=$(date +%F_%T)
  backup_dir="${PLUGINS_BACKUP_ROOT}/${PACKAGE_ID}-${timestamp}"
  if [[ -e "${backup_dir}" ]]; then
    backup_dir="${backup_dir}-$(random_str 4)"
  fi
  if ! mkdir -p "${backup_dir}"; then
    log_error "Failed to create plugin backup directory: ${backup_dir}"
    return 1
  fi
  if ! cp -a "${plugin_dir}/." "${backup_dir}/"; then
    log_error "Failed to back up existing plugin directory: ${plugin_dir}"
    return 1
  fi
  PLUGIN_BACKUP_DIR="${backup_dir}"
  echo "Existing plugin directory backed up to ${PLUGIN_BACKUP_DIR}"
}

function extract_archive_to_plugin_dir() {
  local target=$1
  docker exec -i "${CONTAINER_NAME}" python - "${STAGE_ARCHIVE}" "${target}" <<'PY'
import shutil
import sys
import zipfile
from pathlib import Path

archive_path = Path(sys.argv[1])
target = Path(sys.argv[2])
target.mkdir(parents=True, exist_ok=True)
root = target.resolve()
with zipfile.ZipFile(archive_path) as archive:
    names = archive.namelist()
    if "manifest.json" not in names:
        raise SystemExit("manifest.json missing")
    for info in archive.infolist():
        name = info.filename
        if info.is_dir():
            continue
        if ((info.external_attr >> 16) & 0o170000) == 0o120000:
            raise SystemExit(f"refusing symlink entry: {name!r}")
        if name == "manifest.json" or not name.startswith("files/"):
            continue
        parts = name.split("/")[1:]
        if not parts or any(part in ("", ".", "..") for part in parts):
            raise SystemExit(f"unsafe archive entry: {name!r}")
        dest = target.joinpath(*parts)
        resolved = dest.resolve()
        if root not in resolved.parents:
            raise SystemExit(f"archive entry escapes target: {name!r}")
        dest.parent.mkdir(parents=True, exist_ok=True)
        with archive.open(info) as source, open(dest, "wb") as output:
            shutil.copyfileobj(source, output)
    manifest_dest = target / "xadmin.json"
    with archive.open("manifest.json") as source, open(manifest_dest, "wb") as output:
        shutil.copyfileobj(source, output)
PY
}

function register_apps_in_config() {
  if [[ $# -eq 0 ]]; then
    return 0
  fi
  local current normalized updated app item existing old_ifs
  local -a items=()
  current=$(get_config XADMIN_APPS)
  normalized=$(printf '%s' "${current}" | tr -d '[]"' | tr -d '[:space:]')
  if [[ -n "${normalized}" ]]; then
    IFS=',' read -r -a items <<<"${normalized}"
  fi
  for app in "$@"; do
    [[ -n "${app}" ]] || continue
    existing=0
    if [[ ${#items[@]} -gt 0 ]]; then
      for item in "${items[@]}"; do
        if [[ "${item}" == "${app}" ]]; then
          existing=1
          break
        fi
      done
    fi
    if [[ "${existing}" == "0" ]]; then
      items+=("${app}")
    fi
  done
  updated=""
  if [[ ${#items[@]} -gt 0 ]]; then
    old_ifs=$IFS
    IFS=','
    updated="${items[*]}"
    IFS=${old_ifs}
  fi
  if [[ "${updated}" != "${current}" ]]; then
    if ! set_config XADMIN_APPS "${updated}"; then
      log_error "Failed to update XADMIN_APPS in ${CONFIG_FILE}"
      return 1
    fi
    echo "XADMIN_APPS updated in ${CONFIG_FILE}: ${updated}"
  else
    echo "XADMIN_APPS already contains: ${updated}"
  fi
}

function unregister_apps_from_config() {
  if [[ $# -eq 0 ]]; then
    return 0
  fi
  local current normalized item app drop kept removed
  local -a items=()
  current=$(get_config XADMIN_APPS)
  if [[ -z "${current}" ]]; then
    echo "XADMIN_APPS is empty in ${CONFIG_FILE}; nothing to remove"
    return 0
  fi
  normalized=$(printf '%s' "${current}" | tr -d '[]"' | tr -d '[:space:]')
  if [[ -n "${normalized}" ]]; then
    IFS=',' read -r -a items <<<"${normalized}"
  fi
  kept=""
  removed=""
  if [[ ${#items[@]} -gt 0 ]]; then
    for item in "${items[@]}"; do
      [[ -n "${item}" ]] || continue
      drop=0
      for app in "$@"; do
        if [[ "${item}" == "${app}" || "${item%%.*}" == "${app}" ]]; then
          drop=1
          break
        fi
      done
      if [[ "${drop}" == "1" ]]; then
        if [[ -z "${removed}" ]]; then
          removed="${item}"
        else
          removed="${removed},${item}"
        fi
      else
        if [[ -z "${kept}" ]]; then
          kept="${item}"
        else
          kept="${kept},${item}"
        fi
      fi
    done
  fi
  if [[ "${kept}" != "${normalized}" ]]; then
    if ! set_config XADMIN_APPS "${kept}"; then
      log_error "Failed to update XADMIN_APPS in ${CONFIG_FILE}"
      return 1
    fi
    echo "XADMIN_APPS updated in ${CONFIG_FILE}: ${kept:-<empty>}"
  fi
  if [[ -n "${removed}" ]]; then
    echo "Removed from XADMIN_APPS: ${removed}"
  else
    log_warn "No matching apps found in XADMIN_APPS"
  fi
}

function register_manifest_apps() {
  if [[ -z "${PACKAGE_APPS}" ]]; then
    log_warn "Package ${PACKAGE_ID} declares no apps; nothing to add to XADMIN_APPS"
    return 0
  fi
  local -a apps=()
  IFS=',' read -r -a apps <<<"${PACKAGE_APPS}"
  if [[ ${#apps[@]} -gt 0 ]]; then
    register_apps_in_config "${apps[@]}"
  fi
}

function rebuild_services() {
  local compose_cmd
  compose_cmd=$(get_docker_compose_cmd_line)
  cd "${PROJECT_DIR}" || return 1
  echo "Recreating containers with the updated configuration..."
  # shellcheck disable=SC2086
  ${compose_cmd} down || return 1
  # shellcheck disable=SC2086
  ${compose_cmd} up -d || return 1
  if ! wait_container_healthy "${CONTAINER_NAME}" 300; then
    log_error "${CONTAINER_NAME} did not become healthy after recreating containers"
    return 1
  fi
}

function ensure_plugins_mounted() {
  local probe_name probe_host
  probe_name=".mount-probe-$(random_str 6)"
  probe_host="${PLUGINS_ROOT}/${probe_name}"
  if ! touch "${probe_host}" 2>/dev/null; then
    log_warn "Cannot write mount probe into ${PLUGINS_ROOT}; assuming the plugins directory is mounted"
    return 0
  fi
  if docker exec "${CONTAINER_NAME}" test -f "${CONTAINER_PLUGIN_ROOT}/${probe_name}" >/dev/null 2>&1; then
    rm -f "${probe_host}"
    return 0
  fi
  rm -f "${probe_host}"
  log_warn "Plugins directory is not mounted in the running container; recreating containers with the current compose configuration first"
  rebuild_services || return 1
  # 容器重建后 /tmp 内的归档副本会丢失，重新投递（校验已在旧容器完成）
  stage_package_files "${ARCHIVE}" "${PUBKEY}" || return 1
}

function apply_package_database_changes() {
  local package_id=$1
  local target="${CONTAINER_PLUGIN_ROOT}/${package_id}"
  echo "Running migrate / seeds / self-check for ${package_id}..."
  docker exec -i "${CONTAINER_NAME}" python manage.py xadmin package install "${target}" --no-install --no-enable
}

function read_installed_apps() {
  local package_id=$1 output
  local manifest="${CONTAINER_PLUGIN_ROOT}/${package_id}/xadmin.json"
  if ! output=$(docker exec -i "${CONTAINER_NAME}" python - "${manifest}" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)
backend = data.get("backend") or {}
apps = backend.get("apps") or []
print(",".join(str(app) for app in apps))
PY
  ); then
    log_error "Failed to read installed package manifest: ${manifest}"
    return 1
  fi
  printf '%s\n' "${output}"
}

function print_package_rollback_guide() {
  echo_yellow "Rollback (restore the previous state if the new plugin is abnormal):"
  echo "  1) Stop services:  cd ${PROJECT_DIR} && ./xadmin.sh stop"
  if [[ -n "${DB_BACKUP_FILE}" ]]; then
    echo "  2) Restore database: bash ${SCRIPT_DIR}/6_db_restore.sh ${DB_BACKUP_FILE}"
  else
    echo "  2) Restore database: bash ${SCRIPT_DIR}/6_db_restore.sh <DB backup in ${VOLUME_DIR_PATH:-}/db_backup>"
  fi
  if [[ -n "${CONFIG_BACKUP_FILE}" ]]; then
    echo "  3) Restore config:  cp ${CONFIG_BACKUP_FILE} ${CONFIG_FILE}"
  else
    echo "  3) Restore config:  cp <config backup in ${VOLUME_DIR_PATH:-}/config_backup> ${CONFIG_FILE}"
  fi
  if [[ -n "${PLUGIN_BACKUP_DIR}" ]]; then
    echo "  4) Restore plugin directory: rm -rf ${PLUGINS_ROOT}/${PACKAGE_ID} && cp -a ${PLUGIN_BACKUP_DIR} ${PLUGINS_ROOT}/${PACKAGE_ID}"
  else
    echo "  4) Remove plugin directory: rm -rf ${PLUGINS_ROOT}/${PACKAGE_ID}"
  fi
  echo "  5) Restart services: cd ${PROJECT_DIR} && ./xadmin.sh restart"
  echo "  Note: plugin data/tables are kept; explicit purge is a separate command."
  echo -e "\n"
}

function do_verify() {
  ensure_server_running || return 1
  stage_package_files "${ARCHIVE}" "${PUBKEY}" || return 1
  local rc=0
  verify_staged_archive || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    log_error "Package verification failed: ${ARCHIVE}"
    return "${rc}"
  fi
  log_success "Package verified: ${ARCHIVE}"
}

function do_list() {
  ensure_server_running || return 1
  if [[ $# -gt 0 ]]; then
    run_xadmin_cli package list "$@"
  else
    run_xadmin_cli package list
  fi
}

function create_container_stage_dir() {
  local prefix=$1 suffix
  suffix="$(random_str 8)"
  STAGE_DIR="/tmp/${prefix}-${suffix}"
  if ! docker exec "${CONTAINER_NAME}" mkdir -p "${STAGE_DIR}"; then
    log_error "Failed to create temporary directory in ${CONTAINER_NAME}"
    return 1
  fi
  STAGE_DIRS+=("${STAGE_DIR}")
}

function do_distro_build() {
  local output_host="" output_abs="" force_flag=0 arg container_out rc=0
  local -a cli_args=(distro build)
  while [[ $# -gt 0 ]]; do
    arg=$1
    shift
    case "${arg}" in
    --output)
      if [[ $# -eq 0 || -z "${1:-}" ]]; then
        log_error "--output requires a file path"
        return 1
      fi
      output_host=$1
      shift
      ;;
    --output=*)
      output_host="${arg#--output=}"
      ;;
    --force)
      force_flag=1
      cli_args+=("${arg}")
      ;;
    *)
      cli_args+=("${arg}")
      ;;
    esac
  done
  if [[ -z "${output_host}" ]]; then
    run_xadmin_cli "${cli_args[@]}" || rc=$?
    return "${rc}"
  fi
  output_abs="$(absolute_path "${output_host}")"
  if [[ -e "${output_abs}" && "${force_flag}" != "1" ]]; then
    log_error "Lock file already exists: ${output_abs} (use --force to overwrite)"
    return 1
  fi
  create_container_stage_dir "xadmin-distro" || return 1
  container_out="${STAGE_DIR}/xadmin.lock"
  cli_args+=(--output "${container_out}")
  run_xadmin_cli "${cli_args[@]}" || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    return "${rc}"
  fi
  if [[ ! -d "$(dirname "${output_abs}")" ]]; then
    log_error "Output directory does not exist: $(dirname "${output_abs}")"
    return 1
  fi
  if ! docker cp "${CONTAINER_NAME}:${container_out}" "${output_abs}"; then
    log_error "Failed to copy lock file back to ${output_abs}"
    return 1
  fi
  echo "Lock file written to ${output_abs}"
}

function do_distro_verify() {
  local lock_host="" arg container_lock rc=0
  local -a extra_args=()
  while [[ $# -gt 0 ]]; do
    arg=$1
    shift
    if [[ -z "${lock_host}" && "${arg}" != -* ]]; then
      lock_host=$arg
    else
      extra_args+=("${arg}")
    fi
  done
  if [[ -z "${lock_host}" ]]; then
    log_error "Usage: ./xadmin.sh package distro verify <lock_path> [ARGS...]"
    return 1
  fi
  if [[ ! -f "${lock_host}" ]]; then
    log_error "Lock file not found: ${lock_host}"
    return 1
  fi
  create_container_stage_dir "xadmin-distro" || return 1
  container_lock="${STAGE_DIR}/xadmin.lock"
  if ! docker cp "${lock_host}" "${CONTAINER_NAME}:${container_lock}"; then
    log_error "Failed to copy lock file into ${CONTAINER_NAME}: ${lock_host}"
    return 1
  fi
  local -a cli_args=(distro verify "${container_lock}")
  if [[ ${#extra_args[@]} -gt 0 ]]; then
    cli_args+=("${extra_args[@]}")
  fi
  run_xadmin_cli "${cli_args[@]}" || rc=$?
  return "${rc}"
}

function do_distro() {
  local distro_action=${1-}
  shift || true
  case "${distro_action}" in
  plan)
    ensure_server_running || return 1
    if [[ $# -gt 0 ]]; then
      run_xadmin_cli distro plan "$@"
    else
      run_xadmin_cli distro plan
    fi
    ;;
  build)
    ensure_server_running || return 1
    if [[ $# -gt 0 ]]; then
      do_distro_build "$@"
    else
      do_distro_build
    fi
    ;;
  verify)
    ensure_server_running || return 1
    if [[ $# -gt 0 ]]; then
      do_distro_verify "$@"
    else
      do_distro_verify
    fi
    ;;
  *)
    log_error "Unknown distro action: '${distro_action}' (supported: plan|build|verify)"
    return 1
    ;;
  esac
}

function do_install() {
  verify_and_inspect_package || return 1
  prepare_plugin_storage || return 1
  backup_archive_file "${ARCHIVE}" || return 1
  backup_xadmin_config || return 1
  ensure_plugins_mounted || return 1
  local plugin_dir="${PLUGINS_ROOT}/${PACKAGE_ID}"
  backup_plugin_dir_if_exists "${plugin_dir}" || return 1
  if [[ -d "${plugin_dir}" ]]; then
    rm -rf "${plugin_dir}"
  fi
  prepare_plugin_target_dir "${plugin_dir}" || return 1
  if ! extract_archive_to_plugin_dir "${CONTAINER_PLUGIN_ROOT}/${PACKAGE_ID}"; then
    log_error "Failed to extract package files for ${PACKAGE_ID}"
    print_package_rollback_guide
    return 1
  fi
  if ! register_manifest_apps; then
    log_error "Failed to register package apps in ${CONFIG_FILE}"
    print_package_rollback_guide
    return 1
  fi
  if ! rebuild_services; then
    log_error "Failed to recreate services with package ${PACKAGE_ID}"
    print_package_rollback_guide
    return 1
  fi
  if ! apply_package_database_changes "${PACKAGE_ID}"; then
    log_error "Package post-install steps failed for ${PACKAGE_ID}"
    print_package_rollback_guide
    return 1
  fi
  log_success "Package ${PACKAGE_ID} ${PACKAGE_VERSION} installed"
  echo "Archive backup: ${ARCHIVE_BACKUP_FILE}"
  echo "Configuration backup: ${CONFIG_BACKUP_FILE}"
  if [[ -n "${PLUGIN_BACKUP_DIR}" ]]; then
    echo "Previous plugin directory backup: ${PLUGIN_BACKUP_DIR}"
  fi
  echo "To remove later: cd ${PROJECT_DIR} && ./xadmin.sh package remove ${PACKAGE_ID}"
}

function do_upgrade() {
  verify_and_inspect_package || return 1
  prepare_plugin_storage || return 1
  local plugin_dir="${PLUGINS_ROOT}/${PACKAGE_ID}"
  if [[ ! -d "${plugin_dir}" ]]; then
    log_error "Package ${PACKAGE_ID} is not installed under ${plugin_dir}; use 'package install' for a first install"
    return 1
  fi
  backup_database || return 1
  backup_xadmin_config || return 1
  backup_archive_file "${ARCHIVE}" || return 1
  ensure_plugins_mounted || return 1
  backup_plugin_dir_if_exists "${plugin_dir}" || return 1
  rm -rf "${plugin_dir}"
  prepare_plugin_target_dir "${plugin_dir}" || return 1
  if ! extract_archive_to_plugin_dir "${CONTAINER_PLUGIN_ROOT}/${PACKAGE_ID}"; then
    log_error "Failed to extract package files for ${PACKAGE_ID}"
    print_package_rollback_guide
    return 1
  fi
  if ! register_manifest_apps; then
    log_error "Failed to register package apps in ${CONFIG_FILE}"
    print_package_rollback_guide
    return 1
  fi
  if ! rebuild_services; then
    log_error "Failed to recreate services with package ${PACKAGE_ID}"
    print_package_rollback_guide
    return 1
  fi
  if ! apply_package_database_changes "${PACKAGE_ID}"; then
    log_error "Package post-upgrade steps failed for ${PACKAGE_ID}"
    print_package_rollback_guide
    return 1
  fi
  log_success "Package ${PACKAGE_ID} upgraded to ${PACKAGE_VERSION}"
  echo "Database backup: ${DB_BACKUP_FILE:-skipped}"
  echo "Configuration backup: ${CONFIG_BACKUP_FILE}"
  echo "Previous plugin directory backup: ${PLUGIN_BACKUP_DIR}"
  echo "Archive backup: ${ARCHIVE_BACKUP_FILE}"
}

function do_remove() {
  local package_id=${1-}
  if [[ -z "${package_id}" ]]; then
    log_error "Missing package id"
    usage
    return 1
  fi
  if [[ ! "${package_id}" =~ ^[a-z][a-z0-9_-]*$ ]]; then
    log_error "Invalid package id: ${package_id}"
    return 1
  fi
  ensure_server_running || return 1
  PACKAGE_ID="${package_id}"
  prepare_plugin_storage || return 1
  local plugin_dir="${PLUGINS_ROOT}/${package_id}"
  if [[ ! -d "${plugin_dir}" ]]; then
    log_error "Package ${package_id} is not installed under ${plugin_dir}"
    return 1
  fi
  local apps_raw
  apps_raw=$(read_installed_apps "${package_id}") || return 1
  if [[ -n "${apps_raw}" && ! "${apps_raw}" =~ ^[a-z][a-z0-9_]*(,[a-z][a-z0-9_]*)*$ ]]; then
    log_error "Invalid app labels in installed manifest: '${apps_raw}'"
    return 1
  fi
  backup_xadmin_config || return 1
  backup_plugin_dir_if_exists "${plugin_dir}" || return 1
  local removed_root="${PLUGINS_ROOT}/.removed"
  if ! mkdir -p "${removed_root}"; then
    log_error "Failed to create removed plugin tombstone directory: ${removed_root}"
    return 1
  fi
  chmod 755 "${removed_root}" 2>/dev/null || true
  chown_to_runtime_user "${removed_root}"
  if [[ -e "${removed_root}/${package_id}" ]]; then
    rm -rf "${removed_root:?}/${package_id:?}"
  fi
  if ! mv "${plugin_dir}" "${removed_root}/${package_id}"; then
    log_error "Failed to move removed plugin directory into tombstone: ${removed_root}/${package_id}"
    return 1
  fi
  if [[ -n "${apps_raw}" ]]; then
    local -a apps=()
    IFS=',' read -r -a apps <<<"${apps_raw}"
    if [[ ${#apps[@]} -gt 0 ]]; then
      if ! unregister_apps_from_config "${apps[@]}"; then
        log_error "Failed to remove package apps from ${CONFIG_FILE}"
        print_package_rollback_guide
        return 1
      fi
    fi
  fi
  if ! rebuild_services; then
    log_error "Failed to recreate services after removing package ${package_id}"
    print_package_rollback_guide
    return 1
  fi
  log_success "Package ${package_id} removed (plugin directory and XADMIN_APPS registration); data is retained"
  echo "Plugin directory backup: ${PLUGIN_BACKUP_DIR}"
  echo "Configuration backup: ${CONFIG_BACKUP_FILE}"
  echo "Database tables/data are kept. To purge them explicitly (back up first):"
  echo "  docker exec -i ${CONTAINER_NAME} python manage.py xadmin package purge ${package_id} --dry-run"
  echo "  docker exec -i ${CONTAINER_NAME} python manage.py xadmin package purge ${package_id} --backup /data/xadmin-server/data/plugins_backup/purge --confirm ${package_id}"
  echo "  (backup is stored on the host at ${VOLUME_DIR_PATH}/server/data/plugins_backup/purge)"
}

function main() {
  local current=$1
  shift || true
  case "${current}" in
  verify)
    if [[ $# -gt 0 ]]; then
      parse_archive_args "$@"
    else
      parse_archive_args
    fi
    do_verify
    ;;
  list)
    if [[ $# -gt 0 ]]; then
      do_list "$@"
    else
      do_list
    fi
    ;;
  distro)
    if [[ $# -gt 0 ]]; then
      do_distro "$@"
    else
      do_distro
    fi
    ;;
  install)
    if [[ $# -gt 0 ]]; then
      parse_archive_args "$@"
    else
      parse_archive_args
    fi
    do_install
    ;;
  upgrade)
    if [[ $# -gt 0 ]]; then
      parse_archive_args "$@"
    else
      parse_archive_args
    fi
    do_upgrade
    ;;
  remove)
    if [[ $# -gt 0 ]]; then
      do_remove "$@"
    else
      do_remove
    fi
    ;;
  -h | --help | help)
    usage
    ;;
  "")
    usage
    return 1
    ;;
  *)
    log_error "Unknown package command: ${current}"
    usage
    return 1
    ;;
  esac
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
  if [[ $# -gt 0 ]]; then
    main "$@"
  else
    main ""
  fi
fi

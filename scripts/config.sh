#!/usr/bin/env bash
# 失败即退：离线安装器不允许"半装"状态继续执行（目标机 CentOS 7 自带 bash 4.2，
# 勿用 4.4 才支持的构造：set -u 下展开空数组会报 unbound，须先判 ${#arr[@]}）
set -euo pipefail
#
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"

. "${BASE_DIR}/utils.sh"

action=${1-}
preset=${2-}
flag=0

function usage() {
    echo "Usage: "
    echo "  ./xadmin.sh config [ARGS...]"
    echo "  -h, --help"
    echo
    echo "Args: "
    echo "  ntp              Configuration ntp sync"
    echo "  init             Initialize configuration file"
    echo "  port             Configuration service port"
    echo "  ssl              Configuration web ssl"
    echo "  env              Configuration xadmin environment"
    echo "  profile [core|standard|full]"
    echo "                   Show or set the module preset (MODULE_PRESET, takes effect after restart)"
    echo "                   core: excludes plugin_runtime & devtools (runtime plugin host is NOT loaded)"
    echo "                   standard: includes plugin_runtime (runtime plugin host available), excludes devtools"
    echo "                   frontend images default to full; rebuild with VITE_MODULE_PRESET=<preset> to trim"
    echo "  package-profile [full|standard|minimal]"
    echo "                   Show or set the package profile (PACKAGE_PROFILE, takes effect after restart)"
    echo "                   full: all official packages enabled (default)"
    echo "                   standard: disables open_platform, integrations"
    echo "                   minimal: disables open_platform, integrations, message, dataset, ai, approval, plugin_market, ldap, ops_monitor, datamask"
    echo "                   frontend images default to full; rebuild with VITE_PACKAGE_DISABLE=<csv> to trim"
    echo "  plugin-isolation [0|1|2]"
    echo "                   Show or set PLUGIN_ISOLATION (container security_opt for bwrap plugin isolation;"
    echo "                   1 = seccomp+systempaths; 2 = plus apparmor=unconfined for Ubuntu 24.04;"
    echo "                   default 0, takes effect after restart; never uses --privileged)"
}

function backup_config() {
  volume_dir=$(get_config VOLUME_DIR)
  backup_dir="${volume_dir}/config_backup"
  backup_config_file="${backup_dir}/config.conf-$(date +%F_%T)"
  if [[ ! -d ${backup_dir} ]]; then
    mkdir -p "${backup_dir}"
  fi
  cp -f "${CONFIG_FILE}" "${backup_config_file}"
}

function restart_service() {
    confirm="n"
    read_from_input confirm "Do you want to restart the service?" "y/n" "${confirm}"
    if [[ "${confirm}" == "y" ]]; then
        xadmin restart
    fi
}

function set_ntp() {
    command -v ntpdate >/dev/null || {
        log_error "ntpdate is not installed, please install it first"
        exit 1
    }
    ntp_server="ntp.aliyun.com"
    read_from_input ntp_server "Please enter NTP SERVER" "" "${ntp_server}"
    ntpdate -u "${ntp_server}"
}

function set_port() {
    web_enable=$(get_config WEB_ENABLED)

    if [[ "${web_enable}" != "0" ]]; then
        http_port=$(get_config HTTP_PORT)
        https_port=$(get_config HTTPS_PORT)

        read_from_input http_port "Please enter HTTP PORT" "" "${http_port}"
        set_config HTTP_PORT "${http_port}"
        if [ -n "${https_port}" ]; then
            read_from_input https_port "Please enter HTTPS PORT" "" "${https_port}"
            set_config HTTPS_PORT "${https_port}"
        fi
    fi
    flag=1
}

function set_ssl() {
    http_port=$(get_config HTTP_PORT)
    https_port=$(get_config HTTPS_PORT)
    server_name=$(get_config SERVER_NAME)
    ssl_certificate=$(get_config SSL_CERTIFICATE)
    ssl_certificate_key=$(get_config SSL_CERTIFICATE_KEY)
    ssl_certificate_file=''
    ssl_certificate_key_file=''

    read_from_input http_port "Please enter HTTP PORT" "" "${http_port}"
    read_from_input https_port "Please enter HTTPS PORT" "" "${https_port}"
    read_from_input server_name "Please enter SERVER NAME" "" "${server_name}"

    if [[ -z "${ssl_certificate}" ]]; then
        ssl_certificate="${server_name}.pem"
    fi
    if [[ -z "${ssl_certificate_key}" ]]; then
        ssl_certificate_key="${server_name}.key"
    fi

    read_from_input ssl_certificate_file "Please enter SSL CERTIFICATE FILE Absolute path" "" "${ssl_certificate_file}"
    if [[ ! -f "${ssl_certificate_file}" ]]; then
        log_error "SSL CERTIFICATE FILE not exists: ${ssl_certificate_file}"
        exit 1
    fi
    cp -f "${ssl_certificate_file}" "${CONFIG_DIR}/nginx/cert/${ssl_certificate}"
    chmod 600 "${CONFIG_DIR}/nginx/cert/${ssl_certificate}"

    read_from_input ssl_certificate_key_file "Please enter SSL CERTIFICATE KEY FILE Absolute path" "" "${ssl_certificate_key_file}"
    if [[ ! -f "${ssl_certificate_key_file}" ]]; then
        log_error "SSL CERTIFICATE KEY FILE not exists: ${ssl_certificate_key_file}"
        exit 1
    fi
    cp -f "${ssl_certificate_key_file}" "${CONFIG_DIR}/nginx/cert/${ssl_certificate_key}"
    chmod 600 "${CONFIG_DIR}/nginx/cert/${ssl_certificate_key}"

    set_config HTTP_PORT "${http_port}"
    set_config HTTPS_PORT "${https_port}"
    set_config SERVER_NAME "${server_name}"
    set_config SSL_CERTIFICATE "${ssl_certificate}"
    set_config SSL_CERTIFICATE_KEY "${ssl_certificate_key}"
    ensure_https_certificates
    flag=1
}

function set_env() {
    while true; do
        key=''
        value=''
        read_from_input key "Please enter the environment variable key" "" "${key}"
        if [[ -z "${key}" ]]; then
            break
        fi
        default_value=$(get_config "${key}")

        if [[ -n "${default_value}" ]]; then
            value="${default_value}"
        fi
        read_from_input value "Please enter the environment variable value" "" "${value}"
        echo ""
        if [[ "${value}" != "${default_value}" ]]; then
            echo_yellow "The operation changes are as follows"
            echo "(old) ${key}: ${default_value}"
            echo "(new) ${key}: ${value}"

            confirm="n"
            read_from_input confirm "Do you want to update the environment variable?" "y/n" "${confirm}"
            if [[ "${confirm}" != "y" ]]; then
                break
            fi
            set_config "${key}" "${value}"
            flag=1
        else
            echo_yellow "The environment variable has not changed"
        fi

        echo ""
        confirm="n"
        read_from_input confirm "Do you want to continue to add environment variables?" "y/n" "${confirm}"
        if [[ "${confirm}" != "y" ]]; then
            break
        fi
        echo ""
    done
}

function profile_effect_notes() {
    echo ""
    echo "Module preset notes:"
    echo "  - MODULE_PRESET only configures backend module trimming (saved to config.txt)."
    echo "  - core excludes plugin_runtime and devtools: the runtime plugin host and its endpoints/admin API will NOT load, so installed/enabled runtime plugins will not start."
    echo "  - standard includes plugin_runtime (runtime plugin host available) but excludes devtools (codegen page/endpoints)."
    echo "  - full loads all modules (default)."
    echo "  - Frontend images default to preset full (all pages bundled). To get trimmed frontend assets, rebuild the client image with VITE_MODULE_PRESET=<preset> (optional VITE_MODULE_ENABLE / VITE_MODULE_DISABLE):"
    echo "      docker build -f xadmin-client/Dockerfile --build-arg VERSION=<version> --build-arg VITE_MODULE_PRESET=<preset> -t nineaiyu/xadmin-client:<version> xadmin-client"
    echo "      (or in xadmin-client: VITE_MODULE_PRESET=<preset> pnpm build)"
}

function set_profile() {
    local value="${1-}"
    local current
    if [[ -f "${CONFIG_FILE}" ]]; then
        current=$(get_config MODULE_PRESET)
    else
        current=""
    fi
    if [[ -z "${current}" ]]; then
        current="full"
    fi
    if [[ -z "${value}" ]]; then
        echo "MODULE_PRESET=${current}"
        echo "Options: core, standard, full"
        echo "Usage: ./xadmin.sh config profile [core|standard|full]"
        profile_effect_notes
        return
    fi
    case "${value}" in
    core | standard | full) ;;
    *)
        log_error "Invalid MODULE_PRESET: ${value} (allowed: core, standard, full)"
        exit 1
        ;;
    esac
    if [[ ! -f "${CONFIG_FILE}" ]]; then
        log_error "Configuration file not found: ${CONFIG_FILE}"
        exit 1
    fi
    backup_config
    set_config MODULE_PRESET "${value}"
    echo "MODULE_PRESET=${value} (saved to ${CONFIG_FILE})"
    echo "Restart services to apply: ./xadmin.sh restart"
    profile_effect_notes
}

function package_profile_disabled() {
    # Keep in sync with xadmin-server common/core/package/profiles.py (guard test enforces it).
    case "${1-}" in
    full)
        echo ""
        ;;
    standard)
        echo "open_platform,integrations"
        ;;
    minimal)
        echo "open_platform,integrations,message,dataset,ai,approval,plugin_market,ldap,ops_monitor,datamask"
        ;;
    *)
        return 1
        ;;
    esac
}

function package_profile_notes() {
    local disabled="${1-}"
    echo ""
    echo "Package profile notes:"
    echo "  - PACKAGE_PROFILE configures backend official-package removal (saved to config.txt as PACKAGE_PROFILE)."
    echo "  - full: all official packages enabled; standard: disables open_platform, integrations;"
    echo "    minimal: disables open_platform, integrations, message, dataset, ai, approval, plugin_market, ldap, ops_monitor, datamask."
    echo "  - PACKAGE_DISABLE=${disabled}"
    echo "  - VITE_PACKAGE_DISABLE=${disabled}"
    echo "  - Frontend images default to full (all pages bundled). To get matching trimmed frontend assets, rebuild the client image with:"
    echo "      docker build -f xadmin-client/Dockerfile --build-arg VERSION=<version> --build-arg VITE_PACKAGE_DISABLE=${disabled} -t nineaiyu/xadmin-client:<version> xadmin-client"
    echo "      (or in xadmin-client: VITE_PACKAGE_DISABLE=${disabled} pnpm build)"
    echo "  - Note: demo requires approval and demo-seed requires all optional packages; remove demo from XADMIN_APPS before using standard/minimal."
}

function set_package_profile() {
    local value="${1-}"
    local current
    local disabled
    if [[ -f "${CONFIG_FILE}" ]]; then
        current=$(get_config PACKAGE_PROFILE)
    else
        current=""
    fi
    if [[ -z "${current}" ]]; then
        current="full"
    fi
    if [[ -z "${value}" ]]; then
        if ! disabled=$(package_profile_disabled "${current}"); then
            log_warn "Unknown PACKAGE_PROFILE in ${CONFIG_FILE}: ${current} (allowed: full, standard, minimal)"
            disabled=""
        fi
        echo "PACKAGE_PROFILE=${current}"
        echo "Options: full, standard, minimal"
        echo "Usage: ./xadmin.sh config package-profile [full|standard|minimal]"
        package_profile_notes "${disabled}"
        return
    fi
    if ! package_profile_disabled "${value}" >/dev/null; then
        log_error "Invalid PACKAGE_PROFILE: ${value} (allowed: full, standard, minimal)"
        exit 1
    fi
    if [[ ! -f "${CONFIG_FILE}" ]]; then
        log_error "Configuration file not found: ${CONFIG_FILE}"
        exit 1
    fi
    backup_config
    set_config PACKAGE_PROFILE "${value}"
    disabled=$(package_profile_disabled "${value}")
    echo "PACKAGE_PROFILE=${value} (saved to ${CONFIG_FILE})"
    echo "Restart services to apply: ./xadmin.sh restart"
    package_profile_notes "${disabled}"
}

function plugin_isolation_notes() {
    echo ""
    echo "Plugin isolation notes:"
    echo "  - PLUGIN_ISOLATION=1 adds only seccomp=unconfined and systempaths=unconfined to the server/celery containers"
    echo "    (no --privileged, no extra capabilities), so the bundled bubblewrap (bwrap) can create namespaces and"
    echo "    mount /proc for plugin worker isolation (hosts without an AppArmor userns/mount restriction, e.g. OrbStack)."
    echo "  - PLUGIN_ISOLATION=2 adds apparmor=unconfined on top of 1 for Ubuntu 24.04 hosts, where the Docker"
    echo "    default AppArmor profile rejects bwrap mount propagation (Failed to make / slave) even when the host"
    echo "    allows unprivileged user namespaces. Still no --privileged and no extra capabilities."
    echo "  - The host must allow unprivileged user namespaces for containers: on Ubuntu 24.04 check"
    echo "    kernel.apparmor_restrict_unprivileged_userns=0 (or install an equivalent AppArmor bwrap profile);"
    echo "    kernel.unprivileged_userns_clone must be 1. Re-test bwrap after changing it."
    echo "  - Default is 0 (unchanged default deployment); restart services to apply: ./xadmin.sh restart"
}

function set_plugin_isolation() {
    warn_plugin_isolation_host_restrictions
    local value="${1-}"
    local current
    if [[ -f "${CONFIG_FILE}" ]]; then
        current=$(get_config PLUGIN_ISOLATION "0")
    else
        current=""
    fi
    if [[ -z "${current}" ]]; then
        current="0"
    fi
    if [[ -z "${value}" ]]; then
        echo "PLUGIN_ISOLATION=${current}"
        echo "Options: 0, 1, 2"
        echo "Usage: ./xadmin.sh config plugin-isolation [0|1|2]"
        plugin_isolation_notes
        return
    fi
    case "${value}" in
    0 | 1 | 2) ;;
    *)
        log_error "Invalid PLUGIN_ISOLATION: ${value} (allowed: 0, 1, 2)"
        exit 1
        ;;
    esac
    if [[ ! -f "${CONFIG_FILE}" ]]; then
        log_error "Configuration file not found: ${CONFIG_FILE}"
        exit 1
    fi
    backup_config
    set_config PLUGIN_ISOLATION "${value}"
    echo "PLUGIN_ISOLATION=${value} (saved to ${CONFIG_FILE})"
    echo "Restart services to apply: ./xadmin.sh restart"
    plugin_isolation_notes
}

function main() {
    # 只有「读/改已有配置」的子命令才要求 config.txt 存在：init 的职责就是首次生成
    # 该文件（prepare_config 负责从 config-example.txt 复制），help/未知子命令只打印
    # 用法。曾经的无条件校验让 `config init`（新机器上唯一有意义的场景）与
    # `config --help` 一律以 "Configuration file not found" 退出
    case "${action}" in
    port | ssl | env)
        if [ ! -f "${CONFIG_FILE}" ]; then
            log_error "Configuration file not found: ${CONFIG_FILE}"
            exit 1
        fi
        ;;
    esac

    case "${action}" in
    init)
        prepare_config
        ;;
    port)
        backup_config
        set_port
        ;;
    profile)
        set_profile "${preset}"
        ;;
    package-profile)
        set_package_profile "${preset}"
        ;;
    plugin-isolation)
        set_plugin_isolation "${preset}"
        ;;
    ntp)
        set_ntp
        ;;
    ssl)
        backup_config
        set_ssl
        ;;
    env)
        backup_config
        set_env
        ;;
    -h | --help)
        usage
        ;;
    *)
        usage
        ;;
    esac
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
  main
fi

if [[ "${flag}" == "1" ]]; then
    restart_service
fi

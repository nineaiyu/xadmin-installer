#!/usr/bin/env bash
# 安装器「set -u 未定义变量」运行期守护。
#
# 背景：安装器全部脚本以 set -euo pipefail 运行，而 scripts-check 只做 bash -n
# 语法校验——「引用未初始化变量」这类运行期中止语法完全合法，检查不出来。
# 实际事故：prepare_check_required_pkg 里的 flag 只在「命令缺失」分支赋值，
# 依赖齐全的新机器上引用 $flag 直接 unbound 中止，安装停在「Install Docker」，
# 磁盘留下半装状态（用户机器上复现）。
#
# 做法：把 scripts/ 复制到临时目录并把 const.sh 的 CONFIG_DIR 改写到临时目录
# （绝不读写真实 /opt/xadmin/config），再用最小桩（依赖命令、docker）把几条
# 真实调用路径跑起来。任何一处 unbound 中止都会让本脚本非零退出 → CI 变红。
#
# 要求 bash >= 4.2（[[ -v ]]）。本地执行：bash .github/scripts/set-u-guard.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPO_ROOT}"

fail() {
  echo "::error::$1"
  exit 1
}

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

# 受限 PATH 场景下必须靠绝对路径调用 bash（否则 bash 自身会找不到）
BASH_BIN="$(command -v bash)"

# sed -i 的 GNU/BSD 参数形态不同：统一走临时文件，保证 macOS 本地可跑、CI 行为一致
sed_inplace() {
  local expr="$1"
  local file="$2"
  local tmpf="${file}.sedtmp"
  sed "${expr}" "${file}" >"${tmpf}" && mv "${tmpf}" "${file}"
}

# ---- 隔离副本：CONFIG_DIR 固定指向 /opt/xadmin/config，改写到临时目录 ----
work="${tmp}/repo"
mkdir -p "${work}"
cp -R scripts "${work}/scripts"
cp static.env "${work}/static.env" # const.sh 会 source 仓库根的 static.env
sed_inplace "s#^export CONFIG_DIR=.*#export CONFIG_DIR='${work}/cfg'#" "${work}/scripts/const.sh"
mkdir -p "${work}/cfg"
cat >"${work}/cfg/config.txt" <<EOF
VOLUME_DIR=${tmp}/vol
DB_ENGINE=postgresql
DB_HOST=postgresql
DB_DATABASE=xadmin
DB_USER=server
DB_PASSWORD=pg
CURRENT_VERSION=guard
EOF

# ---- 1. 依赖齐全时依赖检查必须正常返回（flag 不被赋值的分支） ----
stub_all="${tmp}/bin-all"
mkdir -p "${stub_all}"
for c in curl wget tar iptables; do
  printf '#!/bin/sh\nexit 0\n' >"${stub_all}/${c}"
  chmod +x "${stub_all}/${c}"
done
if ! PATH="${stub_all}:${PATH}" "${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; prepare_check_required_pkg" >"${tmp}/out1" 2>&1; then
  cat "${tmp}/out1"
  fail "依赖齐全时 prepare_check_required_pkg 中止（flag 未初始化？）"
fi

# ---- 2. 缺依赖时必须打印可读提示并非零退出，而不是 unbound 中止 ----
# PATH 只给桩目录：确保 iptables 一定不可解析（宿主机 /usr/sbin 也不在搜索路径内）
stub_miss="${tmp}/bin-miss"
mkdir -p "${stub_miss}"
for c in curl wget tar; do
  printf '#!/bin/sh\nexit 0\n' >"${stub_miss}/${c}"
  chmod +x "${stub_miss}/${c}"
done
if PATH="${stub_miss}" "${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; prepare_check_required_pkg" >"${tmp}/out2" 2>&1; then
  fail "缺少 iptables 时应当非零退出"
fi
grep -q "command not found" "${tmp}/out2" || {
  cat "${tmp}/out2"
  fail "缺少依赖时未打印可读提示"
}

# ---- 3. 非交互（stdin 已关闭）时 read_from_input 必须回落默认值而非中止 ----
# 提示语走 stdout，取值只看导出的变量，故把提示重定向丢弃
answer="$("${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; read_from_input a 'Q' '' DFLT </dev/null >/dev/null; printf %s \"\${a}\"")"
[[ "${answer}" == "DFLT" ]] || fail "stdin 关闭时 read_from_input 未回落默认值（得到 '${answer}'）"

answer="$(printf 'yes\n' | "${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; read_from_input a 'Q' '' DFLT >/dev/null; printf %s \"\${a}\"")"
[[ "${answer}" == "yes" ]] || fail "有输入时 read_from_input 未采用输入（得到 '${answer}'）"

answer="$("${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; read_from_input a 'Q' 'y/n' '' </dev/null >/dev/null; printf %s \"\${a}\"")"
[[ -z "${answer}" ]] || fail "无默认值且 stdin 关闭时应取空值（得到 '${answer}'）"

# ---- 4. 环境变量未定义时不得 unbound（旧版 config.txt 缺键的升级场景） ----
answer="$("${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; get_config_or_env NO_SUCH_KEY_XYZ fallback" 2>&1)" || {
  fail "get_config_or_env 对未定义的键中止：${answer}"
}
[[ "${answer}" == "fallback" ]] || fail "get_config_or_env 未回落默认值（得到 '${answer}'）"

# ---- 5. 数据库已在运行时（flag 不被赋值的分支）备份/恢复脚本不得中止 ----
# 桩 docker：ps 输出 xadmin-server（命中「已在运行」分支）；inspect 一律 healthy（跳过等待）
cat >"${tmp}/docker" <<'EOS'
#!/bin/sh
case "$*" in
  *inspect*) echo healthy ;;
  ps*) echo xadmin-server ;;
esac
exit 0
EOS
chmod +x "${tmp}/docker"

if ! PATH="${tmp}:${PATH}" bash "${work}/scripts/5_db_backup.sh" >"${tmp}/out5" 2>&1; then
  cat "${tmp}/out5"
  fail "备份脚本在「数据库已在运行」路径中止（flag 未初始化？）"
fi

printf 'guard-dummy\n' >"${tmp}/guard.dump"
if ! PATH="${tmp}:${PATH}" YES_I_KNOW=1 bash "${work}/scripts/6_db_restore.sh" "${tmp}/guard.dump" >"${tmp}/out6" 2>&1; then
  cat "${tmp}/out6"
  fail "恢复脚本在「数据库已在运行」路径中止（flag 未初始化？）"
fi

# ---- 6. 无参调用 compose 命令行/服务列表函数不得中止（xadmin.sh 的 start/stop/status 路径）----
for fn in get_docker_compose_cmd_line get_docker_compose_services; do
  out=$("${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; ${fn}" 2>&1) || {
    echo "${out}"
    fail "${fn} 无参调用中止（\$1 未绑定？）"
  }
  [[ -n "${out}" ]] || fail "${fn} 无参调用没有输出"
done

# ---- 7. ALLOWED_HOSTS 推导：值必须是服务端可 json.loads 的数组 ----
"${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; ensure_allowed_hosts > /dev/null" >"${tmp}/out7" 2>&1 || {
  cat "${tmp}/out7"
  fail "ensure_allowed_hosts 中止（空数组展开？）"
}
allowed_hosts=$("${BASH_BIN}" -c "source '${work}/scripts/utils.sh'; get_config ALLOWED_HOSTS")
if command -v jq > /dev/null 2>&1; then
  printf '%s' "${allowed_hosts}" | jq -e 'type == "array" and length > 0' > /dev/null ||
    fail "ALLOWED_HOSTS 不是合法 JSON 数组：'${allowed_hosts}'"
else
  # 无 jq 的环境（如 CentOS 7 目标机）退化为结构检查
  [[ "${allowed_hosts}" =~ ^\[\"[^\"]+\"(,\"[^\"]+\")*\]$ ]] ||
    fail "ALLOWED_HOSTS 不是 JSON 数组形态：'${allowed_hosts}'"
fi

# ---- 8. 库不可达时全新库判定必须保守返回非零（否则会跳过升级前体检）----
mkdir -p "${tmp}/bin-nodocker"
printf '#!/bin/sh\nexit 1\n' >"${tmp}/bin-nodocker/docker"
chmod +x "${tmp}/bin-nodocker/docker"
if PATH="${tmp}/bin-nodocker:${PATH}" "${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; is_fresh_database" > /dev/null 2>&1; then
  fail "库不可达时 is_fresh_database 不应判定为全新库"
fi

# ---- 9. 数据目录属主修正不得中止（镜像未就绪时回落 1001，无权限时仅告警）----
PATH="${tmp}/bin-nodocker:${PATH}" "${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; ensure_data_dir_owner" >"${tmp}/out9" 2>&1 || {
  cat "${tmp}/out9"
  fail "ensure_data_dir_owner 中止"
}

# ---- 10. upgrade 目标版本归一化（文档形态带 v 前缀；镜像 tag 不含 v）----
out=$("${BASH_BIN}" -c "set -u; set -- v5.0.1; source '${work}/scripts/7_upgrade.sh'; printf %s \"\${target}\"")
[[ "${out}" == "5.0.1" ]] || fail "upgrade 目标未归一化 v 前缀（得到 '${out}'）"

# ---- 11. 升级基线门禁：低于 4.2.5 阻断，带 v 前缀的当前版本可通过 ----
baseline_case() {
  sed_inplace "s/^CURRENT_VERSION=.*/CURRENT_VERSION=$1/" "${work}/cfg/config.txt"
  "${BASH_BIN}" -c "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; verify_upgrade_version" > /dev/null 2>&1
}
baseline_case 4.2.4 && fail "当前版本 4.2.4 应被升级基线门禁阻断" || true
baseline_case v4.2.5 || fail "当前版本 v4.2.5（带 v 前缀）应通过基线门禁"
baseline_case 5.0.1 || fail "当前版本 5.0.1 应通过基线门禁"

# ---- 12. 备份开关未设置时不得中止（SKIP_BACKUP_DB 必须带 :- 默认值）----
# 走真实备份脚本（docker 桩见第 5 项），对应 upgrade 的「3. Backup database」步骤
if ! PATH="${tmp}:${PATH}" "${BASH_BIN}" -c "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; backup_db" >"${tmp}/out12" 2>&1; then
  cat "${tmp}/out12"
  fail "backup_db 在 SKIP_BACKUP_DB 未设置时中止（可选开关缺 :- 默认值？）"
fi

# ---- 13. 原地对齐探询按标记行判读（退出码 1 同时是「已一致」与「命令不存在」）----
# 目标镜像没有 legacy_align 时 manage.py 以 1 退出；若只看退出码会被误判为「无需对齐」。
probe_case() {
  local name="$1" expect="$2" code="$3"
  local bin="${tmp}/bin-probe-${name}"
  mkdir -p "${bin}"
  cat >"${bin}/docker" <<EOF
#!/bin/sh
printf '%s\n' '${4}'
exit ${code}
EOF
  chmod +x "${bin}/docker"
  if PATH="${bin}:${PATH}" "${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; inplace_align_if_needed" < /dev/null >"${tmp}/out13-${name}" 2>&1; then
    local rc=0
  else
    local rc=$?
  fi
  grep -q "${expect}" "${tmp}/out13-${name}" || {
    cat "${tmp}/out13-${name}"
    fail "inplace probe '${name}' 未输出预期结论（期望命中 '${expect}'）"
  }
  echo "${rc}" >"${tmp}/rc13-${name}"
}

probe_case already-consistent "structure already matches" 1 "inplace-none"
probe_case command-missing "probe unavailable" 1 "Unknown command: 'legacy_align'"
probe_case blocked "blocked by unmapped structure" 2 "inplace-blocked"
[[ "$(cat "${tmp}/rc13-blocked")" != "0" ]] || fail "inplace-blocked 必须中止升级（不应返回 0）"
probe_case needed-declined "In-place alignment declined" 0 "inplace-needed（改名 1 张，补列 0 列）"
[[ "$(cat "${tmp}/rc13-needed-declined")" != "0" ]] || fail "拒绝原地对齐时必须中止升级（不应返回 0）"

# ---- 14. 升级回滚指引必须带入本次 DB / 配置备份路径 ----
out=$("${BASH_BIN}" -c "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; db_backup_file='${tmp}/db.dump'; backup_config_file='${tmp}/config.conf'; print_rollback_guide")
grep -q "6_db_restore.sh ${tmp}/db.dump" <<<"${out}" || fail "回滚指引未带入本次数据库备份文件"
grep -q "cp ${tmp}/config.conf" <<<"${out}" || fail "回滚指引未带入配置备份文件"

# ---- 15. 旧镜像清理默认 n（回车 / 非交互不得删除回滚镜像）----
sed_inplace "s/^CURRENT_VERSION=.*/CURRENT_VERSION=guard/" "${work}/cfg/config.txt"
mkdir -p "${tmp}/bin-images"
cat >"${tmp}/bin-images/docker" <<'EOS'
#!/bin/sh
case "$*" in
  images*) echo "nineaiyu/xadmin-server:guard" ;;
esac
exit 0
EOS
chmod +x "${tmp}/bin-images/docker"
clean_default=$(PATH="${tmp}/bin-images:${PATH}" "${BASH_BIN}" -c "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; to_version='new'; read_from_input() { export \"\$1\"=\"\$4\"; printf '%s' \"\$4\"; }; clean_images" 2>&1)
[[ "${clean_default}" == n* ]] || fail "旧镜像清理默认值不是 n（得到 '${clean_default}'）"
grep -q "Old images kept" <<<"${clean_default}" || fail "默认 n 时仍删除了旧镜像"

# ---- 16. 数据库恢复：默认需确认；YES_I_KNOW=1 时强制停应用容器 ----
mkdir -p "${tmp}/bin-restore"
cat >"${tmp}/bin-restore/docker" <<EOS
#!/bin/sh
echo "\$*" >>"${tmp}/docker-calls.log"
case "\$*" in
  *inspect*) echo healthy ;;
  ps*) echo xadmin-server ;;
esac
exit 0
EOS
chmod +x "${tmp}/bin-restore/docker"

: >"${tmp}/docker-calls.log"
PATH="${tmp}/bin-restore:${PATH}" YES_I_KNOW=0 bash "${work}/scripts/6_db_restore.sh" "${tmp}/guard.dump" \
  </dev/null >"${tmp}/out16-cancel" 2>&1 || {
  cat "${tmp}/out16-cancel"
  fail "无 YES_I_KNOW 且非交互时应取消恢复而非中止"
}
grep -q "Cancelled" "${tmp}/out16-cancel" || fail "非交互未确认时未取消恢复"
if grep -q "stop xadmin-server" "${tmp}/docker-calls.log"; then
  fail "取消恢复时不应停服"
fi

: >"${tmp}/docker-calls.log"
if ! PATH="${tmp}/bin-restore:${PATH}" YES_I_KNOW=1 bash "${work}/scripts/6_db_restore.sh" "${tmp}/guard.dump" \
  >"${tmp}/out16" 2>&1; then
  cat "${tmp}/out16"
  fail "YES_I_KNOW=1 时恢复脚本中止"
fi
grep -q "^stop xadmin-server$" "${tmp}/docker-calls.log" || {
  cat "${tmp}/docker-calls.log"
  fail "恢复前未强制停止 xadmin-server"
}

# ---- 17. 备份脚本必须把本次备份路径回填给升级脚本（回滚指引带参）----
mkdir -p "${tmp}/backup-scripts"
cat >"${tmp}/backup-scripts/5_db_backup.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "${tmp}/fake.dump" >"\${DB_BACKUP_FILE_OUT}"
EOS
out=$("${BASH_BIN}" -c "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; SCRIPT_DIR='${tmp}/backup-scripts'; backup_db; printf '%s' \"\${db_backup_file}\"")
[[ "${out}" == "${tmp}/fake.dump" ]] || fail "backup_db 未回填本次备份路径（得到 '${out}'）"

# ---- 18. 没有旧镜像时 clean_images 不得因 grep 无匹配而中止升级 ----
mkdir -p "${tmp}/bin-noimages"
cat >"${tmp}/bin-noimages/docker" <<'EOS'
#!/bin/sh
case "$*" in
  images*) echo "other/image:1" ;;
esac
exit 0
EOS
chmod +x "${tmp}/bin-noimages/docker"
if ! PATH="${tmp}/bin-noimages:${PATH}" "${BASH_BIN}" -c "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; to_version='new'; clean_images" >"${tmp}/out18" 2>&1; then
  cat "${tmp}/out18"
  fail "无旧镜像时 clean_images 中止（grep 无匹配未兜底？）"
fi

# ---- 19. 旧 config.txt 缺验证码票据键时补齐（升级必现的 captcha.E002），且重跑幂等 ----
"${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; ensure_captcha_ticket_secret" >"${tmp}/out19" 2>&1 || {
  cat "${tmp}/out19"
  fail "ensure_captcha_ticket_secret 中止"
}
captcha_secret=$("${BASH_BIN}" -c "source '${work}/scripts/utils.sh'; get_config CAPTCHA_TICKET_SECRET")
captcha_audience=$("${BASH_BIN}" -c "source '${work}/scripts/utils.sh'; get_config CAPTCHA_TICKET_AUDIENCE")
[[ ${#captcha_secret} -eq 48 ]] || fail "CAPTCHA_TICKET_SECRET 未生成 48 位（得到 ${#captcha_secret} 位）"
[[ -n "${captcha_audience}" ]] || fail "CAPTCHA_TICKET_AUDIENCE 未写入部署标识"
"${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; ensure_captcha_ticket_secret" >/dev/null 2>&1
[[ "$("${BASH_BIN}" -c "source '${work}/scripts/utils.sh'; get_config CAPTCHA_TICKET_SECRET")" == "${captcha_secret}" ]] ||
  fail "ensure_captcha_ticket_secret 重跑覆盖了已有密钥"

# ---- 20. 直接执行升级脚本（不经 xadmin.sh 传参）不得因裸 $1 中止 ----
out=$("${BASH_BIN}" -c "set -u; source '${work}/scripts/7_upgrade.sh'; printf %s \"\${target}\"" 2>&1) || {
  echo "${out}"
  fail "7_upgrade.sh 无参加载中止（target=\$1 未兜底？）"
}
[[ -z "${out}" ]] || fail "无参时 target 应为空（得到 '${out}'）"

# ---- 21. 本机 IP 推导：hostname -I 不可用时必须回落，不能被 set -e 放大成中止 ----
mkdir -p "${tmp}/bin-badhostname"
printf '#!/bin/sh\nexit 1\n' >"${tmp}/bin-badhostname/hostname"
chmod +x "${tmp}/bin-badhostname/hostname"
out=$(PATH="${tmp}/bin-badhostname:${PATH}" "${BASH_BIN}" -euo pipefail -c "source '${work}/scripts/utils.sh'; get_host_ip" 2>&1) || {
  echo "${out}"
  fail "hostname -I 不可用时 get_host_ip 中止（赋值语句的非零退出码被 set -e 放大？）"
}
[[ -n "${out}" ]] || fail "get_host_ip 未输出任何地址（回落分支失效）"

echo "set -u runtime guard passed"

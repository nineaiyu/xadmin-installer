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

# ---- 22. 没有配置文件时 config --help 可用、config init 能生成配置 ----
# 原实现在 main() 里无条件要求 CONFIG_FILE 存在：新机器上 `config init`
# （首次生成配置的唯一入口）与 `config --help` 一律以
# "Configuration file not found" 退出，帮助与初始化两条路径都不可用
noconf="${tmp}/nocfg"
mkdir -p "${noconf}"
cp -R scripts "${noconf}/scripts"
cp static.env "${noconf}/static.env"
cp config-example.txt "${noconf}/config-example.txt"
cp -R config_init "${noconf}/config_init"
# prepare_config 会把 compose/.env 软链到配置文件（真实安装包里 compose/ 一定存在）
mkdir -p "${noconf}/compose"
sed_inplace "s#^export CONFIG_DIR=.*#export CONFIG_DIR='${noconf}/cfg'#" "${noconf}/scripts/const.sh"

out=$("${BASH_BIN}" "${noconf}/scripts/config.sh" --help 2>&1) || {
  echo "${out}"
  fail "缺少配置文件时 config --help 中止"
}
grep -q "Usage" <<<"${out}" || {
  echo "${out}"
  fail "config --help 未打印用法"
}

out=$("${BASH_BIN}" "${noconf}/scripts/config.sh" init 2>&1) || true
grep -q "Configuration file not found" <<<"${out}" && {
  echo "${out}"
  fail "缺少配置文件时 config init 被预检拦下（首次生成配置的唯一入口）"
}
if [[ "$(uname -s)" == "Darwin" ]]; then
  # BSD sed 不支持 set_config 用的 `sed -i`（GNU 语法），macOS 本地只能校验
  # 「不再被预检拦下」；完整跑通由 Linux（CI / 目标机）覆盖
  echo "[skip] config init 完整生成校验（BSD sed 环境）"
else
  "${BASH_BIN}" "${noconf}/scripts/config.sh" init >"${tmp}/out22" 2>&1 || {
    cat "${tmp}/out22"
    fail "缺少配置文件时 config init 中止（首次生成配置的唯一入口）"
  }
  [[ -f "${noconf}/cfg/config.txt" ]] || fail "config init 未生成 config.txt"
fi

# ---- 23. reconfig 必须真的把 compose 命令行交给 docker ----
# xadmin.sh 的 reconfig 分支使用 ${EXE}；一旦它被归到「不需要已有部署」的分组，
# ${EXE} 保持空串，`${EXE} down -v` 退化成执行命令 `down`（command not found，127）。
# xadmin.sh 拒绝在 Darwin 执行，且脚本用到 bash 4 的 ${var^^}，仅 Linux 校验。
if [[ "$(uname -s)" == "Darwin" ]]; then
  echo "[skip] reconfig 行为校验（xadmin.sh 仅面向 Linux）"
else
  cp xadmin.sh "${work}/xadmin.sh"
  cp config-example.txt "${work}/config-example.txt"
  cp -R config_init "${work}/config_init"
  mkdir -p "${work}/compose"
  mkdir -p "${tmp}/bin-reconfig"
  {
    printf '#!/bin/sh\n'
    printf 'echo "$*" >>"%s/reconfig-calls.log"\n' "${tmp}"
    printf 'case "$*" in *inspect*) echo healthy ;; esac\n'
    printf 'exit 0\n'
  } >"${tmp}/bin-reconfig/docker"
  chmod +x "${tmp}/bin-reconfig/docker"
  : >"${tmp}/reconfig-calls.log"
  out=$(cd "${work}" && PATH="${tmp}/bin-reconfig:${PATH}" "${BASH_BIN}" ./xadmin.sh reconfig </dev/null 2>&1) || {
    echo "${out}"
    fail "reconfig 中止（\${EXE} 未解析？）"
  }
  grep -q "down -v" "${tmp}/reconfig-calls.log" || {
    echo "${out}"
    fail "reconfig 未调用 docker compose down -v（\${EXE} 未解析？）"
  }
fi

# ---- 24. 拉取目标：直连 Docker Hub 时第三方短名必须换上游名，带前缀/已带 registry 不得重复拼 ----
# get_images 产出短名（pgvector:pg17 / redis:8.10.4），而 Docker Hub 上没有 library/pgvector；
# 直连形态（DOCKER_IMAGE_MIRROR=0 且 DOCKER_IMAGE_PREFIX 为空）若按短名拉必然失败。
# 上游名以 utils/base-images.yml 的映射键为唯一依据，故这里逐条对账。
short_images=$("${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; get_images")
[[ -n "${short_images}" ]] || fail "get_images 无输出"
while IFS= read -r img; do
  [[ -n "${img}" ]] || continue
  case "${img}" in
    */*) continue ;; # 自有镜像（nineaiyu/xadmin-*）不参与短名映射
  esac
  src=$("${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; third_party_image_source '${img}'")
  [[ -n "${src}" ]] || fail "第三方镜像 ${img} 缺少 Docker Hub 上游名映射"
  [[ "${src}" == *":${img#*:}" ]] || fail "上游名 tag 与短名不一致：${src} vs ${img}"
  grep -q "\"${src}\":" "${REPO_ROOT}/utils/base-images.yml" ||
    fail "上游名 ${src} 不在 utils/base-images.yml 的映射键中"
done <<<"${short_images}"

# 桩 docker：image inspect 一律失败（强制走真实拉取分支），其余调用记进日志
mkdir -p "${tmp}/bin-pull"
cat >"${tmp}/bin-pull/docker" <<EOS
#!/bin/sh
echo "\$*" >>"${tmp}/pull-calls.log"
case "\$*" in
  "image inspect"*) exit 1 ;;
esac
exit 0
EOS
chmod +x "${tmp}/bin-pull/docker"

pull_target() {
  local name="$1" image="$2" expect="$3"
  shift 3
  : >"${tmp}/pull-calls.log"
  if ! PATH="${tmp}/bin-pull:${PATH}" env "$@" "${BASH_BIN}" -c \
    "set -u; source '${work}/scripts/utils.sh'; pull_image '${image}'" >"${tmp}/out24-${name}" 2>&1; then
    cat "${tmp}/out24-${name}"
    fail "pull_image ${name} 中止"
  fi
  grep -qxF "pull ${expect}" "${tmp}/pull-calls.log" || {
    cat "${tmp}/pull-calls.log"
    fail "pull_image ${name} 未拉取 ${expect}"
  }
}

# 直连：短名换上游名（pgvector 的 repo 段与短名不同；redis 属于官方 library 镜像）
pull_target direct-pgvector pgvector:pg17 docker.io/pgvector/pgvector:pg17 \
  DOCKER_IMAGE_MIRROR=0 IMAGE_PULL_POLICY=IfNotPresent
grep -qxF "tag docker.io/pgvector/pgvector:pg17 pgvector:pg17" "${tmp}/pull-calls.log" || {
  cat "${tmp}/pull-calls.log"
  fail "上游名拉取后未 retag 回短名（compose 用的是短名）"
}
pull_target direct-redis redis:8.10.4 docker.io/library/redis:8.10.4 \
  DOCKER_IMAGE_MIRROR=0 IMAGE_PULL_POLICY=IfNotPresent

# 镜像加速：阿里云仓 nineaiyu 命名空间（与 sync-base-image-mirror 的落点一致）
pull_target mirror-mode pgvector:pg17 registry.cn-beijing.aliyuncs.com/nineaiyu/pgvector:pg17 \
  DOCKER_IMAGE_MIRROR=1 IMAGE_PULL_POLICY=IfNotPresent
# 自定义前缀：第三方短名补 nineaiyu/ 段
pull_target custom-prefix pgvector:pg17 my.reg.example.com/mirror/nineaiyu/pgvector:pg17 \
  DOCKER_IMAGE_MIRROR=0 DOCKER_IMAGE_PREFIX=my.reg.example.com/mirror IMAGE_PULL_POLICY=IfNotPresent
# 自有镜像已带 nineaiyu/：不得再补一段 nineaiyu/
pull_target own-image nineaiyu/xadmin-server:5.1.1 my.reg.example.com/mirror/nineaiyu/xadmin-server:5.1.1 \
  DOCKER_IMAGE_MIRROR=0 DOCKER_IMAGE_PREFIX=my.reg.example.com/mirror IMAGE_PULL_POLICY=IfNotPresent
# 已带 registry 主机：原样拉取，不能再拼前缀
pull_target registry-image registry.example.com/nineaiyu/redis:8.10.4 registry.example.com/nineaiyu/redis:8.10.4 \
  DOCKER_IMAGE_MIRROR=0 DOCKER_IMAGE_PREFIX=my.reg.example.com/mirror IMAGE_PULL_POLICY=IfNotPresent

# 命名空间判定本身（旧实现是未锚定的 `xadmin.*` 子串匹配）
"${BASH_BIN}" -c "source '${work}/scripts/utils.sh'; image_has_namespace nineaiyu/xadmin-web:9.9.9" ||
  fail "image_has_namespace 未识别 nineaiyu/xadmin-web"
if "${BASH_BIN}" -c "source '${work}/scripts/utils.sh'; image_has_namespace pgvector:pg17"; then
  fail "image_has_namespace 误判第三方短名"
fi
"${BASH_BIN}" -c "source '${work}/scripts/utils.sh'; image_has_registry registry.example.com/nineaiyu/redis:8.10.4" ||
  fail "image_has_registry 未识别带 registry 主机的引用"
if "${BASH_BIN}" -c "source '${work}/scripts/utils.sh'; image_has_registry nineaiyu/xadmin-server:5.1.1"; then
  fail "image_has_registry 误判 Docker Hub 命名空间引用"
fi

# ---- 26. 升级后 API 健康探测：celery_status 启动短波动有限重试，超时失败 ----
mkdir -p "${tmp}/bin-health"
cat >"${tmp}/bin-health/sleep" <<'EOS'
#!/bin/sh
exit 0
EOS
cat >"${tmp}/bin-health/docker" <<EOS
#!/bin/sh
count_file="${tmp}/health-calls.log"
count=0
[[ -f "\${count_file}" ]] && count=\$(cat "\${count_file}")
count=\$((count + 1))
printf '%s' "\${count}" >"\${count_file}"
case "\${count}" in
  1) printf '{"status":true,"db_status":true,"redis_status":true,"celery_status":false}' ;;
  *) printf '{"status":true,"db_status":true,"redis_status":true,"celery_status":true}' ;;
esac
EOS
chmod +x "${tmp}/bin-health/sleep" "${tmp}/bin-health/docker"
: >"${tmp}/health-calls.log"
PATH="${tmp}/bin-health:${PATH}" "${BASH_BIN}" -c \
  "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; wait_app_health_api 3 0" ||
  fail "wait_app_health_api 未在 celery_status 恢复后通过"

# 始终 celery_status=false：重试耗尽必须返回非零（由 verify_app_health 走回滚指引）
cat >"${tmp}/bin-health/docker" <<'EOS'
#!/bin/sh
printf '{"status":true,"db_status":true,"redis_status":true,"celery_status":false}'
EOS
chmod +x "${tmp}/bin-health/docker"
if PATH="${tmp}/bin-health:${PATH}" "${BASH_BIN}" -c \
  "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; wait_app_health_api 2 0" >/dev/null 2>&1; then
  fail "wait_app_health_api 在 celery_status 持续 false 时不应通过"
fi

# CELERY_ENABLED=0（模块裁剪）：不要求 celery_status=true
cat >"${tmp}/bin-health/docker" <<'EOS'
#!/bin/sh
printf '{"status":true,"db_status":true,"redis_status":true,"celery_status":false}'
EOS
chmod +x "${tmp}/bin-health/docker"
PATH="${tmp}/bin-health:${PATH}" "${BASH_BIN}" -c \
  "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; get_config() { printf '0'; }; wait_app_health_api 1 0" ||
  fail "CELERY_ENABLED=0 时 wait_app_health_api 不应要求 celery_status"

# ---- 27. 无人值守主确认：INPLACE_ALIGN=1 跳过主确认；默认仍为 n（非交互退出 3）----
INPLACE_ALIGN=1 "${BASH_BIN}" -c \
  "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; read_from_input() { return 1; }; confirm_upgrade '6.0.0'" ||
  fail "INPLACE_ALIGN=1 时 confirm_upgrade 应跳过主确认（无人值守 /dev/null 升级）"
if INPLACE_ALIGN=0 "${BASH_BIN}" -c \
  "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; read_from_input() { export \"\$1\"=\"\$4\"; }; confirm_upgrade '6.0.0'" >/dev/null 2>&1; then
  fail "默认主确认值应为 n（非交互必须拒绝升级）"
fi
if INPLACE_ALIGN=1 "${BASH_BIN}" -c \
  "set -u; set -- ''; source '${work}/scripts/7_upgrade.sh'; confirm_upgrade ''" >/dev/null 2>&1; then
  fail "目标版本为空时 INPLACE_ALIGN=1 也不应放行"
fi

# ---- 28. 插件容器隔离可选开关：默认不追加 override；PLUGIN_ISOLATION=1 才追加，且按启用服务拆分 ----
default_compose=$("${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; get_docker_compose_cmd_line")
[[ "${default_compose}" != *"plugin-isolation"* ]] ||
  fail "PLUGIN_ISOLATION 未启用时不应追加 plugin-isolation override（得到：${default_compose}）"
if "${BASH_BIN}" "${work}/scripts/config.sh" plugin-isolation yes >/dev/null 2>&1; then
  fail "config.sh plugin-isolation 应拒绝非法值"
fi
"${BASH_BIN}" "${work}/scripts/config.sh" plugin-isolation 1 >/dev/null ||
  fail "config.sh plugin-isolation 1 失败"
grep -q '^PLUGIN_ISOLATION=1$' "${work}/cfg/config.txt" || fail "PLUGIN_ISOLATION=1 未写入 config.txt"
isolation_compose=$("${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; get_docker_compose_cmd_line")
[[ "${isolation_compose}" == *"-f compose/plugin-isolation.yml"* ]] ||
  fail "PLUGIN_ISOLATION=1 时未追加 server override（得到：${isolation_compose}）"
[[ "${isolation_compose}" == *"-f compose/plugin-isolation-celery.yml"* ]] ||
  fail "PLUGIN_ISOLATION=1 时未追加 celery override（得到：${isolation_compose}）"
# 模块裁剪（如 CELERY_ENABLED=0）时服务列表不含 celery：不得追加仅含 celery 的 override
# （否则 compose 出现缺 image 的游离服务）；用桩替换服务列表，避免依赖 bash 4 的 ${var^^}
trimmed_compose=$("${BASH_BIN}" -c "set -u; source '${work}/scripts/utils.sh'; get_docker_compose_services() { echo 'server web'; }; get_docker_compose_cmd_line")
[[ "${trimmed_compose}" == *"-f compose/plugin-isolation.yml"* ]] ||
  fail "服务裁剪后仍应保留 server override（得到：${trimmed_compose}）"
[[ "${trimmed_compose}" != *"plugin-isolation-celery.yml"* ]] ||
  fail "服务裁剪后不应追加 celery override（得到：${trimmed_compose}）"
# 删除该行后写入 0（走追加分支，避免 BSD sed 下 set_config 的就地替换差异；Linux 目标机两条路径等价）
grep -v '^[[:space:]]*PLUGIN_ISOLATION=' "${work}/cfg/config.txt" >"${work}/cfg/config.tmp"
mv "${work}/cfg/config.tmp" "${work}/cfg/config.txt"
"${BASH_BIN}" "${work}/scripts/config.sh" plugin-isolation 0 >/dev/null ||
  fail "config.sh plugin-isolation 0 失败"
grep -q '^PLUGIN_ISOLATION=0$' "${work}/cfg/config.txt" || fail "PLUGIN_ISOLATION=0 未写回 config.txt"

# ---- 29. 插件隔离宿主机 userns 限制提示：只读告警到 stderr，非 Linux / 文件缺失静默 ----
mkdir -p "${tmp}/proc-restricted/kernel" "${tmp}/proc-apparmor-only/kernel" \
  "${tmp}/proc-open/kernel" "${tmp}/proc-empty/kernel"
echo 1 >"${tmp}/proc-restricted/kernel/apparmor_restrict_unprivileged_userns"
echo 0 >"${tmp}/proc-restricted/kernel/unprivileged_userns_clone"
echo 1 >"${tmp}/proc-apparmor-only/kernel/apparmor_restrict_unprivileged_userns"
echo 0 >"${tmp}/proc-open/kernel/apparmor_restrict_unprivileged_userns"
echo 1 >"${tmp}/proc-open/kernel/unprivileged_userns_clone"
mkdir -p "${tmp}/bin-uname-linux" "${tmp}/bin-uname-darwin"
cat >"${tmp}/bin-uname-linux/uname" <<'EOS'
#!/bin/sh
case "${1-}" in
  -s) echo Linux ;;
  -m) echo x86_64 ;;
  *) echo Linux ;;
esac
EOS
cat >"${tmp}/bin-uname-darwin/uname" <<'EOS'
#!/bin/sh
case "${1-}" in
  -s) echo Darwin ;;
  -m) echo arm64 ;;
  *) echo Darwin ;;
esac
EOS
chmod +x "${tmp}/bin-uname-linux/uname" "${tmp}/bin-uname-darwin/uname"

host_warn() {
  local name="$1" uname_bin="$2" proc_dir="$3"
  PATH="${uname_bin}:${PATH}" XADMIN_PROC_SYS_DIR="${proc_dir}" "${BASH_BIN}" -c \
    "set -u; source '${work}/scripts/utils.sh'; warn_plugin_isolation_host_restrictions" \
    >"${tmp}/out29-${name}.stdout" 2>"${tmp}/out29-${name}.stderr" ||
    fail "warn_plugin_isolation_host_restrictions ${name} 中止"
  [[ ! -s "${tmp}/out29-${name}.stdout" ]] || fail "${name} 告警污染了 stdout"
}

host_warn restricted "${tmp}/bin-uname-linux" "${tmp}/proc-restricted"
grep -q "kernel.apparmor_restrict_unprivileged_userns=1" "${tmp}/out29-restricted.stderr" ||
  fail "受限宿主未提示 apparmor_restrict_unprivileged_userns=1"
grep -q "kernel.unprivileged_userns_clone=0" "${tmp}/out29-restricted.stderr" ||
  fail "受限宿主未提示 unprivileged_userns_clone=0"
grep -q "XADMIN_PLUGIN_WORKER_WRAPPER" "${tmp}/out29-restricted.stderr" ||
  fail "宿主限制提示缺少外部 wrapper 方案说明"

host_warn apparmor-only "${tmp}/bin-uname-linux" "${tmp}/proc-apparmor-only"
grep -q "kernel.apparmor_restrict_unprivileged_userns=1" "${tmp}/out29-apparmor-only.stderr" ||
  fail "仅 apparmor_restrict_unprivileged_userns=1 时未提示"
[[ -s "${tmp}/out29-apparmor-only.stderr" ]] || fail "apparmor-only 提示为空"

host_warn open "${tmp}/bin-uname-linux" "${tmp}/proc-open"
[[ ! -s "${tmp}/out29-open.stderr" ]] || fail "未受限宿主不应输出告警"
host_warn missing "${tmp}/bin-uname-linux" "${tmp}/proc-empty"
[[ ! -s "${tmp}/out29-missing.stderr" ]] || fail "sysctl 文件缺失时应静默"
host_warn non-linux "${tmp}/bin-uname-darwin" "${tmp}/proc-restricted"
[[ ! -s "${tmp}/out29-non-linux.stderr" ]] || fail "非 Linux 宿主不应输出 userns 告警"

# config plugin-isolation 复用同一只读告警，且机器可读 stdout 不受污染
config_out=$(PATH="${tmp}/bin-uname-linux:${PATH}" XADMIN_PROC_SYS_DIR="${tmp}/proc-restricted" \
  "${BASH_BIN}" "${work}/scripts/config.sh" plugin-isolation 2>"${tmp}/out29-config.stderr") ||
  fail "config.sh plugin-isolation 在受限宿主告警路径中止"
grep -q '^PLUGIN_ISOLATION=0$' <<<"${config_out}" || fail "config plugin-isolation stdout 被污染（得到 '${config_out}'）"
grep -q "kernel.apparmor_restrict_unprivileged_userns=1" "${tmp}/out29-config.stderr" ||
  fail "config plugin-isolation 未输出宿主限制告警"

# 安装 / 升级 / 配置入口均已接线
for script in 4_install_xadmin.sh 7_upgrade.sh config.sh; do
  grep -q "warn_plugin_isolation_host_restrictions" "${work}/scripts/${script}" ||
    fail "${script} 未调用 warn_plugin_isolation_host_restrictions"
done

echo "set -u runtime guard passed"

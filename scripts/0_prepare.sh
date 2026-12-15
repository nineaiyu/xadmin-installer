#!/usr/bin/env bash
# 失败即退：离线安装器不允许"半装"状态继续执行（目标机 CentOS 7 自带 bash 4.2，
# 勿用 4.4 才支持的构造：set -u 下展开空数组会报 unbound，须先判 ${#arr[@]}）
set -euo pipefail
#
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

. "${BASE_DIR}/utils.sh"

IMAGE_DIR="${BASE_DIR}/images"

function download_and_verify() {
  local url=$1
  local target_path=$2
  local md5_url=$3
  local md5_target_path="${target_path}.md5"

  parent_dir=$(dirname "${target_path}")
  if [[ ! -d "${parent_dir}" ]]; then
    mkdir -p "${parent_dir}"
  fi

  prepare_check_required_pkg
  if [[ ! -f "${md5_target_path}" ]]; then
    echo "Starting to download: ${url}.md5"

    if [[ -z "${md5_url}" ]]; then
      md5_url="${url}.md5"
    fi

    wget -q "${md5_url}" -O "${md5_target_path}" || {
      log_error "Download fails, check the network is normal"
      rm -f "${md5_target_path}"
      exit 1
    }
  else
    echo "Using cache: ${md5_target_path}"
  fi

  expected_md5=$(cut -d ' ' -f1 "${md5_target_path}")
  md5_matched=$(check_md5 "${target_path}" "${expected_md5}")
  if [[ ! -f "${target_path}" || "${md5_matched}" != "1" ]]; then
    echo "Starting to download: ${url}"
    wget -q "${url}" -O "${target_path}" || {
      log_error "Download fails, check the network is normal"
      rm -f "${target_path}" "${md5_target_path}"
      exit 1
    }
    # 供应链完整性：下载后必须复核 md5（与 quick_start.sh 对 release tarball 的
    # fail-closed 同一标准）。此前 md5 只用于缓存跳过判断，镜像源被劫持或损坏时
    # 会静默安装坏二进制，失败延迟到运行时
    md5_matched=$(check_md5 "${target_path}" "${expected_md5}")
    if [[ "${md5_matched}" != "1" ]]; then
      log_error "Checksum verification failed for $(basename "${target_path}")"
      rm -f "${target_path}" "${md5_target_path}"
      exit 1
    fi
  else
    echo "Using cache: ${target_path}"
  fi
}

function prepare_docker_bin() {
  download_and_verify "${DOCKER_BIN_URL}" "${BASE_DIR}/docker/docker.tar.gz" "${DOCKER_MD5_URL}"
}

function prepare_compose_bin() {
  download_and_verify "${COMPOSE_BIN_URL}" "${BASE_DIR}/docker/docker-compose" "${COMPOSE_MD5_URL}"
  chown -R root:root "${BASE_DIR}/docker/docker-compose"
  chmod +x "${BASE_DIR}/docker/docker-compose"
}

function prepare_image_files() {
  if ! pgrep -f "docker"&>/dev/null; then
    echo "Docker is not running, please install and start ..."
    exit 1
  fi
  pull_images

  images=$(get_images)
  for image in ${images}; do
    filename=$(basename "${image}").zst
    image_path="${IMAGE_DIR}/${filename}"
    md5_filename=$(basename "${image}").md5
    md5_path="${IMAGE_DIR}/${md5_filename}"

    image_id=$(docker inspect -f "{{.ID}}" "${image}")
    saved_id=""
    if [[ -f "${md5_path}" ]]; then
      saved_id=$(cat "${md5_path}")
    fi

    if [[ ! -d "${IMAGE_DIR}" ]]; then
      mkdir -p "${IMAGE_DIR}"
    fi

    if [[ -f "${image_path}" ]]; then
      if [[ "${image_id}" != "${saved_id}" ]]; then
        rm -f "${image_path}" "${md5_path}"
      else
        echo "The image has been saved, skipping: ${image}"
        continue
      fi
    fi
    echo "Save image ${image} -> ${image_path}"
    # 逐镜像串行保存、保存成功后才写 .md5：原实现的 `docker save | zstd &` + 裸 `wait`
    # （无参数时恒返回 0）会掩盖保存失败，留下被截断的 .zst 与匹配的 .md5，
    # 下次打包命中「已保存」分支跳过，离线包会永久带着坏镜像（安装阶段才暴露）。
    if ! docker save "${image}" | zstd -f -q -o "${image_path}"; then
      log_error "Failed to save image ${image}"
      rm -f "${image_path}" "${md5_path}"
      exit 1
    fi
    echo "${image_id}" >"${md5_path}"
  done
}

function main() {
  prepare_check_required_pkg

  echo 'Preparing Docker offline package'
  echo
  time prepare_docker_bin
  time prepare_compose_bin

  echo 'Preparing image offline package'
  echo
  time prepare_image_files
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
  main
fi

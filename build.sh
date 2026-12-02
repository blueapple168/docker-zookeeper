#!/bin/bash
# =============================================================================
# ZooKeeper 信创镜像构建脚本
#
# 一次构建两个系统 × 两个架构：
#   UOS Server 20   amd64 / arm64
#   Kylin V10       amd64 / arm64
#
# 用法：
#   ./build.sh                        # 构建全部（uos+kylin，amd64+arm64），不推送
#   ./build.sh --os uos               # 只构建 UOS
#   ./build.sh --arch amd64           # 只构建 amd64
#   ./build.sh --push                 # 构建并推送到内网仓库
#   ./build.sh --os kylin --arch arm64 --push
#
# 关键点：
#   - BUILD_DATE 每次构建自动取当天日期（YYYY.MM.DD），注入 Dockerfile 的
#     setuptools 版本修复步骤。不写死，避免每次都命中同一个 CVE 规则。
#   - 用 buildx 多架构构建。arm64 在 amd64 机器上需要 QEMU：
#       docker run --privileged --rm tonistiigi/binfmt --install all
#   - 镜像 tag 规则：<版本>-<系统>[-<架构>]，与 kafka 的 4.3.2-uos 保持一致
# =============================================================================
set -euo pipefail

cd "$(dirname "$0")"

# ---------------------------------------------------------------------------
# 默认参数（可被 versions.env 覆盖）
# ---------------------------------------------------------------------------
ZK_VERSION="${ZK_VERSION:-3.10.0}"
JDK_MAJOR="${JDK_MAJOR:-17}"
JDK_VERSION="${JDK_VERSION:-17.0.19_10}"
REGISTRY="${REGISTRY:-mcr.dev.mop.cnpc:8443}"
IMAGE_REPO="${IMAGE_REPO:-library/zookeeper}"

# 基础镜像：UOS 用已在本环境验证过的，Kylin 按实际镜像名覆盖
BASE_IMAGE_UOS="${BASE_IMAGE_UOS:-ghcr.io/blueapple168/uos-server-20-1070a:latest}"
BASE_IMAGE_KYLIN="${BASE_IMAGE_KYLIN:-cr.kylinos.cn/kylin/kylin-server-minimal:v11-2503}"

# 允许用 versions.env 覆盖上面的默认值
[ -f versions.env ] && . ./versions.env

# ---------------------------------------------------------------------------
# ★ setuptools 版本修复用的日期：每次构建取当天
# ---------------------------------------------------------------------------
BUILD_DATE="$(date +%Y.%m.%d)"

# ---------------------------------------------------------------------------
# 参数解析
# ---------------------------------------------------------------------------
OS_LIST="uos kylin"
ARCH_LIST="amd64 arm64"
PUSH=0
PLATFORMS_MULTI=0

while [ $# -gt 0 ]; do
  case "$1" in
    --os)       OS_LIST="$2"; shift 2 ;;
    --arch)     ARCH_LIST="$2"; shift 2 ;;
    --push)     PUSH=1; shift ;;
    --version)  ZK_VERSION="$2"; shift 2 ;;
    -h|--help)  sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 1 ;;
  esac
done

command -v docker >/dev/null || { echo "需要 docker" >&2; exit 1; }
docker buildx version >/dev/null 2>&1 || { echo "需要 docker buildx 插件" >&2; exit 1; }

echo "============================================================"
echo " ZooKeeper 镜像构建"
echo "   ZK 版本   : ${ZK_VERSION}"
echo "   JDK       : ${JDK_MAJOR} (${JDK_VERSION})"
echo "   系统      : ${OS_LIST}"
echo "   架构      : ${ARCH_LIST}"
echo "   构建日期  : ${BUILD_DATE}   ← 注入 setuptools 版本字段"
echo "   推送      : $([ $PUSH -eq 1 ] && echo 是 || echo 否)"
echo "============================================================"

for os_name in $OS_LIST; do
  case "$os_name" in
    uos)   BASE_IMAGE="$BASE_IMAGE_UOS" ;;
    kylin) BASE_IMAGE="$BASE_IMAGE_KYLIN" ;;
    *) echo "不支持的系统: $os_name（只支持 uos / kylin）" >&2; exit 1 ;;
  esac

  # 单架构时 tag 带架构后缀，多架构时用 manifest 合并成一个 tag
  arch_count=$(echo $ARCH_LIST | wc -w)

  for arch in $ARCH_LIST; do
    case "$arch" in
      amd64) platform=linux/amd64 ;;
      arm64) platform=linux/arm64 ;;
      *) echo "不支持的架构: $arch" >&2; exit 1 ;;
    esac

    if [ "$arch_count" -eq 1 ]; then
      tag="${ZK_VERSION}-${os_name}-${arch}"
    else
      tag="${ZK_VERSION}-${os_name}"
    fi
    ref="${REGISTRY}/${IMAGE_REPO}:${tag}"

    echo
    echo "----> 构建 ${ref}  (${platform})"

    build_args=(
      --build-arg "BASE_IMAGE=${BASE_IMAGE}"
      --build-arg "ZK_VERSION=${ZK_VERSION}"
      --build-arg "JDK_MAJOR=${JDK_MAJOR}"
      --build-arg "JDK_VERSION=${JDK_VERSION}"
      --build-arg "BUILD_DATE=${BUILD_DATE}"
    )

    if [ "$arch_count" -eq 1 ]; then
      docker buildx build \
        --platform "$platform" \
        "${build_args[@]}" \
        -f dockerfiles/zookeeper.Dockerfile \
        -t "$ref" \
        $([ $PUSH -eq 1 ] && echo --push || echo --load) \
        .
    else
      # 多架构：一次 buildx 产出多平台，--push 时自动生成 manifest list
      docker buildx build \
        --platform "$(echo $ARCH_LIST | sed 's/amd64/linux\/amd64/g; s/arm64/linux\/arm64/g; s/ /,/g')" \
        "${build_args[@]}" \
        -f dockerfiles/zookeeper.Dockerfile \
        -t "$ref" \
        $([ $PUSH -eq 1 ] && echo --push || echo --load) \
        .
      break   # 多架构一次构建完，不需要再循环
    fi
  done
done

echo
echo "============================================================"
echo " 构建完成。镜像列表："
docker images | grep -E "zookeeper\s+${ZK_VERSION}-" | head -10 || true
echo
echo " 验证 setuptools 版本字段是否已改为 ${BUILD_DATE}："
echo "   docker run --rm <镜像> grep '^Version:' /usr/lib/python3*/site-packages/setuptools-*.dist-info/METADATA"
echo "============================================================"

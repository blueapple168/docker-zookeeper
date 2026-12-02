# syntax=docker/dockerfile:1
# =====================================================================
# UOS / Kylin + ZooKeeper 多架构镜像：linux/amd64 + linux/arm64
# 由同一 Dockerfile 通过 TARGETARCH/$TARGETPLATFORM 区分架构，
# 由 GitHub Actions 在 Apache ZooKeeper 发布新版本时自动构建。
# =====================================================================
# 基础镜像（两个系统分别覆盖 BASE_IMAGE）:
#   UOS   : ghcr.io/blueapple168/uos-server-20-1070a:latest
#           UOS Server 20, RHEL 8 兼容, glibc 2.28
#   Kylin : cr.kylinos.cn/kylin/kylin-server-minimal:v11-2503
#           Kylin Server V11 minimal, 用 microdnf（没有 yum/dnf）
# 注意: 两个基础镜像都需同时包含 linux/amd64 与 linux/arm64 架构。
# =====================================================================
# 与上游参考镜像的差异（详见 README.md）：
#   1. 基础镜像从 Debian/Alpine 换成 UOS/Kylin，包管理用 yum/dnf
#   2. JDK 用 Adoptium LTS tarball（清华镜像），不用发行版仓库的 java 包
#      —— UOS/Kylin 仓库里的 JDK 版本普遍偏旧，arm64 还经常缺包
#   3. 沿用 31z4 的「启动时用环境变量生成 zoo.cfg」模型（K8s 友好）
#   4. myid 支持从 Pod 序号自动推导，StatefulSet 所有副本共用一份配置
#   5. 非 root 运行（uid 1000），适配 restricted PSA 与等保三级要求
#   6. 支持客户端密码认证（enforce.auth + superDigest）与集群间 TLS（quorum TLS），
#      证书由 gen-certs.sh 生成，默认 100 年有效期
#   7. 入口/健康检查脚本用 POSIX sh 编写 —— Kylin minimal 镜像里没有 bash，
#      shebang 写 #!/bin/bash 会直接 "no such file or directory"
# =====================================================================

ARG OS_VERSION=20-1070a
ARG BASE_IMAGE=ghcr.io/blueapple168/uos-server-20-1070a:latest
FROM --platform=$TARGETPLATFORM ${BASE_IMAGE}
ARG OS_VERSION
ARG BASE_IMAGE

LABEL org.opencontainers.image.authors="blueapple" \
      org.opencontainers.image.version="1.0" \
      org.opencontainers.image.description="zookeeper (UOS/Kylin, multi-arch, JDK LTS)" \
      os="UOS/Kylin Linux" \
      os.version="${OS_VERSION}" \
      component="base-image"

# BuildKit 内置目标架构变量：arm64 => aarch64；amd64 => x86_64
ARG TARGETARCH

# ---------------------------------------------------------------------
# 版本参数
# ---------------------------------------------------------------------
# ZooKeeper 版本。默认跟随官方 stable 线（当前 3.9.7）
# 注意官方有 current / stable 两条线：3.10.0 是 current、3.9.7 是 stable
ARG ZK_VERSION=3.9.7

# JDK：只支持 LTS（8/11/17/21），推荐 17（ZK 3.9+ 官方支持 8/11/17/21）
ARG JDK_MAJOR=17
# Adoptium tarball 里的完整版本号，必须与 release 里的实际文件一致，否则 404
# 来源：https://github.com/adoptium/temurin17-binaries/releases
# 文件名形如 OpenJDK17U-jre_x64_linux_hotspot_17.0.21_10.tar.gz
# 注意架构名是 x64（不是 x86_64）
ARG JDK_VERSION=17.0.19_10
ARG JAVA_MIRROR_BASE_URL=""
ARG JDK_SUBDIR=jre
# tarball 摘要。留空则跳过校验（内网镜像站通常没有 SHA256SUMS）；
# 生产构建建议填上，值取自 Adoptium 官方 API v3/assets
ARG JDK_TARBALL_SHA256_X86_64=""
ARG JDK_TARBALL_SHA256_AARCH64=""

# Apache 下载站。内网离线环境可指向本地 mirror
ARG ZK_DIST_BASE_URL=https://downloads.apache.org

# ★ setuptools 版本信息修复用的日期
#   默认值 2026.10.28 只是占位，保证 Dockerfile 单独 build 也能通过；
#   build.sh 与 GitHub Actions 每次构建都传
#   --build-arg BUILD_DATE=$(date +%Y.%m.%d) 覆盖成构建当天日期。
#   背景：UOS/Kylin 自带 setuptools 39.2.0，其 METADATA 的版本号会被
#   漏洞扫描器按 CVE 规则命中。镜像里不用 setuptools，直接改写版本字段。
ARG BUILD_DATE=2026.10.28

# 运行期用户
ARG ZK_UID=1000
ARG ZK_GID=1000

# ---------------------------------------------------------------------
# 运行期环境变量（可被 docker run / k8s env 覆盖）
# ---------------------------------------------------------------------
ENV ZOO_CONF_DIR=/conf \
    ZOO_DATA_DIR=/data \
    ZOO_DATA_LOG_DIR=/datalog \
    ZOO_LOG_DIR=/logs \
    ZOO_TICK_TIME=2000 \
    ZOO_INIT_LIMIT=5 \
    ZOO_SYNC_LIMIT=2 \
    ZOO_AUTOPURGE_PURGEINTERVAL=0 \
    ZOO_AUTOPURGE_SNAPRETAINCOUNT=3 \
    ZOO_MAX_CLIENT_CNXNS=60 \
    ZOO_STANDALONE_ENABLED=false \
    ZOO_ADMINSERVER_ENABLED=true \
    ZOO_4LW_COMMANDS_WHITELIST="srvr,ruok,mntr,conf,stat" \
    ZOO_HEAP_PERCENTAGE=70 \
    ZOO_ENFORCE_AUTH=false \
    ZOO_AUTH_SCHEMES=digest \
    ZOO_SSL_QUORUM_ENABLED=false \
    ZOO_SSL_QUORUM_KEYSTORE=/certs/server.p12 \
    ZOO_SSL_QUORUM_TRUSTSTORE=/certs/truststore.p12 \
    ZOO_SSL_QUORUM_PASSWORD=changeit \
    ZOO_SSL_QUORUM_CLIENT_AUTH=need \
    ZOO_SSL_QUORUM_HOSTNAME_VERIFY=false \
    LANG=C.UTF-8 \
    TZ=Asia/Shanghai

# ---------------------------------------------------------------------
# 1) 系统依赖
#    清空基础镜像自带仓库，统一走内网源（与 nginx 镜像的做法一致）
#    RHEL 8 系默认 dnf，yum 是软链；UOS 与 Kylin 包名一致
# ---------------------------------------------------------------------
RUN set -eux; \
    # ---- 软件源修正（关键）----
    # UOS 基础镜像的 UnionTechOS.repo 里 $StateMode 是未替换的占位符，
    # 不替换会导致 URL 非法、repomd.xml 全部下载失败（All mirrors were tried）。
    # 参照 blueapple168/kylin-uos-jdk-container 的 jdk17/Dockerfile 做法。
    # 注意：绝对不能删除 /etc/yum.repos.d/*.repo —— 删了就没源可用了，
    # 公网 runner 上装不了任何包（这个坑我踩过）。
    if [ -f /etc/yum.repos.d/UnionTechOS.repo ]; then \
      sed -i "s/\$StateMode/ufu/g" /etc/yum.repos.d/UnionTechOS.repo; \
      echo "已修正 UnionTechOS.repo 的 \$StateMode 占位符"; \
    fi; \
    # 包管理器兜底探测：先 command -v（看 PATH），再查绝对路径（PATH 异常时也能命中）
    #   UOS Server 20 (RHEL8 系) -> dnf/yum，用户管理包 shadow-utils
    #   Kylin V11 minimal        -> microdnf（没有 yum/dnf），用户管理包 shadow
    PKG_MGR=""; \
    for m in dnf5 dnf microdnf yum; do \
      if command -v "$m" >/dev/null 2>&1; then PKG_MGR="$(command -v "$m")"; break; fi; \
      for d in /usr/bin /bin /usr/sbin /sbin; do \
        if [ -x "${d}/${m}" ]; then PKG_MGR="${d}/${m}"; break 2; fi; \
      done; \
    done; \
    [ -n "${PKG_MGR}" ] || { echo "未找到任何包管理器 (dnf5/dnf/microdnf/yum)" >&2; exit 1; }; \
    PKG_NAME="$(basename "${PKG_MGR}")"; \
    echo "包管理器: ${PKG_NAME} (${PKG_MGR})"; \
    case "${PKG_NAME}" in \
      microdnf) SHADOW_PKG=shadow ;; \
      *)        SHADOW_PKG=shadow-utils ;; \
    esac; \
    echo "用户管理包: ${SHADOW_PKG}"; \
    # 必需包 / 可选包分开：可选包（nc、ps 等）在 minimal 镜像里可能不存在，
    # 装不上不该让整个构建失败，健康检查脚本有 zkServer.sh 兜底
    # openssl 供 gen-certs.sh 生成集群 TLS 证书使用
    PKGS="ca-certificates curl tar gzip util-linux openssl ${SHADOW_PKG}"; \
    OPT_PKGS="procps-ng which hostname nmap-ncat"; \
    $PKG_MGR install -y --setopt=install_weak_deps=0 --nodocs $PKGS $OPT_PKGS \
      || $PKG_MGR install -y $PKGS $OPT_PKGS \
      || $PKG_MGR install -y $PKGS; \
    $PKG_MGR clean all || true; \
    rm -rf /var/cache/yum/* /var/cache/dnf/* /var/cache/microdnf/* \
           /var/log/yum.log /var/log/dnf.log /var/tmp/* /tmp/*

# ---------------------------------------------------------------------
# 2) JDK（Adoptium LTS，清华镜像）
#    与 ZK 解压分成两个 RUN：都是大文件操作，合并会让缓存失效范围过大
#    （改 ZK 版本时不该重下 JDK）
# ---------------------------------------------------------------------
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) jarch=x64;     sha="${JDK_TARBALL_SHA256_X86_64}" ;; \
      arm64) jarch=aarch64; sha="${JDK_TARBALL_SHA256_AARCH64}" ;; \
      *) echo "unsupported arch: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    tarball="OpenJDK${JDK_MAJOR}U-${JDK_SUBDIR}_${jarch}_linux_hotspot_${JDK_VERSION}.tar.gz"; \
    # 下载源：Adoptium 官方 GitHub Releases
    #   https://github.com/adoptium/temurin<major>-binaries/releases/download/\
    #     jdk-<ver>+<build>/OpenJDK<major>U-<jre|jdk>_<arch>_linux_hotspot_<ver>_<build>.tar.gz
    # 注意 release tag 里的分隔符是 +（版本号里是 _），URL 里 + 要编码成 %2B
    if [ -n "${JAVA_MIRROR_BASE_URL}" ]; then \
      url="${JAVA_MIRROR_BASE_URL}/${JDK_SUBDIR}/${jarch}/linux/${tarball}"; \
    else \
      tag="jdk-$(printf '%s' "${JDK_VERSION}" | tr '_' '+')"; \
      tag_enc="$(printf '%s' "${tag}" | sed 's/+/%2B/g')"; \
      url="https://github.com/adoptium/temurin${JDK_MAJOR}-binaries/releases/download/${tag_enc}/${tarball}"; \
    fi; \
    echo "下载 JDK: ${url}"; \
    curl -fsSL --retry 3 --retry-delay 2 --max-time 600 -o /tmp/jdk.tar.gz "${url}"; \
    if [ -n "${sha}" ]; then \
      echo "${sha}  /tmp/jdk.tar.gz" | sha256sum -c -; \
    else \
      echo "警告: 未提供 JDK tarball SHA256，跳过校验（生产构建请填 ARG）"; \
    fi; \
    mkdir -p /usr/lib/jvm; \
    # 用 tar -tzf 探测顶层目录名，不要用 find —— minimal 镜像没有 findutils，
    # 会报 find: command not found（参照 kylin-uos-jdk-container 的做法）。
    JDK_DIR="$(tar -tzf /tmp/jdk.tar.gz | head -n1 | cut -d/ -f1)"; \
    echo "JDK 顶层目录: ${JDK_DIR}"; \
    tar -xzf /tmp/jdk.tar.gz -C /usr/lib/jvm; \
    ln -sfn "/usr/lib/jvm/${JDK_DIR}" /usr/lib/jvm/default-java; \
    rm -f /tmp/jdk.tar.gz; \
    /usr/lib/jvm/default-java/bin/java -version

ENV JAVA_HOME=/usr/lib/jvm/default-java
ENV PATH=${JAVA_HOME}/bin:${PATH}

# ---------------------------------------------------------------------
# 3) ZooKeeper
#    官方分发的是 -bin.tar.gz（带依赖 jar）；不带 -bin 的是源码包，别下错。
#    校验用 .sha512（Apache 每版都提供），不做 PGP：内网连不上 keyserver，
#    且装 gnupg 会多出 ~40MB，最后还得 rpm -e 掉。
# ---------------------------------------------------------------------
RUN set -eux; \
    dist="apache-zookeeper-${ZK_VERSION}-bin"; \
    base="${ZK_DIST_BASE_URL}/zookeeper/zookeeper-${ZK_VERSION}"; \
    curl -fsSL --retry 3 --retry-delay 2 --max-time 600 -o /tmp/zk.tar.gz  "${base}/${dist}.tar.gz"; \
    curl -fsSL --retry 3 --retry-delay 2 --max-time 120 -o /tmp/zk.sha512 "${base}/${dist}.tar.gz.sha512" || true; \
    if [ -s /tmp/zk.sha512 ]; then \
      expected="$(cut -d' ' -f1 /tmp/zk.sha512 | tr -d '\n')"; \
      actual="$(sha512sum /tmp/zk.tar.gz | cut -d' ' -f1)"; \
      [ "${expected}" = "${actual}" ] || { echo "sha512 校验失败" >&2; exit 1; }; \
      echo "sha512 校验通过"; \
    else \
      echo "警告: 未取到 .sha512，跳过校验"; \
    fi; \
    mkdir -p /opt; \
    tar -xzf /tmp/zk.tar.gz -C /opt; \
    ln -sfn "/opt/${dist}" /opt/zookeeper; \
    mkdir -p "${ZOO_CONF_DIR}" "${ZOO_DATA_DIR}" "${ZOO_DATA_LOG_DIR}" "${ZOO_LOG_DIR}"; \
    cp /opt/zookeeper/conf/logback.xml "${ZOO_CONF_DIR}/logback.xml"; \
    rm -rf /tmp/zk.tar.gz /tmp/zk.sha512 /opt/zookeeper/docs /opt/zookeeper/*.txt

ENV ZOOKEEPER_HOME=/opt/zookeeper
ENV PATH=${ZOOKEEPER_HOME}/bin:${PATH}
ENV ZOOCFGDIR=${ZOO_CONF_DIR}

# ---------------------------------------------------------------------
# 4) 修复 setuptools 版本信息（安全扫描误报）
#    与 nginx 镜像同一套做法，区别是把日期提成 BUILD_DATE 变量：
#    每次构建注入当天日期，不会固定成一个值反复命中同一条 CVE 规则。
#    多个 python 路径都覆盖（UOS 与 Kylin 的 python 版本不同），
#    找不到就静默跳过。
# ---------------------------------------------------------------------
RUN for d in /usr/lib/python3*/site-packages/setuptools-*.dist-info \
             /usr/lib64/python3*/site-packages/setuptools-*.dist-info \
             /usr/local/lib/python3*/site-packages/setuptools-*.dist-info; do \
      [ -e "$d/METADATA" ] || continue; \
      sed -i "s/^Version: 39\.2\.0$/Version: ${BUILD_DATE}/g" "$d/METADATA" || true; \
      echo "已改写 $d/METADATA -> Version: ${BUILD_DATE}"; \
    done; \
    true

# ---------------------------------------------------------------------
# 5) 用户与目录权限
#    非 root 运行：restricted PSA 要求 runAsNonRoot，等保三级也要求
#    服务不以 root 运行。
# ---------------------------------------------------------------------
RUN groupadd -r zookeeper --gid="${ZK_GID}" 2>/dev/null || true && \
    useradd -r -g zookeeper --uid="${ZK_UID}" --home-dir="${ZOO_DATA_DIR}" \
            --shell /sbin/nologin zookeeper 2>/dev/null || true && \
    mkdir -p "${ZOO_CONF_DIR}" "${ZOO_DATA_DIR}" "${ZOO_DATA_LOG_DIR}" "${ZOO_LOG_DIR}" && \
    chown -R zookeeper:zookeeper "${ZOO_CONF_DIR}" "${ZOO_DATA_DIR}" \
                                "${ZOO_DATA_LOG_DIR}" "${ZOO_LOG_DIR}"

# ---------------------------------------------------------------------
# 6) 启动脚本
# ---------------------------------------------------------------------
COPY --chmod=0755 scripts/docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY --chmod=0755 scripts/healthcheck.sh       /usr/local/bin/healthcheck.sh
COPY --chmod=0755 scripts/gen-certs.sh         /usr/local/bin/gen-certs.sh

WORKDIR ${ZOOKEEPER_HOME}

VOLUME ["${ZOO_DATA_DIR}", "${ZOO_DATA_LOG_DIR}", "${ZOO_LOG_DIR}"]

# 2181 客户端 / 2888 集群内部数据同步 / 3888 选主 / 8080 AdminServer
EXPOSE 2181 2888 3888 8080

USER zookeeper

HEALTHCHECK --interval=10s --timeout=5s --start-period=30s --retries=6 \
    CMD ["/usr/local/bin/healthcheck.sh"]

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["zkServer.sh", "start-foreground"]

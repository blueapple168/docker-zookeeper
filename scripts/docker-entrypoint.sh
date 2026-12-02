#!/bin/sh
# =============================================================================
# ZooKeeper 容器入口脚本
#
# 设计参考 31z4/zookeeper-docker 的 docker-entrypoint.sh（「环境变量生成
# zoo.cfg」模型，天然适配 k8s），在此基础上做了三处针对信创/K8s 的增强：
#
#   1. myid 可以从 Pod 序号自动推导（ZOO_MY_ID 不填时用 hostname 尾部数字 +1），
#      StatefulSet 里所有副本共用同一份配置，不需要为每个序号准备 ConfigMap
#   2. 非 root 运行：以 root 启动时先修目录属主，再用 setpriv 降权到 zookeeper
#      （RHEL 系没有 gosu，setpriv 来自 util-linux）
#   3. 堆内存按容器 limit 的百分比算（-XX:MaxRAMPercentage），
#      改 resources.limits.memory 就等于改堆，不用手调 -Xmx
#
# 环境变量：
#   ZOO_MY_ID                 本节点 server id（1 起）。留空则从 Pod 序号推导
#   ZOO_SERVERS               集群成员，空格分隔，格式 N=host:2888:3888;2181
#   ZOO_TICK_TIME / INIT_LIMIT / SYNC_LIMIT   选主与心跳参数
#   ZOO_STANDALONE_ENABLED    true=单机模式；集群模式必须 false
#   ZOO_HEAP_PERCENTAGE       堆占容器内存上限的百分比，默认 70
#   ZOO_CFG_EXTRA             追加到 zoo.cfg 的任意配置（空格分隔）
# =============================================================================
set -e

log() { echo "[entrypoint] $*"; }

# -----------------------------------------------------------------------------
# 以 root 启动时：修好挂载目录属主，然后降权运行
#   为什么要做：PVC 初次挂载通常归 root，容器以 uid 1000 跑会 Permission denied。
#   只在 root 场景处理，正常以 zookeeper 用户启动时这段不会执行。
# -----------------------------------------------------------------------------
if [ "$(id -u)" = '0' ]; then
  log "以 root 启动，修正数据目录属主后降权到 zookeeper"
  mkdir -p "$ZOO_DATA_DIR" "$ZOO_DATA_LOG_DIR" "$ZOO_LOG_DIR" "$ZOO_CONF_DIR"
  chown -R zookeeper:zookeeper \
        "$ZOO_DATA_DIR" "$ZOO_DATA_LOG_DIR" "$ZOO_LOG_DIR" "$ZOO_CONF_DIR"
  if command -v setpriv >/dev/null 2>&1; then
    exec setpriv --reuid=zookeeper --regid=zookeeper --clear-groups "$0" "$@"
  else
    log "警告: 没有 setpriv，继续以 root 运行（不推荐，等保场景应避免）"
  fi
fi

# -----------------------------------------------------------------------------
# 生成 zoo.cfg（只在不存在时生成，避免覆盖用户挂载的配置）
# -----------------------------------------------------------------------------
CONFIG="$ZOO_CONF_DIR/zoo.cfg"
if [ ! -f "$CONFIG" ]; then
  log "生成 $CONFIG"

  {
    echo "dataDir=$ZOO_DATA_DIR"
    echo "dataLogDir=$ZOO_DATA_LOG_DIR"
    echo "clientPort=2181"
    echo "tickTime=$ZOO_TICK_TIME"
    echo "initLimit=$ZOO_INIT_LIMIT"
    echo "syncLimit=$ZOO_SYNC_LIMIT"
    echo "autopurge.snapRetainCount=$ZOO_AUTOPURGE_SNAPRETAINCOUNT"
    echo "autopurge.purgeInterval=$ZOO_AUTOPURGE_PURGEINTERVAL"
    echo "maxClientCnxns=$ZOO_MAX_CLIENT_CNXNS"
    echo "standaloneEnabled=$ZOO_STANDALONE_ENABLED"
    echo "admin.enableServer=$ZOO_ADMINSERVER_ENABLED"
  } >> "$CONFIG"

  # 集群成员
  if [ -z "${ZOO_SERVERS:-}" ]; then
    if [ "$ZOO_STANDALONE_ENABLED" = "true" ]; then
      log "单机模式，不写 server.N"
    else
      log "警告: 集群模式但未设置 ZOO_SERVERS，将按单节点 server.1 启动"
      ZOO_SERVERS="server.1=localhost:2888:3888;2181"
    fi
  fi
  for server in ${ZOO_SERVERS:-}; do
    echo "$server" >> "$CONFIG"
  done

  if [ -n "${ZOO_4LW_COMMANDS_WHITELIST:-}" ]; then
    echo "4lw.commands.whitelist=$ZOO_4LW_COMMANDS_WHITELIST" >> "$CONFIG"
  fi

  # 任意追加配置（空格分隔的 key=value）
  for extra in ${ZOO_CFG_EXTRA:-}; do
    echo "$extra" >> "$CONFIG"
  done

  log "zoo.cfg 内容："
  sed 's/^/    /' "$CONFIG"
fi

# -----------------------------------------------------------------------------
# 写 myid
#   ZOO_MY_ID 优先；否则从 hostname 尾部的序号推导（StatefulSet 的 <name>-<N>）
#   为什么 +1：ZooKeeper 的 server id 从 1 开始，Pod 序号从 0 开始
# -----------------------------------------------------------------------------
if [ ! -f "$ZOO_DATA_DIR/myid" ]; then
  if [ -n "${ZOO_MY_ID:-}" ]; then
    myid="$ZOO_MY_ID"
  else
    ordinal="${HOSTNAME##*-}"
    case "$ordinal" in
      ''|*[!0-9]*) myid=1; log "hostname 里没有序号（$HOSTNAME），myid 兜底为 1" ;;
      *)           myid=$((ordinal + 1)); log "从 Pod 序号推导 myid: $ordinal + 1 = $myid" ;;
    esac
  fi
  echo "$myid" > "$ZOO_DATA_DIR/myid"
fi
log "myid = $(cat "$ZOO_DATA_DIR/myid")"

# -----------------------------------------------------------------------------
# 认证（客户端必须带密码才能操作）
#
# ZooKeeper 没有「连接即校验密码」的机制，实际做法是两步：
#   1) zookeeper.enforce.auth.enabled=true —— 会话没做 addAuth 就拒绝一切请求
#   2) superDigest —— 管理员的超级口令（可绕过 ACL）
#
# digest 方案的固有限制：ZooKeeper 的 digest 认证不校验密码。客户端把
# user:base64(sha1(user:pass)) 发给服务端，服务端只拿它跟 znode 的 ACL 匹配。
# 也就是「密码对不对」由 ACL（digest:user:hash）保证，而不是登录时校验。
# 需要真正校验口令请用 SASL/DIGEST-MD5，见 README「客户端认证」一节。
# -----------------------------------------------------------------------------
if [ "${ZOO_ENFORCE_AUTH:-false}" = "true" ]; then
  echo "zookeeper.enforce.auth.enabled=true" >> "$CONFIG"
  echo "zookeeper.enforce.auth.schemes=${ZOO_AUTH_SCHEMES:-digest}" >> "$CONFIG"
  log "已启用强制认证，schemes=${ZOO_AUTH_SCHEMES:-digest}"
fi

# 管理员超级口令：把 user:pass 转成 ZooKeeper 认识的 digest 形式
if [ -n "${ZOO_SUPER_USER:-}" ] && [ -n "${ZOO_SUPER_PASSWORD:-}" ]; then
  digest=$(java -cp "${ZOOKEEPER_HOME}/lib/*:${ZOOKEEPER_HOME}/zookeeper.jar" \
      org.apache.zookeeper.server.auth.DigestAuthenticationProvider \
      "${ZOO_SUPER_USER}:${ZOO_SUPER_PASSWORD}" 2>/dev/null \
      | sed -n "s/.*-> *//p" | head -1)
  if [ -n "$digest" ]; then
    echo "zookeeper.DigestAuthenticationProvider.superDigest=${digest}" >> "$CONFIG"
    log "已配置管理员超级口令（用户 ${ZOO_SUPER_USER}）"
  else
    log "警告: 生成 superDigest 失败，管理员口令未生效"
  fi
fi

# -----------------------------------------------------------------------------
# 集群间通信 TLS（quorum TLS）
#   只加密 server 之间的数据同步与选主，不影响客户端连接。
#   证书由 gen-certs.sh 生成，默认 100 年有效期。
# -----------------------------------------------------------------------------
if [ "${ZOO_SSL_QUORUM_ENABLED:-false}" = "true" ]; then
  KS="${ZOO_SSL_QUORUM_KEYSTORE:-/certs/server.p12}"
  TS="${ZOO_SSL_QUORUM_TRUSTSTORE:-/certs/truststore.p12}"
  PW="${ZOO_SSL_QUORUM_PASSWORD:-changeit}"
  if [ ! -f "$KS" ] || [ ! -f "$TS" ]; then
    log "错误: 开启 quorum TLS 但证书不存在 (keystore=$KS truststore=$TS)"
    log "请先用 gen-certs.sh 生成，或挂载已有的 PKCS12 到上述路径"
    exit 1
  fi
  {
    echo "ssl.quorum.enabled=true"
    echo "ssl.quorum.keyStore.location=$KS"
    echo "ssl.quorum.keyStore.password=$PW"
    echo "ssl.quorum.keyStore.type=PKCS12"
    echo "ssl.quorum.trustStore.location=$TS"
    echo "ssl.quorum.trustStore.password=$PW"
    echo "ssl.quorum.trustStore.type=PKCS12"
    echo "ssl.quorum.clientAuth=${ZOO_SSL_QUORUM_CLIENT_AUTH:-need}"
    echo "ssl.quorum.hostnameVerification=${ZOO_SSL_QUORUM_HOSTNAME_VERIFY:-false}"
  } >> "$CONFIG"
  log "已启用集群间 TLS（clientAuth=${ZOO_SSL_QUORUM_CLIENT_AUTH:-need}）"
fi

# -----------------------------------------------------------------------------
# JVM 堆：按容器内存 limit 的百分比（JDK 10+ 的 UseContainerSupport 默认开启）
#   SERVER_JVMFLAGS 是 zkServer.sh 认的变量，用户显式给了就不覆盖
# -----------------------------------------------------------------------------
if [ -z "${SERVER_JVMFLAGS:-}" ]; then
  export SERVER_JVMFLAGS="-XX:MaxRAMPercentage=${ZOO_HEAP_PERCENTAGE} -XX:InitialRAMPercentage=$((ZOO_HEAP_PERCENTAGE / 2)) -XX:+ExitOnOutOfMemoryError -Dzookeeper.jmx.log4j.disable=true"
  log "SERVER_JVMFLAGS = $SERVER_JVMFLAGS"
fi

# 日志目录（logback 通过 ZOO_LOG_DIR 找）
export ZOO_LOG_DIR

exec "$@"

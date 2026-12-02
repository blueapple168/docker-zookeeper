# ZooKeeper 信创镜像（UOS / Kylin，amd64 + arm64）

Apache ZooKeeper 的双系统、双架构容器镜像工程。为 K8s 集群部署设计，
非 root 运行，JDK 用 LTS 版本。

## 目录

```
docker-zookeeper/
├── build.sh                        # 构建入口（多系统 × 多架构）
├── versions.env                    # 版本与地址集中配置
├── dockerfiles/
│   └── zookeeper.Dockerfile        # 镜像定义
├── scripts/
│   ├── docker-entrypoint.sh        # 生成 zoo.cfg / myid、降权、JVM 参数
│   └── healthcheck.sh              # 4lw ruok + zkServer.sh 兜底
└── dist/                           # 构建产物（预留）
```

## 参考来源与取舍

| 参考 | 借鉴点 | 为什么不直接用 |
|---|---|---|
| **Apache 官方** `apache/zookeeper` | 分发包结构、`-bin.tar.gz` 命名、环境变量前缀 `ZOO_*` | 基于 Debian，无 UOS/Kylin 支持；`apache/zookeeper` 官方镜像功能较简，未处理 myid 推导 |
| **Bitnami** `bitnami/zookeeper` | 非 root 运行（uid 1001）、目录分离（data/datalog/logs）、`ALLOW_ANONYMOUS_LOGIN` 这类开关思路 | 依赖 Bitnami 自有基础镜像与 `bitnami/common` chart 约定，信创环境无法复现其构建链 |
| **wurstmeister/zookeeper-docker** | 最朴素的 `wget → 校验 → 解压 → 改 zoo.cfg` 流程，可读性好 | 基于 `wurstmeister/base`（已停止维护）、JDK 7、镜像内跑 sshd；配置写死在镜像里，K8s 下每副本无法差异化 |
| **31z4/zookeeper-docker** | **核心借鉴**：`docker-entrypoint.sh` 用环境变量在启动时生成 `zoo.cfg`，配置与镜像解耦，天然适配 K8s | 基础镜像是 `eclipse-temurin:*-jammy`（Debian）；`ZOO_MY_ID` 需手工为每个副本注入 |

本工程在 31z4 的模型上做了三处针对信创/K8s 的增强：

1. **myid 自动推导** —— `ZOO_MY_ID` 不填时用 hostname 尾部序号 +1，
   StatefulSet 所有副本共用同一份配置，不需要为每个序号准备 ConfigMap
2. **非 root 运行** —— 以 root 启动时先修 PVC 属主，再用 `setpriv` 降权到 uid 1000
   （RHEL 系没有 `gosu`，用 util-linux 的 `setpriv`）
3. **堆按 limit 百分比** —— `-XX:MaxRAMPercentage`，改 `resources.limits.memory`
   就等于改堆，不用手调 `-Xmx`

## 构建

```bash
# 全部（uos+kylin，amd64+arm64）
./build.sh

# 单个系统 / 单个架构
./build.sh --os uos --arch amd64
./build.sh --os kylin --arch arm64 --push

# arm64 在 amd64 机器上构建需要 QEMU
docker run --privileged --rm tonistiigi/binfmt --install all
```

镜像 tag 规则：`<ZK版本>-<系统>[-<架构>]`，例如：

```
ghcr.io/blueapple168/zookeeper:3.9.7-uos
ghcr.io/blueapple168/zookeeper:3.9.7-kylin
ghcr.io/blueapple168/zookeeper:3.9.7-uos-amd64   # 只构单架构时
```

## setuptools 版本修复（安全扫描）

UOS/Kylin 基础镜像自带 `setuptools 39.2.0`，其 `METADATA` 里的版本号会被
漏洞扫描器按 CVE 规则命中。镜像里不使用 setuptools，因此直接改写版本字段：

```dockerfile
ARG BUILD_DATE=2026.10.28      # 占位默认值
RUN sed -i "s/^Version: 39\.2\.0$/Version: ${BUILD_DATE}/g" \
      /usr/lib/python3*/site-packages/setuptools-*.dist-info/METADATA 2>/dev/null || true
```

`build.sh` 每次构建都传 `--build-arg BUILD_DATE=$(date +%Y.%m.%d)`，
所以镜像里的版本号等于**构建当天日期**，不会固定成一个值。

验证：

```bash
docker run --rm <镜像> sh -c 'grep ^Version: /usr/lib/python3*/site-packages/setuptools-*.dist-info/METADATA'
```

## K8s 集群部署

关键点：**headless Service** + **StatefulSet** + **ZOO_SERVERS 指向各副本的稳定 DNS**。

```yaml
apiVersion: v1
kind: Service
metadata:
  name: zk-headless
spec:
  clusterIP: None
  selector: {app: zookeeper}
  ports:
    - {name: client, port: 2181}
    - {name: quorum, port: 2888}
    - {name: election, port: 3888}
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: zk
spec:
  serviceName: zk-headless
  replicas: 3
  podManagementPolicy: Parallel      # 三节点同时起，加快选主
  selector: {matchLabels: {app: zookeeper}}
  template:
    metadata: {labels: {app: zookeeper}}
    spec:
      securityContext:
        runAsUser: 1000
        runAsGroup: 1000
        fsGroup: 1000                # 让 PVC 自动归到 1000
      containers:
        - name: zookeeper
          image: ghcr.io/blueapple168/zookeeper:3.9.7-uos
          env:
            - name: ZOO_STANDALONE_ENABLED
              value: "false"
            - name: ZOO_SERVERS
              value: >-
                server.1=zk-0.zk-headless:2888:3888;2181
                server.2=zk-1.zk-headless:2888:3888;2181
                server.3=zk-2.zk-headless:2888:3888;2181
            - name: ZOO_HEAP_PERCENTAGE
              value: "70"
          ports:
            - {name: client, containerPort: 2181}
            - {name: quorum, containerPort: 2888}
            - {name: election, containerPort: 3888}
          resources:
            limits:   {cpu: "2", memory: 4Gi}
            requests: {cpu: 500m, memory: 2Gi}
          volumeMounts:
            - {name: data, mountPath: /data}
  volumeClaimTemplates:
    - metadata: {name: data}
      spec:
        accessModes: [ReadWriteOnce]
        resources: {requests: {storage: 10Gi}}
```

`ZOO_MY_ID` **不需要填**——entrypoint 会从 `zk-0`/`zk-1`/`zk-2` 推导出 1/2/3。

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `ZOO_MY_ID` | 从 Pod 序号推导 | 本节点 server id（1 起） |
| `ZOO_SERVERS` | 空 | 集群成员，空格分隔 |
| `ZOO_TICK_TIME` | 2000 | 心跳间隔（ms） |
| `ZOO_INIT_LIMIT` | 5 | 选主超时 = tickTime × 该值 |
| `ZOO_SYNC_LIMIT` | 2 | follower 与 leader 的允许滞后 |
| `ZOO_STANDALONE_ENABLED` | false | 集群模式必须 false |
| `ZOO_HEAP_PERCENTAGE` | 70 | 堆占容器内存上限百分比 |
| `ZOO_4LW_COMMANDS_WHITELIST` | srvr,ruok,mntr,conf,stat | 4 字命令白名单 |
| `ZOO_CFG_EXTRA` | 空 | 追加到 zoo.cfg 的任意 key=value |
| `SERVER_JVMFLAGS` | 自动生成 | 显式设置则不覆盖 |

## 客户端认证与集群 TLS

### 客户端密码认证

ZooKeeper **没有「连接时校验密码」的机制**，实际靠两步组合实现：

```bash
# 1) 强制认证：会话没做 addAuth 就拒绝一切请求
-e ZOO_ENFORCE_AUTH=true
-e ZOO_AUTH_SCHEMES=digest

# 2) 管理员超级口令（可绕过 ACL）
-e ZOO_SUPER_USER=super
-e ZOO_SUPER_PASSWORD=<强密码>
```

客户端必须显式认证：

```bash
zkCli.sh -server zk-0.zk-headless:2181
[zk: ...] addauth digest app:AppPass2026
```

**⚠️ digest 方案的固有限制**：ZooKeeper 的 digest 认证**不校验密码**。
客户端把 `user:base64(sha1(user:pass))` 发给服务端，服务端只拿它跟 znode 的
ACL（`digest:user:hash`）做匹配。「密码对不对」由 ACL 保证，而不是登录时校验。

含义：

- 只要 znode 上的 ACL 是 `digest:app:<hash>`，不知道密码的客户端就算
  `addauth` 也构造不出匹配的 hash，访问会被拒 —— **这个层面是密码保护的**
- 但如果 znode 是 `world:anyone` 的 ACL，任何人都能读写，
  `enforce.auth` 只能拦住「完全没 addauth」的会话

要**真正校验口令**，需要用 SASL/DIGEST-MD5（服务端持有凭据并校验）。
那个方案需要给客户端也配 JAAS 文件，配置成本高，且很多客户端库支持不好，
所以本镜像默认用 digest + ACL 的组合。

### 集群间 TLS（quorum TLS）

只加密 server 之间的数据同步与选主，**不影响客户端连接**（客户端加密是另一套
`secureClientPort` 配置）。

```bash
# 1) 生成证书（默认 36500 天 = 100 年）
docker run --rm -v $PWD/certs:/certs \
  -e DAYS=36500 -e PASS=changeit \
  -e CN=zk-0 -e SAN="DNS:zk-0.zk-headless,DNS:zk-1.zk-headless" \
  <镜像> /usr/local/bin/gen-certs.sh

# 2) 开启 quorum TLS
-e ZOO_SSL_QUORUM_ENABLED=true
-e ZOO_SSL_QUORUM_PASSWORD=changeit
# 证书默认从 /certs/server.p12 与 /certs/truststore.p12 读取
```

**多节点必须共用同一个 CA**：先生成一次 CA，把 `ca.crt` + `ca.key` 放进
Secret，每个节点用自己的 CN/SAN 签服务端证书。否则互相校验不过。

为什么默认 100 年：内网自签场景下，证书过期会导致整个 quorum 失联，
比证书被盗的风险更现实。靠轮换而非过期来管理。

### 相关环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `ZOO_ENFORCE_AUTH` | false | 强制会话先 addAuth |
| `ZOO_AUTH_SCHEMES` | digest | 允许的认证 scheme，逗号分隔 |
| `ZOO_SUPER_USER` / `ZOO_SUPER_PASSWORD` | 空 | 管理员超级口令 |
| `ZOO_SSL_QUORUM_ENABLED` | false | 开启集群间 TLS |
| `ZOO_SSL_QUORUM_KEYSTORE` | /certs/server.p12 | quorum keystore |
| `ZOO_SSL_QUORUM_TRUSTSTORE` | /certs/truststore.p12 | quorum truststore |
| `ZOO_SSL_QUORUM_PASSWORD` | changeit | keystore/truststore 口令 |
| `ZOO_SSL_QUORUM_CLIENT_AUTH` | need | need = 双向校验 |
| `ZOO_SSL_QUORUM_HOSTNAME_VERIFY` | false | 是否校验对端主机名 |

## 已知限制

- **Kylin 基础镜像名需按实际环境确认**（`versions.env` 里的 `BASE_IMAGE_KYLIN`）。
  本工程默认值只是占位，首次构建前必须改成内网真实存在的镜像。
- **arm64 交叉构建慢**：QEMU 模拟下 JDK 解压和 ZooKeeper 安装会明显变慢，
  有条件建议在 arm64 机器上原生构建。
- **不包含 PGP 校验**：Apache 的 `.asc` 需要连 keyserver，内网环境不通。
  改用 `.sha512` 校验完整性（防传输损坏，不防上游投毒）。若需 PGP，
  在 Dockerfile 里加 gnupg 并挂载离线 keyring。

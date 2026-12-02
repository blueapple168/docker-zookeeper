#!/bin/sh
# =============================================================================
# 生成 ZooKeeper 集群通信（quorum）用的证书材料
#
# 输出（PKCS12，JDK 直接可用）：
#   $OUT/ca.crt             CA 证书
#   $OUT/ca.key             CA 私钥（妥善保管，不要进镜像）
#   $OUT/server.p12         服务端 keystore（含私钥 + 证书链）
#   $OUT/truststore.p12     信任库（只含 CA）
#
# 默认有效期 36500 天 = 100 年，可通过 DAYS 覆盖。
# 为什么默认 100 年：集群间 TLS 是内网自签场景，证书过期会导致整个 quorum
# 失联（比证书被盗风险更现实），所以给足有效期，靠轮换而非过期来管理。
#
# 用法：
#   OUT=/certs DAYS=36500 PASS=changeit SAN="DNS:zk-0,DNS:zk-1" ./gen-certs.sh
#
# 注意：所有节点必须用同一个 CA（同一份 ca.crt），否则互相校验不过。
#      多节点部署时应该先生成一次 CA，把 ca.crt + ca.key 放进 Secret，
#      每个节点各自用自己的 CN/SAN 签服务端证书。
# =============================================================================
set -eu

OUT="${OUT:-/certs}"
DAYS="${DAYS:-36500}"
PASS="${PASS:-changeit}"
CN="${CN:-zookeeper}"
ORG="${ORG:-ZooKeeper}"
COUNTRY="${COUNTRY:-CN}"
SAN="${SAN:-DNS:localhost,DNS:*.svc.cluster.local,IP:127.0.0.1}"

mkdir -p "$OUT"

# ---- 1) CA：不存在才生成（多节点共享同一份）----
if [ ! -f "$OUT/ca.key" ] || [ ! -f "$OUT/ca.crt" ]; then
  echo "[gen-certs] 生成 CA（${DAYS} 天 = $((${DAYS} / 365)) 年）"
  openssl req -x509 -newkey rsa:4096 -sha256 -nodes \
    -keyout "$OUT/ca.key" -out "$OUT/ca.crt" \
    -days "$DAYS" \
    -subj "/C=${COUNTRY}/O=${ORG}/CN=${CN}-ca" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign"
else
  echo "[gen-certs] 复用已有 CA: $OUT/ca.crt"
fi

# ---- 2) 服务端私钥 + CSR ----
echo "[gen-certs] 生成服务端证书 CN=${CN} SAN=${SAN}"
openssl req -newkey rsa:2048 -sha256 -nodes \
  -keyout "$OUT/server.key" -out "$OUT/server.csr" \
  -subj "/C=${COUNTRY}/O=${ORG}/CN=${CN}"

# ---- 3) 用 CA 签发 ----
cat > "$OUT/server.ext" <<EOF
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth,clientAuth
subjectAltName=${SAN}
EOF

openssl x509 -req -in "$OUT/server.csr" \
  -CA "$OUT/ca.crt" -CAkey "$OUT/ca.key" -CAcreateserial \
  -out "$OUT/server.crt" -days "$DAYS" -sha256 \
  -extfile "$OUT/server.ext"

# ---- 4) 打包成 PKCS12（JDK 原生支持）----
# -keypbe/-certpbe/-macalg：OpenSSL 3 默认 PBES2/AES-256 + SHA-256 MAC，
# 部分 JDK 会报 "keystore password was incorrect"（密码其实是对的）。
# 显式指定 3DES + SHA1 保证所有 JDK 都能读。
openssl pkcs12 -export -name zookeeper \
  -inkey "$OUT/server.key" -in "$OUT/server.crt" -certfile "$OUT/ca.crt" \
  -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 \
  -out "$OUT/server.p12" -passout "pass:$PASS"

# truststore 只放 CA。注意不能用 openssl -nokeys 生成纯证书库：
# 那样写出的 certBag Java 的 PKCS12 KeyStore 读出来是 0 条目。
# 这里用 CA 的 key+cert 打包后再取，或者直接用 keytool 更稳。
if command -v keytool >/dev/null 2>&1; then
  rm -f "$OUT/truststore.p12"
  keytool -importcert -noprompt -alias ca \
    -file "$OUT/ca.crt" \
    -keystore "$OUT/truststore.p12" -storetype PKCS12 \
    -storepass "$PASS" >/dev/null 2>&1
  echo "[gen-certs] truststore 由 keytool 生成（含 1 条 CA）"
else
  # 无 keytool 时退而求其次：把 CA 私钥一起打包，Java 能读到证书
  openssl pkcs12 -export -name ca \
    -inkey "$OUT/ca.key" -in "$OUT/ca.crt" \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 \
    -out "$OUT/truststore.p12" -passout "pass:$PASS"
  echo "[gen-certs] 警告: 没有 keytool，truststore 里含 CA 私钥，请勿分发"
fi

# ---- 5) 清理中间产物 ----
rm -f "$OUT/server.csr" "$OUT/server.ext" "$OUT/ca.srl"

# ---- 6) 输出摘要 ----
echo "[gen-certs] 完成，有效期 $((${DAYS} / 365)) 年："
openssl x509 -in "$OUT/server.crt" -noout -subject -dates | sed 's/^/    /'
echo "    keystore   : $OUT/server.p12"
echo "    truststore : $OUT/truststore.p12"

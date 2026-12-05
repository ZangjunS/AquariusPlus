#!/bin/bash
# DS 微服务 CI/CD 执行脚本（Jenkins Freestyle 任务的实际工作体）
#
# 与旧版的区别：源码不再从磁盘挂载复制，而是**从 GitHub 拉取**（默认 ZangjunS/AquariusPlus:main）。
#   1) clone/pull 到 WSL 原生盘 /home/zs/ds-ci/build/src（同时满足 docker daemon 能访问构建上下文）
#   2) Maven 依赖自动落到 /root/.m2/repository（挂宿主 .m2，缺什么自动下载）
#   3) 5 个镜像打唯一 tag → push 私有仓库 → 按需渲染清单并 apply（只换勾选服务的镜像）→ 并行 rollout → 访问验证
#
# 可用环境变量覆盖：REPO_URL / GIT_REF / TAG / SKIP_BUILD / VERIFY_HOST
set -euo pipefail

REPO_URL="${REPO_URL:-https://github.com/ZangjunS/AquariusPlus.git}"
GIT_REF="${GIT_REF:-main}"
WORK=/home/zs/ds-ci/build
SRC="${CI_SRC:-$WORK/src}"          # bootstrap.sh 已同步过就复用，避免重复 clone
TOKEN_FILE=/home/zs/ds-ci/.git-token # 私有仓库时放 PAT（一行），public 仓库不需要
M2_REPO=/mnt/d/dev/envi/maven/.m2/repository
REGISTRY_PUSH=127.0.0.1:5000        # 宿主侧（docker push 由宿主 daemon 执行）
REGISTRY_PULL=172.17.1.1:5000       # kind 节点侧（kubelet 拉取）
VERIFY_HOST=${VERIFY_HOST:-host.docker.internal}
NS=ds
TAG="${TAG:-build-${BUILD_NUMBER:-manual}}"
SKIP_BUILD="${SKIP_BUILD:-false}"

# 容器内能连上的私库 API（REGISTRY_PUSH 是给宿主 docker daemon 用的，容器里打 127.0.0.1 是打自己）
REGISTRY_API=${REGISTRY_API:-}
detect_registry_api() {
  [ -n "$REGISTRY_API" ] && return 0
  for u in 172.17.0.1:5000 host.docker.internal:5000 127.0.0.1:5000; do
    if curl -s -o /dev/null --max-time 3 "http://$u/v2/"; then REGISTRY_API=$u; return 0; fi
  done
  return 1
}
# 私库里是否存在 <repo>:<tag>
reg_has_tag() {
  detect_registry_api || return 1
  curl -sf -o /dev/null --max-time 5 -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "http://${REGISTRY_API}/v2/ds/$1/manifests/$2"
}

# ========= 模块选择（Jenkins 勾选项 → 实际清单） =========
# 构建哪些（默认全不选；BUILD_ALL=true 等于全选）
if [ -n "${BUILD_ALL+x}${BUILD_AUTH+x}" ]; then
  if [ "${BUILD_ALL:-false}" = "true" ]; then
    BUILD_MODULES="ds-auth ds-user ds-product ds-gateway ds-web"
  else
    BUILD_MODULES=""
    [ "${BUILD_AUTH:-false}"    = "true" ] && BUILD_MODULES="$BUILD_MODULES ds-auth"
    [ "${BUILD_USER:-false}"    = "true" ] && BUILD_MODULES="$BUILD_MODULES ds-user"
    [ "${BUILD_PRODUCT:-false}" = "true" ] && BUILD_MODULES="$BUILD_MODULES ds-product"
    [ "${BUILD_GATEWAY:-false}" = "true" ] && BUILD_MODULES="$BUILD_MODULES ds-gateway"
    [ "${BUILD_WEB:-false}"     = "true" ] && BUILD_MODULES="$BUILD_MODULES ds-web"
  fi
  BUILD_MODULES=$(echo $BUILD_MODULES)
else
  # 直接 curl 触发（没传这些参数）时保持旧行为：全部构建
  BUILD_MODULES="ds-auth ds-user ds-product ds-gateway ds-web"
fi

# 重启哪些（默认全选；RS_NONE=true 等于全取消）
if [ "${RS_NONE:-false}" = "true" ]; then
  RS_MODULES=""
else
  RS_MODULES=""
  [ "${RS_AUTH:-true}"    = "true" ] && RS_MODULES="$RS_MODULES ds-auth"
  [ "${RS_USER:-true}"    = "true" ] && RS_MODULES="$RS_MODULES ds-user"
  [ "${RS_PRODUCT:-true}" = "true" ] && RS_MODULES="$RS_MODULES ds-product"
  [ "${RS_GATEWAY:-true}" = "true" ] && RS_MODULES="$RS_MODULES ds-gateway"
  [ "${RS_WEB:-true}"     = "true" ] && RS_MODULES="$RS_MODULES ds-web"
fi
RS_MODULES=$(echo $RS_MODULES)

# 容器内的 127.0.0.1 是容器自己，kubeconfig 要改成走 kind 网络里的 API Server
KC=/tmp/kubeconfig
if [ -f /root/.kube/config ]; then
  cp /root/.kube/config "$KC"
  sed -i '/certificate-authority-data:/d' "$KC"
  sed -i 's|server: https://127.0.0.1:[0-9]*|server: https://ds-kind-control-plane:6443\n    insecure-skip-tls-verify: true|' "$KC"
  export KUBECONFIG="$KC"
fi

echo "===================== 0. 环境 ====================="
docker version --format 'docker server {{.Server.Version}}'
kubectl version --client=true | head -2
echo "TAG=$TAG  REPO=$REPO_URL  REF=$GIT_REF  SRC=$SRC"
echo "构建模块=[${BUILD_MODULES:-无}]  重启程序=[${RS_MODULES:-无}]"

# 私有仓库支持：有 token 文件就走带凭据的 clone，没有就匿名（public 仓库够用）
GIT_ENV=()
if [ -s "$TOKEN_FILE" ]; then
  echo "检测到 $TOKEN_FILE，使用带凭据的拉取"
  GIT_TOKEN=$(tr -d '\r\n' < "$TOKEN_FILE")
  cat > /tmp/gh-askpass.sh <<'EOS'
#!/bin/sh
case "$1" in
  *Username*) echo "x-access-token" ;;
  *Password*) echo "$GIT_TOKEN" ;;
esac
EOS
  chmod 700 /tmp/gh-askpass.sh
  export GIT_TOKEN
  GIT_ENV=(-c "credential.helper=!" -c "core.askPass=/tmp/gh-askpass.sh")
fi

git_run() { git "${GIT_ENV[@]}" "$@"; }

echo "===================== 1. 从 GitHub 拉取源码 ====================="
if [ "$SKIP_BUILD" = "true" ]; then
  echo "SKIP_BUILD=true：跳过拉取 / Maven / 构建 / 推送，直接用仓库里已有的 $TAG"
  [ -d "$SRC" ] || { echo "错误：$SRC 不存在，SKIP_BUILD 需要已有构建产物"; exit 1; }
else
  mkdir -p "$WORK"
  if [ -d "$SRC/.git" ]; then
    echo "增量更新 $SRC"
    git_run -C "$SRC" remote set-url origin "$REPO_URL"
    git_run -C "$SRC" fetch --depth 1 origin "$GIT_REF"
    git_run -C "$SRC" reset --hard "FETCH_HEAD" >/dev/null
    git_run -C "$SRC" clean -fdx >/dev/null
  else
    echo "首次克隆到 $SRC"
    rm -rf "$SRC"
    git_run clone --depth 1 --branch "$GIT_REF" "$REPO_URL" "$SRC"
  fi
  echo "commit: $(git -C "$SRC" log -1 --oneline)"
  [ -f "$SRC/springainativecode/backend/pom.xml" ] || { echo "错误：拉下来的代码结构不对，缺 backend/pom.xml"; exit 1; }
fi
BACKEND="$SRC/springainativecode"
INFRA="$SRC/infra/k8s"

echo "===================== 2. Maven 打包（只打勾选的模块，-pl -am） ====================="
# 只有勾了后端模块才需要 Maven；只勾 ds-web（纯静态页）可以整段跳过
BE_SELECTED=$(echo "$BUILD_MODULES" | tr ' ' '\n' | grep -E '^ds-(auth|user|product|gateway)$' || true)
if [ "$SKIP_BUILD" != "true" ] && [ -n "$BE_SELECTED" ]; then
  echo "本地 m2 缓存：$(du -sh /root/.m2/repository 2>/dev/null | cut -f1 || echo 0)"
  # 只构建勾选的模块；-am 会把它们依赖的 ds-common / ds-api 一并打出来（这是必需的，
  # 因为 jar 里要用到这两个模块的类），未勾选的业务模块（ds-auth/ds-user/...）不会再进 reactor。
  PL=""
  for m in $BE_SELECTED; do PL="$PL,:$m"; done
  PL=${PL#,}
  echo "Maven -pl $PL -am"
  docker run --rm \
    -v "$M2_REPO:/root/.m2/repository" \
    -v "$BACKEND:/src" \
    -w /src/backend \
    maven:3.9-eclipse-temurin-17 \
    mvn -B -s .mvn/settings.xml -Dmaven.repo.local=/root/.m2/repository -DskipTests \
      -pl "$PL" -am clean package
  echo "本次产出的 jar："
  for m in $BE_SELECTED; do
    ls -lh "$BACKEND"/backend/$m/target/*.jar 2>/dev/null || echo "  $m：未产出 jar（看上面 Maven 输出）"
  done

  echo "===================== 3. 构建镜像（只构建勾选的模块） ====================="
  cd "$BACKEND"
  for m in $BUILD_MODULES; do
    if [ "$m" = "ds-web" ]; then
      echo "--- ds-web"
      docker build -f web/Dockerfile \
        -t ${REGISTRY_PUSH}/ds/$m:${TAG} \
        -t ${REGISTRY_PUSH}/ds/$m:latest web >/dev/null
    else
      echo "--- $m"
      docker build -f backend/Dockerfile --build-arg MODULE=$m \
        -t ${REGISTRY_PUSH}/ds/$m:${TAG} \
        -t ${REGISTRY_PUSH}/ds/$m:latest backend >/dev/null
    fi
  done

  echo "===================== 4. 推送到私有仓库（只推送勾选的模块） ====================="
  for m in $BUILD_MODULES; do
    docker push ${REGISTRY_PUSH}/ds/$m:${TAG} >/dev/null
    docker push ${REGISTRY_PUSH}/ds/$m:latest >/dev/null
    echo "pushed ${REGISTRY_PUSH}/ds/$m:${TAG}  (latest 同步)"
  done
  curl -s --max-time 5 http://${VERIFY_HOST}:5000/v2/_catalog || echo "(catalog 查询超时，不影响发布)"
  echo
elif [ "$SKIP_BUILD" = "true" ]; then
  echo "========== 构建阶段：SKIP_BUILD=true，跳过 Maven / 构建 / 推送 =========="
elif [ -n "$BUILD_MODULES" ]; then
  echo "========== 构建阶段：勾选的模块里没有后端模块（只勾了 ds-web）；只构建前端镜像 =========="
  cd "$BACKEND"
  docker build -f web/Dockerfile \
    -t ${REGISTRY_PUSH}/ds/ds-web:${TAG} -t ${REGISTRY_PUSH}/ds/ds-web:latest web >/dev/null
  docker push ${REGISTRY_PUSH}/ds/ds-web:${TAG} >/dev/null
  docker push ${REGISTRY_PUSH}/ds/ds-web:latest >/dev/null
  echo "pushed ${REGISTRY_PUSH}/ds/ds-web:${TAG}"
else
  echo "========== 构建阶段：没有勾选任何模块，跳过 Maven / 构建 / 推送 =========="
fi

echo "===================== 5. 发布到 K8s（只动勾选的程序） ====================="
# 清单里的 image 基线是 :latest。老做法「先 apply（镜像被拉回 latest）→ 再 set image 到 TAG」
# 有个副作用：没勾选重启的服务也会因为 apply 改了镜像字段而白滚一轮（一次发布多起 3 个 Pod，
# 实测每次发布 gateway/product/user 都会多滚一次）。现在改成：先算好每个服务该用的镜像、
# 渲染成临时清单再 apply —— 镜像没变的服务 apply 后 spec 不变，k8s 不会给它起新 Pod。

SERVICES="ds-auth ds-gateway ds-user ds-product ds-web"
REND=/tmp/ds-render
mkdir -p "$REND"

service_image() {   # 该服务本次应使用的镜像；打印到 stdout
  svc=$1
  cur=$(kubectl -n "$NS" get deploy/"$svc" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  case " ${RS_MODULES:-} " in
    *" $svc "*) ;;                                        # 勾了重启 → 允许换镜像
    *) echo "$cur"; return 0 ;;                           # 没勾 → 保持现状，apply 不动它
  esac
  if reg_has_tag "$svc" "$TAG"; then
    echo "${REGISTRY_PULL}/ds/${svc}:${TAG}"
  else
    # tag 不在私库（写错 TAG、或该模块本次没构建）→ 沿用线上，避免 ImagePullBackOff
    echo "  ! 私库没有 ds/${svc}:${TAG}，沿用线上 ${cur}" >&2
    echo "$cur"
  fi
}

render() {   # render <src.yaml> <dst.yaml>：把 image 行换成算好的镜像
  cp -f "$1" "$2"
  for svc in $SERVICES; do
    img=$(service_image "$svc")
    [ -n "$img" ] || continue
    sed -i -E "s|^([[:space:]]*)image:.*/ds/${svc}:.*|\1image: ${img}|" "$2"
  done
}

render "$INFRA/services.yaml" "$REND/services.yaml"
render "$INFRA/web.yaml" "$REND/web.yaml"
kubectl apply -f "$INFRA/namespace.yaml" >/dev/null
kubectl apply -f "$REND/services.yaml" >/dev/null
kubectl apply -f "$REND/web.yaml" >/dev/null
echo "清单已 apply（未勾选重启的服务保持原镜像，不会跟着滚一轮）"

if [ -z "$RS_MODULES" ]; then
  echo "本次未勾选任何重启程序：只 apply 清单结构，不换镜像、不 rollout"
  kubectl -n ${NS} get deploy
  echo "DONE tag=$TAG commit=$(git -C "$SRC" rev-parse --short HEAD 2>/dev/null || echo unknown)（无重启）"
  exit 0
fi

echo "本次重启：$RS_MODULES"
for m in $RS_MODULES; do
  echo "  $m -> $(kubectl -n ${NS} get deploy/"$m" -o jsonpath='{.spec.template.spec.containers[0].image}')"
done
# 不要用 `kubectl wait --for=condition=Available`：旧 Pod 仍 Available，会立刻返回成功，
# 新 Pod 可能还在启动 → 验证阶段打出假 502。rollout status 跟踪的才是本次更新。
pids=""
for m in $RS_MODULES; do
  kubectl -n ${NS} rollout status deploy/$m --timeout=900s &
  pids="$pids $!"
done
rc=0
for p in $pids; do
  wait $p || rc=1
done
kubectl -n ${NS} get pods
if [ $rc -ne 0 ]; then
  echo "滚动更新未在 900s 内全部完成，查看上面 rollout status 输出定位卡住的 Deployment"
  exit 1
fi

echo "===================== 6. 访问验证 ====================="
echo "网关健康:        $(curl -s -o /dev/null -w '%{http_code}' http://${VERIFY_HOST}:30080/actuator/health)"
echo "前端页面:        $(curl -s -o /dev/null -w '%{http_code}' http://${VERIFY_HOST}:30081/)"
echo "无 token/products: $(curl -s -o /dev/null -w '%{http_code}' http://${VERIFY_HOST}:30080/products)  (期望 401)"
TOKEN=$(curl -s -X POST -H 'Content-Type: application/json' \
  -d '{"username":"demo","password":"123456"}' \
  http://${VERIFY_HOST}:30080/auth/login | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
if [ -n "${TOKEN:-}" ]; then
  echo "带 token/products: $(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" http://${VERIFY_HOST}:30080/products)"
fi

echo "===================== 7. 清理上一版镜像（只留 ${TAG} 与 latest） ====================="
# 放在验证之后：只要发布没成功就不动旧镜像，回滚还有得用。
# 设 KEEP_PREV=true 可跳过本步（比如要留一版做对比）。
# 清理是辅助动作，任何一步失败都不该把已成功的发布标成失败，所以这里关掉 errexit。
set +e
if [ "${KEEP_PREV:-false}" = "true" ]; then
  echo "KEEP_PREV=true，跳过清理"
elif [ -z "${BUILD_MODULES:-}" ] && [ "$SKIP_BUILD" != "true" ]; then
  echo "本次没有构建任何模块，跳过清理"
else
  # (a) 宿主：删掉除本次 tag 以外的 ds build-* 镜像
  stale=$(docker images --format '{{.Repository}}:{{.Tag}}' \
    | grep -E '/ds/ds-(auth|user|product|gateway|web):build-' | grep -v ":${TAG}$" || true)
  if [ -n "$stale" ]; then
    echo "$stale" | xargs -r docker rmi >/dev/null 2>&1 || true
    echo "宿主已删：$(echo "$stale" | tr '\n' ' ')"
  else
    echo "宿主：没有更早的 build-* 镜像"
  fi

  # (b) k3s 节点：containerd 里未被保留的 ds 镜像。
  #     保护名单取「当前所有运行中容器的 imageRef」，不能按标签名取！
  #     节点本地的 tag 是镜像被 pull 那一刻的快照：旧镜像上可能还挂着 `latest`，
  #     按 tag 名保护会一直把上一代当成"当前版本"放过（实测攒了 build-2 一整代 741MB）。
  #     按 imageID 判定才准：Pod 在用就留，没在用就是可回收的。
  if docker ps --format '{{.Names}}' | grep -qx 'kiri-k8s'; then
    prot=$( { docker exec kiri-k8s crictl ps -o json 2>/dev/null || true; } \
      | grep -o 'sha256:[a-f0-9]\{64\}' | sort -u)
    victim=$( { docker exec kiri-k8s crictl images 2>/dev/null || true; } \
      | awk '$1 ~ /ds\/ds-(auth|user|product|gateway|web)/ {print $3}' | sort -u)
    if [ -z "$prot" ]; then
      # 取不到运行中容器的 imageRef 就别删，宁可留着旧的也不能删在用的
      echo "节点：取不到运行中容器的 imageRef，跳过节点清理"
    else
      for id in $victim; do
        # 注意：这里必须用 if，不能用 `grep && continue`——grep 不匹配时整条语句返回 1，
        # 在 set -e 下会直接终止脚本（表现为清理步骤静默失败、构建标红）。
        # 另外 prot 是完整 sha256（64 位），$id 是 crictl images 截断后的短 ID，只能前缀匹配。
        if echo "$prot" | grep -q "sha256:${id}"; then
          continue
        fi
        if docker exec kiri-k8s crictl rmi "$id" >/dev/null 2>&1; then
          echo "节点已删：$id"
        fi
      done
    fi
  else
    echo "节点：kiri-k8s 容器不存在，跳过（k3s 未运行？）"
  fi

  # (c) 私库：删掉旧 build-* tag 的 manifest（blob 要等 registry GC 才真正回收）
  #     registry 是按 digest 索引的：两个 tag 指向同一 digest 时删一个会把另一个也删掉。
  #     所以先把「本次 tag / latest」的 digest 记下来，命中就跳过。
  ACC='Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json'
  # REGISTRY_PUSH(127.0.0.1:5000) 只对宿主 daemon 的 docker push 有效；
  # 容器内 curl 打 127.0.0.1:5000 是打自己，会静默拿到空响应（表现为清理毫无输出）。
  # 这里探一个真正能连上的地址。
  REGISTRY_API=${REGISTRY_API:-}
  if [ -z "$REGISTRY_API" ]; then
    for u in 172.17.0.1:5000 host.docker.internal:5000 127.0.0.1:5000; do
      if curl -s -o /dev/null --max-time 3 "http://$u/v2/"; then REGISTRY_API=$u; break; fi
    done
  fi
  echo "私库 API: ${REGISTRY_API:-不可达（跳过私库清理）}"
  for m in ${BUILD_MODULES:-}; do
    [ -n "$REGISTRY_API" ] || break
    keep=$( { curl -sI --max-time 5 -H "$ACC" "http://${REGISTRY_API}/v2/ds/$m/manifests/${TAG}"
               curl -sI --max-time 5 -H "$ACC" "http://${REGISTRY_API}/v2/ds/$m/manifests/latest"; } \
            | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:"{print $2}' | sort -u | tr '\n' ' ')
    tags=$(curl -s --max-time 5 "http://${REGISTRY_API}/v2/ds/$m/tags/list" | tr -d ' ' \
      | sed 's/.*"tags":\[//;s/\].*//' | tr ',' '\n' | tr -d '"')
    for t in $tags; do
      case "$t" in
        ""|"${TAG}"|latest) continue ;;
        build-*) ;;
        *) continue ;;
      esac
      # 新版 buildkit 推的是 OCI manifest，Accept 里必须带 OCI 类型，
      # 否则 HEAD 返回 404 MANIFEST_UNKNOWN（"accept header does not support OCI manifests"）。
      dg=$(curl -sI --max-time 5 -H "$ACC" \
        "http://${REGISTRY_API}/v2/ds/$m/manifests/$t" | tr -d '\r' \
        | awk 'tolower($1)=="docker-content-digest:"{print $2}')
      [ -n "$dg" ] || continue
      if echo " $keep " | grep -q " $dg "; then
        echo "跳过 ds/$m:$t（与本次 tag/latest 同一 digest，删了会误伤）"
        continue
      fi
      code=$(curl -s -S -o /dev/null -w '%{http_code}' --retry 2 --retry-connrefused --max-time 10 \
        -X DELETE "http://${REGISTRY_API}/v2/ds/$m/manifests/$dg" 2>/dev/null)
      case "$code" in
        2*) echo "私库删 ds/$m:$t -> HTTP $code" ;;
        *)  echo "私库删 ds/$m:$t 失败（HTTP $code），tag 保留" ;;
      esac
    done
  done
fi

echo "DONE tag=$TAG commit=$(git -C "$SRC" rev-parse --short HEAD 2>/dev/null || echo unknown)"
# 说明：端口开放（expose.yaml / port-bridge.sh）属于「环境部署」步骤，不在本流水线内执行。

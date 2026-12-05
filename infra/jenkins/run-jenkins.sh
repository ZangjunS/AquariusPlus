#!/bin/bash
# 启动 Jenkins（LTS 2.440.3 + JDK17 容器）。在 WSL2 内以普通用户执行。
# 要点（都是踩过的坑）：
#   1. 不把源码目录挂进容器：代码每次构建都由 bootstrap.sh 从 GitHub clone 到 /home/zs/ds-ci/build/src
#      （该目录是宿主共享目录，docker daemon 能看到，所以 docker build 上下文正常）
#   2. settings.xml 里的 localRepository 是 Windows 路径，容器内无效 → 挂宿主 Maven 仓库到 /root/.m2/repository
#   3. 容器里的 127.0.0.1 不是宿主 → 加 --add-host host.docker.internal:host-gateway
#   4. kind 的 API Server 只绑宿主 127.0.0.1:34875 → Jenkins 容器要接入 kind 网络，用 ds-kind-control-plane:6443
#   5. /tmp 不是宿主 /tmp → 构建工作目录用宿主共享的原生盘目录 /home/zs/ds-ci
#   6. 唯一挂进去的仓库子目录是 init.groovy.d（Jenkins 任务定义，属于配置不是源码）；第一次起容器时用它初始化任务
set -e

REPO_D=/mnt/d/000/dev/code/item/zangs/AI/work/code/AquariusPlus
M2=/mnt/d/dev/envi/maven/.m2/repository
INIT_DIR=$REPO_D/infra/jenkins/init.groovy.d
mkdir -p /home/zs/ds-ci

docker rm -f ds-jenkins >/dev/null 2>&1 || true
docker run -d --name ds-jenkins \
  --restart unless-stopped \
  -u root \
  -p 8090:8080 \
  -p 50000:50000 \
  --add-host host.docker.internal:host-gateway \
  --add-host kiri:host-gateway \
  --memory=1g \
  -e JAVA_OPTS="-Xms128m -Xmx300m -XX:MaxMetaspaceSize=192m -XX:ReservedCodeCacheSize=64m -XX:+UseSerialGC -Djenkins.install.runSetupWizard=false -Dhudson.model.DownloadService.noSignatureCheck=true" \
  -e TZ=Asia/Shanghai \
  -v ds-jenkins-home:/var/jenkins_home \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v /usr/bin/docker:/usr/bin/docker \
  -v /usr/bin/kubectl:/usr/bin/kubectl \
  -e KUBECONFIG=/var/jenkins_home/kube/config \
  -v /home/zs/ds-ci:/home/zs/ds-ci \
  -v "$M2":/root/.m2/repository \
  -v "$INIT_DIR":/var/jenkins_home/init.groovy.d \
  jenkins/jenkins:2.440.3-lts-jdk17

# 接入 kind 网络，才能访问 API Server
docker network connect kind ds-jenkins >/dev/null 2>&1 || true

echo "启动中，等待 http://127.0.0.1:8090 就绪 ..."
for i in $(seq 1 60); do
  code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8090/login || true)
  if [ "$code" = "200" ]; then echo "Jenkins 就绪（第 ${i} 次探测）"; docker logs --tail 5 ds-jenkins; exit 0; fi
  sleep 3
done
echo "超时，查看日志：docker logs ds-jenkins"

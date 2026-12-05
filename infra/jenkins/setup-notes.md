# Jenkins 运行配置（现状：Freestyle + 无插件）

> 2026-12-05 修订。以前这份写的是「通过 UI 装 Pipeline / Docker / K8s 插件」，实际这套环境**一个插件都没装**，
> 用 Freestyle + shell 跑通全链路，本文件按现状记录，便于重建。

## 容器怎么起

统一用 `infra/jenkins/run-jenkins.sh`（不要在 UI 里改 job 参数，重启会被 init 覆盖）。

关键点：

- 镜像 `jenkins/jenkins:2.440.3-lts-jdk17`，宿主 `8090` → 容器 `8080`
- **不挂载源码目录**：每个构建由任务入口从 GitHub clone 到 `/home/zs/ds-ci/boot`
- Maven 仓库：`D:\dev\envi\maven\.m2\repository` → `/root/.m2/repository`
- kubeconfig：卷内 `/var/jenkins_home/kube/config`，`-e KUBECONFIG=` 指过去，server 必须是 `https://kiri:6443`
- `--add-host host.docker.internal:host-gateway`（私库/网关/验证）与 `--add-host kiri:host-gateway`（API Server 证书 SAN 里只有 kiri）
- 共享宿主 `docker.sock` 与 `docker`/`kubectl` 二进制

## 任务长什么样

- 任务名 `ds-cicd`，由 `init.groovy.d/02-job.groovy` 每次启动刷新
- Execute shell：

  ```bash
  BOOT=/home/zs/ds-ci/boot
  rm -rf "$BOOT"
  git clone --depth 1 --branch main https://github.com/ZangjunS/AquariusPlus.git "$BOOT"
  export CI_SRC="$BOOT"
  exec bash "$BOOT/infra/jenkins/bootstrap.sh"
  ```

- 参数：`TAG`、`SKIP_BUILD`、`BUILD_ALL`、`BUILD_AUTH|USER|PRODUCT|GATEWAY|WEB`、`RS_NONE`、`RS_AUTH|...|WEB`
- CSRF crumb 已关闭（`init.groovy.d` 里设置），可直接 curl 触发

## 自检

```bash
docker exec ds-jenkins printenv KUBECONFIG      # /var/jenkins_home/kube/config
docker exec ds-jenkins kubectl get nodes        # kiri Ready
docker exec ds-jenkins git ls-remote --heads https://github.com/ZangjunS/AquariusPlus.git
```

## 不需要做的事

- 不用装 Pipeline / Docker Pipeline / Git 插件（走 shell）
- 不用在 UI 配 Global Tool（Maven 在 `maven:3.9-eclipse-temurin-17` 容器里，JDK 用镜像自带）
- 不用配 Harbor 凭证（当前私库是 `registry:2`，无鉴权）
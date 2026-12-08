# Jenkins 项目配套

主任务的 Script Path 设置为 jenkins/Jenkinsfile；默认部署，必须勾选目标服务器。只验证构建时选择 build_only。构建和运行入口属于本项目，Jenkins 配套不依赖外部运维仓库。

构建页面选择分支、环境、mvnd/mvn、模块、部署目标及通知。路径、凭据、质量服务、镜像仓库及 Helm Chart 在 Jenkinsfile 的 pipelineDefaults/settings 或 Agent 环境配置；不展示为技术参数。源码地址为空时沿用任务 SCM；填写地址时必须明确分支。

buildArgs 一行一个参数，附加选项须由构建入口支持。模块发现使用 package.sh 四列 TSV 接口，诊断写 stderr。构建默认使用不带 deploy-app 标签的节点，settings.build_node_label 可指定构建标签表达式。主机发布将带版本的 tar.gz 服务包、SHA256 和配套脚本经 Jenkins 节点通道传送到所选在线 deploy-app 节点，再调用 deploy.sh 执行该节点的本机部署；复用节点连接配置，无需部署节点安装 Git 或 Maven。ZIP 包同时保留。Docker 部署（docker_deploy）先用 docker/Dockerfile 按 TSV 模块构建并推送镜像，再把 container.sh 与 docker/docker-compose.yml 传送到所选节点，节点上 docker compose pull 后由 container.sh 启动容器并等待健康检查；镜像引用由 DOCKER_REGISTRY 与 IMAGE_TAG 环境变量渲染。docker_push 仅构建推送镜像，k8s_deploy 走 Helm 集群，rollback 支持 Helm 回滚。单容器及 Compose 使用根目录 container.sh，与主机部署独立。

构建页面沿用 rollback_on_failure 参数选择失败处理：continue 默认失败继续，继续处理其余服务和节点，最后汇总并将任务标记为失败；abort 在首个失败时中止；rollback 按部署脚本的环境策略尝试回滚并中止。交互式程序和启动失败均按部署失败处理。

任务结束后自动清理本次工作区的临时制品目录，归档制品按 Jenkins 保留策略管理，部署目录独立保留。

sonarqube/ 和 owasp/ 提供独立质量任务。漏洞豁免模板为空，项目规则必须单独复核。通知使用 Jenkins Secret Text 凭据；默认未配置时跳过。插件脚本默认只读状态，--dry-run 不联网，--install 才提交安装且不自动重启。

blue-green.sh 仅在运维仓库维护，不属于本项目配套。Jenkins 实际运行前仍需配置插件、凭据和 SCM，并通过本实例的流水线校验。

# Jenkins 项目配套

主任务的 Script Path 设置为 jenkins/Jenkinsfile；默认仅构建。构建和运行入口属于本项目，Jenkins 配套不依赖外部运维仓库。

构建参数、SCM、凭据、质量服务、镜像仓库及 Helm Chart 均由任务参数或 Agent 环境提供。源码地址为空时沿用任务 SCM；填写地址时必须明确分支。JDK/Maven 工具名称可留空使用 Agent 的 PATH。

build_extra_args 一行一个参数；generator 可设置 --tool-runtime=boot2。没有 package.sh 四列 TSV 模块接口的项目仅支持 build_only；发布必须具备匹配的项目接口。

sonarqube/ 和 owasp/ 提供独立质量任务。漏洞豁免模板为空，项目规则必须单独复核。通知使用 Jenkins Secret Text 凭据；默认未配置时跳过。插件脚本默认只读状态，--dry-run 不联网，--install 才提交安装且不自动重启。

blue-green.sh 仅在运维仓库维护，不属于本项目配套。Jenkins 实际运行前仍需配置插件、凭据和 SCM，并通过本实例的流水线校验。

# generator 服务镜像 — 分层构建，复用 package.sh 产物
#
# Jenkins 先由 package.sh 构建 jar（产出 *-bin.tar.gz），
# Dockerfile 直接 COPY tar.gz 解压 lib/ 布局，用 classpath 启动。
# 主机部署（deploy.sh）与 Docker 部署共用同一份 .tar.gz 制品与 lib 布局。
#
# 用法:
#   docker build -f docker/Dockerfile \
#       --build-arg MODULE=web \
#       --build-arg JAR_SOURCE=web/target/generator-web-1.0.1-SNAPSHOT-bin.tar.gz \
#       --build-arg JAR_NAME=generator-web \
#       --build-arg MAIN_CLASS=org.hyw.tools.generator.web.WebGenerator \
#       -t generator:tag .
#
# 说明: package.sh 产出的主 jar 为 thin jar（依赖分离在 lib/），
#       通过 classpath 启动，与主机部署 start.sh 一致。

ARG JRE_IMAGE=eclipse-temurin:21-jre-alpine
ARG MODULE=web
ARG JAR_SOURCE=web/target/generator-web-1.0.1-SNAPSHOT-bin.tar.gz
ARG JAR_NAME=generator-web
ARG MAIN_CLASS=org.hyw.tools.generator.web.WebGenerator
ARG SERVICE_PORT=8082
ARG HEALTH_PATH=/v1/gen/health

FROM ${JRE_IMAGE}
ARG MODULE JAR_SOURCE JAR_NAME MAIN_CLASS SERVICE_PORT HEALTH_PATH
WORKDIR /app

# 解压 tar.gz 制品（lib/ 布局），单层完成避免 tar.gz 残留
COPY ${JAR_SOURCE} /tmp/app.tar.gz
RUN tar -xzf /tmp/app.tar.gz -C /app --strip-components=1 && \
    rm -f /tmp/app.tar.gz

# thin jar 启动：classpath 加载 lib/ 下所有依赖
ENV JAR_NAME=${JAR_NAME}
ENTRYPOINT ["sh", "-c", "exec java -cp \"lib/${JAR_NAME}.jar:lib/*\" ${MAIN_CLASS}"]

EXPOSE ${SERVICE_PORT}

HEALTHCHECK --interval=30s --timeout=10s --start-period=40s --retries=3 \
    CMD wget -q -O /dev/null http://localhost:${SERVICE_PORT}${HEALTH_PATH} || exit 1

# generator 服务镜像 — 分层构建，复用 package.sh 产物
#
# Jenkins 先由 package.sh 构建 jar（产出 web/target/generator-web-*-bin.tar.gz），
# Dockerfile 直接 COPY tar.gz 解压 bin 布局（lib/ + conf/），用 java -jar 启动。
# 主机部署（deploy.sh）与 Docker 部署共用同一份 .tar.gz 制品与 bin 布局。
#
# 用法:
#   docker build -f docker/Dockerfile \
#       --build-arg MODULE=web \
#       --build-arg JAR_SOURCE=web/target/generator-web-1.0.1-SNAPSHOT-bin.tar.gz \
#       --build-arg JAR_NAME=generator-web \
#       -t generator:tag .
#
# 说明: package.sh 产出的主 jar 为 Spring Boot repackage 后的 fat jar
#       （内嵌依赖），java -jar 直接启动，与主机部署 start.sh 一致。

ARG JRE_IMAGE=eclipse-temurin:21-jre-alpine
ARG MODULE=web
ARG JAR_SOURCE=web/target/generator-web-1.0.1-SNAPSHOT-bin.tar.gz
ARG JAR_NAME=generator-web
ARG SERVICE_PORT=8082
ARG HEALTH_PATH=/v1/gen/health

FROM ${JRE_IMAGE}
ARG MODULE JAR_SOURCE JAR_NAME SERVICE_PORT HEALTH_PATH
WORKDIR /app

# 复用 package.sh 产出的 tar.gz 制品，解压 bin 布局（lib/ + conf/）
COPY ${JAR_SOURCE} /tmp/app.tar.gz
RUN tar -xzf /tmp/app.tar.gz -C /app --strip-components=1 && \
    rm -f /tmp/app.tar.gz

# java -jar 启动 fat jar（与主机部署 start.sh 一致）
ENV JAR_NAME=${JAR_NAME}
ENTRYPOINT ["sh", "-c", "exec java -jar lib/$JAR_NAME.jar"]

EXPOSE ${SERVICE_PORT}

HEALTHCHECK --interval=30s --timeout=10s --start-period=40s --retries=3 \
    CMD wget -q -O /dev/null http://localhost:${SERVICE_PORT}${HEALTH_PATH} || exit 1

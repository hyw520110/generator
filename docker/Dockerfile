# generator 服务镜像 — 多阶段构建，tar.gz 不残留镜像
#
# Jenkins 先由 package.sh 构建 jar（产出 *-bin.tar.gz），
# Dockerfile 用多阶段构建：阶段1 解压 tar.gz，阶段2 只取 lib/ 内容。
# 主机部署（deploy.sh）与 Docker 部署共用同一份 .tar.gz 制品与 lib 布局。
#
# 说明: package.sh 产出的主 jar 为 thin jar（依赖分离在 lib/），
#       MANIFEST.MF 中 Class-Path 指向 lib/ 下依赖，java -jar 自动加载。

ARG JRE_IMAGE=eclipse-temurin:21-jre-alpine
ARG MODULE=web
ARG JAR_SOURCE=web/target/generator-web-1.0.1-SNAPSHOT-bin.tar.gz
ARG JAR_NAME=generator-web
ARG SERVICE_PORT=8082
ARG HEALTH_PATH=/v1/gen/health

# 阶段1：解压 tar.gz，将 lib/ 等内容平铺到 /tmp/app/
FROM ${JRE_IMAGE} AS extractor
ARG JAR_SOURCE
ADD ${JAR_SOURCE} /tmp/extracted
RUN mkdir -p /tmp/app && mv /tmp/extracted/*/* /tmp/app/ && rm -rf /tmp/extracted

# 阶段2：运行时镜像，只拷入解压后的内容（tar.gz 不进入最终镜像）
FROM ${JRE_IMAGE}
ARG MODULE JAR_NAME SERVICE_PORT HEALTH_PATH
WORKDIR /app
COPY --from=extractor /tmp/app/ /app/

# thin jar 启动：MANIFEST.MF Class-Path 自动加载 lib/ 依赖
ENV JAR_NAME=${JAR_NAME}
ENTRYPOINT ["sh", "-c", "exec java -jar lib/$JAR_NAME.jar"]

EXPOSE ${SERVICE_PORT}

HEALTHCHECK --interval=30s --timeout=10s --start-period=40s --retries=3 \
    CMD wget -q -O /dev/null http://localhost:${SERVICE_PORT}${HEALTH_PATH} || exit 1

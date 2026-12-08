# 通用 Java 服务镜像 — 多模块 Maven 项目
#
# 用法:
#   docker build -f docker/Dockerfile --build-arg MODULE=web -t app:tag .
#
# MODULE: 可部署模块相对路径（对应 package.sh --list-modules --format=tsv 的模块路径列）
# 构建上下文需包含 pom.xml 与各模块源码；target/ 由构建阶段在容器内生成。

ARG MODULE=web

# ---- 构建阶段 ----
FROM maven:3.8.6-openjdk-17 AS builder
ARG MODULE
WORKDIR /build

# 先复制全部 POM 利用层缓存（依赖下载与源码解耦）
COPY pom.xml .
COPY core/pom.xml ./core/
COPY web/pom.xml ./web/
COPY cmd/pom.xml ./cmd/
RUN mvn dependency:go-offline -B -ntp || true

COPY . .
# 只构建目标模块及其依赖（-am 保证公共库先装进容器本地仓库）
RUN mvn package -pl ${MODULE} -am -DskipTests -B -ntp

# ---- 运行阶段 ----
FROM eclipse-temurin:17-jre
ARG MODULE
WORKDIR /app

# curl 供 HEALTHCHECK 使用
RUN apt-get update && apt-get install -y curl \
    && rm -rf /var/lib/apt/lists/*

# Spring Boot repackage 后的可执行 jar（.original / sources / test jar 均不匹配 *.jar）
COPY --from=builder /build/${MODULE}/target/*.jar /app/app.jar

# 非 root 运行
RUN groupadd -r app && useradd -r -g app app && chown -R app:app /app
USER app

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=10s --start-period=40s --retries=3 \
    CMD curl -fsS http://localhost:8080/actuator/health || exit 1

ENTRYPOINT ["java", "-jar", "/app/app.jar"]

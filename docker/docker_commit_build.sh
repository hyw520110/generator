#!/usr/bin/env bash
# docker_commit_build.sh - Build image without buildkit using docker commit
# Usage: docker_commit_build.sh <tar.gz> <image_name> <jar_name> <port>
set -euo pipefail

JAR_SOURCE="$1"
IMAGE_NAME="$2"
JAR_NAME="$3"
PORT="${4:-8082}"

BASE_IMAGE="eclipse-temurin:21-jre-alpine"
CONTAINER="build-$$-$RANDOM"
TMPDIR=$(mktemp -d)
trap 'docker rm -f "$CONTAINER" 2>/dev/null; rm -rf "$TMPDIR"' EXIT

echo ">> 提取制品: $JAR_SOURCE"
tar xzf "$JAR_SOURCE" -C "$TMPDIR"
# tar.gz 通常有一层目录，取里面的内容
if ls "$TMPDIR"/*/ >/dev/null 2>&1; then
  APP_DIR=$(ls -d "$TMPDIR"/*/ | head -1)
else
  APP_DIR="$TMPDIR"
fi

echo ">> 创建容器: $BASE_IMAGE"
docker create --name "$CONTAINER" "$BASE_IMAGE" >/dev/null

echo ">> 复制文件到容器 /app/"
docker cp "$APP_DIR/." "$CONTAINER:/app/" >/dev/null

echo ">> 提交镜像: $IMAGE_NAME"
docker commit \
  -c "WORKDIR=/app" \
  -c "EXPOSE=$PORT" \
  -c 'CMD=["java","-jar","lib/'$JAR_NAME'.jar"]' \
  "$CONTAINER" "$IMAGE_NAME" >/dev/null

docker rm "$CONTAINER" >/dev/null
echo ">> 镜像构建完成: $IMAGE_NAME"
docker images "$IMAGE_NAME" --format "{{.Repository}}:{{.Tag}}\t{{.Size}}"

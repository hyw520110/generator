#!/usr/bin/env bash
# 单容器及 Compose 发布入口，可独立复制到项目或服务器。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MODE="${1:-help}"; [[ $# -eq 0 ]] || shift
DRY_RUN=false IMAGE="" NAME="" PORT="" JVM="" PROFILE="" NETWORK="" SOURCE_DIR="" COMMAND="" AGENT_DIR=""
AGENT_NAME="" AGENT_BACKEND="" DIRECTORY="$SCRIPT_DIR" ACTION=up
AGENT_JAR="${CONTAINER_SKYWALKING_AGENT_JAR:-/opt/skywalking-agent/skywalking-agent.jar}"
HEALTH_URL="" WAIT_SECONDS=60 PURGE=false ENV_FILE=""
VOLUMES=()
FILES_FILE="" MANIFEST_FILE=""
error() { printf '[ERROR] %s\n' "$*" >&2; }
help() {
    cat <<'EOF'
用法:
  container.sh run --image IMAGE [--name NAME] [--port HOST:CONTAINER]
      [--jvm OPTS] [--profile PROFILE] [--env-file FILE] [--volume SRC:DST]
      [--health-url URL] [--wait SECONDS] [--dry-run]
      [--files-file LIST] [--manifest MANIFEST]

  --files-file LIST   增量模式：只发布清单中列出的相对路径文件（配合 gen_manifest.sh --diff）
  --manifest MANIFEST 发布成功后把清单写入容器 /app/.deploy-files.manifest，
                      下次部署用于对比实现细粒度增量
  container.sh compose --dir DIR [build|up|down|restart|status|logs|cleanup]
      [--wait SECONDS] [--purge] [--dry-run]

普通 down/cleanup 保留数据卷；--purge 明确删除当前 Compose 项目的数据卷。
私有镜像默认使用 Docker 已有登录；可通过 REGISTRY_USER/REGISTRY_PASSWORD 登录。
发布失败返回非零；单容器发布失败时恢复已保留的旧容器。
EOF
}
case "$MODE" in
    help|-h|--help) help; exit 0 ;;
    build|up|down|restart|status|logs|cleanup) ACTION="$MODE"; MODE=compose ;;
    run|compose) ;;
    *)
        # 项目入口支持 SERVICE TAG NAME HOST_PORT CONTAINER_PORT JVM PROFILE AGENT BACKEND。
        [[ $# -ge 1 ]] || { help >&2; exit 1; }
        IMAGE="$MODE:$1"; NAME="${2:-$MODE}"; PORT="${3:-8080}:${4:-8080}"
        JVM="${5:-}"; PROFILE="${6:-}"; AGENT_NAME="${7:-$MODE}"; AGENT_BACKEND="${8:-}"
        MODE=run; set -- ;;
esac
while [[ $# -gt 0 ]]; do
    case "$1" in
        --image|--name|--port|--jvm|--profile|--env-file|--volume|--health-url|--wait|--dir|--agent-jar|--agent-name|--agent-backend|--network|--source-dir|--command|--agent-dir|--files-file|--manifest)
            [[ $# -ge 2 && -n "$2" ]] || { error "参数 $1 缺少值"; exit 1; }
            case "$1" in
                --image) IMAGE="$2" ;; --name) NAME="$2" ;; --port) PORT="$2" ;;
                --jvm) JVM="$2" ;; --profile) PROFILE="$2" ;; --env-file) ENV_FILE="$2" ;;
                --volume) VOLUMES+=("$2") ;; --health-url) HEALTH_URL="$2" ;;
                --wait) WAIT_SECONDS="$2" ;; --dir) DIRECTORY="$2" ;;
                --agent-jar) AGENT_JAR="$2" ;; --agent-name) AGENT_NAME="$2" ;; --agent-backend) AGENT_BACKEND="$2" ;; --network) NETWORK="$2" ;; --source-dir) SOURCE_DIR="$2" ;; --command) COMMAND="$2" ;; --agent-dir) AGENT_DIR="$2" ;;
                --files-file) FILES_FILE="$2" ;; --manifest) MANIFEST_FILE="$2" ;;
            esac
            shift 2 ;;
        --dry-run) DRY_RUN=true; shift ;;
        --purge) PURGE=true; shift ;;
        build|up|down|restart|status|logs|cleanup) ACTION="$1"; shift ;;
        -h|--help) help; exit 0 ;;
        *) error "未知参数: $1"; exit 1 ;;
    esac
done
[[ "$WAIT_SECONDS" =~ ^[1-9][0-9]*$ && ${#WAIT_SECONDS} -le 6 ]] || { error '等待时间必须为正整数'; exit 1; }
[[ -z "$HEALTH_URL" || "$HEALTH_URL" =~ ^https?://[^[:space:]]+$ ]] || { error '健康检查只支持 HTTP/HTTPS URL'; exit 1; }
[[ -z "$ENV_FILE" || -f "$ENV_FILE" ]] || { error 'env 文件不存在'; exit 1; }
[[ -z "$FILES_FILE" || -f "$FILES_FILE" ]] || { error '增量文件清单不存在'; exit 1; }
[[ -z "$MANIFEST_FILE" || -f "$MANIFEST_FILE" ]] || { error '部署清单文件不存在'; exit 1; }
if [[ "$MODE" == run ]]; then
    [[ "$IMAGE" =~ ^[A-Za-z0-9][A-Za-z0-9_.:/@-]*$ ]] || { error '镜像引用格式无效'; exit 1; }
    NAME="${NAME:-${IMAGE##*/}}"; NAME="${NAME%%:*}"; NAME="${NAME%%@*}"
    [[ "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || { error '容器名格式无效'; exit 1; }
    if [ -n "$PORT" ]; then
        [[ "$PORT" =~ ^([0-9]+):([0-9]+)$ ]] || { error '端口格式必须为 HOST:CONTAINER'; exit 1; }
        for number in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"; do
            [[ ${#number} -le 5 ]] && (( 10#$number >= 1 && 10#$number <= 65535 )) || { error '端口超出范围'; exit 1; }
        done
    fi
    [[ "$DRY_RUN" != true ]] || { printf '预览: 发布镜像 %s 到容器 %s，端口 %s\n' "$IMAGE" "$NAME" "$PORT"; exit 0; }
else
    DIRECTORY=$(cd "$DIRECTORY" && pwd -P) || { error 'Compose 目录不存在'; exit 1; }
    COMPOSE_FILE=""
    for file in compose.yaml compose.yml docker-compose.yml docker-compose.yaml; do
        if [[ -f "$DIRECTORY/$file" ]]; then COMPOSE_FILE="$DIRECTORY/$file"; break; fi
    done
    [[ -n "$COMPOSE_FILE" ]] || { error '未找到 Compose 配置'; exit 1; }
    [[ "$DRY_RUN" != true ]] || { printf '预览: Compose %s，目录 %s，删除卷 %s\n' "$ACTION" "$DIRECTORY" "$PURGE"; exit 0; }
fi
command -v docker >/dev/null || { error '需要 Docker'; exit 1; }
docker info >/dev/null || { error 'Docker 不可用'; exit 1; }
[[ -z "$HEALTH_URL" ]] || command -v curl >/dev/null || { error 'HTTP 健康检查需要 curl'; exit 1; }
# 自动从 application.yml/properties 检测端口（支持从 jar 内读取）
detect_port() {
    local dir="$1"
    local port
    # 1. 检查独立文件 application.yml
    port=$(grep -E '^[[:space:]]*port:[[:space:]]*([0-9]+)' "$dir/application.yml" 2>/dev/null | head -1 | grep -oE '[0-9]+') || true
    [ -n "$port" ] && { echo "$port"; return 0; }
    # 2. 检查独立文件 application.properties
    port=$(grep -E '^server\.port[[:space:]]*=[[:space:]]*([0-9]+)' "$dir/application.properties" 2>/dev/null | head -1 | grep -oE '[0-9]+') || true
    [ -n "$port" ] && { echo "$port"; return 0; }
    # 3. 从 jar 内读取 (遍历 lib/ 下所有 jar)
    if command -v unzip >/dev/null 2>&1; then
        local jar
        for jar in "$dir"/lib/*.jar; do
            [ -f "$jar" ] || continue
            # application.yml 在 jar 根目录（thin jar）
            port=$(unzip -p "$jar" "application.yml" 2>/dev/null | grep -E '^[[:space:]]*port:[[:space:]]*([0-9]+)' | head -1 | grep -oE '[0-9]+') || true
            [ -n "$port" ] && { echo "$port"; return 0; }
            # application.properties 在 jar 根目录
            port=$(unzip -p "$jar" "application.properties" 2>/dev/null | grep -E '^server\.port[[:space:]]*=[[:space:]]*([0-9]+)' | head -1 | grep -oE '[0-9]+') || true
            [ -n "$port" ] && { echo "$port"; return 0; }
            # BOOT-INF/classes/ (fat jar fallback)
            port=$(unzip -p "$jar" "BOOT-INF/classes/application.yml" 2>/dev/null | grep -E '^[[:space:]]*port:[[:space:]]*([0-9]+)' | head -1 | grep -oE '[0-9]+') || true
            [ -n "$port" ] && { echo "$port"; return 0; }
        done
    fi
    return 1
}

wait_container() {
    local container="$1" deadline="${HEALTH_DEADLINE:-$((SECONDS + WAIT_SECONDS))}" state stable=0
    while (( SECONDS < deadline )); do
        state=$(docker inspect --format '{{.State.Running}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container" 2>/dev/null || true)
        if [[ "$state" == true* ]]; then
            if [[ -z "$HEALTH_URL" ]]; then
                if [[ "$state" == 'true healthy' || "$state" == 'true none' ]]; then
                    stable=$((stable + 1))
                    if (( stable >= 2 || WAIT_SECONDS == 1 )); then return 0; fi
                fi
                sleep 1; continue
            fi
            local remaining=$((deadline - SECONDS)) request_timeout
            request_timeout=$remaining; (( request_timeout <= 3 )) || request_timeout=3
            if (( request_timeout > 0 )) && curl -fsS --connect-timeout "$request_timeout" --max-time "$request_timeout" "$HEALTH_URL" >/dev/null 2>&1; then return 0; fi
        fi
        sleep 1
    done
    error "容器未在时限内就绪: $container"
    return 1
}
if [[ "$MODE" == compose ]]; then
    if docker compose version >/dev/null 2>&1; then COMPOSE=(docker compose)
    elif command -v docker-compose >/dev/null 2>&1; then COMPOSE=(docker-compose)
    else error '需要 Docker Compose'; exit 1; fi
    COMPOSE+=(-f "$COMPOSE_FILE" --project-directory "$DIRECTORY")
    case "$ACTION" in
        build) "${COMPOSE[@]}" build ;;
        down|cleanup)
            DOWN_ARGS=(down); [[ "$PURGE" != true ]] || DOWN_ARGS+=(--volumes)
            "${COMPOSE[@]}" "${DOWN_ARGS[@]}" ;;
        status) "${COMPOSE[@]}" ps ;;
        logs) "${COMPOSE[@]}" logs --tail 200 ;;
        up|restart)
            UP_ARGS=(up -d); [[ "$ACTION" != restart ]] || UP_ARGS+=(--force-recreate)
            "${COMPOSE[@]}" "${UP_ARGS[@]}"
            ids=$("${COMPOSE[@]}" ps -q)
            [[ -n "$ids" ]] || { error 'Compose 没有运行中的服务容器'; exit 1; }
            HEALTH_DEADLINE=$((SECONDS + WAIT_SECONDS))
            for id in $ids; do wait_container "$id" || exit 1; done ;;
    esac
    exit 0
fi

# 锁和运行数据放在用户缓存中，不在运维源码目录生成。
LOCK_ROOT="$HOME/.cache/ops/container-locks"
mkdir -p "$LOCK_ROOT"
LOCK="$LOCK_ROOT/$NAME.lock"
mkdir "$LOCK" 2>/dev/null || { error '该容器正在发布；确认没有发布任务后再清理锁目录'; exit 1; }
OLD_NAME="" OLD_RUNNING=false OLD_RENAMED=false PUBLISHED=false
cleanup_publish() {
    local status="$1"
    if [[ "$status" != 0 && "$OLD_RENAMED" == true && "$PUBLISHED" != true ]]; then
        docker rm -f "$NAME" >/dev/null 2>&1 || true
        if docker rename "$OLD_NAME" "$NAME"; then
            [[ "$OLD_RUNNING" != true ]] || docker start "$NAME" >/dev/null || error '旧容器恢复启动失败'
        else error '旧容器名称恢复失败'; fi
    fi
    rmdir "$LOCK" 2>/dev/null || true
}
trap 'cleanup_publish "$?"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ -n "${REGISTRY_USER:-}" || -n "${REGISTRY_PASSWORD:-}" ]]; then
    [[ -n "${REGISTRY_USER:-}" && -n "${REGISTRY_PASSWORD:-}" ]] || { error '仓库用户名和密码必须同时提供'; exit 1; }
    registry="${IMAGE%%/*}"
    if [[ "$IMAGE" != */* || ( "$registry" != *.* && "$registry" != *:* && "$registry" != localhost ) ]]; then registry=docker.io; fi
    printf '%s' "$REGISTRY_PASSWORD" | docker login --username "$REGISTRY_USER" --password-stdin "$registry"
fi
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull "$IMAGE"
if docker container inspect "$NAME" >/dev/null 2>&1; then
    OLD_RUNNING=$(docker inspect --format '{{.State.Running}}' "$NAME")
    OLD_NAME="$NAME.previous-$(date +%Y%m%d%H%M%S)-$$"
    docker stop "$NAME"
    if ! docker rename "$NAME" "$OLD_NAME"; then docker start "$NAME" >/dev/null || true; exit 1; fi
    OLD_RENAMED=true
fi
# Auto-detect port from SOURCE_DIR if not explicitly set
if [[ -z "$PORT" && -n "$SOURCE_DIR" && -d "$SOURCE_DIR" ]]; then
    PORT=$(detect_port "$SOURCE_DIR" 2>/dev/null || true)
    [[ -n "$PORT" ]] && PORT="$PORT:$PORT" || PORT=""
fi
RUN=(docker run -d --restart=unless-stopped --name "$NAME" --workdir /app --add-host=host.docker.internal:host-gateway)
[[ -n "$PORT" ]] && RUN+=(-p "$PORT")
[[ -z "$ENV_FILE" ]] || RUN+=(--env-file "$ENV_FILE")
for volume in ${VOLUMES[@]+"${VOLUMES[@]}"}; do RUN+=(--volume "$volume"); done
if [[ -n "$AGENT_BACKEND" ]]; then
    JVM="$JVM -javaagent:$AGENT_JAR -Dskywalking.agent.service_name=${AGENT_NAME:-$NAME} -Dskywalking.collector.backend_service=$AGENT_BACKEND"
fi
[[ -z "$JVM" ]] || RUN+=(-e "JAVA_TOOL_OPTIONS=$JVM")
[[ -z "$PROFILE" ]] || RUN+=(-e "SPRING_PROFILES_ACTIVE=$PROFILE")
[[ -n "$AGENT_DIR" && -d "$AGENT_DIR" ]] && RUN+=(--volume "$AGENT_DIR:/opt/skywalking-agent")
[[ -n "$AGENT_DIR" && -d "$AGENT_DIR" ]] && COMMAND="$COMMAND -javaagent:/opt/skywalking-agent/skywalking-agent.jar"
RUN+=("$IMAGE")
[[ -z "$COMMAND" ]] && COMMAND="bash bin/start.sh -c"
[[ -n "$COMMAND" ]] && RUN+=("sh" "-c" "$COMMAND")
if "${RUN[@]}"; then
    if [[ -n "$SOURCE_DIR" && -d "$SOURCE_DIR" ]]; then
        if [[ -n "$FILES_FILE" ]]; then
            # 增量模式：新容器刚创建，jar 缺失会处于重启循环（docker exec 不可用），
            # 且单文件 docker cp 到不存在的父目录会失败。
            # 先在宿主侧按相对路径组装暂存目录，再单次目录级 docker cp
            # （目录级 cp 会创建 /app 及子目录，对已停止容器同样可用）
            staging="${TMPDIR:-/tmp}/deploy-files-$$"
            rm -rf "$staging"
            mkdir -p "$staging" || { error '创建增量暂存目录失败'; exit 1; }
            while IFS= read -r rel; do
                [[ -n "$rel" ]] || continue
                mkdir -p "$staging/$(dirname "$rel")" || { error "创建暂存目录失败: $rel"; exit 1; }
                cp "$SOURCE_DIR/$rel" "$staging/$rel" || { error "暂存文件失败: $rel"; exit 1; }
            done < "$FILES_FILE"
            docker cp "$staging/." "$NAME:/app/" >/dev/null 2>&1 || { error '增量复制到容器失败'; exit 1; }
            rm -rf "$staging"
        else
            docker cp "$SOURCE_DIR/." "$NAME:/app/" >/dev/null 2>&1 || true
        fi
    fi
    if wait_container "$NAME"; then
        PUBLISHED=true
        [[ -z "$OLD_NAME" ]] || docker rm "$OLD_NAME" >/dev/null || error '发布已成功，旧容器保留待清理'
        [[ -z "$MANIFEST_FILE" ]] || docker cp "$MANIFEST_FILE" "$NAME:/app/.deploy-files.manifest" >/dev/null 2>&1 || true
        printf '容器发布成功: %s\n' "$NAME"
    else
        docker rm -f "$NAME" >/dev/null 2>&1 || true
        error '容器发布失败'
        exit 1
    fi
else
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    error '容器启动失败'
    exit 1
fi

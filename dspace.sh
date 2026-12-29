#!/bin/bash

set -Eeuo pipefail

# File locks to prevent duplicate installations or migrations
LOCK_INSTALL=".lock_installed"
LOCK_MIGRATE=".lock_migrated"
LOCK_IN_PROGRESS=".lock_in_progress"
COMPOSE_FILE="docker-compose.prod.yml"
DOCKER_BUILD_DIR=".docker-build"
FRONTEND_THEME_SCRIPT="$(dirname "${BASH_SOURCE[0]}")/scripts/frontend-theme.py"
CURRENT_ACTION=""
TARGET="all"

# -----------------------------------------------------------------------------
# FUNCTIONS
# -----------------------------------------------------------------------------

trim() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

load_env() {
    if [ ! -f .env ]; then
        echo "Error: .env file not found."
        exit 1
    fi

    local raw line key value

    while IFS= read -r raw || [ -n "$raw" ]; do
        line="${raw%$'\r'}"
        line="$(trim "$line")"

        if [ -z "$line" ] || [[ "$line" == \#* ]]; then
            continue
        fi

        if [[ "$line" == export[[:space:]]* ]]; then
            line="$(trim "${line#export}")"
        fi

        if [[ ! "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            echo "Error: invalid .env line: $raw"
            exit 1
        fi

        key="${BASH_REMATCH[1]}"
        value="$(trim "${BASH_REMATCH[2]}")"

        if [[ "${value:0:1}" == "\"" ]]; then
            if [ "${#value}" -lt 2 ] || [[ "${value: -1}" != "\"" ]]; then
                echo "Error: unterminated double-quoted value for $key in .env"
                exit 1
            fi
            value="${value:1:${#value}-2}"
            value="${value//\\\"/\"}"
        elif [[ "${value:0:1}" == "'" ]]; then
            if [ "${#value}" -lt 2 ] || [[ "${value: -1}" != "'" ]]; then
                echo "Error: unterminated single-quoted value for $key in .env"
                exit 1
            fi
            value="${value:1:${#value}-2}"
        else
            value="${value%%[[:space:]]#*}"
            value="$(trim "$value")"
        fi

        printf -v "$key" '%s' "$value"
        export "$key"
    done < .env
}

handle_failure() {
    local exit_code=$?

    if [ "$exit_code" -ne 0 ] && [ -n "${CURRENT_ACTION:-}" ] && [ -f "$LOCK_IN_PROGRESS" ]; then
        echo
        echo "Action failed: '$CURRENT_ACTION' did not finish successfully."
        echo "The in-progress lock '$LOCK_IN_PROGRESS' was kept to prevent accidental reuse of partial Docker volumes."
        echo "Inspect the failure and the Docker volumes before removing this lock manually."
    fi

    exit "$exit_code"
}

trap handle_failure EXIT

start_guarded_action() {
    CURRENT_ACTION="$1"

    if [ -f "$LOCK_IN_PROGRESS" ]; then
        echo "Action Blocked: An unfinished action was detected ($LOCK_IN_PROGRESS)."
        echo "Review the previous failure and Docker volumes before removing this lock manually."
        exit 1
    fi

    printf 'action=%s\nstarted_at=%s\n' "$CURRENT_ACTION" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$LOCK_IN_PROGRESS"
}

finish_guarded_action() {
    rm -f "$LOCK_IN_PROGRESS"
    CURRENT_ACTION=""
}

check_locks() {
    if [ -f "$LOCK_INSTALL" ]; then
        echo "Action Blocked: A previous installation was detected ($LOCK_INSTALL)."
        echo "You cannot run 'install' or 'migrate' again. Use 'update', 'rebuild', or 'restart'."
        exit 1
    fi

    if [ -f "$LOCK_MIGRATE" ]; then
        echo "Action Blocked: A previous migration was detected ($LOCK_MIGRATE)."
        echo "You cannot run 'install' or 'migrate' again. Use 'update', 'rebuild', or 'restart'."
        exit 1
    fi
}

ensure_docker_volumes() {
    echo "Ensuring required Docker volumes exist..."
    docker volume create dspace_docker_deploy_assetstore >/dev/null || true
    docker volume create dspace_docker_deploy_solr_data >/dev/null || true
    docker volume create dspace-docker-deploy_pgdata >/dev/null || true
}

assert_docker_volume_empty() {
    local volume_name="$1"
    local description="$2"

    if ! docker run --rm -v "$volume_name":/data alpine sh -c '[ -z "$(find /data -mindepth 1 -maxdepth 1 -print -quit)" ]'; then
        echo "Error: Docker volume '$volume_name' for $description is not empty."
        echo "Refusing to continue because install/migrate requires clean data volumes."
        exit 1
    fi
}

assert_fresh_data_volumes() {
    assert_docker_volume_empty "dspace-docker-deploy_pgdata" "PostgreSQL data"
    assert_docker_volume_empty "dspace_docker_deploy_assetstore" "DSpace assetstore"
    assert_docker_volume_empty "dspace_docker_deploy_solr_data" "Solr data"
}

migrate_legacy_data() {
    echo "======= Validating Migration Requirements ======="
    local migrate_solr="${MIGRATE_SOLR_DATA:-false}"

    if [ ! -f "${OLD_DB_DUMP_PATH:-}" ]; then
        echo "Error: Legacy database dump file not found at ${OLD_DB_DUMP_PATH:-<empty>}"
        exit 1
    fi

    if [ ! -f "${OLD_LOCAL_CFG_PATH:-}" ]; then
        echo "Error: Legacy local.cfg file not found at ${OLD_LOCAL_CFG_PATH:-<empty>}"
        exit 1
    fi

    if [ ! -d "${OLD_ASSETSTORE_PATH:-}" ]; then
        echo "Error: Legacy assetstore directory not found at ${OLD_ASSETSTORE_PATH:-<empty>}"
        exit 1
    fi

    if [ "$migrate_solr" = "true" ]; then
        if [ ! -d "${OLD_SOLR_DATA_PATH:-}" ]; then
            echo "Error: Legacy Solr data directory not found at ${OLD_SOLR_DATA_PATH:-<empty>}"
            exit 1
        fi
    elif [ "$migrate_solr" != "false" ]; then
        echo "Error: MIGRATE_SOLR_DATA must be either true or false."
        exit 1
    fi

    ensure_docker_volumes
    assert_fresh_data_volumes

    echo "All source files and directories validated successfully."
    echo "======= Starting Legacy Migration to Docker ======="

    echo "Preparing database dump for import..."
    mkdir -p ./migration/db
    cp "$OLD_DB_DUMP_PATH" ./migration/db/01_init_migration.sql

    echo "Overwriting local.cfg with legacy configuration..."
    cp "$OLD_LOCAL_CFG_PATH" ./local.cfg

    echo "Migrating assetstore files via temporary container..."
    docker run --rm \
      -v "$OLD_ASSETSTORE_PATH":/from \
      -v dspace_docker_deploy_assetstore:/to \
      alpine sh -c "cp -r /from/. /to/"

    if [ "$migrate_solr" = "true" ]; then
        echo "Migrating Solr cores data via temporary container..."
        docker run --rm \
          -v "$OLD_SOLR_DATA_PATH":/from \
          -v dspace_docker_deploy_solr_data:/to \
          alpine sh -c "cp -r /from/. /to/ && chown -R 8983:8983 /to"
    else
        echo "Skipping legacy Solr data migration. Reindex DSpace after startup."
    fi

    echo "======= Legacy Migration Data Prepared Successfully ======="
}

require_env() {
    local missing=0
    local name

    for name in "$@"; do
        if [ -z "${!name:-}" ]; then
            echo "Error: required environment variable '$name' is empty or not defined."
            missing=1
        fi
    done

    if [ "$missing" -ne 0 ]; then
        exit 1
    fi
}

clone_repositories() {
    echo "======= Cloning Repositories ======="
    local backend_target="${DSPACE_BACKEND_TAG:-main}"
    require_env DSPACE_BACKEND_REPO DSPACE_FRONTEND_REPO

    if [ ! -d "DSpace" ]; then
        echo "Cloning backend from: $DSPACE_BACKEND_REPO (Target: $backend_target)"
        git clone -b "$backend_target" "$DSPACE_BACKEND_REPO" DSpace
    else
        echo "DSpace directory already exists. Skipping clone."
    fi

    clone_frontend
}

clone_frontend() {
    local target="${DSPACE_FRONTEND_TAG:-main}"
    if [ ! -d dspace-angular ]; then
        require_env DSPACE_FRONTEND_REPO
        echo "Cloning frontend (target: $target)"
        git clone -b "$target" -- "$DSPACE_FRONTEND_REPO" dspace-angular
    else
        echo "dspace-angular directory already exists. Skipping clone."
    fi
}

apply_frontend_theme() {
    if [ -f "$LOCK_IN_PROGRESS" ]; then
        echo "Error: finish the active deployment action before applying a theme."
        exit 1
    fi
    if [ ! -f .dspace-themes/applied.json ]; then
        require_env DSPACE_FRONTEND_THEME_REPO
        clone_frontend
    fi
    python3 "$FRONTEND_THEME_SCRIPT" apply "${DSPACE_FRONTEND_THEME_REPO:-}"
}

update_frontend_theme() {
    if [ -f "$LOCK_IN_PROGRESS" ]; then
        echo "Error: finish the active deployment action before updating a theme."
        exit 1
    fi
    require_env DSPACE_FRONTEND_THEME_REPO
    python3 "$FRONTEND_THEME_SCRIPT" update "$DSPACE_FRONTEND_THEME_REPO"
    echo "Run './dspace.sh rebuild frontend' to deploy the updated theme."
}

ensure_clean_git_repo() {
    local repo_dir="$1"
    local repo_label="$2"

    if [ -n "$(git -C "$repo_dir" status --porcelain)" ]; then
        echo "Error: $repo_label has local modifications in '$repo_dir'."
        echo "Commit, stash, or remove those changes before running update."
        git -C "$repo_dir" status --short
        exit 1
    fi
}

checkout_git_target() {
    local repo_dir="$1"
    local repo_label="$2"
    local target="$3"

    ensure_clean_git_repo "$repo_dir" "$repo_label"

    git -C "$repo_dir" fetch --all --tags --prune

    if git -C "$repo_dir" show-ref --verify --quiet "refs/remotes/origin/$target"; then
        echo "Checking out branch '$target' for $repo_label."
        git -C "$repo_dir" checkout "$target" 2>/dev/null || git -C "$repo_dir" checkout -B "$target" "origin/$target"
        git -C "$repo_dir" pull --ff-only origin "$target"
    elif git -C "$repo_dir" show-ref --verify --quiet "refs/tags/$target"; then
        echo "Checking out tag '$target' for $repo_label."
        git -C "$repo_dir" checkout --detach "$target"
    else
        echo "Error: target '$target' was not found as a remote branch or tag for $repo_label."
        exit 1
    fi
}

update_frontend_repository() (
    local checkout
    if [ -f .dspace-themes/applied.json ]; then
        checkout="$(python3 "$FRONTEND_THEME_SCRIPT" detach)"
        trap 'status=$?; if [ "$status" -ne 0 ]; then python3 "$FRONTEND_THEME_SCRIPT" restore "$checkout"; fi' EXIT
    fi

    checkout_git_target "dspace-angular" "Frontend" "$1"

    if [ -n "${checkout:-}" ]; then
        python3 "$FRONTEND_THEME_SCRIPT" restore "$checkout"
        trap - EXIT
    fi
)

update_repositories() {
    local target="${1:-all}"
    echo "======= Updating Repositories (Git Fetch & Checkout) ======="
    local backend_target="${DSPACE_BACKEND_TAG:-main}"
    local frontend_target="${DSPACE_FRONTEND_TAG:-main}"

    if [ "$target" = "all" ] || [ "$target" = "backend" ]; then
        if [ -d "DSpace" ]; then
            checkout_git_target "DSpace" "Backend" "$backend_target"
        else
            echo "Error: DSpace directory not found."
            exit 1
        fi
    fi

    if [ "$target" = "all" ] || [ "$target" = "frontend" ]; then
        if [ -d "dspace-angular" ]; then
            update_frontend_repository "$frontend_target"
        else
            echo "Error: dspace-angular directory not found."
            exit 1
        fi
    fi
}

configure_maven_mirror() {
    local dockerfile="$1"
    local mirror_url="${MAVEN_MIRROR_URL:-}"
    local escaped_mirror_url settings_instruction temporary_dockerfile

    # Keep the upstream Maven configuration unless a mirror was explicitly set.
    if [ -z "$mirror_url" ]; then
        return 0
    fi

    # The URL is written inside a single-quoted shell argument in the generated
    # Dockerfile. Reject characters that could make that instruction unsafe.
    if [[ "$mirror_url" != http://* && "$mirror_url" != https://* ]] \
        || [[ "$mirror_url" == *"'"* || "$mirror_url" == *$'\n'* || "$mirror_url" == *$'\r'* ]]; then
        echo "Error: MAVEN_MIRROR_URL must be an HTTP(S) URL without quotes or line breaks."
        exit 1
    fi

    # Escape the value for XML while retaining the original URL for Maven.
    escaped_mirror_url="$(printf '%s' "$mirror_url" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')"
    settings_instruction="$(cat <<EOF
# Maven Central mirror configured by dspace.sh
ENV MAVEN_CONFIG=/tmp/dspace-maven
RUN mkdir -p "\${MAVEN_CONFIG}" && printf '%s\\n' \\
  '<settings>' \\
  '  <mirrors>' \\
  '    <mirror>' \\
  '      <id>dspace-build-mirror</id>' \\
  '      <name>Configured Maven Central mirror</name>' \\
  '      <url>${escaped_mirror_url}</url>' \\
  '      <mirrorOf>central</mirrorOf>' \\
  '    </mirror>' \\
  '  </mirrors>' \\
  '</settings>' > "\${MAVEN_CONFIG}/settings.xml"
EOF
)"

    temporary_dockerfile="$(mktemp "${dockerfile}.XXXXXX")"
    if ! MAVEN_SETTINGS_INSTRUCTION="$settings_instruction" awk '
        BEGIN { settings = ENVIRON["MAVEN_SETTINGS_INSTRUCTION"] }
        /^[[:space:]]*RUN[[:space:]]/ && index($0, "mvn") > 0 && !inserted {
            print settings
            inserted = 1
        }
        inserted && $0 !~ /^[[:space:]]*#/ {
            # Pass the settings file explicitly. Some Maven base images do not
            # honor MAVEN_CONFIG when their non-root build user is selected.
            gsub(/mvn[[:space:]]+/, "mvn --settings /tmp/dspace-maven/settings.xml ")
        }
        { print }
        END { exit !inserted }
    ' "$dockerfile" > "$temporary_dockerfile"; then
        rm -f "$temporary_dockerfile"
        echo "Error: no Maven build command was found in $dockerfile."
        exit 1
    fi

    mv "$temporary_dockerfile" "$dockerfile"
}

patch_dockerfiles() {
    local target="${1:-all}"
    echo "======= Generating Dockerfile Production Overrides ======="

    mkdir -p "$DOCKER_BUILD_DIR"

    if [ "$target" = "all" ] || [ "$target" = "backend" ]; then
        if [ ! -f DSpace/Dockerfile ]; then
            echo "Error: DSpace/Dockerfile not found."
            exit 1
        fi

        if grep -q "^USER root$" DSpace/Dockerfile; then
            cp DSpace/Dockerfile "$DOCKER_BUILD_DIR/DSpace.Dockerfile"
        else
            sed '/RUN mkdir \/install/i USER root' DSpace/Dockerfile > "$DOCKER_BUILD_DIR/DSpace.Dockerfile"
        fi

        configure_maven_mirror "$DOCKER_BUILD_DIR/DSpace.Dockerfile"
    fi

    if [ "$target" = "all" ] || [ "$target" = "frontend" ]; then
        local translation_source=""
        if [ ! -f dspace-angular/Dockerfile ]; then
            echo "Error: dspace-angular/Dockerfile not found."
            exit 1
        fi
        if [ -f .dspace-themes/applied.json ]; then
            translation_source="$(python3 "$FRONTEND_THEME_SCRIPT" translation-source)"
        fi

        sed \
            -e '/ENV NODE_ENV=development/d' \
            -e '/CMD npm run serve -- --host 0.0.0.0/d' \
            -e '/ENTRYPOINT \[ "npm", "run", "serve" \]/d' \
            -e '/CMD \["--", "--host 0.0.0.0", "--poll 5000"\]/d' \
            -e '/# --- Native SSR Production Configuration (dspace-docker-deploy) ---/,$d' \
            dspace-angular/Dockerfile > "$DOCKER_BUILD_DIR/dspace-angular.Dockerfile"

        {
            if [ -f dspace-angular/.dockerignore ]; then
                cat dspace-angular/.dockerignore
            fi
            printf '\n# Angular CLI disk cache\n.angular\n'
        } > "$DOCKER_BUILD_DIR/dspace-angular.Dockerfile.dockerignore"

        cat <<'EOF' >> "$DOCKER_BUILD_DIR/dspace-angular.Dockerfile"

# --- Native SSR Production Configuration (dspace-docker-deploy) ---
ENV NODE_ENV=production
EOF

        if [ -n "$translation_source" ]; then
            printf '\nRUN npm run merge-i18n -- -s %s\n' "$translation_source" \
                >> "$DOCKER_BUILD_DIR/dspace-angular.Dockerfile"
        fi

        cat <<'EOF' >> "$DOCKER_BUILD_DIR/dspace-angular.Dockerfile"

# Keep Angular's incremental cache in BuildKit, outside the image layers.
RUN --mount=type=cache,id=dspace-angular-build-cache,target=/app/.angular/cache,sharing=locked \
    ./node_modules/.bin/ng cache enable \
    && node -e 'const fs = require("fs"); const config = JSON.parse(fs.readFileSync("angular.json")); config.cli.cache.environment = "all"; fs.writeFileSync("angular.json", JSON.stringify(config, null, 2) + "\n")' \
    && NODE_OPTIONS="--max_old_space_size=4096" npm run build:prod

CMD ["npm", "run", "serve:ssr"]
EOF
    fi
    echo "Dockerfile overrides generated in $DOCKER_BUILD_DIR."
}

build_environment() {
    echo "======= Building Production Environment ======="
    export MAVEN_OPTS="-Dhttp.keepAlive=false -Dmaven.wagon.http.retryHandler.count=5 -Dmaven.wagon.http.pool=false"
    docker compose -f "$COMPOSE_FILE" build
}

service_for_target() {
    case "$1" in
        backend) printf '%s' "dspace" ;;
        frontend) printf '%s' "dspace-angular" ;;
        *)
            echo "Error: invalid component '$1'. Use 'backend' or 'frontend'." >&2
            exit 1
            ;;
    esac
}

target_label() {
    case "$1" in
        backend) printf '%s' "Backend" ;;
        frontend) printf '%s' "Frontend" ;;
    esac
}

build_target() {
    local target="$1"
    local service
    local label
    service="$(service_for_target "$target")"
    label="$(target_label "$target")"

    echo "======= Building $label Production Image ======="
    export MAVEN_OPTS="-Dhttp.keepAlive=false -Dmaven.wagon.http.retryHandler.count=5 -Dmaven.wagon.http.pool=false"
    docker compose -f "$COMPOSE_FILE" build "$service"
}

start_containers() {
    echo "======= Starting Containers ======="
    docker compose -f "$COMPOSE_FILE" up -d
    echo "======= DSpace Production Environment Online ======="
}

start_target_container() {
    local target="$1"
    local service
    local label
    service="$(service_for_target "$target")"
    label="$(target_label "$target")"

    echo "======= Starting $label Container ======="
    docker compose -f "$COMPOSE_FILE" up -d --no-deps "$service"
}

remove_containers() {
    echo "======= Removing Existing Containers ======="
    docker compose -f "$COMPOSE_FILE" down --remove-orphans
}

restart_containers() {
    echo "======= Restarting Containers ======="
    docker compose -f "$COMPOSE_FILE" restart
}

restart_target_container() {
    local target="$1"
    local service
    local label
    service="$(service_for_target "$target")"
    label="$(target_label "$target")"

    echo "======= Restarting $label Container ======="
    docker compose -f "$COMPOSE_FILE" restart "$service"
}

clean_migration_files() {
    echo "======= Cleaning Temporary Migration Files ======="
    if [ -d "./migration" ]; then
        docker run --rm -v "$(pwd)":/workspace alpine sh -c "rm -rf /workspace/migration"
    else
        echo "No temporary migration directory found."
    fi
}

stop_containers() {
    echo "======= Stopping Containers ======="
    docker compose -f "$COMPOSE_FILE" stop
}

stop_target_container() {
    local target="$1"
    local service
    local label
    service="$(service_for_target "$target")"
    label="$(target_label "$target")"

    echo "======= Stopping $label Container ======="
    docker compose -f "$COMPOSE_FILE" stop "$service"
}

parse_target() {
    TARGET="${2:-all}"

    if [ "$#" -gt 2 ]; then
        echo "Error: too many arguments."
        show_help 1
    fi

    case "$TARGET" in
        all|backend|frontend) ;;
        *)
            echo "Error: invalid component '$TARGET'. Use 'backend' or 'frontend'."
            show_help 1
            ;;
    esac
}

check_service_running() {
    local service="$1"
    docker compose -f "$COMPOSE_FILE" ps --status running --services | grep -qx "$service"
}

http_status_code() {
    local url="$1"
    curl -sS -o /dev/null -w '%{http_code}' "$url" || printf '000'
}

check_http_endpoint() {
    local label="$1"
    local url="$2"
    local code

    code="$(http_status_code "$url")"

    if [ "$code" -ge 200 ] && [ "$code" -lt 500 ]; then
        echo "$label: ok (HTTP $code) -> $url"
        return 0
    fi

    echo "$label: failed (HTTP $code) -> $url"
    return 1
}

health_check() {
    local status=0
    local server_url="${DSPACE_SERVER_URL:-http://localhost:${DSPACE_LOCAL_REST_PORT:-8080}/server}"
    local ui_url="${DSPACE_UI_URL:-http://localhost:${DSPACE_LOCAL_UI_PORT:-4000}}"

    echo "======= DSpace Health Check ======="

    if check_service_running "dspacedb" && docker compose -f "$COMPOSE_FILE" exec -T dspacedb pg_isready -U "${POSTGRES_USER:-dspace}" -d dspace >/dev/null 2>&1; then
        echo "DB: ok"
    else
        echo "DB: failed"
        status=1
    fi

    if check_service_running "dspacesolr" && docker compose -f "$COMPOSE_FILE" exec -T dspacesolr bash -c '</dev/tcp/localhost/8983' >/dev/null 2>&1; then
        echo "Solr: ok"
    else
        echo "Solr: failed"
        status=1
    fi

    if check_service_running "dspace" && check_http_endpoint "Server" "$server_url"; then
        :
    else
        status=1
    fi

    if check_service_running "dspace-angular" && check_http_endpoint "UI" "$ui_url"; then
        :
    else
        status=1
    fi

    if [ "$status" -eq 0 ]; then
        echo "Overall: healthy"
    else
        echo "Overall: unhealthy"
    fi

    return "$status"
}

show_help() {
    local exit_code="${1:-1}"
    echo "Usage: $0 {install|migrate|update|rebuild|restart|start|stop|apply-theme|update-theme|health|clean-migration|help} [backend|frontend]"
    echo
    echo "Commands:"
    echo "  install   Clone repositories and install a clean environment (Runs once)"
    echo "  migrate   Migrate legacy data into docker environment (Runs once)"
    echo "  update [backend|frontend]   Update source code, rebuild images, and restart"
    echo "  rebuild [backend|frontend]  Rebuild local images without updating source code and restart"
    echo "  restart [backend|frontend]  Restart the current containers"
    echo "  start [backend|frontend]    Start the current containers"
    echo "  stop [backend|frontend]     Stop running containers"
    echo "           Without a component, these commands act on the full environment."
    echo "  health    Check whether Solr, DB, Server, and UI are healthy"
    echo "  apply-theme  Install the external Git theme in the frontend (runs once)"
    echo "  update-theme Download and apply the latest external Git theme"
    echo "  clean-migration  Remove temporary migration files after a successful migration"
    echo "  help      Show this help message"
    exit "$exit_code"
}

# -----------------------------------------------------------------------------
# MAIN EXECUTION FLOW
# -----------------------------------------------------------------------------

if [ "${1:-}" = "" ]; then
    show_help 1
fi

load_env

case "$1" in
    apply-theme)
        if [ "$#" -ne 1 ]; then
            show_help 1
        fi
        apply_frontend_theme
        ;;
    update-theme)
        if [ "$#" -ne 1 ]; then
            show_help 1
        fi
        update_frontend_theme
        ;;
    install)
        check_locks
        start_guarded_action "install"
        clone_repositories
        patch_dockerfiles
        ensure_docker_volumes
        assert_fresh_data_volumes
        build_environment
        start_containers
        touch "$LOCK_INSTALL"
        finish_guarded_action
        echo "Success: System installed. Lock file $LOCK_INSTALL created."
        ;;
    migrate)
        check_locks
        start_guarded_action "migrate"
        clone_repositories
        patch_dockerfiles
        migrate_legacy_data
        build_environment
        start_containers
        touch "$LOCK_MIGRATE"
        finish_guarded_action
        echo "Success: Migration finished. Lock file $LOCK_MIGRATE created."
        ;;
    update)
        parse_target "$@"
        start_guarded_action "update"
        update_repositories "$TARGET"
        patch_dockerfiles "$TARGET"
        if [ "$TARGET" = "all" ]; then
            remove_containers
            build_environment
            start_containers
        else
            build_target "$TARGET"
            start_target_container "$TARGET"
        fi
        finish_guarded_action
        ;;
    rebuild)
        parse_target "$@"
        start_guarded_action "rebuild"
        patch_dockerfiles "$TARGET"
        if [ "$TARGET" = "all" ]; then
            remove_containers
            build_environment
            start_containers
        else
            build_target "$TARGET"
            start_target_container "$TARGET"
        fi
        finish_guarded_action
        ;;
    restart)
        parse_target "$@"
        start_guarded_action "restart"
        if [ "$TARGET" = "all" ]; then restart_containers; else restart_target_container "$TARGET"; fi
        finish_guarded_action
        ;;
    start)
        parse_target "$@"
        start_guarded_action "start"
        if [ "$TARGET" = "all" ]; then start_containers; else start_target_container "$TARGET"; fi
        finish_guarded_action
        ;;
    stop)
        parse_target "$@"
        start_guarded_action "stop"
        if [ "$TARGET" = "all" ]; then stop_containers; else stop_target_container "$TARGET"; fi
        finish_guarded_action
        ;;
    health)
        health_check
        ;;
    clean-migration)
        clean_migration_files
        ;;
    help|-h|--help)
        show_help 0
        ;;
    *)
        show_help 1
        ;;
esac

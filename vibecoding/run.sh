#!/bin/bash

# Parse arguments
INPLACE_MODE=true
TMUX_MODE=false
BUILD_ONLY=false
BUILD_ALL=false
SERVE_MODE=false
SERVER_PORT=4096
SHARE_VOLUME_NAME="opencode-share"
PLUGIN_CACHE_VOLUME="opencode-plugin-cache"
STATE_VOLUME="opencode-state"
EXPECT_SHARE_VOLUME_NAME=false
BRIDGE_DIR=""
BRIDGE_PID=""
BRIDGE_SOCKET_CONTAINER=""

cleanup_worktree() {
  local repo_root="$1"
  local worktree_dir="$2"
  local status

  [ -d "$worktree_dir" ] || return 0

  if ! status=$(git -C "$worktree_dir" status --porcelain); then
    echo "Unable to check worktree state; keeping it: $worktree_dir"
    return
  fi

  if [ -n "$status" ]; then
    echo "⚠️ Worktree has uncommitted changes: $worktree_dir"
    if [ -t 0 ]; then
      read -r -p "[k]eep it or [r]emove it and discard changes? [k] " choice || choice=k
    else
      choice=k
    fi
    case "$choice" in
      r|R) git -C "$repo_root" worktree remove --force "$worktree_dir" ;;
      *) echo "Keeping worktree: $worktree_dir" ;;
    esac
  else
    git -C "$repo_root" worktree remove "$worktree_dir"
    echo "Removed clean worktree: $worktree_dir"
  fi
}

if [ "${1:-}" = "__cleanup-worktree" ]; then
  cleanup_worktree "$2" "$3"
  exit
fi

for arg in "$@"; do
  if [ "$EXPECT_SHARE_VOLUME_NAME" = true ]; then
    SHARE_VOLUME_NAME="$arg"
    EXPECT_SHARE_VOLUME_NAME=false
    continue
  fi

  case $arg in
    sandbox)
      INPLACE_MODE=false
      ;;
    tmux)
      TMUX_MODE=true
      ;;
    build)
      BUILD_ONLY=true
      ;;
    --all)
      BUILD_ALL=true
      ;;
    serve)
      SERVE_MODE=true
      ;;
    -v)
      EXPECT_SHARE_VOLUME_NAME=true
      ;;
  esac
done

if [ "$EXPECT_SHARE_VOLUME_NAME" = true ]; then
  echo "❌ Missing volume name after -v"
  exit 1
fi

echo "🚀 Starting OpenCode..."

SOURCE_DIR="$(pwd)"
WORKSPACE_NAME="$(basename "$SOURCE_DIR")"
WORKTREE_NAME=$(pwd | sed 's/[^a-zA-Z0-9_-]/_/g')

# Check if current directory is a git repository and inplace mode is not enabled
if [ "$INPLACE_MODE" = false ] && git rev-parse --git-dir > /dev/null 2>&1; then
    # Get the repository root and current relative path
    REPO_ROOT=$(git rev-parse --show-toplevel)
    CURRENT_REL_PATH=$(realpath --relative-to="$REPO_ROOT" "$(pwd)")
    WORKSPACE_NAME=$(basename "$REPO_ROOT")
    MAIN_BRANCH=main
    while true; do
        read -r -p "Enter a branch name (new branches are based on $MAIN_BRANCH): " NEW_BRANCH || exit 1
        git check-ref-format --branch "$NEW_BRANCH" >/dev/null 2>&1 && break
        echo "❌ Invalid branch name"
    done

    WORKTREE_NAME=$(printf '%s-%s' "$WORKSPACE_NAME" "$NEW_BRANCH" | sed 's/[^a-zA-Z0-9_-]/_/g')
    WORKTREE_DIR="$HOME/.opencode-projects/$WORKSPACE_NAME/$NEW_BRANCH"

    # Create worktree if it doesn't exist
    if [ ! -d "$WORKTREE_DIR" ]; then
        mkdir -p "$(dirname "$WORKTREE_DIR")"
        if git show-ref --verify --quiet "refs/heads/$NEW_BRANCH"; then
            git worktree add "$WORKTREE_DIR" "$NEW_BRANCH" || exit 1
        else
            git worktree add "$WORKTREE_DIR" -b "$NEW_BRANCH" "$MAIN_BRANCH" || exit 1
        fi
        echo "Created worktree for branch: $NEW_BRANCH"
    fi

    # Mount the worktree to /home/node/project, adjusting source path for subdirectory context
    if [ "$CURRENT_REL_PATH" != "." ]; then
        # When in a subdirectory, mount the subdirectory directly
        PROJECT_DIR="$WORKTREE_DIR/$CURRENT_REL_PATH"
        echo "📁 Preserving subdirectory context: $CURRENT_REL_PATH"
    else
        # When at repo root, mount the entire worktree
        PROJECT_DIR="$WORKTREE_DIR"
    fi
else
    PROJECT_DIR="$SOURCE_DIR"
fi

PROJECT_MOUNT="$PROJECT_DIR:/home/node/project/$WORKTREE_NAME"

# Get the absolute path of the script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

AGENTS_DIR="$HOME/.agents"
mkdir -p "$AGENTS_DIR"

if [ "$SERVE_MODE" = true ]; then
  CONTAINER_NAME="opencode${WORKTREE_NAME}-serve-$(date +%s)-$$"
else
  CONTAINER_NAME="opencode$WORKTREE_NAME"
fi

# Build the docker image
build_image() {
  echo "🐳 Building OpenCode image..."
  if [ "$BUILD_ALL" = true ]; then
    docker build --no-cache -t opencode:latest $SCRIPT_DIR -f "$SCRIPT_DIR/Dockerfile"
  else
    docker build --no-cache-filter opencode -t opencode:latest $SCRIPT_DIR -f "$SCRIPT_DIR/Dockerfile"
  fi
  echo "✅ OpenCode image built successfully"
}

cleanup_bridge() {
  if [ -n "$BRIDGE_PID" ] && kill -0 "$BRIDGE_PID" 2>/dev/null; then
    kill -- "-$BRIDGE_PID" 2>/dev/null || true
    wait "$BRIDGE_PID" 2>/dev/null || true
  fi
  [ -n "$BRIDGE_DIR" ] && rmdir "$BRIDGE_DIR" 2>/dev/null || true
}

start_bridge() {
  if [[ "$(uname -s)" != "Linux" ]] || [ -z "${XDG_RUNTIME_DIR:-}" ] || [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] || ! command -v go >/dev/null || ! command -v setsid >/dev/null || ! command -v notify-send >/dev/null; then
    return
  fi

  local runtime_dir="$XDG_RUNTIME_DIR"
  if ! BRIDGE_DIR=$(mktemp -d "$runtime_dir/opencode-bridge.XXXXXX"); then
    BRIDGE_DIR=""
    return
  fi
  local socket_name
  if ! socket_name=$(mktemp -u "$BRIDGE_DIR/bridge.XXXXXX.sock"); then
    rmdir "$BRIDGE_DIR" 2>/dev/null || true
    BRIDGE_DIR=""
    return
  fi
  local socket_path="$BRIDGE_DIR/${socket_name##*/}"

  setsid go run "$SCRIPT_DIR/bridge.go" "$socket_path" "$SCRIPT_DIR/agent-notification.oga" >/dev/null 2>&1 &
  BRIDGE_PID=$!
  for _ in {1..50}; do
    [ -S "$socket_path" ] && break
    sleep 0.1
  done
  if [ ! -S "$socket_path" ]; then
    cleanup_bridge
    BRIDGE_DIR=""
    BRIDGE_PID=""
    return
  fi

  BRIDGE_SOCKET_HOST="$socket_path"
  BRIDGE_SOCKET_CONTAINER="/run/opencode-bridge/${socket_path##*/}"

  (
    for _ in {1..300}; do
      docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1 && break
      sleep 0.1
    done
    while docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; do sleep 2; done
    cleanup_bridge
  ) >/dev/null 2>&1 &
}

# Keep the host port when Docker removes and recreates the container.
project_port() {
  local mode="$1"
  local state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/opencode/docker-ports"
  local project key checksum offset port slot owner
  project=$(cd -- "$PROJECT_DIR" && pwd -P) || return 1
  key="$project/$mode"
  checksum=$(printf '%s' "$key" | cksum) || return 1
  mkdir -p -- "$state_dir" || return 1

  # Keep claims after shutdown so another project cannot take a saved port.
  for ((offset = 0; offset < 10000; offset++)); do
    port=$((20000 + (${checksum%% *} + offset) % 10000))
    slot="$state_dir/$port"
    if ! owner=$(readlink "$slot"); then
      # Creating the link is atomic across simultaneous launches.
      if ln -sn -- "$key" "$slot" 2>/dev/null; then
        owner="$key"
      else
        owner=$(readlink "$slot") || {
          echo "Unable to reserve OpenCode host port $port in $state_dir" >&2
          return 1
        }
      fi
    fi
    if [ "$owner" = "$key" ]; then
      printf '%s\n' "$port"
      return 0
    fi
  done
  echo "No OpenCode host ports left in $state_dir" >&2
  return 1
}

# Build the docker command array
build_docker_command() {
  docker run --rm --user 0:0 --entrypoint /bin/sh \
    -v "$PLUGIN_CACHE_VOLUME:/home/node/.cache/opencode:rw" \
    -v "$STATE_VOLUME:/home/node/.local/state/opencode:rw" \
    opencode:latest -c "chown -R $(id -u):$(id -g) /home/node/.cache/opencode /home/node/.local/state/opencode"

  # Check if container already exists
  if [ "$SERVE_MODE" = false ] && docker ps -q -f name="^${CONTAINER_NAME}$" | grep -q .; then
    echo "docker exec -it $CONTAINER_NAME /bin/bash"
    return 0
  fi
  
  local docker_cmd=(docker run --rm --init --memory=16g --memory-swap=16g --name "$CONTAINER_NAME")
  local mode=tui
  if [ "$SERVE_MODE" = true ]; then
    docker_cmd+=(-d)
    mode=serve
  else
    docker_cmd+=(-it)
  fi
  local host_port
  host_port=$(project_port "$mode") || return 1
  docker_cmd+=(-p "$host_port:$SERVER_PORT")
  docker_cmd+=(-v "$SHARE_VOLUME_NAME:/home/node/.local/share:rw")
  docker_cmd+=(-v "$PLUGIN_CACHE_VOLUME:/home/node/.cache/opencode:rw")
  docker_cmd+=(-v "$STATE_VOLUME:/home/node/.local/state/opencode:rw")
  docker_cmd+=(-v opencode-go-cache:/go-cache:rw)
  docker_cmd+=(-v opencode-go-path:/go-path:rw)
  docker_cmd+=(-v "$PROJECT_MOUNT")
  docker_cmd+=(-v "$SCRIPT_DIR/opencode:/home/node/.config/opencode")
  if [ -n "$BRIDGE_DIR" ]; then
    docker_cmd+=(-v "$BRIDGE_DIR:/run/opencode-bridge:ro")
  fi
  docker_cmd+=(-v "$AGENTS_DIR:/home/node/.agents")
  docker_cmd+=(-v "$SCRIPT_DIR/entrypoint.sh:/etc/entrypoint.sh")
  docker_cmd+=(-v "$HOME/.config/nvim:/home/node/.config/nvim")
  if [ -f "$HOME/.config/git/ignore" ]; then
    docker_cmd+=(-v "$HOME/.config/git/ignore:/home/node/.config/git/ignore:ro")
  fi
  if [ -f "$HOME/.nvimrc" ]; then
    docker_cmd+=(-v "$HOME/.nvimrc:/home/node/.nvimrc")
  fi
  docker_cmd+=(-w "/home/node/project/$WORKTREE_NAME")
  docker_cmd+=(-e PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/go/bin)
  docker_cmd+=(-e GOCACHE=/go-cache)
  docker_cmd+=(-e GOPATH=/go-path)
  docker_cmd+=(-e HOST_ADDR="${HOST_ADDR:-host.docker.internal}")
  docker_cmd+=(-e OPENCODE_DISABLE_CLAUDE_CODE_SKILLS=1)
  docker_cmd+=(-e OPENCODE_EXPERIMENTAL_PLAN_MODE=1)
  docker_cmd+=(-e OPENCODE_WORKSPACE="$WORKSPACE_NAME")
  docker_cmd+=(-e OPENCODE_CONTAINER_NAME="$CONTAINER_NAME")
  if [ -n "$BRIDGE_SOCKET_CONTAINER" ]; then
    docker_cmd+=(-e OPENCODE_BRIDGE_SOCKET="$BRIDGE_SOCKET_CONTAINER")
  fi

  docker_cmd+=(--label opencode.managed=true)
  docker_cmd+=(--label "opencode.mode=$mode")
  docker_cmd+=(--label "opencode.source_dir=${SOURCE_DIR}")
  docker_cmd+=(--label "opencode.worktree_name=${WORKTREE_NAME}")
  docker_cmd+=(-e "OPENCODE_MODE=$mode" -e "OPENCODE_PORT=$SERVER_PORT")
  docker_cmd+=(-e TINI_KILL_PROCESS_GROUP=1)

  # Clipboard support
  if [[ "$(uname -s)" == "Linux" ]]; then
    local agent_status_dir="$XDG_RUNTIME_DIR/waybar-agent-status"
    mkdir -p "$agent_status_dir"
    chmod 700 "$agent_status_dir"
    docker_cmd+=(--add-host host.docker.internal:host-gateway)
    docker_cmd+=(-u $(id -u):$(id -g))
    docker_cmd+=(-v $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY:/run/user/$(id -u)/$WAYLAND_DISPLAY)
    docker_cmd+=(-v "$agent_status_dir:/run/user/$(id -u)/waybar-agent-status:ro")
    docker_cmd+=(-e XDG_RUNTIME_DIR=/run/user/$(id -u))
    docker_cmd+=(-e WAYLAND_DISPLAY=$WAYLAND_DISPLAY)
  elif [[ "$(uname -s)" == "Darwin" ]]; then
    # macOS - not supported for now
    :
  fi

  docker_cmd+=(opencode:latest)
  
  printf '%q ' "${docker_cmd[@]}"
}

# Start the container
start_container() {
  # Check if image exists, build if needed
  if ! docker image inspect opencode:latest >/dev/null 2>&1; then
    build_image
  fi

  start_bridge
  local docker_cmd
  docker_cmd=$(build_docker_command)
  
  # Check if we got an exec command
  case $docker_cmd in
    "docker exec"*)
      echo "🔍 Container ${CONTAINER_NAME} already exists, connecting..."
      ;;
  esac
  
  # Execute the docker command
  eval "$docker_cmd"
}

set -ex

# Handle build-only mode
if [ "$BUILD_ONLY" = true ]; then
  build_image
  exit 0
fi

# Handle tmux mode
if [ "$TMUX_MODE" = true ]; then
  if [ "$SERVE_MODE" = true ]; then
    echo "❌ tmux mode cannot be combined with serve mode"
    exit 1
  fi

  if ! command -v tmux &> /dev/null; then
    echo "❌ tmux is not installed. Please install tmux first."
    exit 1
  fi

  if [ "$INPLACE_MODE" = true ]; then
    WORKTREE_PATH="$(pwd)"
  else
    WORKTREE_PATH="$WORKTREE_DIR"
    if [ ! -d "$WORKTREE_DIR" ]; then
      echo "❌ Worktree directory not found: $WORKTREE_DIR"
      exit 1
    fi
  fi

  echo "🪟 Creating tmux window with two panes..."
  
  # Build the docker command once
  start_bridge
  docker_cmd=$(build_docker_command)
  
  # Check if container exists for tmux mode
  case $docker_cmd in
    "docker exec"*)
      echo "🔍 Container ${CONTAINER_NAME} already exists, connecting in tmux..."
      ;;
  esac

  # Create a new tmux window or session
  if [ -n "$TMUX" ]; then
    # Already in tmux, create new window
    tmux new-window -n "opencode-$WORKTREE_NAME"
    WINDOW_TARGET="opencode-$WORKTREE_NAME"
  else
    # Start new tmux session
    tmux new-session -d -s "opencode-$WORKTREE_NAME" -n "opencode-$WORKTREE_NAME"
    WINDOW_TARGET="opencode-$WORKTREE_NAME:opencode-$WORKTREE_NAME"
  fi

  # Split the newly created window vertically
  tmux split-window -h -t "$WINDOW_TARGET"

  # Left pane: shell in worktree directory
  tmux send-keys -t "$WINDOW_TARGET.0" "cd '$WORKTREE_PATH'" C-m
  tmux send-keys -t "$WINDOW_TARGET.0" "clear" C-m

  # Right pane: opencode container
  if [ -n "${WORKTREE_DIR:-}" ]; then
    printf -v cleanup_cmd '%q ' "$SCRIPT_DIR/run.sh" __cleanup-worktree "$REPO_ROOT" "$WORKTREE_DIR"
    docker_cmd="$docker_cmd; $cleanup_cmd"
  fi
  tmux send-keys -t "$WINDOW_TARGET.1" "$docker_cmd" C-m

  # Attach to tmux if not already in tmux
  if [ -z "$TMUX" ]; then
    tmux attach-session -t "opencode-$WORKTREE_NAME"
  fi
  
  exit 0
fi

# Start container normally
if [ -n "${WORKTREE_DIR:-}" ] && [ "$SERVE_MODE" = false ]; then
  trap 'cleanup_worktree "$REPO_ROOT" "$WORKTREE_DIR"' EXIT
fi
start_container

if [ "$SERVE_MODE" = true ]; then
  echo "🌐 Published OpenCode server address:"
  docker port "$CONTAINER_NAME" "$SERVER_PORT/tcp"
fi

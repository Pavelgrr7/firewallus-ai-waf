#!/usr/bin/env bash
# =============================================================================
# sec-audit.sh — Universal Shift-Left DevSecOps Audit Runner
#
# Runs a structured security audit against any local project directory:
#   Stage 1: Secret Scanning          (gitleaks: git history or directory)
#   Stage 2: Dockerfile / Compose IaC (trivy config + hadolint)
#   Stage 3: SAST & Dependency SCA    (semgrep/bandit + trivy fs)
#   Stage 4: Container Image Scan     (optional docker build + trivy image)
#   Stage 5: Dynamic Analysis (DAST)  (optional compose/container up + OWASP ZAP)
#
# Works on Linux, macOS, WSL, and Windows (Git Bash + Docker Desktop).
# In --mode docker (or auto fallback), the only host dependency is Docker.
# =============================================================================

set -u
export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL="*"

# --- Defaults ----------------------------------------------------------------
TARGET_DIR="."
DOCKERFILE_PATH=""
COMPOSE_PATH=""
IMAGE_TAG=""
DO_BUILD=0
MODE="auto"            # auto | docker | local
SEVERITY="HIGH,CRITICAL"
IGNORE_UNFIXED=1
SKIP_DB_UPDATE=0
FAST_MODE=0
TRIVY_CACHE_VOL="${TRIVY_CACHE_VOL:-sec-audit-trivy-cache}"
SKIP_DIRS_LIST=("**/.git" "**/node_modules" "**/build" "**/dist" "**/.venv" "**/sec-audit-reports")
DAST_URL=""
DAST_UP=0
WAIT_TIMEOUT=45
OUT_DIR=""
STRICT=0
START_EPOCH="$(date +%s)"

# Runtime state for cleanup trap
STARTED_COMPOSE=0
STARTED_CONTAINER=""
OVERALL_FAIL=0

# Stage status tracking
declare -a STAGE_NAMES=()
declare -a STAGE_STATUSES=()
declare -a STAGE_NOTES=()

# --- Colors (disabled when stdout is not a TTY) ------------------------------
if [ -t 1 ]; then
  C_RESET='\033[0m'
  C_BOLD='\033[1m'
  C_DIM='\033[2m'
  C_RED='\033[0;31m'
  C_GREEN='\033[0;32m'
  C_YELLOW='\033[0;33m'
  C_BLUE='\033[0;34m'
  C_CYAN='\033[0;36m'
else
  C_RESET=''; C_BOLD=''; C_DIM=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_CYAN=''
fi

# --- Helpers -----------------------------------------------------------------
usage() {
  cat <<'EOF'
Usage: sec-audit.sh [TARGET_DIR] [OPTIONS]

Universal Shift-Left DevSecOps scanner (Secrets -> IaC/Docker -> SAST/SCA -> Image -> DAST).

Arguments:
  TARGET_DIR                 Project directory to scan (default: current directory)

Options:
  -f, --dockerfile PATH      Path to Dockerfile (default: <TARGET_DIR>/Dockerfile if present)
  -c, --compose PATH         Path to docker-compose.yml / compose.yml (default: auto-detect)
  -i, --image TAG            Docker image to scan (or tag to build with --build)
      --build                Build Docker image from Dockerfile before scanning
      --mode MODE            Execution mode: auto | docker | local (default: auto)
      --severity LEVELS      Trivy severity filter (default: HIGH,CRITICAL)
      --include-unfixed      Include unfixed upstream CVEs in Trivy results
      --skip-db-update       Pass --skip-db-update to Trivy (offline cache mode)
      --fast                 Fast pre-commit mode: gitleaks scans working tree only
                             (skips full git history) and trivy fs skips duplicate secret scan
      --skip-dirs DIRS       Comma-separated directories to exclude from Trivy scans
                             (repeatable; added to defaults: .git, node_modules, build, dist, .venv, sec-audit-reports)
      --dast-url URL         Run OWASP ZAP baseline against URL (e.g. http://127.0.0.1:5000)
      --dast-up              Auto-start docker compose before DAST and tear down on exit
      --wait-timeout SEC     Seconds to wait for --dast-url readiness (default: 45)
  -o, --out DIR              Output directory for reports (default: ./sec-audit-reports/<ts>)
      --strict               Fail (exit 1) also on IaC/Hadolint/DAST warnings
  -h, --help                 Show this help message

Examples:
  ./sec-audit.sh ./my-app
  ./sec-audit.sh ./my-app --mode docker --build -i my-app:audit
  ./sec-audit.sh ./my-app -f ./deploy/Dockerfile -c ./deploy/compose.yml --dast-url http://127.0.0.1:8080 --dast-up
EOF
}

log_info()  { printf "${C_CYAN}[INFO]${C_RESET} %s\n" "$*"; }
log_ok()    { printf "${C_GREEN}[PASS]${C_RESET} %s\n" "$*"; }
log_warn()  { printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$*"; }
log_fail()  { printf "${C_RED}[FAIL]${C_RESET} %s\n" "$*"; }
log_skip()  { printf "${C_DIM}[SKIP]${C_RESET} %s\n" "$*"; }

section() {
  printf "\n${C_BOLD}${C_BLUE}==> %s${C_RESET}\n" "$*"
}

record_stage() {
  STAGE_NAMES+=("$1")
  STAGE_STATUSES+=("$2")
  STAGE_NOTES+=("$3")
}

abs_path() {
  local p="$1"
  if [ -d "$p" ]; then
    (cd "$p" && pwd)
  elif [ -e "$p" ]; then
    local dir base
    dir="$(dirname "$p")"
    base="$(basename "$p")"
    printf "%s/%s\n" "$(cd "$dir" && pwd)" "$base"
  else
    printf "%s\n" "$p"
  fi
}

# Convert path for Docker bind mounts (handles Git Bash /c/... paths safely)
docker_mount_path() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -m "$p"
  else
    printf "%s\n" "$p"
  fi
}

have_cmd() {
  command -v "$1" >/dev/null 2>&1
}

have_docker() {
  have_cmd docker && docker info >/dev/null 2>&1
}

# Decide runner for a tool: "local" | "docker" | "none"
pick_runner() {
  local tool="$1"
  case "$MODE" in
    local)
      have_cmd "$tool" && echo "local" || echo "none"
      ;;
    docker)
      have_docker && echo "docker" || echo "none"
      ;;
    auto)
      if have_cmd "$tool"; then
        echo "local"
      elif have_docker; then
        echo "docker"
      else
        echo "none"
      fi
      ;;
  esac
}

cleanup() {
  if [ "$STARTED_COMPOSE" -eq 1 ] && [ -n "$COMPOSE_PATH" ]; then
    log_info "Cleanup: stopping docker compose stack ($COMPOSE_PATH)..."
    docker compose -f "$COMPOSE_PATH" down --remove-orphans >/dev/null 2>&1 || true
  fi
  if [ -n "$STARTED_CONTAINER" ]; then
    log_info "Cleanup: removing temporary container $STARTED_CONTAINER..."
    docker rm -f "$STARTED_CONTAINER" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# --- Parse arguments ---------------------------------------------------------
POSITIONAL_SET=0
while [ $# -gt 0 ]; do
  case "$1" in
    -f|--dockerfile)   DOCKERFILE_PATH="$2"; shift 2 ;;
    -c|--compose)      COMPOSE_PATH="$2"; shift 2 ;;
    -i|--image)        IMAGE_TAG="$2"; shift 2 ;;
    --build)           DO_BUILD=1; shift ;;
    --mode)            MODE="$2"; shift 2 ;;
    --severity)        SEVERITY="$2"; shift 2 ;;
    --include-unfixed) IGNORE_UNFIXED=0; shift ;;
    --skip-db-update)  SKIP_DB_UPDATE=1; shift ;;
    --fast)            FAST_MODE=1; shift ;;
    --skip-dirs)
      IFS=',' read -r -a _extra_dirs <<< "$2"
      for _d in "${_extra_dirs[@]}"; do
        [ -n "$_d" ] && SKIP_DIRS_LIST+=("$_d")
      done
      shift 2
      ;;
    --dast-url)        DAST_URL="$2"; shift 2 ;;
    --dast-up)         DAST_UP=1; shift ;;
    --wait-timeout)    WAIT_TIMEOUT="$2"; shift 2 ;;
    -o|--out)          OUT_DIR="$2"; shift 2 ;;
    --strict)          STRICT=1; shift ;;
    -h|--help)         usage; exit 0 ;;
    -*)
      echo "Unknown option: $1" >&2
      usage
      exit 2
      ;;
    *)
      if [ "$POSITIONAL_SET" -eq 0 ]; then
        TARGET_DIR="$1"
        POSITIONAL_SET=1
      else
        echo "Unexpected positional argument: $1" >&2
        exit 2
      fi
      shift
      ;;
  esac
done

case "$MODE" in
  auto|docker|local) ;;
  *) echo "Invalid --mode '$MODE' (expected: auto | docker | local)" >&2; exit 2 ;;
esac

if [ ! -d "$TARGET_DIR" ]; then
  echo "Target directory does not exist: $TARGET_DIR" >&2
  exit 2
fi

TARGET_ABS="$(abs_path "$TARGET_DIR")"
TARGET_MOUNT="$(docker_mount_path "$TARGET_ABS")"

# Auto-detect Dockerfile and compose file if not explicitly passed
if [ -z "$DOCKERFILE_PATH" ] && [ -f "$TARGET_ABS/Dockerfile" ]; then
  DOCKERFILE_PATH="$TARGET_ABS/Dockerfile"
elif [ -n "$DOCKERFILE_PATH" ]; then
  DOCKERFILE_PATH="$(abs_path "$DOCKERFILE_PATH")"
fi

if [ -z "$COMPOSE_PATH" ]; then
  for cand in "docker-compose.yml" "docker-compose.yaml" "compose.yml" "compose.yaml"; do
    if [ -f "$TARGET_ABS/$cand" ]; then
      COMPOSE_PATH="$TARGET_ABS/$cand"
      break
    fi
  done
elif [ -n "$COMPOSE_PATH" ]; then
  COMPOSE_PATH="$(abs_path "$COMPOSE_PATH")"
fi

TS="$(date +%Y%m%d-%H%M%S)"
if [ -z "$OUT_DIR" ]; then
  OUT_DIR="$PWD/sec-audit-reports/$TS"
fi
mkdir -p "$OUT_DIR"
OUT_ABS="$(abs_path "$OUT_DIR")"
OUT_MOUNT="$(docker_mount_path "$OUT_ABS")"

# Common Trivy flags
TRIVY_COMMON=()
[ "$IGNORE_UNFIXED" -eq 1 ] && TRIVY_COMMON+=(--ignore-unfixed)
[ "$SKIP_DB_UPDATE" -eq 1 ] && TRIVY_COMMON+=(--skip-db-update)

TRIVY_SKIP_ARGS=()
for _sd in "${SKIP_DIRS_LIST[@]}"; do
  TRIVY_SKIP_ARGS+=(--skip-dirs "$_sd")
done

TRIVY_CONFIG_FLAGS=()
[ "$SKIP_DB_UPDATE" -eq 1 ] && TRIVY_CONFIG_FLAGS+=(--skip-check-update)

TRIVY_DOCKER_CACHE=(-v "$TRIVY_CACHE_VOL:/root/.cache")
TRIVY_DOCKER_FS_OPTS=()
[ -d "$TARGET_ABS/.git" ] && TRIVY_DOCKER_FS_OPTS+=(--tmpfs /src/.git)

printf "${C_BOLD}========================================================================${C_RESET}\n"
printf "${C_BOLD}  DEVSECOPS SHIFT-LEFT AUDIT${C_RESET}\n"
printf "  Target     : %s\n" "$TARGET_ABS"
printf "  Mode       : %s (Docker ready: %s | Fast: %s)\n" "$MODE" "$(have_docker && echo yes || echo no)" "$([ "$FAST_MODE" -eq 1 ] && echo yes || echo no)"
printf "  Dockerfile : %s\n" "${DOCKERFILE_PATH:-<not found>}"
printf "  Compose    : %s\n" "${COMPOSE_PATH:-<not found>}"
printf "  Image      : %s\n" "${IMAGE_TAG:-<none>}"
printf "  DAST URL   : %s\n" "${DAST_URL:-<disabled>}"
printf "  Reports    : %s\n" "$OUT_ABS"
printf "${C_BOLD}========================================================================${C_RESET}\n"

# =============================================================================
# STAGE 1: Secret Scanning (gitleaks)
# =============================================================================
section "Stage 1/5: Secret Scanning (gitleaks)"
GL_RUNNER="$(pick_runner gitleaks)"
GL_REPORT="$OUT_ABS/01-gitleaks.txt"
IS_GIT=0
[ -d "$TARGET_ABS/.git" ] && IS_GIT=1

if [ "$GL_RUNNER" = "none" ]; then
  log_skip "gitleaks unavailable (neither local binary nor Docker)"
  record_stage "1. Secrets (gitleaks)" "SKIP" "gitleaks not installed"
else
  GL_RC=0
  GL_SCOPE="dir"
  if [ "$IS_GIT" -eq 1 ] && [ "$FAST_MODE" -eq 1 ]; then
    GL_SCOPE="pre-commit diff"
    if [ "$GL_RUNNER" = "local" ]; then
      log_info "Running local gitleaks git --pre-commit (--fast: uncommitted diff only)..."
      gitleaks git --pre-commit --redact -v "$TARGET_ABS" >"$GL_REPORT" 2>&1 || GL_RC=$?
    else
      log_info "Running gitleaks git --pre-commit in Docker (--fast: uncommitted diff only)..."
      docker run --rm -v "$TARGET_MOUNT:/src:ro" zricethezav/gitleaks:latest \
        git --pre-commit --redact -v /src >"$GL_REPORT" 2>&1 || GL_RC=$?
    fi
  elif [ "$IS_GIT" -eq 1 ]; then
    GL_SCOPE="git"
    if [ "$GL_RUNNER" = "local" ]; then
      log_info "Running local gitleaks detect (git history + working tree)..."
      gitleaks detect --source "$TARGET_ABS" --redact -v >"$GL_REPORT" 2>&1 || GL_RC=$?
    else
      log_info "Running gitleaks in Docker (git history + working tree)..."
      docker run --rm -v "$TARGET_MOUNT:/src:ro" zricethezav/gitleaks:latest \
        detect --source /src --redact -v >"$GL_REPORT" 2>&1 || GL_RC=$?
    fi
  else
    GL_SCOPE="dir"
    if [ "$GL_RUNNER" = "local" ]; then
      log_info "No .git directory — running local gitleaks dir..."
      gitleaks dir --redact -v "$TARGET_ABS" >"$GL_REPORT" 2>&1 || GL_RC=$?
    else
      log_info "No .git directory — running gitleaks dir in Docker..."
      docker run --rm -v "$TARGET_MOUNT:/src:ro" zricethezav/gitleaks:latest \
        dir --redact -v /src >"$GL_REPORT" 2>&1 || GL_RC=$?
    fi
  fi

  if [ "$GL_RC" -eq 0 ]; then
    log_ok "No secrets detected (report: 01-gitleaks.txt)"
    record_stage "1. Secrets (gitleaks)" "PASS" "0 leaks ($GL_SCOPE)"
  else
    log_fail "Secrets detected! See $GL_REPORT"
    grep -E "Finding:|RuleID:|File:|Line:|leaks found" "$GL_REPORT" | head -n 15 || true
    record_stage "1. Secrets (gitleaks)" "FAIL" "Leaks detected (rc=$GL_RC)"
    OVERALL_FAIL=1
  fi
fi

# =============================================================================
# STAGE 2: Dockerfile & docker-compose IaC Analysis (trivy config + hadolint)
# =============================================================================
section "Stage 2/5: Dockerfile & Compose IaC Audit"
IAC_REPORT="$OUT_ABS/02-iac-trivy-config.txt"
HADO_REPORT="$OUT_ABS/02-hadolint.txt"

if [ -z "$DOCKERFILE_PATH" ] && [ -z "$COMPOSE_PATH" ]; then
  log_skip "Neither Dockerfile nor docker-compose file found"
  record_stage "2. IaC (Docker/Compose)" "SKIP" "No Dockerfile or compose file"
else
  IAC_ISSUES=0

  # 2a. Trivy config scan (Dockerfile + compose misconfigurations)
  TRIVY_RUNNER="$(pick_runner trivy)"
  if [ "$TRIVY_RUNNER" = "local" ]; then
    log_info "Running local trivy config on $TARGET_ABS..."
    trivy config "${TRIVY_CONFIG_FLAGS[@]}" "${TRIVY_SKIP_ARGS[@]}" --severity "$SEVERITY" --exit-code 1 "$TARGET_ABS" >"$IAC_REPORT" 2>&1 || IAC_ISSUES=1
  elif [ "$TRIVY_RUNNER" = "docker" ]; then
    log_info "Running trivy config in Docker (cache: $TRIVY_CACHE_VOL)..."
    docker run --rm "${TRIVY_DOCKER_CACHE[@]}" -v "$TARGET_MOUNT:/src:ro" "${TRIVY_DOCKER_FS_OPTS[@]}" aquasec/trivy:latest \
      config "${TRIVY_CONFIG_FLAGS[@]}" "${TRIVY_SKIP_ARGS[@]}" --severity "$SEVERITY" --exit-code 1 /src >"$IAC_REPORT" 2>&1 || IAC_ISSUES=1
  else
    log_skip "trivy unavailable for IaC config scan"
  fi

  # 2b. Hadolint (if Dockerfile exists and hadolint is available or docker mode)
  HADO_RC=0
  if [ -n "$DOCKERFILE_PATH" ] && [ -f "$DOCKERFILE_PATH" ]; then
    HADO_RUNNER="$(pick_runner hadolint)"
    if [ "$HADO_RUNNER" = "local" ]; then
      log_info "Running local hadolint on $DOCKERFILE_PATH..."
      hadolint "$DOCKERFILE_PATH" >"$HADO_REPORT" 2>&1 || HADO_RC=$?
    elif [ "$MODE" = "docker" ] && have_docker; then
      log_info "Running hadolint in Docker on $DOCKERFILE_PATH..."
      docker run --rm -i hadolint/hadolint:latest < "$DOCKERFILE_PATH" >"$HADO_REPORT" 2>&1 || HADO_RC=$?
    fi
  fi

  if [ "$IAC_ISSUES" -eq 0 ] && [ "$HADO_RC" -eq 0 ]; then
    log_ok "No HIGH/CRITICAL IaC misconfigurations found"
    record_stage "2. IaC (Docker/Compose)" "PASS" "Clean ($SEVERITY)"
  else
    if [ "$STRICT" -eq 1 ]; then
      log_fail "IaC/Dockerfile issues detected (strict mode). See $IAC_REPORT"
      record_stage "2. IaC (Docker/Compose)" "FAIL" "Misconfigs found (strict)"
      OVERALL_FAIL=1
    else
      log_warn "IaC/Dockerfile warnings detected. See $IAC_REPORT"
      record_stage "2. IaC (Docker/Compose)" "WARN" "Review 02-iac-trivy-config.txt"
    fi
  fi
fi

# =============================================================================
# STAGE 3: SAST (Bandit / Semgrep) & Dependency SCA (trivy fs)
# =============================================================================
section "Stage 3/5: SAST & Dependency SCA"
SAST_REPORT="$OUT_ABS/03-sast.txt"
SCA_REPORT="$OUT_ABS/03-trivy-fs.txt"

# 3a. SAST: prefer semgrep if installed, else bandit for Python projects, else docker semgrep in docker mode
HAS_PY=0
if find "$TARGET_ABS" -maxdepth 3 -name "*.py" -not -path "*/.git/*" -print -quit 2>/dev/null | grep -q .; then
  HAS_PY=1
fi

SAST_RC=0
SAST_TOOL=""
if [ "$MODE" != "docker" ] && have_cmd semgrep; then
  SAST_TOOL="semgrep (local)"
  log_info "Running local semgrep..."
  semgrep scan --config auto --error "$TARGET_ABS" >"$SAST_REPORT" 2>&1 || SAST_RC=$?
elif [ "$MODE" != "docker" ] && [ "$HAS_PY" -eq 1 ] && have_cmd bandit; then
  SAST_TOOL="bandit (local)"
  log_info "Running local bandit on Python files..."
  bandit -r "$TARGET_ABS" -x "$TARGET_ABS/.git,$TARGET_ABS/wheels,$TARGET_ABS/.venv" -v >"$SAST_REPORT" 2>&1 || SAST_RC=$?
elif [ "$MODE" = "docker" ] && have_docker; then
  SAST_TOOL="semgrep (docker)"
  log_info "Running semgrep in Docker..."
  docker run --rm -v "$TARGET_MOUNT:/src:ro" semgrep/semgrep:latest \
    semgrep scan --config auto --error /src >"$SAST_REPORT" 2>&1 || SAST_RC=$?
fi

if [ -z "$SAST_TOOL" ]; then
  log_skip "No SAST tool matched (install bandit/semgrep or use --mode docker)"
  record_stage "3a. SAST" "SKIP" "Tool not available"
elif [ "$SAST_RC" -eq 0 ]; then
  log_ok "SAST clean via $SAST_TOOL (report: 03-sast.txt)"
  record_stage "3a. SAST ($SAST_TOOL)" "PASS" "0 findings"
else
  log_fail "SAST findings detected via $SAST_TOOL! See $SAST_REPORT"
  grep -E ">> Issue:|Severity:|Location:|Total issues" "$SAST_REPORT" | head -n 15 || true
  record_stage "3a. SAST ($SAST_TOOL)" "FAIL" "Code issues found (rc=$SAST_RC)"
  OVERALL_FAIL=1
fi

# 3b. Dependency SCA (trivy fs)
TRIVY_RUNNER="$(pick_runner trivy)"
TRIVY_FS_SCANNERS="vuln,secret"
[ "$FAST_MODE" -eq 1 ] && TRIVY_FS_SCANNERS="vuln"
if [ "$TRIVY_RUNNER" = "none" ]; then
  log_skip "trivy unavailable for dependency SCA"
  record_stage "3b. SCA (trivy fs)" "SKIP" "trivy not installed"
else
  SCA_RC=0
  if [ "$TRIVY_RUNNER" = "local" ]; then
    log_info "Running local trivy fs --scanners $TRIVY_FS_SCANNERS --severity $SEVERITY..."
    trivy fs "${TRIVY_COMMON[@]}" "${TRIVY_SKIP_ARGS[@]}" --scanners "$TRIVY_FS_SCANNERS" --severity "$SEVERITY" --exit-code 1 \
      "$TARGET_ABS" >"$SCA_REPORT" 2>&1 || SCA_RC=$?
  else
    log_info "Running trivy fs in Docker (scanners: $TRIVY_FS_SCANNERS, cache: $TRIVY_CACHE_VOL)..."
    docker run --rm "${TRIVY_DOCKER_CACHE[@]}" -v "$TARGET_MOUNT:/src:ro" "${TRIVY_DOCKER_FS_OPTS[@]}" aquasec/trivy:latest \
      fs "${TRIVY_COMMON[@]}" "${TRIVY_SKIP_ARGS[@]}" --scanners "$TRIVY_FS_SCANNERS" --severity "$SEVERITY" --exit-code 1 \
      /src >"$SCA_REPORT" 2>&1 || SCA_RC=$?
  fi

  if [ "$SCA_RC" -eq 0 ]; then
    log_ok "No $SEVERITY dependency vulnerabilities or secrets in filesystem"
    record_stage "3b. SCA (trivy fs)" "PASS" "0 $SEVERITY findings"
  else
    log_fail "trivy fs found $SEVERITY issues! See $SCA_REPORT"
    record_stage "3b. SCA (trivy fs)" "FAIL" "Findings detected (rc=$SCA_RC)"
    OVERALL_FAIL=1
  fi
fi

# =============================================================================
# STAGE 4: Container Image Build & Scan (trivy image)
# =============================================================================
section "Stage 4/5: Container Image Scan (trivy image)"
IMG_REPORT="$OUT_ABS/04-trivy-image.txt"

if [ "$DO_BUILD" -eq 1 ]; then
  if [ -z "$DOCKERFILE_PATH" ] || [ ! -f "$DOCKERFILE_PATH" ]; then
    log_fail "--build requested, but Dockerfile not found"
    record_stage "4. Image (trivy)" "FAIL" "Dockerfile missing"
    OVERALL_FAIL=1
  elif ! have_docker; then
    log_fail "--build requested, but Docker daemon is not reachable"
    record_stage "4. Image (trivy)" "FAIL" "Docker unavailable"
    OVERALL_FAIL=1
  else
    [ -z "$IMAGE_TAG" ] && IMAGE_TAG="sec-audit-$(basename "$TARGET_ABS" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9._-'):audit"
    log_info "Building Docker image $IMAGE_TAG from $DOCKERFILE_PATH..."
    if ! docker build -f "$DOCKERFILE_PATH" -t "$IMAGE_TAG" "$TARGET_ABS" >"$OUT_ABS/04-docker-build.log" 2>&1; then
      log_fail "docker build failed! See $OUT_ABS/04-docker-build.log"
      record_stage "4. Image (trivy)" "FAIL" "docker build failed"
      OVERALL_FAIL=1
      IMAGE_TAG=""
    else
      log_ok "Image built: $IMAGE_TAG"
    fi
  fi
fi

if [ -z "$IMAGE_TAG" ]; then
  if [ "$DO_BUILD" -eq 0 ]; then
    log_skip "No --image or --build specified; skipping container image scan"
    record_stage "4. Image (trivy)" "SKIP" "Pass -i <image> or --build"
  fi
else
  TRIVY_RUNNER="$(pick_runner trivy)"
  if [ "$TRIVY_RUNNER" = "none" ]; then
    log_skip "trivy unavailable for image scan"
    record_stage "4. Image (trivy)" "SKIP" "trivy not installed"
  else
    IMG_RC=0
    if [ "$TRIVY_RUNNER" = "local" ]; then
      log_info "Scanning image $IMAGE_TAG with local trivy ($SEVERITY)..."
      trivy image "${TRIVY_COMMON[@]}" --scanners vuln,secret --severity "$SEVERITY" --exit-code 1 \
        "$IMAGE_TAG" >"$IMG_REPORT" 2>&1 || IMG_RC=$?
    else
      log_info "Scanning image $IMAGE_TAG with trivy in Docker (cache: $TRIVY_CACHE_VOL)..."
      docker run --rm "${TRIVY_DOCKER_CACHE[@]}" -v /var/run/docker.sock:/var/run/docker.sock aquasec/trivy:latest \
        image "${TRIVY_COMMON[@]}" --scanners vuln,secret --severity "$SEVERITY" --exit-code 1 \
        "$IMAGE_TAG" >"$IMG_REPORT" 2>&1 || IMG_RC=$?
    fi

    if [ "$IMG_RC" -eq 0 ]; then
      log_ok "Image $IMAGE_TAG clean for $SEVERITY (report: 04-trivy-image.txt)"
      record_stage "4. Image ($IMAGE_TAG)" "PASS" "0 $SEVERITY findings"
    else
      log_fail "Image $IMAGE_TAG has $SEVERITY CVEs or secrets! See $IMG_REPORT"
      grep -E "Total:|Secrets" "$IMG_REPORT" | head -n 10 || true
      record_stage "4. Image ($IMAGE_TAG)" "FAIL" "Findings detected (rc=$IMG_RC)"
      OVERALL_FAIL=1
    fi
  fi
fi

# =============================================================================
# STAGE 5: Dynamic Analysis — OWASP ZAP Baseline (optional)
# =============================================================================
section "Stage 5/5: Dynamic Analysis (OWASP ZAP Baseline)"
ZAP_CONSOLE="$OUT_ABS/05-zap-console.txt"

if [ -z "$DAST_URL" ]; then
  log_skip "DAST disabled (pass --dast-url http://127.0.0.1:<port> to enable)"
  record_stage "5. DAST (OWASP ZAP)" "SKIP" "No --dast-url provided"
elif ! have_docker; then
  log_skip "Docker required to run OWASP ZAP container"
  record_stage "5. DAST (OWASP ZAP)" "SKIP" "Docker unavailable"
else
  # Optionally bring up compose stack
  if [ "$DAST_UP" -eq 1 ]; then
    if [ -n "$COMPOSE_PATH" ] && [ -f "$COMPOSE_PATH" ]; then
      log_info "Starting docker compose stack: $COMPOSE_PATH..."
      docker compose -f "$COMPOSE_PATH" up -d --build >"$OUT_ABS/05-compose-up.log" 2>&1
      STARTED_COMPOSE=1
    else
      log_fail "--dast-up requested, but no docker-compose file found (use -c PATH)"
      record_stage "5. DAST (OWASP ZAP)" "FAIL" "Compose file missing"
      OVERALL_FAIL=1
    fi
  fi

  # Wait until target URL responds
  READY=0
  if [ "$OVERALL_FAIL" -eq 0 ] || [ "$DAST_UP" -eq 0 ]; then
    log_info "Waiting up to ${WAIT_TIMEOUT}s for $DAST_URL ..."
    for ((sec=1; sec<=WAIT_TIMEOUT; sec++)); do
      if curl -fsS --max-time 2 "$DAST_URL" >/dev/null 2>&1; then
        READY=1
        break
      fi
      sleep 1
    done
  fi

  if [ "$READY" -eq 0 ]; then
    log_fail "Target $DAST_URL did not become reachable within ${WAIT_TIMEOUT}s"
    record_stage "5. DAST (OWASP ZAP)" "FAIL" "Target unreachable"
    OVERALL_FAIL=1
  else
    log_info "Target is up! Running OWASP ZAP baseline against $DAST_URL ..."
    ZAP_TARGET="$DAST_URL"
    ZAP_NET_ARGS=(--network host)
    # On Docker Desktop (macOS/Windows), --network host does not share host loopback
    case "$(uname -s)" in
      MINGW*|MSYS*|CYGWIN*|Darwin)
        ZAP_NET_ARGS=()
        ZAP_TARGET="${ZAP_TARGET//127.0.0.1/host.docker.internal}"
        ZAP_TARGET="${ZAP_TARGET//localhost/host.docker.internal}"
        ;;
    esac

    ZAP_RC=0
    docker run --rm "${ZAP_NET_ARGS[@]}" -v "$OUT_MOUNT:/zap/wrk:rw" \
      ghcr.io/zaproxy/zaproxy:stable \
      zap-baseline.py -t "$ZAP_TARGET" -r 05-zap-report.html -J 05-zap-report.json \
      >"$ZAP_CONSOLE" 2>&1 || ZAP_RC=$?

    ZAP_SUMMARY="$(grep -E '^FAIL-NEW:' "$ZAP_CONSOLE" | tail -n 1 || echo "rc=$ZAP_RC")"
    if [ "$ZAP_RC" -eq 0 ]; then
      log_ok "OWASP ZAP passed with 0 warnings ($ZAP_SUMMARY)"
      record_stage "5. DAST (OWASP ZAP)" "PASS" "$ZAP_SUMMARY"
    elif [ "$ZAP_RC" -eq 2 ] && [ "$STRICT" -eq 0 ]; then
      log_warn "OWASP ZAP finished with warnings ($ZAP_SUMMARY). See 05-zap-report.html"
      record_stage "5. DAST (OWASP ZAP)" "WARN" "$ZAP_SUMMARY"
    else
      log_fail "OWASP ZAP reported failures ($ZAP_SUMMARY). See 05-zap-report.html"
      record_stage "5. DAST (OWASP ZAP)" "FAIL" "$ZAP_SUMMARY"
      OVERALL_FAIL=1
    fi
  fi
fi

# =============================================================================
# SUMMARY TABLE & MARKDOWN REPORT
# =============================================================================
SUMMARY_MD="$OUT_ABS/summary.md"
{
  echo "# DevSecOps Audit Summary"
  echo ""
  echo "- **Target:** \`$TARGET_ABS\`"
  echo "- **Timestamp:** \`$TS\`"
  echo "- **Mode:** \`$MODE\` | **Severity:** \`$SEVERITY\`"
  echo ""
  echo "| Stage | Status | Details |"
  echo "|---|---|---|"
  for i in "${!STAGE_NAMES[@]}"; do
    printf "| %s | **%s** | %s |\n" "${STAGE_NAMES[$i]}" "${STAGE_STATUSES[$i]}" "${STAGE_NOTES[$i]}"
  done
} > "$SUMMARY_MD"

printf "\n${C_BOLD}========================================================================${C_RESET}\n"
printf "${C_BOLD}  AUDIT SUMMARY${C_RESET}\n"
printf "${C_BOLD}========================================================================${C_RESET}\n"
printf "  %-28s %-8s %s\n" "STAGE" "STATUS" "DETAILS"
printf "  %-28s %-8s %s\n" "----------------------------" "--------" "------------------------------"
for i in "${!STAGE_NAMES[@]}"; do
  st="${STAGE_STATUSES[$i]}"
  col="$C_DIM"
  case "$st" in
    PASS) col="$C_GREEN" ;;
    WARN) col="$C_YELLOW" ;;
    FAIL) col="$C_RED" ;;
  esac
  printf "  %-28s ${col}%-8s${C_RESET} %s\n" "${STAGE_NAMES[$i]}" "$st" "${STAGE_NOTES[$i]}"
done
printf "  Summary saved to: %s\n" "$SUMMARY_MD"
printf "  Duration        : %ss\n" "$(( $(date +%s) - START_EPOCH ))"
printf "${C_BOLD}========================================================================${C_RESET}\n"

if [ "$OVERALL_FAIL" -eq 0 ]; then
  printf "${C_GREEN}${C_BOLD}  OVERALL RESULT: PASS${C_RESET}\n"
  exit 0
else
  printf "${C_RED}${C_BOLD}  OVERALL RESULT: FAIL${C_RESET}\n"
  exit 1
fi

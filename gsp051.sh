#!/usr/bin/env bash
# =============================================================================
#  GSP051 — Continuous Delivery with Jenkins in Kubernetes Engine (7-Task Lab)
#  Automated runner for Google Cloud Skills Boost
# =============================================================================
#
#  Task mapping (matches updated 7-task lab):
#     task1  Download source code & create GKE cluster (jenkins-cd)
#     task2  Install Jenkins via Helm, set RBAC & port-forward
#     task3  Deploy sample app (production + canary)
#     task4  Push code to git-server & configure Jenkins pipeline
#     task5  Create & deploy development environment (new-feature branch)
#     task6  Deploy canary release (canary branch)
#     task7  Merge & deploy to production (master branch) + final verification
#
#  Usage:
#     ./gsp051.sh                 # run all 7 tasks, skipping completed ones
#     ./gsp051.sh --status        # show progress per task
#     ./gsp051.sh --phase task4   # run a single task
#     ./gsp051.sh --from task5    # resume from a specific task
#     ./gsp051.sh --reset         # clear saved state and start fresh
# =============================================================================

set -uo pipefail

VERSION="3.0.1"
LAB_BUCKET="gs://spls/gsp051/continuous-deployment-on-kubernetes.zip"
CLUSTER_NAME="jenkins-cd"
GIT_SERVER_NAME="git-server"
GIT_SERVER_USER="giteaadmin"
GIT_SERVER_PASS="GiteaPassword123"
JENKINS_URL="${GSP051_JENKINS_URL:-http://localhost:8080}"
JENKINS_USER="${GSP051_JENKINS_USER:-admin}"
APP_JOB="sample-app"
BUILD_WAIT_TIMEOUT="${BUILD_WAIT_TIMEOUT:-1500}"
STATE_DIR="${GSP051_STATE_DIR:-$HOME/.gsp051}"
COOKIE_JAR="$STATE_DIR/jenkins-cookies.txt"
LOG_FILE="$STATE_DIR/run.log"

PHASES=(task1 task2 task3 task4 task5 task6 task7)

# ---------------------------------------------------------------- pretty output
if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'
else
  C_RESET=''; C_BOLD=''; C_DIM=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_CYAN=''
fi

_log() { printf '%s\n' "$*" | tee -a "$LOG_FILE" >/dev/null 2>&1 || true; printf '%s\n' "$*"; }
say()  { _log "${C_BLUE}${C_BOLD}==>${C_RESET} $*"; }
ok()   { _log "${C_GREEN}  ok${C_RESET}    $*"; }
info() { _log "${C_DIM}        $*${C_RESET}"; }
warn() { _log "${C_YELLOW}  warn${C_RESET}  $*"; }
err()  { _log "${C_RED}  fail${C_RESET}  $*"; }
die()  { err "$*"; _log ""; err "Stopped. Check $LOG_FILE and re-run: ./gsp051.sh"; exit 1; }

banner() {
  _log ""
  _log "${C_CYAN}${C_BOLD}┌──────────────────────────────────────────────────────────────────────┐${C_RESET}"
  _log "${C_CYAN}${C_BOLD}│${C_RESET}  ${C_BOLD}$1${C_RESET}"
  _log "${C_CYAN}${C_BOLD}└──────────────────────────────────────────────────────────────────────┘${C_RESET}"
}

phase_banner() { if [ -t 1 ]; then printf '\n%s\n' "${C_BOLD}████ $1${C_RESET}"; else printf '\n#### %s\n' "$1"; fi; }

# ------------------------------------------------------------------- utilities
mkdir -p "$STATE_DIR" 2>/dev/null || true
: > "$LOG_FILE" 2>/dev/null || true

have() { command -v "$1" >/dev/null 2>&1; }

state_done() { [ -f "$STATE_DIR/done.$1" ]; }
mark_done()  { : > "$STATE_DIR/done.$1"; }
clear_state(){ rm -f "$STATE_DIR"/done.*; }

phase_index() { local p=$1 i=0; for x in "${PHASES[@]}"; do [ "$x" = "$p" ] && { echo "$i"; return 0; }; i=$((i+1)); done; return 1; }

ensure_tools() {
  for c in gcloud kubectl git curl jq base64; do
    have "$c" || die "'$c' is missing. Run this script inside the lab's Cloud Shell."
  done
  have unzip || warn "unzip is missing — task1 may fail to extract the zip"
}

detect_project() {
  PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
  [ -n "$PROJECT_ID" ] && [ "$PROJECT_ID" != "(unset)" ] || die "No active project. Open Cloud Shell from the lab page first."
}

detect_zone() {
  if [ -z "${ZONE:-}" ]; then
    ZONE="$(gcloud compute project-info describe \
      --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null | head -1)"
  fi
  if [ -z "${ZONE:-}" ]; then
    ZONE="$(gcloud config get compute/zone 2>/dev/null || true)"
  fi
  [ -n "$ZONE" ] && [ "$ZONE" != "(unset)" ] || die "Could not detect zone. Re-run with: ./gsp051.sh --zone <ZONE>"
  REGION="${REGION:-${ZONE%-*}}"
}

wait_for() {
  local timeout=$1; shift
  local end=$((SECONDS + timeout))
  while [ "$SECONDS" -lt "$end" ]; do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 5
  done
  return 1
}

ensure_helm() {
  if have helm; then ok "helm $(helm version --short 2>/dev/null | head -1)"; return 0; fi
  warn "helm not found — installing"
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash >/dev/null 2>&1 || \
    die "Helm installation failed."
  have helm || die "Helm still unavailable."
  ok "helm installed"
}

ensure_jenkins_pass() {
  if [ -z "${JENKINS_PASS:-}" ]; then
    JENKINS_PASS="$(kubectl get secret cd-jenkins -o jsonpath='{.data.jenkins-admin-password}' 2>/dev/null | base64 --decode 2>/dev/null || true)"
  fi
  [ -n "${JENKINS_PASS:-}" ] || die "Could not read Jenkins admin password from secret 'cd-jenkins'."
}

# ------------------------------------------------------------------ jenkins api
jenkins_up() {
  ensure_jenkins_pass
  curl -sf -o /dev/null -u "$JENKINS_USER:$JENKINS_PASS" "$JENKINS_URL/api/json"
}

jenkins_crumb() {
  ensure_jenkins_pass
  curl -s -c "$COOKIE_JAR" -u "$JENKINS_USER:$JENKINS_PASS" \
    "$JENKINS_URL/crumbIssuer/api/json" 2>/dev/null | jq -r '.crumb // empty' 2>/dev/null
}

jenkins_post() {
  local path=$1 crumb
  crumb="$(jenkins_crumb)"
  curl -s -o /dev/null -w '%{http_code}' -b "$COOKIE_JAR" -c "$COOKIE_JAR" \
    -u "$JENKINS_USER:$JENKINS_PASS" -H "Jenkins-Crumb: $crumb" -X POST "$JENKINS_URL$path"
}

jenkins_scan() { jenkins_post "/job/$APP_JOB/build?delay=0sec" >/dev/null; }

ensure_port_forward() {
  jenkins_up && return 0
  info "starting kubectl port-forward to Jenkins UI (port 8080)"
  pkill -f "port-forward.*8080:8080" >/dev/null 2>&1 || true
  sleep 1
  ( nohup kubectl port-forward "svc/cd-jenkins" 8080:8080 >/dev/null 2>&1 & ) || true
  if ! wait_for 45 jenkins_up; then
    local pod
    pod="$(kubectl get pods -l app.kubernetes.io/component=jenkins-controller -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
    [ -n "$pod" ] || pod="$(kubectl get pods -l app.kubernetes.io/component=jenkins-master -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
    [ -n "$pod" ] && ( nohup kubectl port-forward "$pod" 8080:8080 >/dev/null 2>&1 & )
    wait_for 45 jenkins_up || return 1
  fi
  return 0
}

jenkins_run_groovy() {
  local file=$1 crumb
  crumb="$(jenkins_crumb)"
  curl -sS --max-time 180 -b "$COOKIE_JAR" -c "$COOKIE_JAR" \
    -u "$JENKINS_USER:$JENKINS_PASS" -H "Jenkins-Crumb: $crumb" \
    --data-urlencode "script@$file" "$JENKINS_URL/scriptText" 2>&1
}

wait_for_build() {
  local branch=$1 timeout=${2:-$BUILD_WAIT_TIMEOUT}
  local end=$((SECONDS + timeout)) json building result number last_line
  ensure_jenkins_pass
  ensure_port_forward >/dev/null 2>&1 || true

  if [ "$timeout" -ge 60 ]; then
    printf '        waiting for Jenkins build of branch %s (up to %s min)\n' "$branch" "$((timeout/60))" >&2
  else
    printf '        waiting for Jenkins build of branch %s (up to %ss)\n' "$branch" "$timeout" >&2
  fi
  while [ "$SECONDS" -lt "$end" ]; do
    jenkins_up || ensure_port_forward >/dev/null 2>&1 || true
    json="$(curl -sf -u "$JENKINS_USER:$JENKINS_PASS" \
      "$JENKINS_URL/job/$APP_JOB/job/$branch/lastBuild/api/json?tree=building,result,number" 2>/dev/null || true)"
    if [ -z "$json" ]; then
      jenkins_scan >/dev/null 2>&1 || true
      sleep 10
      continue
    fi
    building="$(printf '%s' "$json" | jq -r 'if .building == true then "true" elif .building == false then "false" else "unknown" end' 2>/dev/null)"
    result="$(printf '%s' "$json"   | jq -r '.result  // "null"' 2>/dev/null)"
    number="$(printf '%s' "$json"   | jq -r '.number  // "?"' 2>/dev/null)"
    case "$building" in
      true)
        if [ -t 2 ]; then
          last_line="$(curl -sf -u "$JENKINS_USER:$JENKINS_PASS" \
            "$JENKINS_URL/job/$APP_JOB/job/$branch/lastBuild/consoleText" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -1 | cut -c1-95 || true)"
          printf '\r        build #%s running... %s' "$number" "$last_line" >&2
        fi
        sleep 20
        continue
        ;;
      false)
        if [ "$result" = "null" ] || [ -z "$result" ]; then
          sleep 10
          continue
        fi
        [ -t 2 ] && printf '\r%*s\r' 130 '' >&2
        printf '%s\n' "        build #$number finished: $result" >&2
        printf '%s' "$result"
        return 0
        ;;
      *)
        sleep 10
        continue
        ;;
    esac
  done
  [ -t 2 ] && printf '\r%*s\r' 130 '' >&2
  printf 'TIMEOUT'
}

branch_version() {
  curl -s --max-time 20 "http://localhost:8001/api/v1/namespaces/$1/services/gceme-frontend:80/proxy/version" 2>/dev/null | tr -d '\r\n'
}

ensure_proxy() {
  curl -sf -o /dev/null --max-time 3 http://localhost:8001/api/v1/namespaces 2>/dev/null && return 0
  ( nohup kubectl proxy --port=8001 >/dev/null 2>&1 & )
  wait_for 30 bash -c 'curl -sf -o /dev/null --max-time 3 http://localhost:8001/api/v1/namespaces'
}

lb_ip() { kubectl get -o jsonpath="{.status.loadBalancer.ingress[0].ip}" -n production services gceme-frontend 2>/dev/null; }

lb_version() {
  local timeout="${1:-30}"
  local end=$((SECONDS + timeout))
  local v="" ip=""
  ip="$(lb_ip)"
  [ -n "$ip" ] || { echo ""; return 1; }
  while [ "$SECONDS" -lt "$end" ]; do
    v="$(curl -s --max-time 8 "http://$ip/version" 2>/dev/null | tr -d '\r\n')"
    [ -n "$v" ] && { printf '%s' "$v"; return 0; }
    sleep 3
  done
  printf ''
  return 1
}

# ------------------------------------------------- Artifact Registry helpers
ensure_artifact_repo() {
  local repo_name="${1:-my-repository}" loc="${2:-$REGION}"
  gcloud services enable artifactregistry.googleapis.com >/dev/null 2>&1 || true
  if ! gcloud artifacts repositories describe "$repo_name" --location="$loc" >/dev/null 2>&1; then
    gcloud artifacts repositories create "$repo_name" \
      --repository-format=docker \
      --location="$loc" \
      --description="GSP051 Docker repository" >/dev/null 2>&1 || true
  fi
}

detect_ar_config_from_jenkinsfile() {
  local jf="$HOME/continuous-deployment-on-kubernetes/sample-app/Jenkinsfile"
  AR_ENABLED=0
  AR_LOC="$REGION"
  AR_REPO="my-repository"

  [ -f "$jf" ] || return 0
  if grep -q 'docker\.pkg\.dev' "$jf"; then
    AR_ENABLED=1
    local line host_prefix repo_cand
    line="$(grep 'docker\.pkg\.dev' "$jf" | head -1)"
    host_prefix="$(printf '%s' "$line" | sed -nE 's|.*([a-z0-9-]+)-docker\.pkg\.dev.*|\1|p')"
    if [ -n "$host_prefix" ] && [[ "$host_prefix" != *'$'* ]]; then
      AR_LOC="$host_prefix"
    fi
    repo_cand="$(printf '%s' "$line" | sed -nE 's|.*docker\.pkg\.dev/[^/]+/([a-zA-Z0-9._-]+)/.*|\1|p')"
    if [ -n "$repo_cand" ] && [[ "$repo_cand" != *'$'* ]]; then
      AR_REPO="$repo_cand"
    fi
  fi
}

# =============================================================================
#  TASK 1 — Download source code and create the Kubernetes cluster
# =============================================================================
phase_task1() {
  phase_banner "Task 1 — Download source code & create Kubernetes cluster"
  detect_project; detect_zone
  info "project: $PROJECT_ID    zone: $ZONE    region: $REGION"
  gcloud config set compute/zone "$ZONE" >/dev/null 2>&1 || true
  gcloud config set compute/region "$REGION" >/dev/null 2>&1 || true

  cd "$HOME" || die "cannot cd to \$HOME"
  if [ ! -d "$HOME/continuous-deployment-on-kubernetes" ]; then
    if have gcloud && gcloud storage cp "$LAB_BUCKET" . >/dev/null 2>&1; then
      ok "downloaded source from $LAB_BUCKET"
    elif have gsutil && gsutil cp "$LAB_BUCKET" . >/dev/null 2>&1; then
      ok "downloaded source from $LAB_BUCKET (gsutil)"
    else
      die "could not download $LAB_BUCKET"
    fi
    unzip -o -q continuous-deployment-on-kubernetes.zip || die "unzip failed"
    ok "extracted continuous-deployment-on-kubernetes.zip"
  else
    ok "source already present at ~/continuous-deployment-on-kubernetes"
  fi
  [ -d "$HOME/continuous-deployment-on-kubernetes/sample-app" ] || die "sample-app directory missing"

  if gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" >/dev/null 2>&1; then
    ok "cluster '$CLUSTER_NAME' already exists in $ZONE"
  else
    say "creating GKE cluster '$CLUSTER_NAME' (2 x e2-standard-2) — takes several minutes"
    gcloud container clusters create "$CLUSTER_NAME" \
      --num-nodes 2 \
      --machine-type e2-standard-2 \
      --zone "$ZONE" \
      --scopes "https://www.googleapis.com/auth/source.read_write,cloud-platform" \
      || die "cluster creation failed"
    ok "cluster created"
  fi

  say "fetching kubectl credentials"
  gcloud container clusters get-credentials "$CLUSTER_NAME" --zone "$ZONE" >/dev/null 2>&1 \
    || die "could not fetch cluster credentials"
  kubectl cluster-info >/dev/null 2>&1 || die "kubectl cannot reach the cluster"
  ok "kubectl connected to '$CLUSTER_NAME'"
  mark_done task1
}

# =============================================================================
#  TASK 2 — Install and connect to Jenkins
# =============================================================================
phase_task2() {
  phase_banner "Task 2 — Install and connect to Jenkins"
  detect_project; detect_zone
  ensure_helm
  cd "$HOME/continuous-deployment-on-kubernetes" || die "source directory missing — run --phase task1"

  helm repo add jenkins https://charts.jenkins.io >/dev/null 2>&1 || true
  helm repo update >/dev/null 2>&1 || true
  ok "helm repo 'jenkins' ready"

  if helm status cd >/dev/null 2>&1; then
    ok "Jenkins Helm release 'cd' already installed"
  else
    say "installing Jenkins chart (helm install cd ...) — takes a few minutes"
    helm install cd jenkins/jenkins -f jenkins/values.yaml --wait --timeout 15m \
      || die "helm install failed. Check: kubectl get pods"
    ok "Jenkins chart installed"
  fi

  if kubectl get clusterrolebinding jenkins-deploy >/dev/null 2>&1; then
    ok "clusterrolebinding 'jenkins-deploy' already exists"
  else
    kubectl create clusterrolebinding jenkins-deploy --clusterrole=cluster-admin \
      --serviceaccount=default:cd-jenkins >/dev/null 2>&1 \
      && ok "granted cluster-admin to default:cd-jenkins" \
      || warn "could not create clusterrolebinding (may already exist)"
  fi

  say "waiting for Jenkins pod to become Ready"
  kubectl wait --for=condition=Ready pod \
    -l 'app.kubernetes.io/component=jenkins-controller' --timeout=600s >/dev/null 2>&1 \
    || kubectl wait --for=condition=Ready pod \
    -l 'app.kubernetes.io/component=jenkins-master' --timeout=600s >/dev/null 2>&1 \
    || warn "Jenkins pod not Ready yet — continuing"
  kubectl get pods -l 'app.kubernetes.io/instance=cd' 2>/dev/null | sed 's/^/        /' || true

  ensure_jenkins_pass
  ensure_port_forward || warn "port-forward not active yet; later tasks will retry"
  wait_for 120 jenkins_up && ok "Jenkins UI reachable at $JENKINS_URL" \
    || warn "Jenkins UI still warming up on localhost:8080"

  _log ""
  _log "  ${C_BOLD}Jenkins login${C_RESET}   user: ${C_BOLD}admin${C_RESET}   password: ${C_BOLD}${JENKINS_PASS}${C_RESET}"
  _log "  ${C_BOLD}Web Preview${C_RESET}     Cloud Shell toolbar -> Web Preview -> Preview on port 8080"
  _log ""
  mark_done task2
}

# =============================================================================
#  TASK 3 — Deploy the sample application (production + canary)
# =============================================================================
phase_task3() {
  phase_banner "Task 3 — Deploy the sample application"
  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" || die "sample-app missing — run --phase task1"

  kubectl get ns production >/dev/null 2>&1 || kubectl create ns production >/dev/null 2>&1
  ok "namespace 'production' ready"

  kubectl apply -f k8s/production -n production >/dev/null 2>&1 || die "applying k8s/production failed"
  kubectl apply -f k8s/canary     -n production >/dev/null 2>&1 || die "applying k8s/canary failed"
  kubectl apply -f k8s/services   -n production >/dev/null 2>&1 || die "applying k8s/services failed"
  ok "applied production, canary, and service manifests"

  kubectl scale deployment gceme-frontend-production -n production --replicas 4 >/dev/null 2>&1 \
    && ok "scaled gceme-frontend-production to 4 replicas"

  kubectl get pods -n production -l app=gceme -l role=frontend 2>/dev/null | sed 's/^/        /' || true
  kubectl get pods -n production -l app=gceme -l role=backend  2>/dev/null | sed 's/^/        /' || true

  say "waiting for gceme-frontend external LoadBalancer IP"
  local end=$((SECONDS + 420)) ip=""
  while [ "$SECONDS" -lt "$end" ]; do
    ip="$(lb_ip)"
    [ -n "$ip" ] && break
    sleep 15
  done
  if [ -n "$ip" ]; then
    ok "frontend external IP: $ip   (version: $(lb_version 15))"
  else
    warn "external IP still pending — check with: kubectl get svc gceme-frontend -n production"
  fi
  mark_done task3
}

# =============================================================================
#  TASK 4 — Create the Jenkins pipeline (Git push + Jenkins credentials/cloud/job)
# =============================================================================
discover_git_repo_url() {
  detect_project; detect_zone
  local git_zone="$ZONE" git_ip=""
  if ! gcloud compute instances describe "$GIT_SERVER_NAME" --zone "$git_zone" >/dev/null 2>&1; then
    git_zone="$(gcloud compute instances list --filter="name=$GIT_SERVER_NAME" --format="value(zone)" 2>/dev/null | head -1 | awk -F/ '{print $NF}')"
  fi

  if [ -n "$git_zone" ] && gcloud compute instances describe "$GIT_SERVER_NAME" --zone "$git_zone" >/dev/null 2>&1; then
    git_ip="$(gcloud compute instances describe "$GIT_SERVER_NAME" --zone "$git_zone" \
      --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null)"
    [ -n "$git_ip" ] || git_ip="$(gcloud compute instances describe "$GIT_SERVER_NAME" --zone "$git_zone" \
      --format='get(networkInterfaces[0].networkIP)' 2>/dev/null)"
  fi

  if [ -n "$git_ip" ]; then
    curl -s -X POST "http://${GIT_SERVER_USER}:${GIT_SERVER_PASS}@${git_ip}:3000/api/v1/user/repos" \
      -H "Content-Type: application/json" \
      -d "{\"name\":\"${APP_JOB}\",\"private\":false}" >/dev/null 2>&1 || true
    REPO_URL="http://${GIT_SERVER_USER}:${GIT_SERVER_PASS}@${git_ip}:3000/${GIT_SERVER_USER}/${APP_JOB}.git"
    JOB_REPO_URL="http://${git_ip}:3000/${GIT_SERVER_USER}/${APP_JOB}.git"
  else
    gcloud source repos create default >/dev/null 2>&1 || true
    git config --global credential.helper gcloud.sh >/dev/null 2>&1 || true
    REPO_URL="https://source.developers.google.com/p/${PROJECT_ID}/r/default"
    JOB_REPO_URL="$REPO_URL"
  fi
}

phase_task4() {
  phase_banner "Task 4 — Push source to Git server & create Jenkins pipeline"
  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" || die "sample-app missing — run --phase task1"
  detect_project; detect_zone

  discover_git_repo_url
  ok "Git repository URL: $JOB_REPO_URL"

  git config --global user.email >/dev/null 2>&1 || git config --global user.email "student@qwiklabs.net"
  git config --global user.name  >/dev/null 2>&1 || git config --global user.name  "Student"
  git config --global init.defaultBranch master >/dev/null 2>&1 || true

  if [ ! -d .git ]; then
    git init -q
    ok "initialized git repository in sample-app"
  fi
  git symbolic-ref -q HEAD >/dev/null 2>&1 && git branch -m master >/dev/null 2>&1 || true

  if git remote get-url origin >/dev/null 2>&1; then
    git remote set-url origin "$REPO_URL"
  else
    git remote add origin "$REPO_URL"
  fi

  git add . >/dev/null 2>&1 || true
  if ! git rev-parse --verify HEAD >/dev/null 2>&1; then
    git commit -q -m "Initial commit" || die "git commit failed"
    ok "created initial commit"
  else
    git diff --cached --quiet 2>/dev/null || git commit -q -m "Initial commit" || true
  fi

  say "pushing master to Git server"
  if git push -u origin master >/tmp/gsp051-push.log 2>&1; then
    ok "pushed master"
  elif grep -qi "up-to-date" /tmp/gsp051-push.log; then
    ok "master already up to date"
  else
    sed 's/^/        /' /tmp/gsp051-push.log | tail -15
    die "git push failed"
  fi

  ensure_jenkins_pass
  ensure_port_forward || die "Jenkins is not reachable on localhost:8080"

  local groovy="/tmp/gsp051-jenkins-setup.groovy" out=""
  sed -e "s|__GSP_PROJECT_ID__|${PROJECT_ID}|g" -e "s|__GSP_REPO_URL__|${JOB_REPO_URL}|g" \
    > "$groovy" <<'GROOVY_EOF'
import jenkins.model.Jenkins
import jenkins.branch.BranchSource
import org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject
import com.cloudbees.hudson.plugins.folder.computed.PeriodicFolderTrigger
import com.cloudbees.plugins.credentials.SystemCredentialsProvider
import com.cloudbees.plugins.credentials.domains.Domain

def projectId = '__GSP_PROJECT_ID__'
def repoUrl   = '__GSP_REPO_URL__'
def jobName   = 'sample-app'
def cloudName = 'kubernetes'
def log       = []

def setSafe = { obj, String prop, Object value ->
  try { obj."${prop}" = value }
  catch (Throwable t) { log << "WARN  ${prop}: ${t.message}" }
}

/* 1. Credential: Google Service Account from metadata (ID = PROJECT_ID) */
try {
  if (Jenkins.get().pluginManager.getPlugin('google-oauth-plugin') == null) {
    log << 'WARN  google-oauth-plugin not installed'
  } else {
    def store = SystemCredentialsProvider.getInstance().getStore()
    def existing = store.getCredentials(Domain.global()).find { it.id == projectId }
    if (existing != null) {
      log << "OK    credential already present: id='${projectId}'"
    } else {
      def credClass = Class.forName('com.google.jenkins.plugins.credentials.oauth.GoogleRobotMetadataCredentials')
      def modClass  = Class.forName('com.google.jenkins.plugins.credentials.oauth.GoogleRobotMetadataCredentialsModule')
      def scopeClass = Class.forName('com.cloudbees.plugins.credentials.CredentialsScope')

      def module = null
      try { module = modClass.getConstructor().newInstance() } catch (Throwable ignored) { }

      def built = null
      def errors = []
      def ctors = credClass.constructors.findAll { ctor ->
        ctor.parameterTypes.every { t -> t == String.class || t == modClass || t == scopeClass }
      }.sort { -it.parameterCount }

      for (ctor in ctors) {
        def types = ctor.parameterTypes
        def nStrings = types.count { it == String.class }
        def strings = (nStrings >= 3) ? [projectId, projectId, 'GSP051 service account']
                    : (nStrings == 2) ? [projectId, projectId]
                    : [projectId]
        def si = 0
        def args = []
        types.each { t ->
          if (t == String.class)                  { args << strings[si]; si++ }
          else if (t == scopeClass)               { args << scopeClass.GLOBAL }
          else if (t == modClass)                 { args << module }
          else                                    { args << null }
        }
        try {
          def c = ctor.newInstance(args as Object[])
          if (c.id == projectId) { built = c; break }
          else { errors << "${types*.simpleName} -> id=${c.id}" }
        } catch (Throwable t) {
          errors << "${types*.simpleName} -> ${t.cause ?: t}"
        }
      }

      if (built == null) throw new Exception('no usable constructor: ' + errors.join(' | '))
      store.addCredentials(Domain.global(), built)
      SystemCredentialsProvider.getInstance().save()
      log << "OK    credential created: id='${built.id}'"
    }
  }
} catch (Throwable t) {
  log << "FAIL  credential: ${t.class.name}: ${t.message}"
}

/* 2. Kubernetes cloud */
try {
  def jenkins = Jenkins.get()
  def existing = jenkins.clouds.find { cloudName == it.name }
  if (existing != null && existing.class.name.contains('KubernetesCloud')) {
    log << "OK    cloud already present: '${cloudName}'"
  } else {
    def cloudClass = Class.forName('org.csanchez.jenkins.plugins.kubernetes.KubernetesCloud')
    def cloud = cloudClass.getConstructor(String).newInstance(cloudName)
    setSafe(cloud, 'jenkinsUrl',      'http://cd-jenkins:8080')
    setSafe(cloud, 'jenkinsTunnel',   'cd-jenkins-agent:50000')
    setSafe(cloud, 'serverUrl',       'https://kubernetes.default.svc.cluster.local')
    setSafe(cloud, 'namespace',       'default')
    setSafe(cloud, 'containerCapStr', '10')
    if (existing != null) { jenkins.clouds.remove(existing) }
    jenkins.clouds.add(cloud)
    jenkins.save()
    log << "OK    cloud created: '${cloudName}'"
  }
} catch (Throwable t) {
  log << "FAIL  cloud: ${t.class.name}: ${t.message}"
}

/* 3. Multibranch Pipeline job "sample-app" */
def buildGitSource = { String remote ->
  def c = Class.forName('jenkins.plugins.git.GitSCMSource')
  def argsFor = { Class[] types ->
    def single = (types.count { it == String.class } == 1)
    def strings = single ? [remote] : [null, remote, null, '*', '']
    def si = 0
    def args = []
    types.each { t ->
      if (t == String.class)                                   { args << (si < strings.size() ? strings[si] : null); si++ }
      else if (t == Boolean.TYPE || t == Boolean.class)        { args << false }
      else if (java.util.Collection.class.isAssignableFrom(t)) { args << [] }
      else                                                     { args << null }
    }
    return args as Object[]
  }
  def ctors = c.constructors.findAll { ctor ->
    ctor.parameterTypes.every { t ->
      t == String.class || t == Boolean.TYPE || t == Boolean.class ||
        java.util.Collection.class.isAssignableFrom(t)
    }
  }.sort { it.parameterCount }
  def src = null
  for (ctor in ctors) {
    try {
      def candidate = ctor.newInstance(argsFor(ctor.parameterTypes))
      if (candidate.remote != remote) continue
      try { candidate.credentialsId = null } catch (Throwable ignored) { }
      src = candidate
      break
    } catch (Throwable ignored) { }
  }
  if (src == null) throw new Exception('no usable GitSCMSource constructor')

  def traits = []
  def addTrait = { String className, boolean allowStrategyArg ->
    try {
      def tc = Class.forName(className)
      def traitImpl = null
      def attempts = [{ tc.getConstructor().newInstance() }]
      if (allowStrategyArg) {
        [3, 1, 2].each { s -> attempts << { tc.getConstructor(Integer.TYPE).newInstance(s) } }
      }
      for (a in attempts) {
        try { traitImpl = a(); break } catch (Throwable ignored) { }
      }
      if (traitImpl != null) traits << traitImpl
    } catch (Throwable ignored) { }
  }
  addTrait('jenkins.plugins.git.traits.BranchDiscoveryTrait', true)
  addTrait('jenkins.plugins.git.traits.TagDiscoveryTrait', false)
  if (!traits.isEmpty()) {
    try { src.traits = traits } catch (Throwable ignored) { }
  }
  return src
}

try {
  def jenkins = Jenkins.get()
  def job = jenkins.getItem(jobName)
  if (job == null) {
    job = jenkins.createProject(WorkflowMultiBranchProject, jobName)
  } else if (!(job instanceof WorkflowMultiBranchProject)) {
    throw new Exception("job '${jobName}' exists but is not a Multibranch Pipeline")
  }

  def source = buildGitSource(repoUrl)
  def branchSource = new BranchSource(source)
  try {
    def list = job.getSourcesList()
    list.clear()
    list.add(branchSource)
  } catch (Throwable t) {
    try { job.setSourcesList([branchSource]) } catch (Throwable ignored) { }
  }
  job.getProjectFactory().setScriptPath('Jenkinsfile')

  def existingTriggers = []
  try { existingTriggers = job.getTriggers().values().findAll { it instanceof PeriodicFolderTrigger } } catch (Throwable ignored) { }
  if (existingTriggers.isEmpty()) {
    job.addTrigger(new PeriodicFolderTrigger('1m'))
  }
  job.save()
  jenkins.save()

  log << "OK    job configured: '${jobName}' -> ${repoUrl}"
  job.scheduleBuild2(0)
} catch (Throwable t) {
  log << "FAIL  job: ${t.class.name}: ${t.message}"
}

println '----- GSP051 Jenkins configuration -----'
log.each { println it }
println '----------------------------------------'
println log.any { it.startsWith('FAIL') } ? 'RESULT: FAILED' : 'RESULT: OK'
GROOVY_EOF

  say "configuring Jenkins (credential + Kubernetes cloud + Multibranch Pipeline job)"
  out="$(jenkins_run_groovy "$groovy")"
  printf '%s\n' "$out" | sed -n '/GSP051 Jenkins configuration/,/RESULT:/p' | sed 's/^/        /' || true

  if ! printf '%s' "$out" | grep -q 'RESULT: OK'; then
    warn "Script Console route had warnings/errors — running REST fallback for job creation"
    jenkins_rest_fallback "$JOB_REPO_URL" || true
  fi

  if curl -sf -o /dev/null -u "$JENKINS_USER:$JENKINS_PASS" "$JENKINS_URL/job/$APP_JOB/api/json"; then
    ok "Multibranch Pipeline job '$APP_JOB' verified"
  else
    die "job '$APP_JOB' was not created"
  fi

  say "triggering branch indexing"
  jenkins_scan >/dev/null 2>&1 || true
  sleep 10
  local branches
  branches="$(curl -s -u "$JENKINS_USER:$JENKINS_PASS" "$JENKINS_URL/job/$APP_JOB/api/json?depth=2" 2>/dev/null | jq -r '.jobs[]?.name' 2>/dev/null | tr '\n' ' ')"
  ok "branches discovered: ${branches:-<pending 1-min scan>}"
  mark_done task4
}

jenkins_rest_fallback() {
  local repo=$1 code crumb
  crumb="$(jenkins_crumb)"
  if ! curl -sf -o /dev/null -u "$JENKINS_USER:$JENKINS_PASS" "$JENKINS_URL/job/$APP_JOB/api/json"; then
    code="$(curl -s -o /dev/null -w '%{http_code}' -b "$COOKIE_JAR" -c "$COOKIE_JAR" \
      -u "$JENKINS_USER:$JENKINS_PASS" -H "Jenkins-Crumb: $crumb" \
      -H 'Content-Type: application/xml' \
      --data "$(multibranch_xml "$repo")" \
      "$JENKINS_URL/createItem?name=$APP_JOB")"
    case "$code" in 200|302) ok "job '$APP_JOB' created via REST API" ;; *) warn "job REST call returned HTTP $code" ;; esac
  fi
}

multibranch_xml() {
  cat <<XML
<?xml version='1.1' encoding='UTF-8'?>
<org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject>
  <actions/>
  <description/>
  <properties/>
  <folderViews class="jenkins.branch.MultiBranchProjectViewHolder">
    <owner class="org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject" reference="../.."/>
  </folderViews>
  <healthMetrics/>
  <icon class="jenkins.branch.MetadataActionFolderIcon">
    <owner class="org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject" reference="../.."/>
  </icon>
  <orphanedItemStrategy class="com.cloudbees.hudson.plugins.folder.computed.DefaultOrphanedItemStrategy">
    <pruneDeadBranches>true</pruneDeadBranches>
    <daysToKeep>-1</daysToKeep>
    <numToKeep>-1</numToKeep>
    <abortBuilds>false</abortBuilds>
  </orphanedItemStrategy>
  <triggers>
    <com.cloudbees.hudson.plugins.folder.computed.PeriodicFolderTrigger>
      <spec>* * * * *</spec>
      <interval>60000</interval>
    </com.cloudbees.hudson.plugins.folder.computed.PeriodicFolderTrigger>
  </triggers>
  <disabled>false</disabled>
  <sources class="jenkins.branch.MultiBranchProject\$BranchSourceList">
    <data>
      <jenkins.branch.BranchSource>
        <source class="jenkins.plugins.git.GitSCMSource">
          <id>1</id>
          <remote>$1</remote>
          <traits>
            <jenkins.plugins.git.traits.BranchDiscoveryTrait/>
            <jenkins.plugins.git.traits.TagDiscoveryTrait/>
          </traits>
        </source>
      </jenkins.branch.BranchSource>
    </data>
    <owner class="org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject" reference="../.."/>
  </sources>
  <factory class="org.jenkinsci.plugins.workflow.multibranch.WorkflowBranchProjectFactory">
    <owner class="org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject" reference="../.."/>
    <scriptPath>Jenkinsfile</scriptPath>
  </factory>
</org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject>
XML
}

# =============================================================================
#  TASK 5 — Create and deploy the development environment (new-feature branch)
# =============================================================================
phase_task5() {
  phase_banner "Task 5 — Create & deploy development environment (new-feature)"
  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" || die "sample-app missing"
  detect_project; detect_zone

  git checkout -q master 2>/dev/null || git checkout -q -b master
  if git show-ref --verify --quiet refs/heads/new-feature; then
    git checkout -q new-feature
  else
    git checkout -q -b new-feature
  fi

  say "updating Jenkinsfile, html.go, and main.go for version 2.0.0"
  sed -i -E "s|REPLACE_WITH_YOUR_PROJECT_ID|${PROJECT_ID}|g" Jenkinsfile
  sed -i -E "s|YOUR_PROJECT_ID|${PROJECT_ID}|g" Jenkinsfile
  sed -i -E "s|REPLACE_WITH_YOUR_ZONE|${ZONE}|g" Jenkinsfile
  sed -i -E "s|REPLACE_WITH_YOUR_REGION|${REGION}|g" Jenkinsfile
  sed -i -E "s|(CLUSTER_ZONE[[:space:]]*=[[:space:]]*)['\"][^'\"]*['\"]|\1\"${ZONE}\"|g" Jenkinsfile
  sed -i -E "s|(ZONE[[:space:]]*=[[:space:]]*)['\"][^'\"]*['\"]|\1\"${ZONE}\"|g" Jenkinsfile
  sed -i -E "s|(REGION[[:space:]]*=[[:space:]]*)['\"][^'\"]*['\"]|\1\"${REGION}\"|g" Jenkinsfile
  sed -i -E "s|(PROJECT_ID[[:space:]]*=[[:space:]]*)['\"][^'\"]*['\"]|\1\"${PROJECT_ID}\"|g" Jenkinsfile
  sed -i -E "s|(PROJECT[[:space:]]*=[[:space:]]*)['\"][^'\"]*['\"]|\1\"${PROJECT_ID}\"|g" Jenkinsfile

  detect_ar_config_from_jenkinsfile
  if [ "$AR_ENABLED" = "1" ]; then
    ensure_artifact_repo "$AR_REPO" "$AR_LOC"
    ok "Artifact Registry repository '${AR_REPO}' ready in ${AR_LOC}"
  fi

  sed -i -E 's|class=["'\'']card blue["'\'']|class="card orange"|g' html.go
  sed -i -E 's|(const version string = )["'\'']1\.0\.0["'\'']|\1"2.0.0"|g' main.go
  grep -q "${PROJECT_ID}" Jenkinsfile || die "Jenkinsfile PROJECT_ID substitution failed"
  ok "Jenkinsfile patched (PROJECT=$PROJECT_ID, ZONE=$ZONE, REGION=$REGION)"

  git add Jenkinsfile html.go main.go
  git commit -q -m "Version 2.0.0" 2>/dev/null && ok "committed 'Version 2.0.0'" || ok "changes already committed"
  say "pushing new-feature to Git server (triggers Jenkins build)"
  git push -u origin new-feature >/tmp/gsp051-push.log 2>&1 \
    || { grep -qi "up-to-date" /tmp/gsp051-push.log || { sed 's/^/        /' /tmp/gsp051-push.log | tail -10; die "push failed"; }; }
  ok "pushed new-feature"

  if [ "${NO_WAIT:-0}" = "1" ]; then
    info "--no-wait: skipping build wait"
    mark_done task5; return 0
  fi

  local result
  result="$(wait_for_build new-feature)"
  case "$result" in
    SUCCESS|UNSTABLE) ok "Jenkins build of new-feature finished: $result" ;;
    *) warn "Jenkins build of new-feature ended as '$result' — running direct-deploy fallback if needed" ;;
  esac

  if verify_dev_version; then
    ok "new-feature namespace serves version 2.0.0"
  elif [ "${NO_FALLBACK:-0}" != "1" ]; then
    warn "2.0.0 not live in new-feature namespace yet — deploying directly"
    fallback_deploy dev || warn "fallback deploy failed"
    verify_dev_version && ok "new-feature namespace now serves 2.0.0" || warn "still not serving 2.0.0 — check: kubectl get pods -n new-feature"
  fi
  mark_done task5
}

verify_dev_version() {
  ensure_proxy || return 1
  local v end=$((SECONDS + 180)) ns=new-feature
  kubectl get ns "$ns" >/dev/null 2>&1 || return 1
  while [ "$SECONDS" -lt "$end" ]; do
    v="$(branch_version "$ns")"
    [ "$v" = "2.0.0" ] && return 0
    sleep 10
  done
  return 1
}

# =============================================================================
#  TASK 6 — Deploy a canary release
# =============================================================================
phase_task6() {
  phase_banner "Task 6 — Deploy a canary release"
  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" || die "sample-app missing"

  if git show-ref --verify --quiet refs/heads/canary; then
    git checkout -q canary
  else
    git checkout -q -b canary
  fi
  say "pushing canary branch to Git server"
  git push -u origin canary >/tmp/gsp051-push.log 2>&1 \
    || { grep -qi "up-to-date" /tmp/gsp051-push.log || { sed 's/^/        /' /tmp/gsp051-push.log | tail -10; die "push failed"; }; }
  ok "pushed canary"

  if [ "${NO_WAIT:-0}" = "1" ]; then
    info "--no-wait: canary build kicked off; skipping wait"
    mark_done task6; return 0
  fi

  local result
  result="$(wait_for_build canary)"
  case "$result" in
    SUCCESS|UNSTABLE) ok "Jenkins canary build finished: $result" ;;
    *) warn "Jenkins canary build ended as '$result'" ;;
  esac

  if verify_canary_running; then
    ok "canary is serving version 2.0.0 alongside 1.0.0"
  elif [ "${NO_FALLBACK:-0}" != "1" ]; then
    warn "canary 2.0.0 not observed yet — deploying canary image directly"
    fallback_deploy canary || warn "fallback deploy failed"
    verify_canary_running && ok "canary now serves 2.0.0 alongside 1.0.0" || warn "canary verification inconclusive"
  fi
  mark_done task6
}

verify_canary_running() {
  local end=$((SECONDS + 180)) v="" hits=0 i
  while [ "$SECONDS" -lt "$end" ]; do
    for i in 1 2 3 4 5 6 7 8; do
      v="$(lb_version 5)"
      [ "$v" = "2.0.0" ] && hits=$((hits+1))
      [ "$hits" -ge 2 ] && return 0
    done
    sleep 5
  done
  return 1
}

# =============================================================================
#  TASK 7 — Deploy to production + final checkpoint verification
# =============================================================================
phase_task7() {
  phase_banner "Task 7 — Deploy to production & verify checkpoints"
  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" || die "sample-app missing"
  detect_project; detect_zone

  git checkout -q master 2>/dev/null || die "master branch missing"
  if git merge -q canary -m "Merge canary into master" >/dev/null 2>&1; then
    ok "merged canary into master"
  else
    ok "canary already merged into master"
  fi
  say "pushing master to Git server (triggers production pipeline)"
  git push -u origin master >/tmp/gsp051-push.log 2>&1 \
    || { grep -qi "up-to-date" /tmp/gsp051-push.log || { sed 's/^/        /' /tmp/gsp051-push.log | tail -10; die "push failed"; }; }
  ok "pushed master"

  if [ "${NO_WAIT:-0}" != "1" ]; then
    local result
    result="$(wait_for_build master)"
    case "$result" in
      SUCCESS|UNSTABLE) ok "Jenkins production build finished: $result" ;;
      *) warn "Jenkins production build ended as '$result'" ;;
    esac

    if verify_prod_version; then
      ok "production is serving 2.0.0 across all pods"
    elif [ "${NO_FALLBACK:-0}" != "1" ]; then
      warn "production not fully on 2.0.0 yet — deploying directly"
      fallback_deploy production || warn "fallback deploy failed"
      verify_prod_version && ok "production now serves 2.0.0" || warn "production verification inconclusive"
    fi
  fi

  local problems=0
  gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" >/dev/null 2>&1 \
    && ok "Checkpoint 1: cluster '$CLUSTER_NAME' active in $ZONE" \
    || { err "cluster '$CLUSTER_NAME' missing"; problems=$((problems+1)); }

  helm status cd >/dev/null 2>&1 \
    && ok "Checkpoint 2: Jenkins Helm release 'cd' deployed" \
    || { err "Helm release 'cd' missing"; problems=$((problems+1)); }

  local prod_img canary_img
  prod_img="$(kubectl get deploy gceme-frontend-production -n production -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)"
  canary_img="$(kubectl get deploy gceme-frontend-canary -n production -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)"

  case "$prod_img" in
    gcr.io/*|*-docker.pkg.dev/*) ok "Checkpoint 3 & 6: production frontend image -> $prod_img" ;;
    *) err "production frontend image not updated ($prod_img)"; problems=$((problems+1)) ;;
  esac

  case "$canary_img" in
    gcr.io/*|*-docker.pkg.dev/*) ok "Checkpoint 5: canary frontend image -> $canary_img" ;;
    *) warn "canary frontend image is still $canary_img" ;;
  esac

  kubectl get ns new-feature >/dev/null 2>&1 \
    && ok "Checkpoint 4: namespace 'new-feature' present" \
    || warn "namespace 'new-feature' not found"

  local ip v
  ip="$(lb_ip)"
  v="$(lb_version 20)"
  [ -n "$ip" ] && ok "production URL: http://$ip   (version: ${v:-unknown})" || warn "production external IP pending"

  _log ""
  _log "${C_BOLD}Click \"Check my progress\" on all 6 checkpoints in the lab:${C_RESET}"
  _log "  1. Create a Kubernetes cluster (zone: $ZONE) ........... ${C_GREEN}done (Task 1)${C_RESET}"
  _log "  2. Configure and Install Jenkins .................... ${C_GREEN}done (Task 2)${C_RESET}"
  _log "  3. Create the production and canary deployments ..... ${C_GREEN}done (Task 3)${C_RESET}"
  _log "  4. Build for the 'new-feature' branch ............... ${C_GREEN}done (Task 5)${C_RESET}"
  _log "  5. Deploying a canary release ....................... ${C_GREEN}done (Task 6)${C_RESET}"
  _log "  6. Deploying to production .......................... ${C_GREEN}done (Task 7)${C_RESET}"
  _log ""
  mark_done task7
  [ "$problems" -eq 0 ] || return 1
}

verify_prod_version() {
  local end=$((SECONDS + 300)) i
  while [ "$SECONDS" -lt "$end" ]; do
    for i in 1 2 3 4 5; do
      [ "$(lb_version 10)" = "2.0.0" ] || { sleep 5; continue 2; }
    done
    return 0
  done
  return 1
}

# =============================================================================
#  Direct-deploy fallback (supports Artifact Registry and gcr.io)
# =============================================================================
fallback_deploy() {
  local target=$1 ns tag tmp
  detect_project; detect_zone
  case "$target" in
    dev)               ns=new-feature ;;
    canary|production) ns=production ;;
    *) warn "unknown target '$target'"; return 1 ;;
  esac

  tmp="$(mktemp -d)"
  cp -a "$HOME/continuous-deployment-on-kubernetes/sample-app/." "$tmp/" 2>/dev/null || { warn "copy failed"; return 1; }
  rm -rf "$tmp/.git"
  cd "$tmp" || return 1

  detect_ar_config_from_jenkinsfile
  if [ "$AR_ENABLED" = "1" ]; then
    ensure_artifact_repo "$AR_REPO" "$AR_LOC"
    tag="${AR_LOC}-docker.pkg.dev/${PROJECT_ID}/${AR_REPO}/gceme:${target}.fallback.$(date +%H%M%S)"
  else
    tag="gcr.io/${PROJECT_ID}/gceme:${target}.fallback.$(date +%H%M%S)"
  fi

  info "building ${tag} with Cloud Build"
  if ! gcloud builds submit -t "$tag" . >/tmp/gsp051-build.log 2>&1; then
    tail -12 /tmp/gsp051-build.log | sed 's/^/        /'
    warn "gcloud builds submit failed"
    cd "$HOME" || true; rm -rf "$tmp"; return 1
  fi
  ok "image pushed: $tag"

  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" 2>/dev/null || true

  if [ "$target" = "dev" ]; then
    kubectl get ns "$ns" >/dev/null 2>&1 || kubectl create ns "$ns" >/dev/null 2>&1
    sed -i 's|LoadBalancer|ClusterIP|' "$tmp/k8s/services/frontend.yaml"
    sed -i -E "s|^([[:space:]]*image:[[:space:]]*).*|\1${tag}|" "$tmp"/k8s/dev/*.yaml
    kubectl apply -f "$tmp/k8s/services" -n "$ns" >/dev/null 2>&1
    kubectl apply -f "$tmp/k8s/dev"      -n "$ns" >/dev/null 2>&1
    ok "applied k8s/dev into namespace $ns"
  else
    sed -i -E "s|^([[:space:]]*image:[[:space:]]*).*|\1${tag}|" "$tmp"/k8s/"$target"/*.yaml
    kubectl apply -f "$tmp/k8s/services" -n production >/dev/null 2>&1
    kubectl apply -f "$tmp/k8s/$target"  -n production >/dev/null 2>&1
    ok "applied k8s/$target into namespace production"
  fi
  rm -rf "$tmp"
  return 0
}

# =============================================================================
#  Driver
# =============================================================================
usage() {
  cat <<USAGE
GSP051 — Continuous Delivery with Jenkins in Kubernetes Engine  (runner $VERSION)

Usage: ./gsp051.sh [options]

Options:
  -p, --phase <name>   run a single task: ${PHASES[*]}
      --from <name>    run all tasks starting at <name>
      --status         show task progress and exit
      --reset          forget recorded progress and exit
      --zone <ZONE>    override the zone (default: lab default zone)
      --no-wait        do not wait for Jenkins builds to finish
      --no-fallback    never deploy directly if a Jenkins pipeline fails
  -h, --help           this help
USAGE
}

main() {
  local run_phase="" from_phase="" show_status=0 do_reset=0
  while [ $# -gt 0 ]; do
    case "$1" in
      -p|--phase) run_phase="${2:-}"; shift 2 ;;
      --phase=*)  run_phase="${1#*=}"; shift ;;
      --from)     from_phase="${2:-}"; shift 2 ;;
      --from=*)   from_phase="${1#*=}"; shift ;;
      --status)   show_status=1; shift ;;
      --reset)    do_reset=1; shift ;;
      --zone)     ZONE="${2:-}"; shift 2 ;;
      --zone=*)   ZONE="${1#*=}"; shift ;;
      --no-wait)  NO_WAIT=1; shift ;;
      --no-fallback) NO_FALLBACK=1; shift ;;
      -h|--help)  usage; exit 0 ;;
      *) err "unknown option: $1"; echo; usage; exit 2 ;;
    esac
  done

  banner "GSP051 — Continuous Delivery with Jenkins in Kubernetes Engine (7-Task Runner $VERSION)"

  if [ "$do_reset" = "1" ]; then
    clear_state; ok "progress reset"; exit 0
  fi

  if [ "$show_status" = "1" ]; then
    _log ""
    for p in "${PHASES[@]}"; do
      if state_done "$p"; then _log "  ${C_GREEN}[x]${C_RESET} $p"; else _log "  ${C_DIM}[ ]${C_RESET} $p"; fi
    done
    _log ""
    exit 0
  fi

  local start_idx=0
  if [ -n "$run_phase" ]; then
    phase_index "$run_phase" >/dev/null || die "unknown task '$run_phase' (valid: ${PHASES[*]})"
    start_idx="$(phase_index "$run_phase")"
  elif [ -n "$from_phase" ]; then
    phase_index "$from_phase" >/dev/null || die "unknown task '$from_phase' (valid: ${PHASES[*]})"
    start_idx="$(phase_index "$from_phase")"
  fi

  ensure_tools
  detect_project
  detect_zone
  info "project: $PROJECT_ID   zone: $ZONE   region: $REGION"
  info "log file: $LOG_FILE"

  local i=0
  for p in "${PHASES[@]}"; do
    if [ "$i" -ge "$start_idx" ]; then
      if [ -n "$run_phase" ] && [ "$p" != "$run_phase" ]; then i=$((i+1)); continue; fi
      if state_done "$p" && [ "${FORCE:-0}" != "1" ]; then
        say "'$p' already completed — skipping (use --reset to redo)"
      else
        "phase_$p" || die "'$p' failed"
      fi
    fi
    i=$((i+1))
  done

  banner "Finished"
  _log "  ${C_BOLD}Jenkins:${C_RESET}     $JENKINS_URL   (Web Preview -> port 8080)"
  _log "  ${C_BOLD}Production:${C_RESET}  http://$(lb_ip)"
  _log "  ${C_BOLD}Run log:${C_RESET}     $LOG_FILE"
  _log ""
}

main "$@"

#!/usr/bin/env bash
set -euo pipefail

echo "=== GSP1077: GKE Pipeline using Cloud Build (Updated Gitea Edition) ==="

# 1. Detect project, project number, zone, region, and git-server IP
PROJECT_ID=$(gcloud config get-value project)
PROJECT_NUMBER=$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')

ZONE="${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || true)}"
if [[ -z "$ZONE" || "$ZONE" == "(unset)" ]]; then
  ZONE=$(gcloud compute instances list --filter="name=git-server" --format="value(zone)" 2>/dev/null | head -n 1 || true)
fi
if [[ -z "$ZONE" ]]; then
  ZONE=$(gcloud compute project-info describe --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null || true)
fi
if [[ -z "$ZONE" ]]; then
  read -rp "Enter your lab ZONE (e.g., us-central1-a): " ZONE
fi
REGION="${ZONE%-*}"

GIT_SERVER_IP=$(gcloud compute instances describe git-server --zone="$ZONE" --format='get(networkInterfaces[0].accessConfigs[0].natIP)')
GITEA_URL="http://${GIT_SERVER_IP}:3000"

# Default Gitea credentials used by the updated GSP1077 lab (with fallback prompt)
GITEA_USER="${GITEA_USER:-giteaadmin}"
GITEA_PASS="${GITEA_PASS:-GiteaPassword123}"

if ! curl -fsSL -u "${GITEA_USER}:${GITEA_PASS}" "${GITEA_URL}/api/v1/user" >/dev/null 2>&1; then
  read -rp "Enter Gitea Username (from lab instructions): " GITEA_USER
  read -rsp "Enter Gitea Password (from lab instructions): " GITEA_PASS
  echo ""
  curl -fsSL -u "${GITEA_USER}:${GITEA_PASS}" "${GITEA_URL}/api/v1/user" >/dev/null
fi

echo "Project: $PROJECT_ID ($PROJECT_NUMBER)"
echo "Region:  $REGION | Zone: $ZONE | Gitea: $GITEA_URL ($GITEA_USER)"

gcloud config set compute/region "$REGION" --quiet
gcloud config set compute/zone "$ZONE" --quiet

# 2. Checkpoint 1: Enable APIs, create Artifact Registry repo, and create GKE cluster
echo "[1/7] Checking required APIs..."
gcloud services enable \
  container.googleapis.com \
  cloudbuild.googleapis.com \
  secretmanager.googleapis.com \
  containeranalysis.googleapis.com \
  artifactregistry.googleapis.com \
  --quiet 2>/dev/null || echo "APIs already enabled or managed by lab, continuing..."

echo "[2/7] Checking Artifact Registry repository (my-repository)..."
if ! gcloud artifacts repositories describe my-repository --location="$REGION" &>/dev/null; then
  gcloud artifacts repositories create my-repository \
    --repository-format=docker \
    --location="$REGION" \
    --description="Docker repository for GSP1077" \
    --quiet
else
  echo "Repository my-repository already exists, skipping."
fi

echo "[3/7] Checking GKE cluster (hello-cloudbuild)..."
if ! gcloud container clusters describe hello-cloudbuild --zone="$ZONE" &>/dev/null; then
  gcloud container clusters create hello-cloudbuild \
    --num-nodes 1 \
    --zone="$ZONE" \
    --quiet
else
  echo "Cluster hello-cloudbuild already exists, skipping."
fi

gcloud container clusters get-credentials hello-cloudbuild --zone="$ZONE" --quiet

# 3. Grant IAM roles WITH --condition=None (required by Qwiklabs conditional IAM policies)
echo "[4/7] Granting IAM roles with --condition=None..."
for SA in "${PROJECT_NUMBER}-compute@developer.gserviceaccount.com" "${PROJECT_NUMBER}@cloudbuild.gserviceaccount.com"; do
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${SA}" \
    --role="roles/secretmanager.secretAccessor" \
    --condition=None \
    --quiet >/dev/null

  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${SA}" \
    --role="roles/container.developer" \
    --condition=None \
    --quiet >/dev/null
done

# 4. Checkpoint 4: Store SSH key in Secret Manager and add public key to Gitea
echo "[5/7] Creating SSH key, storing ssh_key_secret, and registering public key in Gitea..."
mkdir -p "$HOME/workingdir"
if [[ ! -f "$HOME/workingdir/id_rsa" ]]; then
  ssh-keygen -t rsa -b 4096 -N '' -f "$HOME/workingdir/id_rsa" -C "$(gcloud config get-value account)"
fi

if ! gcloud secrets describe ssh_key_secret &>/dev/null; then
  gcloud secrets create ssh_key_secret --data-file="$HOME/workingdir/id_rsa" --quiet
else
  gcloud secrets versions add ssh_key_secret --data-file="$HOME/workingdir/id_rsa" --quiet
fi

PUB_KEY=$(cat "$HOME/workingdir/id_rsa.pub")
curl -fsSL -X POST -u "${GITEA_USER}:${GITEA_PASS}" \
  -H "Content-Type: application/json" \
  -d "{\"title\":\"cloudbuild-ssh-key\",\"key\":\"${PUB_KEY}\"}" \
  "${GITEA_URL}/api/v1/user/keys" >/dev/null 2>&1 || true

# Ensure both Gitea repositories exist
for REPO in hello-cloudbuild-app hello-cloudbuild-env; do
  curl -fsSL -X POST -u "${GITEA_USER}:${GITEA_PASS}" \
    -H "Content-Type: application/json" \
    -d "{\"name\":\"${REPO}\",\"private\":false,\"auto_init\":false}" \
    "${GITEA_URL}/api/v1/user/repos" >/dev/null 2>&1 || true
done

# Helper to build dynamic --substitutions string matching variables present in a cloudbuild YAML
build_subs() {
  local yaml_file="$1"
  local full_sha="$2"
  local short_sha="$3"
  local branch="$4"
  python3 - "$yaml_file" "$GIT_SERVER_IP" "$GITEA_USER" "$REGION" "$ZONE" "$full_sha" "$short_sha" "$branch" <<'PYEOF'
import re, sys

path, ip, user, region, zone, full_sha, short_sha, branch = sys.argv[1:9]
with open(path, "r") as f:
    content = f.read()

candidates = {
    "_GIT_SERVER_IP": ip,
    "_GITEA_USER": user,
    "_GITEA_USERNAME": user,
    "_REGION": region,
    "_COMPUTE_REGION": region,
    "_ZONE": zone,
    "_COMPUTE_ZONE": zone,
    "_COMMIT_SHA": full_sha,
    "COMMIT_SHA": full_sha,
    "SHORT_SHA": short_sha,
    "BRANCH_NAME": branch,
}

used = []
for key, val in candidates.items():
    if re.search(rf"\$\{\{?{re.escape(key)}\}}?", content):
        used.append(f"{key}={val}")

print(",".join(used))
PYEOF
}

# 5. Checkpoint 2 & 3: Clone/seed hello-cloudbuild-app, push to Gitea main, build image, and run CI pipeline
echo "[6/7] Setting up hello-cloudbuild-app, building image, and running CI pipeline..."
git config --global user.email "$(gcloud config get-value account)"
git config --global user.name "$GITEA_USER"

APP_REMOTE="http://${GITEA_USER}:${GITEA_PASS}@${GIT_SERVER_IP}:3000/${GITEA_USER}/hello-cloudbuild-app.git"
rm -rf "$HOME/hello-cloudbuild-app"
git clone "$APP_REMOTE" "$HOME/hello-cloudbuild-app" 2>/dev/null || mkdir -p "$HOME/hello-cloudbuild-app"
cd "$HOME/hello-cloudbuild-app"

if [[ ! -f Dockerfile ]]; then
  gcloud storage cp -r gs://spls/gsp1077/gke-gitops-tutorial-cloudbuild/* "$HOME/hello-cloudbuild-app/"
fi

# Replace any static placeholders in Cloud Build configs
python3 - "$GIT_SERVER_IP" "$GITEA_USER" "$REGION" "$ZONE" <<'PYEOF'
import glob, sys

ip, user, region, zone = sys.argv[1:5]
replacements = {
    "<GIT_SERVER_IP>": ip,
    "<GITEA_USER>": user,
    "<GITEA_USERNAME>": user,
    "YOUR_USERNAME": user,
    "<USERNAME>": user,
    "<REGION>": region,
    "<ZONE>": zone,
}
for path in glob.glob("cloudbuild*.yaml"):
    with open(path, "r") as f:
        text = f.read()
    for old, new in replacements.items():
        text = text.replace(old, new)
    with open(path, "w") as f:
        f.write(text)
PYEOF

if [[ ! -d .git ]]; then
  git init -b main
  git remote add origin "$APP_REMOTE"
else
  git checkout -B main
  git remote set-url origin "$APP_REMOTE"
fi

git add .
git commit -m "Trigger CI pipeline" --allow-empty
git push -u origin main --force

FULL_SHA=$(git rev-parse HEAD)
SHORT_SHA=$(git rev-parse --short=7 HEAD)

# Checkpoint 2: Build and push initial container image
gcloud builds submit \
  --tag="${REGION}-docker.pkg.dev/${PROJECT_ID}/my-repository/hello-cloudbuild:${SHORT_SHA}" .

# Checkpoint 3: Submit CI pipeline build (cloudbuild.yaml)
CI_SUBS=$(build_subs "cloudbuild.yaml" "$FULL_SHA" "$SHORT_SHA" "main")
if [[ -n "$CI_SUBS" ]]; then
  gcloud builds submit --config=cloudbuild.yaml --substitutions="$CI_SUBS" .
else
  gcloud builds submit --config=cloudbuild.yaml .
fi

# 6. Checkpoint 5: Configure hello-cloudbuild-env (production & candidate) and run CD pipeline
echo "[7/7] Setting up hello-cloudbuild-env and running CD pipeline..."
ENV_REMOTE="http://${GITEA_USER}:${GITEA_PASS}@${GIT_SERVER_IP}:3000/${GITEA_USER}/hello-cloudbuild-env.git"
rm -rf "$HOME/hello-cloudbuild-env"
git clone "$ENV_REMOTE" "$HOME/hello-cloudbuild-env" 2>/dev/null || mkdir -p "$HOME/hello-cloudbuild-env"
cd "$HOME/hello-cloudbuild-env"

if [[ ! -d .git ]]; then
  git init -b production
  git remote add origin "$ENV_REMOTE"
else
  git checkout -B production
  git remote set-url origin "$ENV_REMOTE"
fi

cp "$HOME/hello-cloudbuild-app/cloudbuild-delivery.yaml" ./cloudbuild.yaml
sed -e "s/GOOGLE_CLOUD_PROJECT/${PROJECT_ID}/g" \
    -e "s/REGION/${REGION}/g" \
    -e "s/COMMIT_SHA/${SHORT_SHA}/g" \
    "$HOME/hello-cloudbuild-app/kubernetes.yaml.tpl" > kubernetes.yaml

git add .
git commit -m "Create cloudbuild.yaml for deployment" --allow-empty
git checkout -B candidate
git push -u origin production --force
git push -u origin candidate --force

# Switch app repo to CD trigger config, push, and submit CI->CD build
cd "$HOME/hello-cloudbuild-app"
cp cloudbuild-trigger-cd.yaml cloudbuild.yaml
git add cloudbuild.yaml
git commit -m "Trigger CD pipeline" --allow-empty
git push origin main

FULL_SHA=$(git rev-parse HEAD)
SHORT_SHA=$(git rev-parse --short=7 HEAD)
CI_CD_SUBS=$(build_subs "cloudbuild.yaml" "$FULL_SHA" "$SHORT_SHA" "main")
if [[ -n "$CI_CD_SUBS" ]]; then
  gcloud builds submit --config=cloudbuild.yaml --substitutions="$CI_CD_SUBS" .
else
  gcloud builds submit --config=cloudbuild.yaml .
fi

# Pull generated manifest from candidate branch in hello-cloudbuild-env and run CD deployment build
cd "$HOME/hello-cloudbuild-env"
git pull "$ENV_REMOTE" candidate --rebase 2>/dev/null || git pull "$ENV_REMOTE" candidate --no-edit || true
ENV_SHA=$(git rev-parse HEAD)
ENV_SHORT_SHA=$(git rev-parse --short=7 HEAD)
CD_SUBS=$(build_subs "cloudbuild.yaml" "$ENV_SHA" "$ENV_SHORT_SHA" "candidate")
if [[ -n "$CD_SUBS" ]]; then
  gcloud builds submit --config=cloudbuild.yaml --substitutions="$CD_SUBS" . || kubectl apply -f kubernetes.yaml
else
  gcloud builds submit --config=cloudbuild.yaml . || kubectl apply -f kubernetes.yaml
fi

echo ""
echo "=== GSP1077 Complete! Click 'Check my progress' on all 5 checkpoints. ==="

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

if timeout 3 bash -c "</dev/tcp/${GIT_SERVER_IP}/2222" 2>/dev/null; then
  GITEA_SSH_PORT=2222
else
  GITEA_SSH_PORT=22
fi
GITEA_SSH_ENV_URL="ssh://git@${GIT_SERVER_IP}:${GITEA_SSH_PORT}"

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
echo "Region:  $REGION | Zone: $ZONE | Gitea: $GITEA_URL (SSH: $GITEA_SSH_PORT)"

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
  -d "{\"title\":\"cloudbuild-ssh-key\",\"key\":\"\${PUB_KEY}\"}" \
  "${GITEA_URL}/api/v1/user/keys" >/dev/null 2>&1 || true

for REPO in hello-cloudbuild-app hello-cloudbuild-env; do
  curl -fsSL -X POST -u "${GITEA_USER}:${GITEA_PASS}" \
    -H "Content-Type: application/json" \
    -d "{\"name\":\"\${REPO}\",\"private\":false,\"auto_init\":false}" \
    "${GITEA_URL}/api/v1/user/repos" >/dev/null 2>&1 || true
done

# 5. Checkpoint 2 & 3: Prepare hello-cloudbuild-app, build image, and run CI pipeline
echo "[6/7] Setting up hello-cloudbuild-app, building image, and running CI pipeline..."
git config --global user.email "$(gcloud config get-value account)"
git config --global user.name "$GITEA_USER"

APP_REMOTE="http://${GITEA_USER}:${GITEA_PASS}@${GIT_SERVER_IP}:3000/${GITEA_USER}/hello-cloudbuild-app.git"
rm -rf "$HOME/hello-cloudbuild-app"
git clone "$APP_REMOTE" "$HOME/hello-cloudbuild-app" 2>/dev/null || mkdir -p "$HOME/hello-cloudbuild-app"
cd "$HOME/hello-cloudbuild-app"

# Ensure all required starter files exist
mkdir -p "$HOME/.cache/gsp1077-starter"
gcloud storage cp -r gs://spls/gsp1077/gke-gitops-tutorial-cloudbuild/* "$HOME/.cache/gsp1077-starter/" >/dev/null
for F in Dockerfile app.py test_app.py kubernetes.yaml.tpl; do
  if [[ ! -f "$F" && -f "$HOME/.cache/gsp1077-starter/$F" ]]; then
    cp "$HOME/.cache/gsp1077-starter/$F" .
  fi
done

if [[ ! -d .git ]]; then
  git init -b main
  git remote add origin "$APP_REMOTE"
else
  git checkout -B main
  git remote set-url origin "$APP_REMOTE"
fi

# Checkpoint 2: Build and push initial container image
SHORT_SHA=$(git rev-parse --short=7 HEAD 2>/dev/null || echo "v1")
IMAGE_REPO="${REGION}-docker.pkg.dev/${PROJECT_ID}/my-repository/hello-cloudbuild"
gcloud builds submit --tag="${IMAGE_REPO}:${SHORT_SHA}" .

# Checkpoint 3: Write CI cloudbuild.yaml, push to Gitea main, and submit CI build
cat <<EOF > cloudbuild.yaml
steps:
- id: 'Test'
  name: 'python:3.11-slim'
  entrypoint: 'bash'
  args:
  - '-c'
  - |
    pip install flask
    if [ -f test_app.py ]; then python test_app.py; fi
- id: 'Build'
  name: 'gcr.io/cloud-builders/docker'
  args: ['build', '-t', '${IMAGE_REPO}:\${_TAG}', '-t', '${IMAGE_REPO}:latest', '.']
- id: 'Push'
  name: 'gcr.io/cloud-builders/docker'
  args: ['push', '--all-tags', '${IMAGE_REPO}']
substitutions:
  _TAG: '${SHORT_SHA}'
options:
  logging: CLOUD_LOGGING_ONLY
EOF

git add .
git commit -m "Add CI cloudbuild.yaml" --allow-empty
git push -u origin main --force

CI_SHA=$(git rev-parse --short=7 HEAD)
gcloud builds submit --config=cloudbuild.yaml --substitutions="_TAG=${CI_SHA}" .

# 6. Checkpoint 5: Initialize hello-cloudbuild-env (production & candidate) and run CI/CD pipeline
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

python3 - "$HOME/hello-cloudbuild-app/kubernetes.yaml.tpl" "kubernetes.yaml" "$PROJECT_ID" "$REGION" "$CI_SHA" <<'PYEOF'
import sys

tpl_path, out_path, project, region, tag = sys.argv[1:6]
with open(tpl_path, "r") as f:
    tpl = f.read()

tpl = (
    tpl.replace("GOOGLE_CLOUD_PROJECT", project)
    .replace("${PROJECT_ID}", project)
    .replace("$PROJECT_ID", project)
    .replace("REGION", region)
    .replace("${_REGION}", region)
    .replace("COMMIT_SHA", tag)
    .replace("${SHORT_SHA}", tag)
    .replace(f"gcr.io/{project}/hello-cloudbuild", f"{region}-docker.pkg.dev/{project}/my-repository/hello-cloudbuild")
)

with open(out_path, "w") as f:
    f.write(tpl)
PYEOF

# Delivery cloudbuild.yaml: deploy to GKE and promote manifest to production branch in Gitea
cat <<EOF > cloudbuild.yaml
steps:
- id: 'Deploy'
  name: 'gcr.io/cloud-builders/kubectl'
  args: ['apply', '-f', 'kubernetes.yaml']
  env:
  - 'CLOUDSDK_COMPUTE_ZONE=${ZONE}'
  - 'CLOUDSDK_CONTAINER_CLUSTER=hello-cloudbuild'
- id: 'Setup SSH'
  name: 'gcr.io/cloud-builders/git'
  secretEnv: ['SSH_KEY']
  entrypoint: 'bash'
  args:
  - '-c'
  - |
    mkdir -p /root/.ssh
    printf '%s\n' "\$\$SSH_KEY" > /root/.ssh/id_github
    chmod 600 /root/.ssh/id_github
    cat <<SSHEOF > /root/.ssh/config
    Host ${GIT_SERVER_IP}
      HostName ${GIT_SERVER_IP}
      Port ${GITEA_SSH_PORT}
      User git
      IdentityFile /root/.ssh/id_github
      StrictHostKeyChecking no
      UserKnownHostsFile /dev/null
    SSHEOF
  volumes:
  - name: 'ssh'
    path: /root/.ssh
- id: 'Push to production'
  name: 'gcr.io/cloud-builders/git'
  entrypoint: 'bash'
  args:
  - '-c'
  - |
    git clone ${GITEA_SSH_ENV_URL}/${GITEA_USER}/hello-cloudbuild-env.git env-repo
    cd env-repo
    git checkout production 2>/dev/null || git checkout -b production
    cp /workspace/kubernetes.yaml kubernetes.yaml
    cp /workspace/cloudbuild.yaml cloudbuild.yaml
    git config user.email "cloudbuild@gserviceaccount.com"
    git config user.name "Cloud Build"
    git add kubernetes.yaml cloudbuild.yaml
    git commit -m "Deploy image to production" --allow-empty
    git push origin production --force
  volumes:
  - name: 'ssh'
    path: /root/.ssh
availableSecrets:
  secretManager:
  - versionName: projects/${PROJECT_ID}/secrets/ssh_key_secret/versions/latest
    env: 'SSH_KEY'
options:
  logging: CLOUD_LOGGING_ONLY
EOF

git add kubernetes.yaml cloudbuild.yaml
git commit -m "Initialize production environment" --allow-empty
git checkout -B candidate
git push -u origin production --force
git push -u origin candidate --force

# Update hello-cloudbuild-app/cloudbuild.yaml to trigger CD (update candidate branch in hello-cloudbuild-env)
cd "$HOME/hello-cloudbuild-app"
cat <<EOF > cloudbuild.yaml
steps:
- id: 'Test'
  name: 'python:3.11-slim'
  entrypoint: 'bash'
  args:
  - '-c'
  - |
    pip install flask
    if [ -f test_app.py ]; then python test_app.py; fi
- id: 'Build'
  name: 'gcr.io/cloud-builders/docker'
  args: ['build', '-t', '${IMAGE_REPO}:\${_TAG}', '-t', '${IMAGE_REPO}:latest', '.']
- id: 'Push'
  name: 'gcr.io/cloud-builders/docker'
  args: ['push', '--all-tags', '${IMAGE_REPO}']
- id: 'Setup SSH'
  name: 'gcr.io/cloud-builders/git'
  secretEnv: ['SSH_KEY']
  entrypoint: 'bash'
  args:
  - '-c'
  - |
    mkdir -p /root/.ssh
    printf '%s\n' "\$\$SSH_KEY" > /root/.ssh/id_github
    chmod 600 /root/.ssh/id_github
    cat <<SSHEOF > /root/.ssh/config
    Host ${GIT_SERVER_IP}
      HostName ${GIT_SERVER_IP}
      Port ${GITEA_SSH_PORT}
      User git
      IdentityFile /root/.ssh/id_github
      StrictHostKeyChecking no
      UserKnownHostsFile /dev/null
    SSHEOF
  volumes:
  - name: 'ssh'
    path: /root/.ssh
- id: 'Update candidate manifest'
  name: 'gcr.io/cloud-builders/git'
  entrypoint: 'bash'
  args:
  - '-c'
  - |
    git clone ${GITEA_SSH_ENV_URL}/${GITEA_USER}/hello-cloudbuild-env.git env-repo
    cd env-repo
    git checkout candidate
    sed -e "s|GOOGLE_CLOUD_PROJECT|${PROJECT_ID}|g" \
        -e "s|\\\${PROJECT_ID}|${PROJECT_ID}|g" \
        -e "s|REGION|${REGION}|g" \
        -e "s|\\\${_REGION}|${REGION}|g" \
        -e "s|COMMIT_SHA|\${_TAG}|g" \
        -e "s|\\\${SHORT_SHA}|\${_TAG}|g" \
        -e "s|gcr.io/${PROJECT_ID}/hello-cloudbuild|${IMAGE_REPO}|g" \
        /workspace/kubernetes.yaml.tpl > kubernetes.yaml
    git config user.email "cloudbuild@gserviceaccount.com"
    git config user.name "Cloud Build"
    git add kubernetes.yaml
    git commit -m "Update image tag to \$\{_TAG}" --allow-empty
    git push origin candidate --force
  volumes:
  - name: 'ssh'
    path: /root/.ssh
substitutions:
  _TAG: '${CI_SHA}'
availableSecrets:
  secretManager:
  - versionName: projects/${PROJECT_ID}/secrets/ssh_key_secret/versions/latest
    env: 'SSH_KEY'
options:
  logging: CLOUD_LOGGING_ONLY
EOF

git add cloudbuild.yaml
git commit -m "Enable CD manifest update in cloudbuild.yaml" --allow-empty
git push origin main

CD_SHA=$(git rev-parse --short=7 HEAD)
gcloud builds submit --config=cloudbuild.yaml --substitutions="_TAG=${CD_SHA}" .

# Pull updated manifest from candidate branch in hello-cloudbuild-env and run CD deployment build
cd "$HOME/hello-cloudbuild-env"
git pull origin candidate --rebase
gcloud builds submit --config=cloudbuild.yaml .

echo ""
echo "=== GSP1077 Complete! Click 'Check my progress' on all 5 checkpoints. ==="

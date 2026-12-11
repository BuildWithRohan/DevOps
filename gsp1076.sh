#!/usr/bin/env bash
set -euo pipefail

echo "=== GSP1076: Working with Artifact Registry ==="

# 1. Detect or prompt for ZONE
ZONE="${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || true)}"
if [[ -z "$ZONE" || "$ZONE" == "(unset)" ]]; then
  ZONE=$(gcloud compute project-info describe --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null || true)
fi
if [[ -z "$ZONE" ]]; then
  read -rp "Enter your lab ZONE (e.g., us-central1-a): " ZONE
fi

REGION="${ZONE%-*}"
PROJECT_ID=$(gcloud config get-value project)

echo "Project: $PROJECT_ID | Region: $REGION | Zone: $ZONE"

gcloud config set compute/region "$REGION" --quiet
gcloud config set compute/zone "$ZONE" --quiet

# 2. Enable required APIs
echo "[1/7] Enabling APIs..."
gcloud services enable \
  cloudresourcemanager.googleapis.com \
  container.googleapis.com \
  artifactregistry.googleapis.com \
  containerregistry.googleapis.com \
  containerscanning.googleapis.com \
  --quiet 2>/dev/null || echo "APIs already enabled or managed by lab, continuing..."

# 3. Clone sample repository
echo "[2/7] Cloning cloud-code-samples..."
if [[ ! -d "$HOME/cloud-code-samples" ]]; then
  git clone https://github.com/GoogleCloudPlatform/cloud-code-samples/ "$HOME/cloud-code-samples"
fi

# 4. Create GKE cluster (if not already present) & fetch credentials
echo "[3/7] Creating GKE cluster (container-dev-cluster)..."
if ! gcloud container clusters describe container-dev-cluster --zone="$ZONE" &>/dev/null; then
  gcloud container clusters create container-dev-cluster --zone="$ZONE" --quiet
else
  echo "Cluster container-dev-cluster already exists, skipping."
fi

gcloud container clusters get-credentials container-dev-cluster --zone="$ZONE" --quiet

# 5. Task 2: Create Docker repo, build and push image
echo "[4/7] Creating Docker repository and pushing image..."
if ! gcloud artifacts repositories describe container-dev-repo --location="$REGION" &>/dev/null; then
  gcloud artifacts repositories create container-dev-repo \
    --repository-format=docker \
    --location="$REGION" \
    --description="Docker repository for Container Dev Workshop" \
    --quiet
fi

gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet

cd "$HOME/cloud-code-samples/java/java-hello-world"
IMAGE_URI="${REGION}-docker.pkg.dev/${PROJECT_ID}/container-dev-repo/java-hello-world:tag1"
docker build -t "$IMAGE_URI" .
docker push "$IMAGE_URI"

# 6. Task 3: Integration with Cloud Code (Skaffold deploy to GKE)
echo "[5/7] Deploying application to GKE via Skaffold (Cloud Code integration)..."
sed -i "s/It's running!/It's updated!/g" src/main/java/cloudcode/helloworld/web/HelloWorldController.java
skaffold run --default-repo="${REGION}-docker.pkg.dev/${PROJECT_ID}/container-dev-repo"

# 7. Task 4: Create Maven repo, configure pom.xml, and deploy
echo "[6/7] Creating Maven repository..."
if ! gcloud artifacts repositories describe container-dev-java-repo --location="$REGION" &>/dev/null; then
  gcloud artifacts repositories create container-dev-java-repo \
    --repository-format=maven \
    --location="$REGION" \
    --description="Java package repository for Container Dev Workshop" \
    --quiet
fi

# Application Default Credentials (required by Artifact Registry Maven wagon)
if [[ ! -f "$HOME/.config/gcloud/application_default_credentials.json" ]]; then
  echo ""
  echo ">>> Action Required: Complete the Application Default Credentials login below."
  echo ">>> Open the link in your lab browser, sign in with your lab account, and paste the code."
  gcloud auth application-default login
fi

echo "[7/7] Updating pom.xml and running mvn deploy..."
MVN_SETTINGS=$(gcloud artifacts print-settings mvn \
  --repository=container-dev-java-repo \
  --location="$REGION")

python3 - "$HOME/cloud-code-samples/java/java-hello-world/pom.xml" "$MVN_SETTINGS" <<'PYEOF'
import re, sys

pom_path, settings = sys.argv[1], sys.argv[2]
with open(pom_path, "r") as f:
    pom = f.read()

if "artifactregistry://" in pom:
    print("pom.xml already configured for Artifact Registry, skipping patch.")
    sys.exit(0)

dist_mgmt = re.search(r"<distributionManagement>.*?</distributionManagement>", settings, re.S)
repos = re.search(r"<repositories>.*?</repositories>", settings, re.S)
ext = re.search(r"<extension>.*?</extension>", settings, re.S)

if not (dist_mgmt and repos and ext):
    print("Error: Could not parse gcloud artifacts print-settings mvn output.", file=sys.stderr)
    sys.exit(1)

# Insert <extensions> inside <build>
if "<extensions>" in pom:
    pom = pom.replace("</extensions>", f"  {ext.group(0)}\n    </extensions>", 1)
else:
    pom = pom.replace("<build>", f"<build>\n    <extensions>\n      {ext.group(0)}\n    </extensions>", 1)

# Insert <distributionManagement> and <repositories> before </project>
insert_block = f"\n  {dist_mgmt.group(0)}\n\n  {repos.group(0)}\n"
pom = pom.replace("</project>", f"{insert_block}</project>", 1)

with open(pom_path, "w") as f:
    f.write(pom)

print("pom.xml updated successfully.")
PYEOF

mvn deploy

echo ""
echo "=== GSP1076 Complete! Verify your progress in the lab panel. ==="

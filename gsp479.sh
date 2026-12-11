#!/usr/bin/env bash
set -euo pipefail

echo "=== GSP479: Google Kubernetes Engine Security: Binary Authorization ==="

# 1. Detect or prompt for ZONE and derive REGION
ZONE="${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || true)}"
if [[ -z "$ZONE" || "$ZONE" == "(unset)" ]]; then
  ZONE=$(gcloud compute project-info describe --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null || true)
fi
if [[ -z "$ZONE" ]]; then
  read -rp "Enter your lab ZONE (e.g., us-central1-a): " ZONE
fi
REGION="${ZONE%-*}"
PROJECT_ID=$(gcloud config get-value project)
PROJECT_NUMBER=$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')

echo "Project: $PROJECT_ID ($PROJECT_NUMBER) | Region: $REGION | Zone: $ZONE"

gcloud config set compute/region "$REGION" --quiet
gcloud config set compute/zone "$ZONE" --quiet

# 2. Enable required APIs (non-fatal if pre-enabled)
echo "[1/6] Checking required APIs..."
gcloud services enable \
  container.googleapis.com \
  binaryauthorization.googleapis.com \
  containeranalysis.googleapis.com \
  artifactregistry.googleapis.com \
  --quiet 2>/dev/null || echo "APIs already enabled or managed by lab, continuing..."

# 3. Deploy Binary Authorization-enabled GKE cluster directly
echo "[2/6] Creating GKE cluster (my-cluster-1) with Binary Authorization..."
if ! gcloud container clusters describe my-cluster-1 --zone="$ZONE" &>/dev/null; then
  gcloud container clusters create my-cluster-1 \
    --zone="$ZONE" \
    --machine-type=e2-medium \
    --num-nodes=2 \
    --binauthz-evaluation-mode=PROJECT_SINGLETON_POLICY_ENFORCE \
    --quiet
else
  echo "Cluster my-cluster-1 already exists, updating Binary Authorization mode..."
  gcloud container clusters update my-cluster-1 \
    --zone="$ZONE" \
    --binauthz-evaluation-mode=PROJECT_SINGLETON_POLICY_ENFORCE \
    --quiet 2>/dev/null || true
fi

gcloud container clusters get-credentials my-cluster-1 --zone="$ZONE" --quiet

# 4. Create Artifact Registry repo and push private nginx image
echo "[3/6] Creating Artifact Registry repo and pushing nginx image..."
REPO_NAME="my-repo"
if ! gcloud artifacts repositories describe "$REPO_NAME" --location="$REGION" &>/dev/null; then
  gcloud artifacts repositories create "$REPO_NAME" \
    --repository-format=docker \
    --location="$REGION" \
    --description="Binary Authorization Docker repository" \
    --quiet
fi

gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet

IMAGE_TAG="${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO_NAME}/nginx:latest"
docker pull nginx:latest
docker tag nginx:latest "$IMAGE_TAG"
docker push "$IMAGE_TAG"

DIGEST=$(gcloud artifacts docker images describe "$IMAGE_TAG" --format='get(image_summary.digest)')
IMAGE_PATH="${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO_NAME}/nginx@${DIGEST}"
echo "Signed image URI: $IMAGE_PATH"

# 5. Create Container Analysis Note, GPG key, and Binary Authorization Attestor
echo "[4/6] Creating Container Analysis note and attestor (test-attestor)..."
NOTE_ID="test-attestor-note"
ATTESTOR_ID="test-attestor"
ATTESTOR_EMAIL="test-attestor@example.com"

curl -s -X POST \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $(gcloud auth print-access-token)" \
  -H "X-Goog-User-Project: ${PROJECT_ID}" \
  --data-binary @- \
  "https://containeranalysis.googleapis.com/v1/projects/${PROJECT_ID}/notes/?noteId=${NOTE_ID}" <<EOF >/dev/null || true
{
  "name": "projects/${PROJECT_ID}/notes/${NOTE_ID}",
  "attestation": {
    "hint": {
      "human_readable_name": "Attestor Note"
    }
  }
}
EOF

mkdir -p "$HOME/.gnupg"
chmod 700 "$HOME/.gnupg"

if ! gpg --list-keys "$ATTESTOR_EMAIL" &>/dev/null; then
  gpg --batch --passphrase '' --quick-gen-key "$ATTESTOR_EMAIL" default default never
fi

PGP_FINGERPRINT=$(gpg --list-keys --with-colons "$ATTESTOR_EMAIL" | awk -F: '/^fpr:/ {print $10; exit}')
gpg --armor --export "$ATTESTOR_EMAIL" > "$HOME/generated-key.pgp"

if ! gcloud container binauthz attestors describe "$ATTESTOR_ID" &>/dev/null; then
  gcloud container binauthz attestors create "$ATTESTOR_ID" \
    --attestation-authority-note="$NOTE_ID" \
    --attestation-authority-note-project="$PROJECT_ID"
fi

gcloud container binauthz attestors public-keys add \
  --attestor="$ATTESTOR_ID" \
  --pgp-public-key-file="$HOME/generated-key.pgp" 2>/dev/null || true

# 6. Sign the container image and create the attestation
echo "[5/6] Signing image and creating Binary Authorization attestation..."
gcloud container binauthz create-signature-payload \
  --artifact-url="$IMAGE_PATH" > "$HOME/generated_payload.json"

gpg --batch --yes --pinentry-mode loopback --passphrase '' \
  --local-user "$ATTESTOR_EMAIL" \
  --armor \
  --output "$HOME/generated_signature.pgp" \
  --sign "$HOME/generated_payload.json"

gcloud container binauthz attestations create \
  --artifact-url="$IMAGE_PATH" \
  --attestor="projects/${PROJECT_ID}/attestors/${ATTESTOR_ID}" \
  --signature-file="$HOME/generated_signature.pgp" \
  --public-key-id="$PGP_FINGERPRINT" 2>/dev/null || true

# 7. Enforce attestation policy and deploy signed pod
echo "[6/6] Updating Binary Authorization policy and deploying signed pod..."
cat <<EOF > "$HOME/policy.yaml"
admissionWhitelistPatterns:
- namePattern: gcr.io/google_containers/*
- namePattern: gcr.io/google-containers/*
- namePattern: k8s.gcr.io/*
- namePattern: gke.gcr.io/*
- namePattern: registry.k8s.io/*
- namePattern: gcr.io/stackdriver-agents/*
defaultAdmissionRule:
  evaluationMode: REQUIRE_ATTESTATION
  enforcementMode: ENFORCED_BLOCK_AND_AUDIT_LOG
  requireAttestationsBy:
  - projects/${PROJECT_ID}/attestors/${ATTESTOR_ID}
name: projects/${PROJECT_ID}/policy
EOF

gcloud container binauthz policy import "$HOME/policy.yaml"

kubectl delete pod nginx --ignore-not-found --quiet
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: nginx
spec:
  containers:
  - name: nginx
    image: "${IMAGE_PATH}"
    ports:
    - containerPort: 80
EOF

echo ""
echo "=== GSP479 Complete! Verify your progress in the lab panel. ==="

#!/usr/bin/env bash
set -euo pipefail

echo "=== GSP479: Google Kubernetes Engine Security: Binary Authorization ==="

# 1. Detect, validate, or prompt for ZONE and derive REGION
is_valid_zone() {
  [[ "$1" =~ ^[a-z]+-[a-z0-9]+-[a-z]$ && "$1" != google-compute-* ]]
}

CANDIDATE_ZONE="\${ZONE:-}"
if ! is_valid_zone "$CANDIDATE_ZONE"; then
  CANDIDATE_ZONE=$(gcloud config get-value compute/zone 2>/dev/null || true)
fi
if ! is_valid_zone "$CANDIDATE_ZONE"; then
  CANDIDATE_ZONE=$(gcloud compute project-info describe --format="value(commonInstanceMetadata.items.filter(key:google-compute-default-zone).value)" 2>/dev/null || true)
fi
while ! is_valid_zone "$CANDIDATE_ZONE"; do
  read -rp "Enter your lab ZONE (e.g., us-central1-a): " CANDIDATE_ZONE
done

export ZONE="$CANDIDATE_ZONE"
export REGION="\${ZONE%-*}"
PROJECT_ID=$(gcloud config get-value project)
PROJECT_NUMBER=$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')

echo "Project: $PROJECT_ID ($PROJECT_NUMBER) | Region: $REGION | Zone: $ZONE"

gcloud config set compute/region "$REGION" --quiet
gcloud config set compute/zone "$ZONE" --quiet

# 2. Copy lab resources and restore executable permissions
echo "[1/8] Copying GSP479 resources..."
gcloud storage cp -r gs://spls/gke-binary-auth/* "$HOME/"
cd "$HOME/gke-binary-auth-demo"
chmod +x ./*.sh 2>/dev/null || true

# 3. Enable required APIs (non-fatal if pre-enabled)
echo "[2/8] Checking required APIs..."
gcloud services enable \
  container.googleapis.com \
  binaryauthorization.googleapis.com \
  containeranalysis.googleapis.com \
  artifactregistry.googleapis.com \
  --quiet 2>/dev/null || echo "APIs already enabled or managed by lab, continuing..."

# 4. Deploy Binary Authorization-enabled GKE cluster
echo "[3/8] Creating GKE cluster (my-cluster-1)..."
if ! gcloud container clusters describe my-cluster-1 --zone="$ZONE" &>/dev/null; then
  if [[ -f ./create.sh ]]; then
    sed -i "s/us-central1-a/\${ZONE}/g" create.sh common.sh 2>/dev/null || true
    ZONE="$ZONE" REGION="$REGION" bash ./create.sh -c my-cluster-1 || \
      gcloud container clusters create my-cluster-1 \
        --zone="$ZONE" \
        --binauthz-evaluation-mode=PROJECT_SINGLETON_POLICY_ENFORCE \
        --num-nodes=2 \
        --quiet
  else
    gcloud container clusters create my-cluster-1 \
      --zone="$ZONE" \
      --binauthz-evaluation-mode=PROJECT_SINGLETON_POLICY_ENFORCE \
      --num-nodes=2 \
      --quiet
  fi
else
  echo "Cluster my-cluster-1 already exists, skipping."
fi

gcloud container clusters get-credentials my-cluster-1 --zone="$ZONE" --quiet

# 5. Build and push private nginx image to GCR
echo "[4/8] Pushing private nginx image to gcr.io/\${PROJECT_ID}/nginx:latest..."
gcloud auth configure-docker gcr.io --quiet
docker pull nginx:latest
docker tag nginx:latest "gcr.io/\${PROJECT_ID}/nginx:latest"
docker push "gcr.io/\${PROJECT_ID}/nginx:latest"

DIGEST=$(gcloud container images describe "gcr.io/\${PROJECT_ID}/nginx:latest" --format='get(image_summary.digest)')
IMAGE_PATH=$(printf 'gcr.io/%s/nginx\x40%s' "$PROJECT_ID" "$DIGEST")
echo "Image digest URI: $IMAGE_PATH"

# 6. Intermediate Policy Checkpoints (Project Disallow All -> Cluster Disallow All + Blocked Pod)
echo "[5/8] Applying intermediate Disallow-All policies for early checkpoints..."
cat <<EOF > "$HOME/policy-disallow-project.yaml"
admissionWhitelistPatterns:
- namePattern: gcr.io/google_containers/*
- namePattern: gcr.io/google-containers/*
- namePattern: k8s.gcr.io/*
- namePattern: gke.gcr.io/*
- namePattern: gcr.io/stackdriver-agents/*
- namePattern: "*.pkg.dev/gke-release/*"
defaultAdmissionRule:
  evaluationMode: ALWAYS_DENY
  enforcementMode: ENFORCED_BLOCK_AND_AUDIT_LOG
name: projects/\${PROJECT_ID}/policy
EOF
gcloud container binauthz policy import "$HOME/policy-disallow-project.yaml"

cat <<EOF > "$HOME/policy-disallow-cluster.yaml"
admissionWhitelistPatterns:
- namePattern: gcr.io/google_containers/*
- namePattern: gcr.io/google-containers/*
- namePattern: k8s.gcr.io/*
- namePattern: gke.gcr.io/*
- namePattern: gcr.io/stackdriver-agents/*
- namePattern: "*.pkg.dev/gke-release/*"
defaultAdmissionRule:
  evaluationMode: ALWAYS_ALLOW
  enforcementMode: ENFORCED_BLOCK_AND_AUDIT_LOG
clusterAdmissionRules:
  \${ZONE}.my-cluster-1:
    evaluationMode: ALWAYS_DENY
    enforcementMode: ENFORCED_BLOCK_AND_AUDIT_LOG
name: projects/\${PROJECT_ID}/policy
EOF
gcloud container binauthz policy import "$HOME/policy-disallow-cluster.yaml"

kubectl run nginx-blocked --image=nginx:latest 2>&1 || true

echo ""
echo ">>> ACTION REQUIRED: Click 'Check my progress' on the first 4 checkpoints (Cluster, Project Disallow, Cluster Disallow, Blocked Pod)."
read -rp ">>> Once those are green, press ENTER to continue with Attestation & Signed Deployment... "

# 7. Create Container Analysis Note, GPG key, and Binary Authorization Attestor
echo "[6/8] Creating Container Analysis note and attestor (test-attestor)..."
NOTE_ID="test-attestor-note"
ATTESTOR_ID="test-attestor"
ATTESTOR_EMAIL="test-attestor@example.com"

curl -s -X POST \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $(gcloud auth print-access-token)" \
  -H "X-Goog-User-Project: \${PROJECT_ID}" \
  --data-binary @- \
  "https://containeranalysis.googleapis.com/v1/projects/\${PROJECT_ID}/notes/?noteId=\${NOTE_ID}" <<EOF >/dev/null || true
{
  "name": "projects/\${PROJECT_ID}/notes/\${NOTE_ID}",
  "attestation": {
    "hint": {
      "human_readable_name": "Attestor Note"
    }
  }
}
EOF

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

# 8. Sign the container image and create the attestation
echo "[7/8] Signing image and creating Binary Authorization attestation..."
gcloud beta container binauthz create-signature-payload \
  --artifact-url="$IMAGE_PATH" > "$HOME/generated_payload.json"

gpg --local-user "$ATTESTOR_EMAIL" \
  --armor --yes \
  --output "$HOME/generated_signature.pgp" \
  --sign "$HOME/generated_payload.json"

gcloud beta container binauthz attestations create \
  --artifact-url="$IMAGE_PATH" \
  --attestor="projects/\${PROJECT_ID}/attestors/\${ATTESTOR_ID}" \
  --signature-file="$HOME/generated_signature.pgp" \
  --public-key-id="$PGP_FINGERPRINT" 2>/dev/null || true

# 9. Update Binary Authorization policy to require attestation and deploy signed pod
echo "[8/8] Updating Binary Authorization policy and deploying signed pod..."
cat <<EOF > "$HOME/policy.yaml"
admissionWhitelistPatterns:
- namePattern: gcr.io/google_containers/*
- namePattern: gcr.io/google-containers/*
- namePattern: k8s.gcr.io/*
- namePattern: gke.gcr.io/*
- namePattern: gcr.io/stackdriver-agents/*
- namePattern: "*.pkg.dev/gke-release/*"
defaultAdmissionRule:
  evaluationMode: REQUIRE_ATTESTATION
  enforcementMode: ENFORCED_BLOCK_AND_AUDIT_LOG
  requireAttestationsBy:
  - projects/\${PROJECT_ID}/attestors/\${ATTESTOR_ID}
name: projects/\${PROJECT_ID}/policy
EOF

gcloud container binauthz policy import "$HOME/policy.yaml"

kubectl delete pod nginx --ignore-not-found
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: nginx
spec:
  containers:
  - name: nginx
    image: "\${IMAGE_PATH}"
    ports:
    - containerPort: 80
EOF

echo ""
echo "=== GSP479 Complete! Verify all remaining checkpoints in the lab panel. ==="

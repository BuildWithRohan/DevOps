#!/usr/bin/env bash
set -euo pipefail

echo "=== GSP233: Getting Started with Cloud KMS ==="

PROJECT_ID=$(gcloud config get-value project)
USER_EMAIL=$(gcloud config get-value account)
KEYRING_NAME="test"
CRYPTOKEY_NAME="qwiklab"

# 1. Detect pre-created bucket or create one if permitted
echo "[1/6] Checking Cloud Storage bucket..."
EXISTING_BUCKET=$(gsutil ls 2>/dev/null | head -n 1 | sed 's|gs://||; s|/||' || true)
if [[ -n "$EXISTING_BUCKET" ]]; then
  BUCKET_NAME="$EXISTING_BUCKET"
  echo "Using pre-created bucket: gs://${BUCKET_NAME}"
else
  BUCKET_NAME="${PROJECT_ID}-enron_corpus"
  gsutil mb "gs://${BUCKET_NAME}"
fi

echo "Project: $PROJECT_ID | Account: $USER_EMAIL | Bucket: $BUCKET_NAME"

# 2. Enable Cloud KMS API (non-fatal if pre-enabled / restricted IAM)
echo "[2/6] Checking Cloud KMS API..."
gcloud services enable cloudkms.googleapis.com --quiet 2>/dev/null || echo "API already enabled or managed by lab, continuing..."

# 3. Create KeyRing and CryptoKey
echo "[3/6] Creating KeyRing (${KEYRING_NAME}) and CryptoKey (${CRYPTOKEY_NAME})..."
if ! gcloud kms keyrings describe "$KEYRING_NAME" --location global &>/dev/null; then
  gcloud kms keyrings create "$KEYRING_NAME" --location global --quiet
else
  echo "KeyRing $KEYRING_NAME already exists, skipping."
fi

if ! gcloud kms keys describe "$CRYPTOKEY_NAME" --location global --keyring "$KEYRING_NAME" &>/dev/null; then
  gcloud kms keys create "$CRYPTOKEY_NAME" \
    --location global \
    --keyring "$KEYRING_NAME" \
    --purpose encryption \
    --quiet
else
  echo "CryptoKey $CRYPTOKEY_NAME already exists, skipping."
fi

# 4. Configure IAM permissions on the KeyRing
echo "[4/6] Granting Cloud KMS IAM roles to ${USER_EMAIL}..."
gcloud kms keyrings add-iam-policy-binding "$KEYRING_NAME" \
  --location global \
  --member "user:${USER_EMAIL}" \
  --role roles/cloudkms.admin \
  --quiet

gcloud kms keyrings add-iam-policy-binding "$KEYRING_NAME" \
  --location global \
  --member "user:${USER_EMAIL}" \
  --role roles/cloudkms.cryptoKeyEncrypterDecrypter \
  --quiet

# 5. Download, encrypt, and upload single sample file
echo "[5/6] Encrypting and uploading sample email (1.)..."
WORK_DIR="$HOME/gsp233-work"
mkdir -p "$WORK_DIR"
cd "$WORK_DIR"

gsutil cp gs://enron_corpus/allen-p/inbox/1. .
gcloud kms encrypt \
  --plaintext-file=1. \
  --ciphertext-file=1.encrypted \
  --location=global \
  --keyring="$KEYRING_NAME" \
  --key="$CRYPTOKEY_NAME"

gsutil cp 1.encrypted "gs://${BUCKET_NAME}/1.encrypted"

# 6. Encrypt and back up the entire allen-p/inbox directory
echo "[6/6] Downloading, encrypting, and backing up allen-p/inbox..."
mkdir -p "$WORK_DIR/allen-p"
gsutil -m cp -r gs://enron_corpus/allen-p/inbox "$WORK_DIR/allen-p/"

find "$WORK_DIR/allen-p/inbox" -type f ! -name "*.encrypted" | while IFS= read -r file; do
  gcloud kms encrypt \
    --plaintext-file="$file" \
    --ciphertext-file="${file}.encrypted" \
    --location=global \
    --keyring="$KEYRING_NAME" \
    --key="$CRYPTOKEY_NAME"
done

gsutil -m cp "$WORK_DIR/allen-p/inbox/"*.encrypted "gs://${BUCKET_NAME}/allen-p/inbox/"

echo ""
echo "=== GSP233 Complete! Verify your progress in the lab panel. ==="

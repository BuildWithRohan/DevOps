#!/usr/bin/env bash
# =============================================================================
#  GSP001 — Create a Virtual Machine (Updated 2026 Lab)
#  Automated runner for Google Cloud Skills Boost
# =============================================================================
#
#  Usage:
#     ./gsp001.sh                   # confirms detected zone and runs all tasks
#     ./gsp001.sh --zone us-east1-b # run non-interactively in a specific zone
# =============================================================================

set -euo pipefail

ZONE_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --zone)    ZONE_ARG="${2:-}"; shift 2 ;;
    --zone=*)  ZONE_ARG="${1#*=}"; shift ;;
    -h|--help)
      echo "Usage: ./gsp001.sh [--zone <ZONE>]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1"
      exit 2
      ;;
  esac
done

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  echo "ERROR: No active GCP project. Open Cloud Shell from the lab page first."
  exit 1
fi

DET_ZONE="$(gcloud compute project-info describe \
  --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null | head -1)"
if [ -z "$DET_ZONE" ]; then
  DET_ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
fi
[ "$DET_ZONE" = "(unset)" ] && DET_ZONE=""

if [ -n "$ZONE_ARG" ]; then
  ZONE="$ZONE_ARG"
elif [ -n "${ZONE:-}" ]; then
  ZONE="$ZONE"
else
  DEFAULT_Z="${DET_ZONE:-us-central1-c}"
  read -r -p "Enter lab Zone (press ENTER for [$DEFAULT_Z]): " INPUT_ZONE
  ZONE="${INPUT_ZONE:-$DEFAULT_Z}"
fi

REGION="${ZONE%-*}"
gcloud config set compute/zone "$ZONE" >/dev/null 2>&1 || true
gcloud config set compute/region "$REGION" >/dev/null 2>&1 || true

echo ""
echo "==================================================================="
echo " GSP001 — Create a Virtual Machine"
echo " Project: $PROJECT_ID | Region: $REGION | Zone: $ZONE"
echo "==================================================================="

# -----------------------------------------------------------------------------
# Task 1: Create 'gcelab' (e2-medium, default Debian, Allow HTTP traffic)
# -----------------------------------------------------------------------------
echo ""
echo "==> Task 1: Creating VM instance 'gcelab' with HTTP firewall access..."

if gcloud compute instances describe gcelab --zone="$ZONE" >/dev/null 2>&1; then
  echo "  ok   Instance 'gcelab' already exists in $ZONE"
else
  gcloud compute instances create gcelab \
    --zone="$ZONE" \
    --machine-type=e2-medium \
    --tags=http-server
  echo "  ok   Created 'gcelab' (e2-medium, default Debian)"
fi

if gcloud compute firewall-rules describe default-allow-http >/dev/null 2>&1; then
  echo "  ok   Firewall rule 'default-allow-http' already exists"
else
  gcloud compute firewall-rules create default-allow-http \
    --network=default \
    --action=ALLOW \
    --direction=INGRESS \
    --rules=tcp:80 \
    --source-ranges=0.0.0.0/0 \
    --target-tags=http-server
  echo "  ok   Created firewall rule 'default-allow-http' (tcp:80 -> http-server)"
fi

# -----------------------------------------------------------------------------
# Task 2: SSH into 'gcelab' and install NGINX web server
# -----------------------------------------------------------------------------
echo ""
echo "==> Task 2: Installing and starting NGINX on 'gcelab'..."

if [ ! -f "$HOME/.ssh/google_compute_engine" ]; then
  mkdir -p "$HOME/.ssh"
  chmod 700 "$HOME/.ssh"
  ssh-keygen -t rsa -f "$HOME/.ssh/google_compute_engine" -N "" -q
fi

INSTALL_CMD="sudo apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx && sudo systemctl enable --now nginx"
SSH_OK=0

for attempt in 1 2 3 4 5 6; do
  if gcloud compute ssh gcelab \
    --zone="$ZONE" \
    --quiet \
    --ssh-flag="-o StrictHostKeyChecking=no" \
    --ssh-flag="-o ConnectTimeout=10" \
    --command="$INSTALL_CMD" >/dev/null 2>&1; then
    SSH_OK=1
    break
  fi

  if [ "$attempt" -ge 3 ]; then
    if gcloud compute ssh gcelab \
      --zone="$ZONE" \
      --tunnel-through-iap \
      --quiet \
      --ssh-flag="-o StrictHostKeyChecking=no" \
      --ssh-flag="-o ConnectTimeout=15" \
      --command="$INSTALL_CMD" >/dev/null 2>&1; then
      SSH_OK=1
      break
    fi
  fi

  echo "  wait Waiting for SSH on 'gcelab' (attempt $attempt/6)..."
  sleep 10
done

if [ "$SSH_OK" -ne 1 ]; then
  echo "ERROR: Could not connect to 'gcelab' via SSH."
  exit 1
fi
echo "  ok   NGINX installed and running on 'gcelab'"

# -----------------------------------------------------------------------------
# Task 3: Create 'gcelab2' using gcloud
# -----------------------------------------------------------------------------
echo ""
echo "==> Task 3: Creating VM instance 'gcelab2' via gcloud..."

if gcloud compute instances describe gcelab2 --zone="$ZONE" >/dev/null 2>&1; then
  echo "  ok   Instance 'gcelab2' already exists in $ZONE"
else
  gcloud compute instances create gcelab2 \
    --machine-type=e2-medium \
    --zone="$ZONE"
  echo "  ok   Created 'gcelab2' (e2-medium)"
fi

# -----------------------------------------------------------------------------
# Self-Check & Checkpoint Summary
# -----------------------------------------------------------------------------
echo ""
echo "=================== SELF-CHECK ==================="
EXT_IP="$(gcloud compute instances describe gcelab --zone="$ZONE" \
  --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"

if [ -n "$EXT_IP" ] && curl -fsS --max-time 10 "http://${EXT_IP}" >/dev/null 2>&1; then
  echo "  PASS  NGINX is serving HTTP at http://${EXT_IP}"
else
  echo "  WARN  NGINX HTTP check on http://${EXT_IP:-unknown} did not respond yet"
fi

gcloud compute instances list --filter="name=(gcelab gcelab2)"

echo ""
echo "==================================================================="
echo " GSP001 Complete! Click 'Check my progress' on both checkpoints:"
echo "   1. Create a Compute Engine instance and add an NGINX Server (50)"
echo "   2. Create a new instance with gcloud (50)"
echo "==================================================================="

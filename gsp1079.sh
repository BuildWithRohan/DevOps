#!/bin/bash
set -euo pipefail

# 1. Set Project, Zone, and Region variables
export PROJECT_ID=$(gcloud config get-value project)
export ZONE=$(gcloud compute project-info describe --format="value(commonInstanceMetadata.items[google-compute-default-zone])")

if [ -z "$ZONE" ]; then
  read -p "Enter your lab Zone (e.g., us-central1-a): " ZONE
fi

export REGION=${ZONE%-*}

gcloud config set compute/region "$REGION"
gcloud config set compute/zone "$ZONE"
gcloud config set deploy/region "$REGION"

echo "Project: $PROJECT_ID | Region: $REGION | Zone: $ZONE"

# 2. Enable required APIs
gcloud services enable \
  container.googleapis.com \
  artifactregistry.googleapis.com \
  cloudbuild.googleapis.com \
  clouddeploy.googleapis.com

# 3. Create the three GKE clusters asynchronously
gcloud container clusters create test --node-locations="$ZONE" --num-nodes=1 --async
gcloud container clusters create staging --node-locations="$ZONE" --num-nodes=1 --async
gcloud container clusters create prod --node-locations="$ZONE" --num-nodes=1 --async

# 4. Create the Artifact Registry repository
gcloud artifacts repositories create web-app \
  --description="Image registry for tutorial web app" \
  --repository-format=docker \
  --location="$REGION"

# 5. Clone the tutorial repository and checkout pinned commit
rm -rf cloud-deploy-tutorials
git clone https://github.com/GoogleCloudPlatform/cloud-deploy-tutorials.git
cd cloud-deploy-tutorials
git checkout c3cae80 --quiet
cd tutorials/base

# Create Cloud Build staging bucket if it does not exist
gcloud storage buckets create --project="$PROJECT_ID" "gs://${PROJECT_ID}_cloudbuild" || true

# 6. Build and push container images directly to Artifact Registry (Updated v1 flow)
gcloud builds submit web/leeroy-web \
  --tag="$REGION-docker.pkg.dev/$PROJECT_ID/web-app/leeroy-web:v1"

gcloud builds submit web/leeroy-app \
  --tag="$REGION-docker.pkg.dev/$PROJECT_ID/web-app/leeroy-app:v1"

# 7. Create the Cloud Deploy delivery pipeline
cp clouddeploy-config/delivery-pipeline.yaml.template clouddeploy-config/delivery-pipeline.yaml
gcloud deploy apply --file=clouddeploy-config/delivery-pipeline.yaml
gcloud deploy delivery-pipelines describe web-app

# 8. Wait for all three GKE clusters to reach RUNNING state
echo "Waiting for GKE clusters (test, staging, prod) to reach RUNNING state..."
while true; do
  RUNNING_COUNT=$(gcloud container clusters list --format="value(name,status)" | grep -E "^(test|staging|prod)[[:space:]]+RUNNING$" | wc -l)
  if [ "$RUNNING_COUNT" -eq 3 ]; then
    echo "All three clusters are RUNNING."
    break
  fi
  echo "Clusters ready: $RUNNING_COUNT/3. Checking again in 15s..."
  sleep 15
done

# 9. Configure kubectl contexts and create the web-app namespace in each cluster
CONTEXTS=("test" "staging" "prod")
for CONTEXT in "${CONTEXTS[@]}"; do
  gcloud container clusters get-credentials "${CONTEXT}" --region "${REGION}"
  kubectl config rename-context "gke_${PROJECT_ID}_${REGION}_${CONTEXT}" "${CONTEXT}"
  kubectl --context "${CONTEXT}" apply -f kubernetes-config/web-app-namespace.yaml
done

# 10. Create the Cloud Deploy targets (test, staging, prod)
for CONTEXT in "${CONTEXTS[@]}"; do
  envsubst < "clouddeploy-config/target-${CONTEXT}.yaml.template" > "clouddeploy-config/target-${CONTEXT}.yaml"
  gcloud deploy apply --file="clouddeploy-config/target-${CONTEXT}.yaml"
done

gcloud deploy targets list

# 11. Create Release web-app-001 (automatically rolls out to test)
gcloud deploy releases create web-app-001 \
  --delivery-pipeline=web-app \
  --source=web/ \
  --images="leeroy-web=$REGION-docker.pkg.dev/$PROJECT_ID/web-app/leeroy-web:v1,leeroy-app=$REGION-docker.pkg.dev/$PROJECT_ID/web-app/leeroy-app:v1"

# Helper function to wait for a rollout to SUCCEED
wait_for_rollout() {
  local ROLLOUT_NAME=$1
  echo "Waiting for rollout $ROLLOUT_NAME to SUCCEED..."
  while true; do
    STATE=$(gcloud deploy rollouts describe "$ROLLOUT_NAME" \
      --delivery-pipeline=web-app \
      --release=web-app-001 \
      --format="value(state)" 2>/dev/null || echo "PENDING")
    if [ "$STATE" == "SUCCEEDED" ]; then
      echo "Rollout $ROLLOUT_NAME SUCCEEDED."
      break
    elif [ "$STATE" == "FAILED" ]; then
      echo "ERROR: Rollout $ROLLOUT_NAME FAILED."
      exit 1
    fi
    sleep 15
  done
}

wait_for_rollout "web-app-001-to-test-0001"

# 12. Promote the release to staging
gcloud deploy releases promote \
  --delivery-pipeline=web-app \
  --release=web-app-001 \
  --to-target=staging \
  --quiet

wait_for_rollout "web-app-001-to-staging-0001"

# 13. Promote the release to prod and approve the rollout
gcloud deploy releases promote \
  --delivery-pipeline=web-app \
  --release=web-app-001 \
  --to-target=prod \
  --quiet

# Wait briefly for the approval-pending rollout resource to register
sleep 10

gcloud deploy rollouts approve web-app-001-to-prod-0001 \
  --delivery-pipeline=web-app \
  --release=web-app-001 \
  --quiet

wait_for_rollout "web-app-001-to-prod-0001"

echo "Lab GSP1079 completed successfully! Verify all checkpoints in the lab panel."
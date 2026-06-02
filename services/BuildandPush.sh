#!/bin/bash
set -e

DOCKERHUB_USER="sulaiman3352"
TAG="latest"   # or use a date/git-sha tag for reproducibility

services=(
  "database:custom-postgres:13"
  "gateway-service:gateway-service"
  "session-service:session-service"
  "hotel-service:hotel-service"
  "booking-service:booking-service"
  "payment-service:payment-service"
  "loyalty-service:loyalty-service"
  "report-service:report-service"
)

for entry in "${services[@]}"; do
  dir="${entry%%:*}"
  rest="${entry#*:}"
  image_name="${rest%%:*}"
  image_tag="${rest#*:}"
  [ "$image_tag" = "$image_name" ] && image_tag="$TAG"

  full_image="${DOCKERHUB_USER}/${image_name}:${image_tag}"
  echo
  echo "===== Building ${full_image} from ./${dir} ====="
  docker build -t "${full_image}" "./${dir}"
  echo "===== Pushing ${full_image} ====="
  docker push "${full_image}"
done

echo
echo "All images built and pushed."

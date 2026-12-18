#!/usr/bin/env bash
# Container version on AWS: images in ECR, each tier as an ECS Fargate service.
# Safe to re-run: rebuilds the images and redeploys.
#
# How it maps to docker-compose.yml:
#   networks + service names -> security groups + Service Connect
#   pgdata volume            -> EFS
#   .env passwords           -> encrypted SSM parameters
source "$(dirname "$0")/lib.sh"
load_env

ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
REGISTRY="$ACCOUNT.dkr.ecr.$AWS_DEFAULT_REGION.amazonaws.com"
CLUSTER="$PROJECT"
NAMESPACE="$PROJECT"          # used by Service Connect
LOG_GROUP="/ecs/$PROJECT"
EXEC_ROLE="$PROJECT-ecs-execution"
SSM_PREFIX="/$PROJECT"
SSM_ARN="arn:aws:ssm:$AWS_DEFAULT_REGION:$ACCOUNT:parameter$SSM_PREFIX"
DB_NAME=expenses
DB_USER=expense

ensure_network

log "Security groups (same rules as Compose's networks: only web is public)"
SG_WEB="$(ensure_sg "$PROJECT-ecs-web" "Nginx: 8080 from anywhere")"
SG_API="$(ensure_sg "$PROJECT-ecs-api" "API: 8000 from the web tier")"
SG_DB="$(ensure_sg "$PROJECT-ecs-db" "PostgreSQL: 5432 from the API tier")"
SG_CACHE="$(ensure_sg "$PROJECT-ecs-cache" "Redis: 6379 from the API tier")"
SG_EFS="$(ensure_sg "$PROJECT-efs" "NFS: 2049 from the db tier")"
allow "$SG_WEB" 8080 0.0.0.0/0
allow "$SG_API" 8000 "$SG_WEB"
allow "$SG_DB" 5432 "$SG_API"
allow "$SG_CACHE" 6379 "$SG_API"
allow "$SG_EFS" 2049 "$SG_DB"

log "Secrets in SSM Parameter Store (encrypted; ECS injects them as environment variables)"
put_secret() {
  aws ssm put-parameter --name "$SSM_PREFIX/$1" --type SecureString --value "$2" --overwrite >/dev/null
}
put_secret postgres-password "$POSTGRES_PASSWORD"
put_secret redis-password "$REDIS_PASSWORD"
put_secret database-url "postgresql://$DB_USER:$POSTGRES_PASSWORD@db:5432/$DB_NAME"
put_secret redis-url "redis://:$REDIS_PASSWORD@cache:6379/0"

log "Task execution role (lets ECS pull images, write logs and read only these secrets)"
if ! aws iam get-role --role-name "$EXEC_ROLE" >/dev/null 2>&1; then
  aws iam create-role --role-name "$EXEC_ROLE" --tags "Key=Project,Value=$PROJECT" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  aws iam attach-role-policy --role-name "$EXEC_ROLE" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
  NEW_ROLE=1
fi
aws iam put-role-policy --role-name "$EXEC_ROLE" --policy-name read-project-secrets \
  --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"ssm:GetParameters\",\"Resource\":\"$SSM_ARN/*\"}]}"
EXEC_ROLE_ARN="arn:aws:iam::$ACCOUNT:role/$EXEC_ROLE"
[ -n "${NEW_ROLE:-}" ] && sleep 15   # new IAM roles take a few seconds to work

if [ "$(aws logs describe-log-groups --log-group-name-prefix "$LOG_GROUP" \
      --query 'length(logGroups)' --output text)" = 0 ]; then
  aws logs create-log-group --log-group-name "$LOG_GROUP" --tags "Project=$PROJECT"
  aws logs put-retention-policy --log-group-name "$LOG_GROUP" --retention-in-days 7
fi

log "Building and pushing images to ECR"
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
for img in web:frontend api:api db:db; do
  name="$PROJECT-${img%%:*}"; dir="${img#*:}"
  if ! aws ecr describe-repositories --repository-names "$name" >/dev/null 2>&1; then
    aws ecr create-repository --repository-name "$name" --image-scanning-configuration scanOnPush=true \
      --tags "Key=Project,Value=$PROJECT" >/dev/null
  fi
  # Relative path, since docker.exe on Windows can't read paths like /c/Users/...
  (cd "$REPO_ROOT" && docker build -q --platform linux/amd64 -t "$REGISTRY/$name:latest" "$dir")
  docker push -q "$REGISTRY/$name:latest"
done

log "EFS file system for PostgreSQL data (encrypted, persists across task restarts)"
FS_ID="$(aws efs describe-file-systems \
  --query "FileSystems[?Name=='$PROJECT-pgdata'].FileSystemId | [0]" --output text)"
if [ "$FS_ID" = None ]; then
  FS_ID="$(aws efs create-file-system --encrypted --performance-mode generalPurpose \
    --throughput-mode bursting --tags "Key=Name,Value=$PROJECT-pgdata" "Key=Project,Value=$PROJECT" \
    --query FileSystemId --output text)"
fi
until [ "$(aws efs describe-file-systems --file-system-id "$FS_ID" \
          --query 'FileSystems[0].LifeCycleState' --output text)" = available ]; do sleep 5; done
for subnet in "$SUBNET_A" "$SUBNET_B"; do
  if [ "$(aws efs describe-mount-targets --file-system-id "$FS_ID" \
        --query "length(MountTargets[?SubnetId=='$subnet'])" --output text)" = 0 ]; then
    aws efs create-mount-target --file-system-id "$FS_ID" --subnet-id "$subnet" \
      --security-groups "$SG_EFS" >/dev/null
  fi
done
until [ "$(aws efs describe-mount-targets --file-system-id "$FS_ID" \
          --query "length(MountTargets[?LifeCycleState!='available'])" --output text)" = 0 ]; do sleep 5; done
# The db container sees /pgdata as the postgres user (uid 999).
AP_ID="$(aws efs describe-access-points --file-system-id "$FS_ID" \
  --query 'AccessPoints[0].AccessPointId' --output text)"
if [ "$AP_ID" = None ]; then
  AP_ID="$(aws efs create-access-point --file-system-id "$FS_ID" \
    --posix-user Uid=999,Gid=999 \
    --root-directory 'Path=/pgdata,CreationInfo={OwnerUid=999,OwnerGid=999,Permissions=700}' \
    --tags "Key=Project,Value=$PROJECT" --query AccessPointId --output text)"
fi

log "ECS cluster with Service Connect (tiers find each other by name, like in Compose)"
# The first time ECS is used in an account, its service role must exist first.
aws iam create-service-linked-role --aws-service-name ecs.amazonaws.com >/dev/null 2>&1 || true
for attempt in $(seq 1 12); do
  [ "$(aws ecs describe-clusters --clusters "$CLUSTER" \
        --query 'clusters[0].status' --output text)" = ACTIVE ] && break
  aws ecs create-cluster --cluster-name "$CLUSTER" --service-connect-defaults "namespace=$NAMESPACE" \
    --tags "key=Project,value=$PROJECT" >/dev/null 2>&1 && break
  [ "$attempt" = 12 ] && die "Could not create the ECS cluster (is the ECS service-linked role ready?)."
  sleep 10
done
for attempt in $(seq 1 36); do   # wait while the cluster finishes setting up
  [ "$(aws ecs describe-clusters --clusters "$CLUSTER" \
        --query 'clusters[0].status' --output text)" = ACTIVE ] && break
  [ "$attempt" = 36 ] && die "ECS cluster $CLUSTER did not become ACTIVE."
  sleep 5
done

# --- Task definitions: 0.25 vCPU and 512 MB each, the smallest size ---
logs() {
  echo "{\"logDriver\":\"awslogs\",\"options\":{\"awslogs-group\":\"$LOG_GROUP\",\"awslogs-region\":\"$AWS_DEFAULT_REGION\",\"awslogs-stream-prefix\":\"$1\"}}"
}
register() {   # tier container-json [volumes-json]
  aws ecs register-task-definition --cli-input-json "{
    \"family\": \"$PROJECT-$1\",
    \"networkMode\": \"awsvpc\",
    \"requiresCompatibilities\": [\"FARGATE\"],
    \"runtimePlatform\": {\"cpuArchitecture\": \"X86_64\", \"operatingSystemFamily\": \"LINUX\"},
    \"cpu\": \"256\", \"memory\": \"512\",
    \"executionRoleArn\": \"$EXEC_ROLE_ARN\",
    \"containerDefinitions\": [$2],
    \"volumes\": ${3:-[]},
    \"tags\": [{\"key\": \"Project\", \"value\": \"$PROJECT\"}]
  }" >/dev/null
}

register db "{
  \"name\": \"db\", \"image\": \"$REGISTRY/$PROJECT-db:latest\", \"essential\": true,
  \"portMappings\": [{\"name\": \"db\", \"containerPort\": 5432, \"protocol\": \"tcp\"}],
  \"environment\": [
    {\"name\": \"POSTGRES_DB\", \"value\": \"$DB_NAME\"},
    {\"name\": \"POSTGRES_USER\", \"value\": \"$DB_USER\"},
    {\"name\": \"PGDATA\", \"value\": \"/var/lib/postgresql/data/pgdata\"}],
  \"secrets\": [{\"name\": \"POSTGRES_PASSWORD\", \"valueFrom\": \"$SSM_ARN/postgres-password\"}],
  \"mountPoints\": [{\"sourceVolume\": \"pgdata\", \"containerPath\": \"/var/lib/postgresql/data\"}],
  \"healthCheck\": {\"command\": [\"CMD-SHELL\", \"pg_isready -U $DB_USER -d $DB_NAME\"],
                    \"interval\": 10, \"timeout\": 5, \"retries\": 5, \"startPeriod\": 60},
  \"logConfiguration\": $(logs db)
}" "[{\"name\": \"pgdata\", \"efsVolumeConfiguration\": {\"fileSystemId\": \"$FS_ID\",
      \"transitEncryption\": \"ENABLED\", \"authorizationConfig\": {\"accessPointId\": \"$AP_ID\", \"iam\": \"DISABLED\"}}}]"

register cache "{
  \"name\": \"cache\", \"image\": \"public.ecr.aws/docker/library/redis:7-alpine\", \"essential\": true,
  \"portMappings\": [{\"name\": \"cache\", \"containerPort\": 6379, \"protocol\": \"tcp\"}],
  \"command\": [\"sh\", \"-c\", \"exec redis-server --requirepass \\\"\$REDISCLI_AUTH\\\" --maxmemory 64mb --maxmemory-policy allkeys-lru\"],
  \"secrets\": [{\"name\": \"REDISCLI_AUTH\", \"valueFrom\": \"$SSM_ARN/redis-password\"}],
  \"healthCheck\": {\"command\": [\"CMD\", \"redis-cli\", \"ping\"], \"interval\": 10, \"timeout\": 5, \"retries\": 5},
  \"logConfiguration\": $(logs cache)
}"

register api "{
  \"name\": \"api\", \"image\": \"$REGISTRY/$PROJECT-api:latest\", \"essential\": true,
  \"portMappings\": [{\"name\": \"api\", \"containerPort\": 8000, \"protocol\": \"tcp\"}],
  \"environment\": [{\"name\": \"CACHE_ENABLED\", \"value\": \"true\"}, {\"name\": \"GUNICORN_WORKERS\", \"value\": \"3\"}],
  \"secrets\": [
    {\"name\": \"DATABASE_URL\", \"valueFrom\": \"$SSM_ARN/database-url\"},
    {\"name\": \"REDIS_URL\", \"valueFrom\": \"$SSM_ARN/redis-url\"}],
  \"healthCheck\": {\"command\": [\"CMD\", \"python\", \"-c\", \"import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/api/health', timeout=2)\"],
                    \"interval\": 10, \"timeout\": 5, \"retries\": 3, \"startPeriod\": 20},
  \"logConfiguration\": $(logs api)
}"

register web "{
  \"name\": \"web\", \"image\": \"$REGISTRY/$PROJECT-web:latest\", \"essential\": true,
  \"portMappings\": [{\"name\": \"web\", \"containerPort\": 8080, \"protocol\": \"tcp\"}],
  \"environment\": [{\"name\": \"API_UPSTREAM\", \"value\": \"api:8000\"}],
  \"healthCheck\": {\"command\": [\"CMD-SHELL\", \"wget -q -O /dev/null http://127.0.0.1:8080/nginx-health || exit 1\"],
                    \"interval\": 10, \"timeout\": 5, \"retries\": 3},
  \"logConfiguration\": $(logs web)
}"

# --- Services, data tiers first so each name exists before the tiers that use it ---
sg_for() { case "$1" in web) echo "$SG_WEB" ;; api) echo "$SG_API" ;; db) echo "$SG_DB" ;; cache) echo "$SG_CACHE" ;; esac; }
connect_for() {   # db, cache and api publish a name. web only connects.
  case "$1" in
    web) echo "{\"enabled\":true,\"namespace\":\"$NAMESPACE\"}" ;;
    *)   local port; port="$(case "$1" in db) echo 5432 ;; cache) echo 6379 ;; api) echo 8000 ;; esac)"
         echo "{\"enabled\":true,\"namespace\":\"$NAMESPACE\",\"services\":[{\"portName\":\"$1\",\"discoveryName\":\"$1\",\"clientAliases\":[{\"port\":$port,\"dnsName\":\"$1\"}]}]}" ;;
  esac
}

for tier in $TIERS; do
  status="$(aws ecs describe-services --cluster "$CLUSTER" --services "$tier" \
    --query 'services[0].status' --output text 2>/dev/null || true)"
  if [ "$status" = ACTIVE ]; then
    log "Redeploying service $tier"
    aws ecs update-service --cluster "$CLUSTER" --service "$tier" --task-definition "$PROJECT-$tier" \
      --force-new-deployment >/dev/null
  else
    log "Creating service $tier"
    # Never run two db copies at once: they would share one data directory.
    deploy_cfg='maximumPercent=200,minimumHealthyPercent=100'
    [ "$tier" = db ] && deploy_cfg='maximumPercent=100,minimumHealthyPercent=0'
    aws ecs create-service --cluster "$CLUSTER" --service-name "$tier" \
      --task-definition "$PROJECT-$tier" --desired-count 1 --launch-type FARGATE \
      --deployment-configuration "$deploy_cfg" \
      --network-configuration "awsvpcConfiguration={subnets=[$SUBNET_A,$SUBNET_B],securityGroups=[$(sg_for "$tier")],assignPublicIp=ENABLED}" \
      --service-connect-configuration "$(connect_for "$tier")" \
      --tags "key=Project,value=$PROJECT" --propagate-tags SERVICE >/dev/null
  fi
  echo "  waiting for $tier to become healthy..."
  aws ecs wait services-stable --cluster "$CLUSTER" --services "$tier"
done

TASK="$(aws ecs list-tasks --cluster "$CLUSTER" --service-name web --desired-status RUNNING \
  --query 'taskArns[0]' --output text)"
ENI="$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK" \
  --query "tasks[0].attachments[?type=='ElasticNetworkInterface'] | [0].details[?name=='networkInterfaceId'].value | [0]" \
  --output text)"
WEB_IP="$(aws ec2 describe-network-interfaces --network-interface-ids "$ENI" \
  --query 'NetworkInterfaces[0].Association.PublicIp' --output text)"

log "Waiting for the app at http://$WEB_IP:8080"
for _ in $(seq 1 30); do
  curl -fsS -m 5 "http://$WEB_IP:8080/api/health" && break
  sleep 2
done
echo
log "Done. Open http://$WEB_IP:8080   (tear down with: bash aws/teardown.sh)"

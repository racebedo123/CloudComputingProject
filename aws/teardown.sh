#!/usr/bin/env bash
# Deletes everything the AWS scripts created, so nothing keeps billing.
source "$(dirname "$0")/lib.sh"

VPC_ID="$(aws ec2 describe-vpcs --filters "Name=tag:Project,Values=$PROJECT" \
  --query 'Vpcs[0].VpcId' --output text)"

ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"

# --- ECS services and cluster ---
if [ "$(aws ecs describe-clusters --clusters "$PROJECT" --query 'clusters[0].status' --output text)" = ACTIVE ]; then
  SERVICES="$(aws ecs list-services --cluster "$PROJECT" --query 'serviceArns' --output text)"
  if [ -n "$SERVICES" ]; then
    for svc in $SERVICES; do
      log "Deleting ECS service ${svc##*/}"
      aws ecs delete-service --cluster "$PROJECT" --service "$svc" --force >/dev/null
    done
    aws ecs wait services-inactive --cluster "$PROJECT" --services $SERVICES
  fi
  log "Deleting ECS cluster $PROJECT"
  aws ecs delete-cluster --cluster "$PROJECT" >/dev/null
fi

for ns in $(aws servicediscovery list-namespaces \
    --query "Namespaces[?Name=='$PROJECT'].Id" --output text); do
  for sd in $(aws servicediscovery list-services --filters "Name=NAMESPACE_ID,Values=$ns" \
      --query 'Services[].Id' --output text); do
    aws servicediscovery delete-service --id "$sd" >/dev/null 2>&1 || true
  done
  log "Deleting Service Connect namespace $ns"
  # The namespace is free, and AmazonECS_FullAccess can't delete it,
  # so a missing permission only warns instead of stopping the teardown.
  aws servicediscovery delete-namespace --id "$ns" >/dev/null 2>&1 \
    || echo "  (skipped: needs servicediscovery:DeleteNamespace; it's free, and ecs_up.sh reuses it)"
done

for td in $(aws ecs list-task-definitions --family-prefix "$PROJECT-" --query 'taskDefinitionArns' --output text); do
  aws ecs deregister-task-definition --task-definition "$td" >/dev/null
done

for repo in $(aws ecr describe-repositories \
    --query "repositories[?starts_with(repositoryName, '$PROJECT-')].repositoryName" --output text); do
  log "Deleting ECR repository $repo (and its images)"
  aws ecr delete-repository --repository-name "$repo" --force >/dev/null
done

# --- EFS (the container version's database storage) ---
for fs in $(aws efs describe-file-systems \
    --query "FileSystems[?Name=='$PROJECT-pgdata'].FileSystemId" --output text); do
  log "Deleting EFS file system $fs"
  for ap in $(aws efs describe-access-points --file-system-id "$fs" --query 'AccessPoints[].AccessPointId' --output text); do
    aws efs delete-access-point --access-point-id "$ap"
  done
  for mt in $(aws efs describe-mount-targets --file-system-id "$fs" --query 'MountTargets[].MountTargetId' --output text); do
    aws efs delete-mount-target --mount-target-id "$mt"
  done
  until [ "$(aws efs describe-mount-targets --file-system-id "$fs" --query 'length(MountTargets)' --output text)" = 0 ]; do
    sleep 5
  done
  aws efs delete-file-system --file-system-id "$fs"
done

# --- Secrets, logs, IAM role ---
PARAMS="$(aws ssm get-parameters-by-path --path "/$PROJECT" --query 'Parameters[].Name' --output text)"
if [ -n "$PARAMS" ]; then
  log "Deleting SSM parameters"
  aws ssm delete-parameters --names $PARAMS >/dev/null
fi

if [ "$(aws logs describe-log-groups --log-group-name-prefix "/ecs/$PROJECT" --query 'length(logGroups)' --output text)" != 0 ]; then
  log "Deleting log group /ecs/$PROJECT"
  aws logs delete-log-group --log-group-name "/ecs/$PROJECT"
fi

ROLE="$PROJECT-ecs-execution"
if aws iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  log "Deleting IAM role $ROLE"
  aws iam delete-role-policy --role-name "$ROLE" --policy-name read-project-secrets 2>/dev/null || true
  aws iam detach-role-policy --role-name "$ROLE" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy 2>/dev/null || true
  aws iam delete-role --role-name "$ROLE"
fi

# --- EC2 instances (their disks are deleted with them) ---
IDS="$(aws ec2 describe-instances --filters "Name=tag:Project,Values=$PROJECT" \
  Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId' --output text)"
if [ -n "$IDS" ]; then
  log "Terminating instances: $IDS"
  aws ec2 terminate-instances --instance-ids $IDS >/dev/null
  aws ec2 wait instance-terminated --instance-ids $IDS
fi

if [ "$(aws ec2 describe-key-pairs --filters "Name=key-name,Values=$KEY_NAME" \
      --query 'length(KeyPairs)' --output text)" != 0 ]; then
  log "Deleting key pair $KEY_NAME"
  aws ec2 delete-key-pair --key-name "$KEY_NAME" >/dev/null
fi
rm -f "$KEY_FILE" "$KNOWN_HOSTS"

# --- Network ---
if [ "$VPC_ID" != None ]; then
  # The groups refer to each other, so remove their rules first.
  SGS="$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" \
    --query "SecurityGroups[?GroupName!='default'].GroupId" --output text)"
  for sg in $SGS; do
    rules="$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$sg" \
      --query 'SecurityGroupRules[?!IsEgress].SecurityGroupRuleId' --output text)"
    [ -n "$rules" ] && aws ec2 revoke-security-group-ingress --group-id "$sg" \
      --security-group-rule-ids $rules >/dev/null
  done
  for sg in $SGS; do
    log "Deleting security group $sg"
    for _ in $(seq 1 30); do   # stopped tasks can hold a group for a short while
      aws ec2 delete-security-group --group-id "$sg" >/dev/null 2>&1 && break
      sleep 10
    done
  done

  for subnet in $(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" \
      --query 'Subnets[].SubnetId' --output text); do
    log "Deleting subnet $subnet"
    aws ec2 delete-subnet --subnet-id "$subnet"
  done

  for rtb in $(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC_ID" \
      "Name=tag:Project,Values=$PROJECT" --query 'RouteTables[].RouteTableId' --output text); do
    log "Deleting route table $rtb"
    aws ec2 delete-route-table --route-table-id "$rtb"
  done

  for igw in $(aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=$VPC_ID" \
      --query 'InternetGateways[].InternetGatewayId' --output text); do
    log "Deleting internet gateway $igw"
    aws ec2 detach-internet-gateway --internet-gateway-id "$igw" --vpc-id "$VPC_ID"
    aws ec2 delete-internet-gateway --internet-gateway-id "$igw"
  done

  log "Deleting VPC $VPC_ID"
  aws ec2 delete-vpc --vpc-id "$VPC_ID"
fi

log "Teardown complete."

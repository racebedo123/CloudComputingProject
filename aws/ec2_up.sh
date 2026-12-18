#!/usr/bin/env bash
# VM version on AWS: one EC2 instance per tier, set up by the same Ansible roles
# as the local VMs. Safe to re-run.
source "$(dirname "$0")/lib.sh"
load_env

ensure_network

log "Security groups (mirror the VMs' ufw rules; SSH only from this machine's IP)"
ADMIN_CIDR="$(my_ip)/32"
SG_WEB="$(ensure_sg "$PROJECT-ec2-web" "Nginx: 8080 from anywhere")"
SG_API="$(ensure_sg "$PROJECT-ec2-api" "API: 8000 from the web tier")"
SG_DB="$(ensure_sg "$PROJECT-ec2-db" "PostgreSQL: 5432 from the API tier")"
SG_CACHE="$(ensure_sg "$PROJECT-ec2-cache" "Redis: 6379 from the API tier")"
allow "$SG_WEB" 8080 0.0.0.0/0
allow "$SG_API" 8000 "$SG_WEB"
allow "$SG_DB" 5432 "$SG_API"
allow "$SG_CACHE" 6379 "$SG_API"
for sg in "$SG_WEB" "$SG_API" "$SG_DB" "$SG_CACHE"; do allow "$sg" 22 "$ADMIN_CIDR"; done

log "SSH key pair"
if [ "$(aws ec2 describe-key-pairs --filters "Name=key-name,Values=$KEY_NAME" \
      --query 'length(KeyPairs)' --output text)" = 0 ]; then
  aws ec2 create-key-pair --key-name "$KEY_NAME" --key-type ed25519 \
    --tag-specifications "$(tags key-pair "$KEY_NAME")" \
    --query KeyMaterial --output text | tr -d '\r' > "$KEY_FILE"   # strip Windows line endings
  chmod 600 "$KEY_FILE"
elif [ ! -f "$KEY_FILE" ]; then
  die "Key pair $KEY_NAME exists in AWS but $KEY_FILE is missing. Run aws/teardown.sh and start again."
fi

AMI_ID="$(aws ssm get-parameter \
  --name /aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id \
  --query Parameter.Value --output text)"

sg_for() { case "$1" in web) echo "$SG_WEB" ;; api) echo "$SG_API" ;; db) echo "$SG_DB" ;; cache) echo "$SG_CACHE" ;; esac; }
instance_id() {
  aws ec2 describe-instances --filters "Name=tag:Project,Values=$PROJECT" "Name=tag:Name,Values=$PROJECT-$1" \
    Name=instance-state-name,Values=pending,running,stopping,stopped \
    --query 'Reservations[0].Instances[0].InstanceId' --output text
}

log "Instances ($INSTANCE_TYPE, Ubuntu 24.04, $AMI_ID)"
IDS=()
for tier in $TIERS; do
  id="$(instance_id "$tier")"
  if [ "$id" = None ]; then
    # Encrypted disk, IMDSv2 required, and "standard" CPU credits so a busy
    # instance slows down instead of adding charges.
    id="$(aws ec2 run-instances --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" \
      --key-name "$KEY_NAME" --subnet-id "$SUBNET_A" --private-ip-address "$(ec2_ip "$tier")" \
      --security-group-ids "$(sg_for "$tier")" \
      --credit-specification CpuCredits=standard \
      --metadata-options HttpTokens=required,HttpEndpoint=enabled \
      --block-device-mappings 'DeviceName=/dev/sda1,Ebs={VolumeSize=8,VolumeType=gp3,Encrypted=true,DeleteOnTermination=true}' \
      --tag-specifications "$(tags instance "$PROJECT-$tier")" "$(tags volume "$PROJECT-$tier")" \
      --query 'Instances[0].InstanceId' --output text)"
    echo "  $tier: created $id"
  else
    echo "  $tier: exists $id"
    aws ec2 start-instances --instance-ids "$id" >/dev/null 2>&1 || true
  fi
  IDS+=("$id")
done
aws ec2 wait instance-running --instance-ids "${IDS[@]}"

public_ip() {
  aws ec2 describe-instances --instance-ids "$(instance_id "$1")" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text
}

log "Packaging the repo (without .git, .env, virtualenvs or keys)"
BUNDLE="$(mktemp -d)/expense-src.tgz"
tar -czf "$BUNDLE" -C "$REPO_ROOT" \
  --exclude=.git --exclude=.venv --exclude=.env --exclude=.vagrant --exclude='*.pem' \
  --exclude=.known_hosts --exclude=__pycache__ --exclude=.pytest_cache .

SECRETS="{\"db_password\": \"$POSTGRES_PASSWORD\", \"redis_password\": \"$REDIS_PASSWORD\"}"

for tier in $TIERS; do
  ip="$(public_ip "$tier")"
  log "Configuring $tier ($ip) with Ansible"
  for attempt in $(seq 1 30); do
    ssh $(ssh_opts) "$SSH_USER@$ip" true 2>/dev/null && break
    [ "$attempt" = 30 ] && die "SSH to $tier ($ip) never came up."
    sleep 5
  done
  scp -q $(ssh_opts) "$BUNDLE" "$SSH_USER@$ip:/tmp/expense-src.tgz"
  scp -q $(ssh_opts) "$REPO_ROOT/aws/ec2_provision.sh" "$SSH_USER@$ip:/tmp/ec2_provision.sh"
  printf '%s' "$SECRETS" | ssh $(ssh_opts) "$SSH_USER@$ip" "bash /tmp/ec2_provision.sh $tier"
done
rm -rf "$(dirname "$BUNDLE")"

WEB_IP="$(public_ip web)"
log "Waiting for the app at http://$WEB_IP:8080"
for _ in $(seq 1 30); do
  curl -fsS -m 5 "http://$WEB_IP:8080/api/health" && break
  sleep 2
done
echo
log "Done. Open http://$WEB_IP:8080   (tear down with: bash aws/teardown.sh)"

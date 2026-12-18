# Settings and helpers shared by the AWS scripts (sourced, not run directly).
# Everything is tagged Project=expense-tracker so teardown.sh can find it.

set -euo pipefail
export MSYS_NO_PATHCONV=1   # stop Git Bash rewriting arguments like /aws/service/...
export AWS_PAGER=""

REGION="${AWS_REGION:-$(aws configure get region 2>/dev/null || true)}"
export AWS_DEFAULT_REGION="${REGION:-us-east-2}"

PROJECT=expense-tracker
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

VPC_CIDR=10.20.0.0/16
SUBNET_A_CIDR=10.20.1.0/24   # EC2 instances and ECS tasks
SUBNET_B_CIDR=10.20.2.0/24   # a second zone, for ECS

INSTANCE_TYPE=t3.micro
KEY_NAME="$PROJECT-key"
KEY_FILE="$REPO_ROOT/aws/$KEY_NAME.pem"          # gitignored (*.pem)
KNOWN_HOSTS="$REPO_ROOT/aws/.known_hosts"          # gitignored
SSH_USER=ubuntu
TIERS="db cache api web"                           # data tiers first

# Fixed private IPs, matching ansible/inventories/aws/hosts.yml.
ec2_ip() {
  case "$1" in
    web) echo 10.20.1.10 ;; api) echo 10.20.1.11 ;;
    db) echo 10.20.1.12 ;; cache) echo 10.20.1.13 ;;
  esac
}

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

tags() { echo "ResourceType=$1,Tags=[{Key=Project,Value=$PROJECT},{Key=Name,Value=$2}]"; }

# Read the passwords from .env, the same file Compose and Vagrant use.
load_env() {
  [ -f "$REPO_ROOT/.env" ] || die "Missing .env: copy .env.example to .env and set the passwords."
  POSTGRES_PASSWORD="$(sed -n 's/^POSTGRES_PASSWORD=//p' "$REPO_ROOT/.env" | tr -d '\r')"
  REDIS_PASSWORD="$(sed -n 's/^REDIS_PASSWORD=//p' "$REPO_ROOT/.env" | tr -d '\r')"
  [ -n "$POSTGRES_PASSWORD" ] && [ -n "$REDIS_PASSWORD" ] || die ".env must set POSTGRES_PASSWORD and REDIS_PASSWORD."
  case "$POSTGRES_PASSWORD$REDIS_PASSWORD" in *change-me*) die "Replace the change-me passwords in .env first." ;; esac
}

# --- Network: a VPC, two public subnets and an internet gateway (no NAT Gateway, to save cost) ---
ensure_network() {
  VPC_ID="$(aws ec2 describe-vpcs --filters "Name=tag:Project,Values=$PROJECT" \
    --query 'Vpcs[0].VpcId' --output text)"
  if [ "$VPC_ID" = None ]; then
    log "Creating VPC $VPC_CIDR"
    VPC_ID="$(aws ec2 create-vpc --cidr-block "$VPC_CIDR" \
      --tag-specifications "$(tags vpc "$PROJECT-vpc")" --query Vpc.VpcId --output text)"
    aws ec2 wait vpc-available --vpc-ids "$VPC_ID"
    aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames
  fi

  IGW_ID="$(aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=$VPC_ID" \
    --query 'InternetGateways[0].InternetGatewayId' --output text)"
  if [ "$IGW_ID" = None ]; then
    log "Creating internet gateway"
    IGW_ID="$(aws ec2 create-internet-gateway \
      --tag-specifications "$(tags internet-gateway "$PROJECT-igw")" \
      --query InternetGateway.InternetGatewayId --output text)"
    aws ec2 attach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID"
  fi

  RTB_ID="$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC_ID" \
    "Name=tag:Project,Values=$PROJECT" --query 'RouteTables[0].RouteTableId' --output text)"
  if [ "$RTB_ID" = None ]; then
    log "Creating public route table"
    RTB_ID="$(aws ec2 create-route-table --vpc-id "$VPC_ID" \
      --tag-specifications "$(tags route-table "$PROJECT-public")" \
      --query RouteTable.RouteTableId --output text)"
    aws ec2 create-route --route-table-id "$RTB_ID" --destination-cidr-block 0.0.0.0/0 \
      --gateway-id "$IGW_ID" >/dev/null
  fi

  local azs; read -r -a azs <<<"$(aws ec2 describe-availability-zones \
    --filters Name=state,Values=available Name=zone-type,Values=availability-zone \
    --query 'AvailabilityZones[0:2].ZoneName' --output text)"
  SUBNET_A="$(ensure_subnet "$SUBNET_A_CIDR" "${azs[0]}" "$PROJECT-public-a")"
  SUBNET_B="$(ensure_subnet "$SUBNET_B_CIDR" "${azs[1]}" "$PROJECT-public-b")"
}

ensure_subnet() {   # cidr az name -> subnet id
  local id
  id="$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" "Name=cidr-block,Values=$1" \
    --query 'Subnets[0].SubnetId' --output text)"
  if [ "$id" = None ]; then
    log "Creating subnet $1 in $2" >&2
    id="$(aws ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block "$1" --availability-zone "$2" \
      --tag-specifications "$(tags subnet "$3")" --query Subnet.SubnetId --output text)"
    aws ec2 modify-subnet-attribute --subnet-id "$id" --map-public-ip-on-launch
    aws ec2 associate-route-table --route-table-id "$RTB_ID" --subnet-id "$id" >/dev/null
  fi
  echo "$id"
}

# --- Security groups ---
ensure_sg() {   # name description -> group id
  local id
  id="$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$1" \
    --query 'SecurityGroups[0].GroupId' --output text)"
  if [ "$id" = None ]; then
    id="$(aws ec2 create-security-group --vpc-id "$VPC_ID" --group-name "$1" --description "$2" \
      --tag-specifications "$(tags security-group "$1")" --query GroupId --output text)"
  fi
  echo "$id"
}

allow() {   # group-id port source (a CIDR or a group id). Skips rules that already exist.
  local perm out
  case "$3" in
    sg-*) perm="IpProtocol=tcp,FromPort=$2,ToPort=$2,UserIdGroupPairs=[{GroupId=$3}]" ;;
    *)    perm="IpProtocol=tcp,FromPort=$2,ToPort=$2,IpRanges=[{CidrIp=$3}]" ;;
  esac
  out="$(aws ec2 authorize-security-group-ingress --group-id "$1" --ip-permissions "$perm" 2>&1)" \
    || case "$out" in *InvalidPermission.Duplicate*) ;; *) echo "$out" >&2; return 1 ;; esac
}

my_ip() { curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]'; }

ssh_opts() {
  echo "-i $KEY_FILE -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$KNOWN_HOSTS -o ConnectTimeout=10 -o BatchMode=yes"
}

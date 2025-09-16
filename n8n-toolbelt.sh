#!/usr/bin/env bash
set -euo pipefail

# Auto-load environment from .env if present (explicit and predictable)
if [[ -f .env ]]; then
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a
fi

# =========================
# Config (EDIT THESE ONCE)
# =========================
AWS_REGION="${AWS_REGION:-ap-southeast-1}"
AWS_PROFILE="${AWS_PROFILE:-myprofile}" # leave empty to use default creds
AZ="${AZ:-ap-southeast-1c}"             # where your data volume lives & where SubnetId must be
STACK_DATA="n8n-data"                   # cloudformation persistent data stack name
STACK_RUN="n8n-run"                     # cloudformation ephemeral run stack name

# n8n behavior flags
# Controls env access from Code node/expressions (CFN param: N8nBlockEnvAccessInNode)
N8N_BLOCK_ENV_ACCESS_IN_NODE="${N8N_BLOCK_ENV_ACCESS_IN_NODE:-false}"    # 'true' to block, 'false' to allow
N8N_IMAGE_TAG="${N8N_IMAGE_TAG:-1.110.1}"

# Your network & DNS (PLACEHOLDERS — set these!)
VPC_ID="${VPC_ID:-vpc-xxxxxxxx}"                  # REQUIRED (replace with your VPC ID)
SUBNET_ID="${SUBNET_ID:-subnet-xxxxxxxx}"        # REQUIRED (must be in AZ above)
HOSTED_ZONE_ID="${HOSTED_ZONE_ID:-ZXXXXXXXXXXXXXX}" # REQUIRED (HostedZoneId of your domain)
FQDN="${FQDN:-n8n.example.com}"                   # DNS A record name
VPN_CIDR="${VPN_CIDR:-203.0.113.0/32}"            # allow-list inbound (replace with your IP/CIDR)

# Elastic IP handling
EXISTING_EIP_ALLOC_ID="${EXISTING_EIP_ALLOC_ID:-}" # Optional AllocationId (eipalloc-xxxx) to reuse an EIP

# Storage sizes
DATA_VOL_SIZE_GIB="${DATA_VOL_SIZE_GIB:-30}"
ROOT_VOL_SIZE_GIB="${ROOT_VOL_SIZE_GIB:-12}"

# Template file paths
TPL_DATA="templates/n8n-data.yml"
TPL_RUN="templates/n8n-run-arm-route53.yml"

# =========================
# Helpers
# =========================
aws() { command aws ${AWS_PROFILE:+--profile "$AWS_PROFILE"} --region "$AWS_REGION" "$@"; }
say() { printf "\033[1m%s\033[0m\n" "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || die "Missing dependency: $1"; }

check_placeholders() {
  local bad=()
  [[ "$VPC_ID" == "vpc-xxxxxxxx" ]] && bad+=(VPC_ID)
  [[ "$SUBNET_ID" == "subnet-xxxxxxxx" ]] && bad+=(SUBNET_ID)
  [[ "$HOSTED_ZONE_ID" == "ZXXXXXXXXXXXXXX" ]] && bad+=(HOSTED_ZONE_ID)
  [[ "$FQDN" == "n8n.example.com" ]] && bad+=(FQDN)
  [[ "$VPN_CIDR" == "203.0.113.0/32" ]] && bad+=(VPN_CIDR)
  if (( ${#bad[@]} > 0 )); then
    die "Please set these placeholders in n8n-toolbelt.sh: ${bad[*]}"
  fi
}

get_data_volume_id() {
  aws cloudformation describe-stacks --stack-name "$STACK_DATA" \
    --query "Stacks[0].Outputs[?OutputKey=='VolumeId'].OutputValue" --output text
}

get_run_output() {
  local key="$1"
  aws cloudformation describe-stacks --stack-name "$STACK_RUN" \
    --query "Stacks[0].Outputs[?OutputKey=='$key'].OutputValue" --output text 2>/dev/null || true
}

cmd_init_data() {
  need aws; need jq; need dig
  aws sts get-caller-identity >/dev/null || die "AWS credentials/region not working"

  # Optional: allow overriding data template path
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --template-data)
        shift; [[ -n "${1:-}" ]] || die "--template-data requires a path"; TPL_DATA="$1"; shift ;;
      *) die "Unknown option for init-data: $1" ;;
    esac
  done
  [[ -f "$TPL_DATA" ]] || die "Template not found: $TPL_DATA"

  say "Creating/Updating persistent data stack: $STACK_DATA"
  aws cloudformation deploy \
    --template-file "$TPL_DATA" \
    --stack-name "$STACK_DATA" \
    --parameter-overrides DataVolumeSizeGiB="$DATA_VOL_SIZE_GIB" AvailabilityZone="$AZ"

  say "Deploy finished. Fetching VolumeId…"
  local vol
  vol="$(get_data_volume_id)"
  [[ -n "$vol" && "$vol" != "None" ]] || die "VolumeId not found in stack outputs"
  say "Data volume ready: $vol (AZ=$AZ, Size=${DATA_VOL_SIZE_GIB}GiB, gp3, Retain=on)"
}

cmd_run() {
  need aws; need jq; need dig
  check_placeholders

  local vol alloc_flag alloc_id block_env generic_timezone tz
  block_env="$N8N_BLOCK_ENV_ACCESS_IN_NODE"
  generic_timezone=""; tz=""

  # Parse optional flags
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --block-env) shift; [[ "${1:-}" =~ ^(true|false)$ ]] || die "--block-env requires true|false"; block_env="$1"; shift ;;
      --generic-timezone|--generic_timezone) shift; [[ -n "${1:-}" ]] || die "--generic-timezone requires a value"; generic_timezone="$1"; shift ;;
      --tz) shift; [[ -n "${1:-}" ]] || die "--tz requires a value"; tz="$1"; shift ;;
      --image-tag) shift; [[ -n "${1:-}" ]] || die "--image-tag requires a value (e.g., 1.110.1)"; N8N_IMAGE_TAG="$1"; shift ;;
      --template-run) shift; [[ -n "${1:-}" ]] || die "--template-run requires a path"; TPL_RUN="$1"; shift ;;
      --template-data) shift; [[ -n "${1:-}" ]] || die "--template-data requires a path"; TPL_DATA="$1"; shift ;;
      *) die "Unknown option for run: $1" ;;
    esac
  done
  [[ -f "$TPL_RUN" ]] || die "Run template not found: $TPL_RUN"
  [[ -f "$TPL_DATA" ]] || die "Data template not found: $TPL_DATA"

  vol="$(get_data_volume_id)"
  [[ -n "$vol" && "$vol" != "None" ]] || die "Data volume not found. Run: $0 init-data"

  alloc_flag="true"
  alloc_id="${EXISTING_EIP_ALLOC_ID}"
  if [[ -z "$alloc_id" ]]; then
    say "No EXISTING_EIP_ALLOC_ID provided; run stack will allocate a NEW EIP."
  else
    say "Reusing existing EIP AllocationId: $alloc_id"
  fi

  [[ "$VPC_ID" == vpc-* ]] || die "Set VPC_ID at top of script"
  [[ "$SUBNET_ID" == subnet-* ]] || die "Set SUBNET_ID at top of script"
  [[ -n "$HOSTED_ZONE_ID" ]] || die "Set HOSTED_ZONE_ID at top of script"

  # Build parameter overrides
  local params
  params=(
    "VpcId=$VPC_ID" "SubnetId=$SUBNET_ID" "AllowedIpCidr=$VPN_CIDR" "ExistingVolumeId=$vol"
    "RecordName=$FQDN" "HostedZoneId=$HOSTED_ZONE_ID" "AllocateEip=$alloc_flag"
    "ExistingAllocationId=$alloc_id" "N8nBlockEnvAccessInNode=$block_env" "N8nImageTag=$N8N_IMAGE_TAG"
  )
  [[ -n "$generic_timezone" ]] && params+=("GenericTimezone=$generic_timezone")
  [[ -n "$tz" ]] && params+=("Tz=$tz")

  say "Deploying run stack: $STACK_RUN"
  aws cloudformation deploy \
    --template-file "$TPL_RUN" \
    --stack-name "$STACK_RUN" \
    --parameter-overrides "${params[@]}" \
    --capabilities CAPABILITY_NAMED_IAM

  say "Outputs:"
  echo "  PublicIP: $(get_run_output PublicIP)"
  echo "  N8nURL  : $(get_run_output N8nURL)"
}

cmd_status() {
  say "Stacks:"
  aws cloudformation describe-stacks --query "Stacks[?StackName=='$STACK_DATA' || StackName=='$STACK_RUN'].[StackName,StackStatus,CreationTime]" --output table || true
  if aws cloudformation describe-stacks --stack-name "$STACK_RUN" >/dev/null 2>&1; then
    say "Run stack outputs:"
    echo "  PublicIP: $(get_run_output PublicIP)"
    echo "  N8nURL  : $(get_run_output N8nURL)"
  fi
  say "Route53 A record lookup:"
  dig +short "$FQDN" || true
}

cmd_destroy() {
  local create_snapshot="false" vol snap stamp

  # Parse optional flags: --create-snapshot true|false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --create-snapshot) shift; [[ "${1:-}" =~ ^(true|false)$ ]] || die "--create-snapshot requires true|false"; create_snapshot="$1"; shift ;;
      *) die "Unknown option for destroy: $1" ;;
    esac
  done

  if [[ "$create_snapshot" == "true" ]]; then
    say "Locating data volume (stack: $STACK_DATA)"
    vol="$(get_data_volume_id)"
    [[ -n "$vol" && "$vol" != "None" ]] || die "Cannot find VolumeId from $STACK_DATA"
    stamp="$(date +%Y%m%d-%H%M%S)"
    say "Creating snapshot of $vol"
    snap="$(aws ec2 create-snapshot --volume-id "$vol" --description "n8n-data snapshot $stamp" \
      --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=n8n-data-$stamp},{Key=App,Value=n8n},{Key=Stack,Value=$STACK_DATA}]" \
      --query SnapshotId --output text)"
    echo "Snapshot: $snap (waiting...)"
    aws ec2 wait snapshot-completed --snapshot-ids "$snap"
    say "Snapshot complete: $snap"
  else
    say "Skipping snapshot (use --create-snapshot true to enable)"
  fi

  local eip_ref eip_alloc eip_ip assoc res_json
  eip_ref=""; eip_alloc=""; eip_ip=""
  if aws cloudformation describe-stacks --stack-name "$STACK_RUN" >/dev/null 2>&1; then
    say "Inspecting run stack resources for NEW EIP"
    res_json="$(aws cloudformation list-stack-resources --stack-name "$STACK_RUN")"
    eip_ref="$(echo "$res_json" | jq -r '.StackResourceSummaries[]? | select(.LogicalResourceId=="EipNew") | .PhysicalResourceId' || true)"
    if [[ -n "$eip_ref" && "$eip_ref" != "null" ]]; then
      if [[ "$eip_ref" == eipalloc-* ]]; then eip_alloc="$eip_ref"; else eip_ip="$eip_ref"; eip_alloc="$(aws ec2 describe-addresses --public-ips "$eip_ip" --query 'Addresses[0].AllocationId' --output text 2>/dev/null || true)"; [[ "$eip_alloc" == "None" ]] && eip_alloc=""; fi
      if [[ -n "$eip_alloc" ]]; then echo "Detected newly allocated EIP AllocationId: $eip_alloc${eip_ip:+ (IP $eip_ip)}"; else echo "Detected EIP reference ($eip_ref) but could not resolve AllocationId."; fi
    else
      echo "No NEW EIP allocation found (likely reused existing EIP or no EIP)."; eip_alloc=""; eip_ip=""
    fi
  else
    echo "Run stack $STACK_RUN not found; skipping delete."
  fi

  if aws cloudformation describe-stacks --stack-name "$STACK_RUN" >/dev/null 2>&1; then
    say "Deleting run stack: $STACK_RUN"
    aws cloudformation delete-stack --stack-name "$STACK_RUN"
    aws cloudformation wait stack-delete-complete --stack-name "$STACK_RUN"
    echo "Run stack deleted."
  fi

  if [[ -n "$eip_alloc" ]]; then
    say "Checking if NEW EIP ($eip_alloc${eip_ip:+, $eip_ip}) still exists after stack deletion"
    assoc="$(aws ec2 describe-addresses --allocation-ids "$eip_alloc" --query 'Addresses[0].AssociationId' --output text 2>/dev/null || true)"
    if [[ -n "$assoc" && "$assoc" != "None" ]]; then aws ec2 disassociate-address --association-id "$assoc" || true; fi
    alloc_present="$(aws ec2 describe-addresses --allocation-ids "$eip_alloc" --query 'Addresses[0].AllocationId' --output text 2>/dev/null || true)"
    if [[ "$alloc_present" == "$eip_alloc" ]]; then aws ec2 release-address --allocation-id "$eip_alloc"; echo "Released EIP: $eip_alloc${eip_ip:+ (IP $eip_ip)}"; else echo "EIP already released by CloudFormation."; fi
  fi

  if [[ "$create_snapshot" == "true" ]]; then
    say "Done ✅  Snapshot: $snap  |  Data volume: $vol"
  else
    say "Done ✅  No snapshot created."
  fi
}

cmd_cost() {
  say "Ballpark hourly cost (ap-southeast-1, on-demand):"
  cat <<EOF
Compute (t4g.small):    ~\$0.018–\$0.020/hr
Elastic IP (IPv4):      \$0.0050/hr
EBS gp3 (42 GiB):       ~\$0.005–\$0.006/hr
-------------------------------------------
Total while running:    ~\$0.028–\$0.031/hr (excl. data egress)
EOF
}

usage() {
  cat <<EOF
Usage: $0 <command>

Commands:
  init-data [--template-data path]
                Create/upgrade the persistent gp3 volume stack (${STACK_DATA})
  run [--block-env true|false] [--generic-timezone Area/City] [--tz Area/City] \
      [--template-run path] [--template-data path]
                Launch/upgrade the ephemeral run stack (${STACK_RUN}) and attach the data volume.
                Optional:
                  --block-env true|false     Set N8N_BLOCK_ENV_ACCESS_IN_NODE (default: ${N8N_BLOCK_ENV_ACCESS_IN_NODE})
                  --generic-timezone X/Y     Set GENERIC_TIMEZONE (default: Asia/Singapore)
                  --tz X/Y                   Set TZ (default: Asia/Singapore)
                  --template-run path        Path to run stack template (default: templates/n8n-run-arm-route53.yml)
                  --template-data path       Path to data stack template (default: templates/n8n-data.yml)
  status        Show current stacks, outputs, and DNS resolution
  destroy [--create-snapshot true|false]
                Delete run stack and release any newly allocated EIP.
                Optional: create a data volume snapshot first with --create-snapshot true (default: false)
  cost          Print quick cost ballpark
EOF
}

main() {
  need aws; need jq; need dig
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    init-data) cmd_init_data "$@" ;;
    run) cmd_run "$@" ;;
    status) cmd_status "$@" ;;
    destroy) cmd_destroy "$@" ;;
    cost) cmd_cost "$@" ;;
    ""|help|-h|--help) usage ;;
    *) die "Unknown command: $cmd" ;;
  esac
}

main "$@"

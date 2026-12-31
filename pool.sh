# shellcheck shell=bash disable=SC2154 # repo_dir and ssh_hosts_dir come from ./herdhost
# `herdhost pool`: temporary EC2 workers, sourced by ./herdhost.
# Uses the AWS CLI's own configuration: AWS_PROFILE and AWS_REGION.

readonly pools_dir="$repo_dir/pools"
readonly POOL_TAG=herdhost:pool
readonly EXPIRES_TAG=herdhost:expires
readonly DEFAULT_INSTANCE_TYPE=c7i.4xlarge
readonly DEFAULT_HOURS=4
readonly DEFAULT_DISK_GIB=60
readonly DISK_MIB_PER_SECOND=500 # the default 125 leaves linkers waiting
readonly KEPT_HOURS=12
readonly KEPT_DISK_GIB=200
readonly KEPT_IDLE_MINUTES=30
readonly KEPT_MONTHLY_HOURS=80
readonly MIN_START_MINUTES=15
readonly MAX_WORKERS=99
readonly MAX_HOURS=72
readonly SSH_PORT=22
readonly UBUNTU_AMI_PARAMETER=/aws/service/canonical/ubuntu/server/24.04/stable/current
readonly PUBLIC_IP_URL=https://checkip.amazonaws.com
readonly LIVE_STATES=pending,running,stopping,stopped,shutting-down

pool_usage() {
  cat <<'USAGE'
usage: herdhost pool up <pool> <count> [--key <public-key>] [--agent-key <public-key>]...
                        [--type c7i.4xlarge] [--spot] [--hours 4] [--disk-gib 60]
                        [--subnet <subnet-id>] [--allow <cidr>]...
                        [--keep [--idle-minutes 30] [--monthly-hours 80]]
       herdhost pool start <pool>
       herdhost pool stop <pool>
       herdhost pool list
       herdhost pool down <pool> [--yes]

  up    launch <count> EC2 instances and provision each as a worker named
        <pool>-01, <pool>-02, ...: the development tools without harnesses.
        Each powers off, and so terminates, after --hours.
          --key        also let this public key log in, as admin and agent. This
                       machine uses a key made for the pool, so that agents
                       never wait for a passphrase or a password manager
          --agent-key  another public key that may log in as agent only
          --allow      another address range that may reach port 22
                       (this machine's public address always can)
          --keep       a warm builder: it stops instead of terminating, and so
                       keeps its build output. It stops when idle, after --hours
                       (default 12) at a time, and at --monthly-hours. Its disk
                       (default 200 GiB) is billed until `pool down`.
  start start a kept pool again, within its monthly hours
  stop  stop a kept pool now
  list  show every pool's instances in the current region
  down  terminate a pool's instances and remove its security group

Writes pools/<pool>/ssh_config, entries another host can include.
USAGE
}

aws_text() { aws --output text "$@"; }

aws_region() {
  local region="${AWS_REGION:-${AWS_DEFAULT_REGION:-$(aws configure get region || true)}}"
  [ -n "$region" ] || die "no AWS region: set AWS_REGION or configure one" "$EXIT_USAGE"
  printf '%s\n' "$region"
}

pool_dir() { printf '%s/%s\n' "$pools_dir" "$1"; }

worker_name() { printf '%s-%02d\n' "$1" "$2"; }

format_utc() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

require_public_key() {
  [ -f "$1" ] || die "no public key at $1" "$EXIT_USAGE"
  ssh-keygen -l -f "$1" >/dev/null 2>&1 || die "$1 is not an SSH public key" "$EXIT_USAGE"
  awk '{ print $1 " " $2 }' "$1"
}

# Prints "subnet vpc": the given subnet, or a default one.
resolve_subnet() {
  local subnet="$1" found
  if [ -n "$subnet" ]; then
    found="$(aws_text ec2 describe-subnets --subnet-ids "$subnet" --query 'Subnets[0].[SubnetId,VpcId]')" ||
      die "no subnet $subnet in this region"
  else
    found="$(aws_text ec2 describe-subnets --filters Name=default-for-az,Values=true \
      --query 'Subnets[0].[SubnetId,VpcId]')"
    [ "$found" != None ] || die "this region has no default VPC -- pass --subnet with a public subnet" "$EXIT_USAGE"
  fi
  printf '%s\n' "$found"
}

ubuntu_image() {
  local instance_type="$1" architecture
  architecture="$(aws_text ec2 describe-instance-types --instance-types "$instance_type" \
    --query 'InstanceTypes[0].ProcessorInfo.SupportedArchitectures[0]')" ||
    die "unknown instance type: $instance_type" "$EXIT_USAGE"
  case "$architecture" in
    x86_64) architecture=amd64 ;;
    arm64) ;;
    *) die "$instance_type is $architecture; herdhost needs x86_64 or arm64" "$EXIT_USAGE" ;;
  esac
  aws_text ssm get-parameter --name "$UBUNTU_AMI_PARAMETER/$architecture/hvm/ebs-gp3/ami-id" \
    --query Parameter.Value
}

create_security_group() {
  local pool="$1" vpc="$2" group cidr
  shift 2
  group="$(aws_text ec2 create-security-group --group-name "herdhost-$pool" --vpc-id "$vpc" \
    --description "herdhost pool $pool: SSH from the hosts that use it" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=$POOL_TAG,Value=$pool}]" \
    --query GroupId)"
  for cidr in "$@"; do
    aws_text ec2 authorize-security-group-ingress --group-id "$group" \
      --ip-permissions "IpProtocol=tcp,FromPort=$SSH_PORT,ToPort=$SSH_PORT,IpRanges=[{CidrIp=$cidr}]" >/dev/null
  done
  printf '%s\n' "$group"
}

write_pool_file() {
  local file="$1" power_off="$2"
  shift 2
  {
    printf '# Shared by every worker in this pool.\n'
    printf '{\n  herdhost = {\n    harnesses = false;\n    %s;\n' "$power_off"
    printf '    extraAgentKeys = [\n'
    local key
    for key in "$@"; do printf '      "%s"\n' "$key"; done
    printf '    ];\n  };\n}\n'
  } >"$file"
}

pool_up() {
  local pool="" count="" key_file="" instance_type="$DEFAULT_INSTANCE_TYPE" spot=no
  local hours="" disk_gib="" subnet="" keep=no idle_minutes="$KEPT_IDLE_MINUTES" monthly_hours="$KEPT_MONTHLY_HOURS"
  local agent_key agent_keys=() allowed=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --key | --agent-key | --type | --hours | --disk-gib | --subnet | --allow | --idle-minutes | --monthly-hours)
        [ $# -ge 2 ] || die "$1 needs a value" "$EXIT_USAGE"
        case "$1" in
          --key) key_file="$2" ;;
          --agent-key)
            agent_key="$(require_public_key "$2")"
            agent_keys+=("$agent_key")
            ;;
          --type) instance_type="$2" ;;
          --hours) hours="$2" ;;
          --disk-gib) disk_gib="$2" ;;
          --subnet) subnet="$2" ;;
          --allow) allowed+=("$2") ;;
          --idle-minutes) idle_minutes="$2" ;;
          --monthly-hours) monthly_hours="$2" ;;
        esac
        shift
        ;;
      --spot) spot=yes ;;
      --keep) keep=yes ;;
      -*) die "unknown option: $1" "$EXIT_USAGE" ;;
      *) if [ -z "$pool" ]; then pool="$1"; elif [ -z "$count" ]; then count="$1"; else die "unexpected argument: $1" "$EXIT_USAGE"; fi ;;
    esac
    shift
  done
  if [ "$keep" = yes ]; then
    [ "$spot" = no ] || die "--keep cannot use --spot: a spot worker cannot be stopped and started" "$EXIT_USAGE"
    [[ "$idle_minutes" =~ ^[1-9][0-9]*$ ]] || die "--idle-minutes must be a whole number" "$EXIT_USAGE"
    [[ "$monthly_hours" =~ ^[1-9][0-9]*$ ]] || die "--monthly-hours must be a whole number" "$EXIT_USAGE"
    hours="${hours:-$KEPT_HOURS}" disk_gib="${disk_gib:-$KEPT_DISK_GIB}"
  fi
  hours="${hours:-$DEFAULT_HOURS}" disk_gib="${disk_gib:-$DEFAULT_DISK_GIB}"
  [ -n "$count" ] || die "pool up needs a pool name and a count" "$EXIT_USAGE"
  [[ "$count" =~ ^[1-9][0-9]?$ ]] && [ "$count" -le "$MAX_WORKERS" ] ||
    die "count must be 1 to $MAX_WORKERS" "$EXIT_USAGE"
  require_name "$(worker_name "$pool" "$count")"
  [[ "$hours" =~ ^[1-9][0-9]*$ ]] && [ "$hours" -le "$MAX_HOURS" ] ||
    die "--hours must be a whole number from 1 to $MAX_HOURS" "$EXIT_USAGE"
  [[ "$disk_gib" =~ ^[0-9]+$ ]] && [ "$disk_gib" -ge "$MIN_DISK_GIB" ] ||
    die "--disk-gib must be at least $MIN_DISK_GIB" "$EXIT_USAGE"
  local extra_key="" directory
  [ -z "$key_file" ] || extra_key="$(require_public_key "$key_file")"
  directory="$(pool_dir "$pool")"
  [ ! -e "$directory" ] || die "pools/$pool exists -- take it down first, or pick another name"

  local region
  region="$(aws_region)"
  export AWS_REGION="$region"
  step "Preparing pool $pool in $region"
  local subnet_and_vpc vpc image root_device public_ip group
  subnet_and_vpc="$(resolve_subnet "$subnet")"
  subnet="${subnet_and_vpc%%[[:space:]]*}"
  vpc="${subnet_and_vpc##*[[:space:]]}"
  image="$(ubuntu_image "$instance_type")"
  root_device="$(aws_text ec2 describe-images --image-ids "$image" --query 'Images[0].RootDeviceName')"
  public_ip="$(curl -fsS --max-time 10 "$PUBLIC_IP_URL")" || die "could not look up this machine's public address"

  mkdir -p "$directory/logs"
  local pool_key="$directory/id_ed25519"
  ssh-keygen -q -t ed25519 -N "" -C "herdhost-pool-$pool" -f "$pool_key"
  group="$(create_security_group "$pool" "$vpc" "$public_ip/32" ${allowed[@]+"${allowed[@]}"})"

  local now expires_at shutdown_minutes user_data
  now="$(date +%s)"
  expires_at=$((now + hours * 3600))
  shutdown_minutes=$((hours * 60))
  local power_off="expiresAt = $expires_at" on_shutdown=terminate
  [ "$keep" = no ] || { power_off="idleMinutes = $idle_minutes" on_shutdown=stop; }
  write_pool_file "$directory/pool.nix" "$power_off" ${agent_keys[@]+"${agent_keys[@]}"}
  {
    printf 'AWS_REGION=%s\n' "$region"
    [ -z "${AWS_PROFILE:-}" ] || printf 'AWS_PROFILE=%s\n' "$AWS_PROFILE"
    [ "$keep" = no ] || printf 'KEPT_MAX_HOURS=%s\nKEPT_MONTHLY_LIMIT=%s\n' "$hours" "$monthly_hours"
  } >"$directory/aws.env"
  # Ubuntu's own deadline covers the minutes before NixOS takes over.
  user_data="$directory/user-data"
  {
    printf '#cloud-config\nssh_authorized_keys:\n  - %s\n' "$(cat "$pool_key.pub")"
    [ -z "$extra_key" ] || printf '  - %s\n' "$extra_key"
    printf 'runcmd:\n  - [shutdown, -P, "+%s"]\n' "$shutdown_minutes"
  } >"$user_data"

  local market_options=()
  [ "$spot" = no ] || market_options=(--instance-market-options
    'MarketType=spot,SpotOptions={SpotInstanceType=one-time,InstanceInterruptionBehavior=terminate}')
  local expires_utc tags
  expires_utc="$(format_utc "$expires_at")"
  [ "$keep" = no ] || expires_utc="kept, stops when idle"
  tags="{Key=$POOL_TAG,Value=$pool},{Key=$EXPIRES_TAG,Value='$expires_utc'}"
  step "Launching $count $instance_type$([ "$spot" = no ] || printf ' spot') instances ($expires_utc)"
  local instances
  instances="$(aws_text ec2 run-instances --image-id "$image" --instance-type "$instance_type" \
    --count "$count" \
    --network-interfaces "DeviceIndex=0,SubnetId=$subnet,Groups=$group,AssociatePublicIpAddress=true,DeleteOnTermination=true" \
    --block-device-mappings "DeviceName=$root_device,Ebs={VolumeSize=$disk_gib,VolumeType=gp3,Throughput=$DISK_MIB_PER_SECOND,DeleteOnTermination=true}" \
    --instance-initiated-shutdown-behavior "$on_shutdown" \
    --metadata-options HttpTokens=required \
    --user-data "file://$user_data" \
    --tag-specifications "ResourceType=instance,Tags=[$tags]" "ResourceType=volume,Tags=[$tags]" \
    ${market_options[@]+"${market_options[@]}"} \
    --query 'Instances[].InstanceId')" || {
    aws_text ec2 delete-security-group --group-id "$group" >/dev/null || true
    rm -rf "$directory"
    die "launch failed; nothing is running"
  }
  # shellcheck disable=SC2086 # one argument per instance ID
  aws ec2 wait instance-running --instance-ids $instances

  local index id address names=() pids=() name
  : >"$directory/ssh_config"
  # shellcheck disable=SC2086 # one argument per instance ID
  while read -r index id address; do
    name="$(worker_name "$pool" $((index + 1)))"
    names+=("$name")
    aws_text ec2 create-tags --resources "$id" --tags "Key=Name,Value=$name" >/dev/null
    printf 'Host %s\n  HostName %s\n  User agent\n  StrictHostKeyChecking accept-new\n\n' "$name" "$address" \
      >>"$directory/ssh_config"
    step "Provisioning $name ($id, $address): pools/$pool/logs/$name.log"
    (
      wait_for_host "ubuntu@$address" -i "$pool_key" -o IdentitiesOnly=yes
      provision "$name" "ubuntu@$address" -i "$pool_key" --pool "$pool" --yes
    ) >"$directory/logs/$name.log" 2>&1 &
    pids+=($!)
  done < <(aws_text ec2 describe-instances --instance-ids $instances \
    --query 'Reservations[].Instances[].[AmiLaunchIndex,InstanceId,PublicIpAddress]' | sort -n)

  local position failed=()
  for position in "${!pids[@]}"; do
    wait "${pids[$position]}" || failed+=("${names[$position]}")
  done
  [ ${#failed[@]} -eq 0 ] ||
    die "${failed[*]} failed -- see pools/$pool/logs/, then: herdhost pool down $pool"
  if [ "$keep" = yes ]; then
    for name in "${names[@]}"; do limit_uptime "$name" $((hours * 60)); done
  fi
  step "Pool $pool is ready ($expires_utc): ${names[*]}"
  printf 'Another host reaches the workers by including pools/%s/ssh_config.\n' "$pool" >&2
}

load_pool() {
  require_name "$1"
  local settings
  settings="$(pool_dir "$1")/aws.env"
  [ -f "$settings" ] || die "no pool $1 here" "$EXIT_USAGE"
  set -a
  # shellcheck disable=SC1090 # written by pool up
  . "$settings"
  set +a
}

require_kept_pool() {
  load_pool "$1"
  [ -n "${KEPT_MAX_HOURS:-}" ] || die "pool $1 was not made with --keep" "$EXIT_USAGE"
}

pool_instances() {
  aws_text ec2 describe-instances \
    --filters "Name=tag:$POOL_TAG,Values=$1" "Name=instance-state-name,Values=$2" \
    --query 'Reservations[].Instances[].InstanceId'
}

# EC2 records one CPU sample a minute while an instance runs.
minutes_used_this_month() {
  local instance samples total=0
  for instance in "$@"; do
    samples="$(aws_text cloudwatch get-metric-statistics --namespace AWS/EC2 --metric-name CPUUtilization \
      --dimensions "Name=InstanceId,Value=$instance" --statistics SampleCount --period 86400 \
      --start-time "$(date -u +%Y-%m-01T00:00:00Z)" --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --query 'sum(Datapoints[].SampleCount)')" || return 1
    total=$((total + ${samples%.*}))
  done
  printf '%s\n' "$total"
}

# The idle check normally stops a kept worker; this bounds one that stays busy.
limit_uptime() {
  # shellcheck disable=SC2029 # the minutes expand here
  ssh -o BatchMode=yes "admin@$1" "sudo shutdown -P +$2" 2>/dev/null || die "could not limit how long $1 stays up"
}

allow_own_address() {
  local group="$1" public_ip
  public_ip="$(curl -fsS --max-time 10 "$PUBLIC_IP_URL")" || die "could not look up this machine's public address"
  aws_text ec2 describe-security-groups --group-ids "$group" \
    --query 'SecurityGroups[].IpPermissions[].IpRanges[].CidrIp' | grep -qF "$public_ip/32" ||
    aws_text ec2 authorize-security-group-ingress --group-id "$group" --protocol tcp --port "$SSH_PORT" \
      --cidr "$public_ip/32" >/dev/null
}

# shellcheck disable=SC2046,SC2086 # instance IDs are one argument each
pool_start() {
  [ $# -eq 1 ] || die "pool start needs one pool" "$EXIT_USAGE"
  require_kept_pool "$1"
  local pool="$1" instances count used remaining minutes
  instances="$(pool_instances "$pool" "$LIVE_STATES")"
  [ -n "$instances" ] || die "pool $pool has no instances"
  count="$(wc -w <<<"$instances" | tr -d ' ')"
  used="$(minutes_used_this_month $instances)" || die "could not read this month's use"
  remaining=$(((KEPT_MONTHLY_LIMIT * 60 - used) / count))
  minutes=$((KEPT_MAX_HOURS * 60))
  [ "$remaining" -ge "$minutes" ] || minutes="$remaining"
  step "Pool $pool used $((used / 60)) of $KEPT_MONTHLY_LIMIT hours this month"
  [ "$minutes" -ge "$MIN_START_MINUTES" ] || die "pool $pool reached its monthly hours"

  allow_own_address "$(aws_text ec2 describe-security-groups --filters "Name=tag:$POOL_TAG,Values=$pool" \
    --query 'SecurityGroups[0].GroupId')"
  aws ec2 wait instance-stopped --instance-ids $(pool_instances "$pool" stopping) 2>/dev/null || true
  aws_text ec2 start-instances --instance-ids $instances >/dev/null
  aws ec2 wait instance-running --instance-ids $instances

  local name address directory
  directory="$(pool_dir "$pool")"
  : >"$directory/ssh_config"
  # A started instance has a new public address.
  while read -r name address; do
    printf 'Host %s\n  HostName %s\n  User agent\n  StrictHostKeyChecking accept-new\n\n' "$name" "$address" \
      >>"$directory/ssh_config"
    sed -i.old "s/^  HostName .*/  HostName $address/" "$ssh_hosts_dir/$name.conf"
    rm -f "$ssh_hosts_dir/$name.conf.old"
    wait_for_host "$name" </dev/null
    limit_uptime "$name" "$minutes" </dev/null
  done < <(aws_text ec2 describe-instances --instance-ids $instances \
    --query "Reservations[].Instances[].[Tags[?Key=='Name']|[0].Value,PublicIpAddress]" | sort)
  step "Pool $pool is running; it stops when idle, or in $((minutes / 60)) hours"
}

pool_stop() {
  [ $# -eq 1 ] || die "pool stop needs one pool" "$EXIT_USAGE"
  require_kept_pool "$1"
  local instances
  instances="$(pool_instances "$1" pending,running)"
  [ -n "$instances" ] || { step "Pool $1 is not running"; return 0; }
  # shellcheck disable=SC2086 # one argument per instance ID
  aws_text ec2 stop-instances --instance-ids $instances >/dev/null
  step "Pool $1 is stopping"
}

pool_list() {
  aws_text ec2 describe-instances \
    --filters "Name=tag-key,Values=$POOL_TAG" "Name=instance-state-name,Values=$LIVE_STATES" \
    --query "Reservations[].Instances[].[Tags[?Key=='Name']|[0].Value,State.Name,InstanceType,InstanceLifecycle||'on-demand',PublicIpAddress,Tags[?Key=='$EXPIRES_TAG']|[0].Value]" |
    sort | column -t
}

pool_down() {
  local pool="" confirmed=no
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes) confirmed=yes ;;
      -*) die "unknown option: $1" "$EXIT_USAGE" ;;
      *) [ -z "$pool" ] || die "unexpected argument: $1" "$EXIT_USAGE"; pool="$1" ;;
    esac
    shift
  done
  [ -n "$pool" ] || die "pool down needs a pool name" "$EXIT_USAGE"
  require_name "$pool"
  local directory
  directory="$(pool_dir "$pool")"
  if [ -f "$directory/aws.env" ]; then
    set -a
    # shellcheck disable=SC1091 # written by pool up
    . "$directory/aws.env"
    set +a
  fi

  local instances
  instances="$(aws_text ec2 describe-instances \
    --filters "Name=tag:$POOL_TAG,Values=$pool" "Name=instance-state-name,Values=$LIVE_STATES" \
    --query 'Reservations[].Instances[].InstanceId')"
  if [ -n "$instances" ] && [ "$confirmed" = no ]; then
    local answer
    printf '\nThis terminates %s instance(s) in pool %s.\nType "%s" to continue: ' \
      "$(wc -w <<<"$instances" | tr -d ' ')" "$pool" "$pool" >&2
    read -r answer
    [ "$answer" = "$pool" ] || die "cancelled; nothing was changed"
  fi
  if [ -n "$instances" ]; then
    step "Terminating $(wc -w <<<"$instances" | tr -d ' ') instance(s)"
    # shellcheck disable=SC2086 # one argument per instance ID
    aws_text ec2 terminate-instances --instance-ids $instances >/dev/null
    # shellcheck disable=SC2086
    aws ec2 wait instance-terminated --instance-ids $instances
  fi

  local group
  for group in $(aws_text ec2 describe-security-groups --filters "Name=tag:$POOL_TAG,Values=$pool" \
    --query 'SecurityGroups[].GroupId'); do
    step "Deleting security group $group"
    aws_text ec2 delete-security-group --group-id "$group" >/dev/null
  done
  local name
  [ ! -f "$directory/ssh_config" ] || while read -r name; do
    rm -f "$ssh_hosts_dir/$name.conf"
  done < <(sed -n 's/^Host //p' "$directory/ssh_config")
  rm -rf "$directory"
  step "Pool $pool is gone"
}

pool() {
  command -v aws >/dev/null || die "the AWS CLI is not installed"
  [ $# -ge 1 ] || { pool_usage >&2; exit "$EXIT_USAGE"; }
  local subcommand="$1"
  shift
  case "$subcommand" in
    up) pool_up "$@" ;;
    start) pool_start "$@" ;;
    stop) pool_stop "$@" ;;
    list) pool_list "$@" ;;
    down) pool_down "$@" ;;
    -h | --help | help) pool_usage ;;
    *) pool_usage >&2; die "unknown pool command: $subcommand" "$EXIT_USAGE" ;;
  esac
}

#!/usr/bin/env bash
# GBC Ubuntu patch agent: one-time setup. Run on each Ubuntu machine as root:
#     sudo bash gbc_ubuntu_agent.sh
# It creates the gbcpatch user, installs the agent (apt upgrades and docker compose updates with health check and
# rollback), limits sudo to that one program, and opens tcp/22 in ufw for the two Hyper-V hosts only.
# Safe to run again: it only changes what differs.
set -u

# ---------------------------------------------------------------- settings
AGENT_USER='gbcpatch'
AGENT_PASS=''      # Fill in once, the same on every machine. Leave empty and the script asks for it. Do not put a single quote in it.
PUBKEYS=''         # Optional: public key(s) of the two Hyper-V hosts (ssh-keygen output), one per line, between these quotes.
ALLOW_FROM=('192.0.2.1' '198.51.100.1')   # EDIT: the addresses of the two Hyper-V hosts that run the orchestration (examples here)
AGENT_PATH='/usr/local/sbin/gbc-patch-agent'
SUDOERS_FILE='/etc/sudoers.d/gbc-patch-agent'

say()  { printf '%s\n' "$*"; }
good() { printf '  ok:   %s\n' "$*"; }
warn() { printf '  WARN: %s\n' "$*"; WARNED=1; }
die()  { printf '  FAIL: %s\n' "$*" >&2; exit 1; }
WARNED=0
case " ${ALLOW_FROM[*]} " in *' 192.0.2.1 '*|*' 198.51.100.1 '*) die 'Edit ALLOW_FROM at the top of this script first: it still holds the example addresses.' ;; esac

# ---------------------------------------------------------------- checks
[ "$(id -u)" -eq 0 ] || die 'Run this as root: sudo bash gbc_ubuntu_agent.sh'
# shellcheck disable=SC1091
. /etc/os-release
case "${ID:-}" in ubuntu|debian) ;; *) die "This is ${PRETTY_NAME:-an unknown OS}. The agent is for Ubuntu or Debian only (not Home Assistant OS)." ;; esac
say "GBC patch agent setup on $(hostname) (${PRETTY_NAME})"

# ---------------------------------------------------------------- 1 password
say '1. Password'
if [ -z "$AGENT_PASS" ]; then
    read -rsp "  Password for $AGENT_USER: " AGENT_PASS; echo
    read -rsp '  Again: ' again; echo
    [ "$AGENT_PASS" = "$again" ] || die 'The two passwords differ.'
fi
[ -n "$AGENT_PASS" ] || die 'No password given.'
good 'password ready (never printed or stored in this script run)'

# ---------------------------------------------------------------- 2 user
say "2. User $AGENT_USER"
if id "$AGENT_USER" >/dev/null 2>&1; then
    good "$AGENT_USER already exists"
else
    useradd -m -s /bin/bash -c 'GBC patch agent' "$AGENT_USER" || die 'useradd failed'
    good "created $AGENT_USER"
fi
printf '%s:%s\n' "$AGENT_USER" "$AGENT_PASS" | chpasswd || die 'could not set the password'
chage -M -1 "$AGENT_USER"
good 'password set, and it never expires (an expiry would block unattended logins)'
AGENT_HOME=$(getent passwd "$AGENT_USER" | cut -d: -f6)

# ---------------------------------------------------------------- 3 keys
say '3. SSH keys'
if [ -n "$PUBKEYS" ]; then
    install -d -m 700 -o "$AGENT_USER" -g "$AGENT_USER" "$AGENT_HOME/.ssh"
    from=$(IFS=,; printf '%s' "${ALLOW_FROM[*]}")
    tmpk=$(mktemp)
    n=0
    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in ''|'#'*) continue ;; esac
        if printf '%s\n' "$line" | ssh-keygen -l -f /dev/stdin >/dev/null 2>&1; then
            printf 'from="%s",no-port-forwarding,no-agent-forwarding,no-X11-forwarding %s\n' "$from" "$line" >> "$tmpk"
            n=$((n + 1))
        else
            warn "skipped a line that is not a valid public key: ${line:0:40}"
        fi
    done <<< "$PUBKEYS"
    if [ "$n" -gt 0 ]; then
        install -m 600 -o "$AGENT_USER" -g "$AGENT_USER" "$tmpk" "$AGENT_HOME/.ssh/authorized_keys"
        good "$n key(s) installed, each limited to logins from $from"
    fi
    rm -f "$tmpk"
else
    say '  no keys pasted. Add them later, or the hosts can use the password for the first login.'
fi

# ---------------------------------------------------------------- 4 agent
say "4. Agent program $AGENT_PATH"
cat > "$AGENT_PATH" <<'AGENT_EOF'
#!/usr/bin/env bash
# gbc-patch-agent (version 2): apt full-upgrade and docker compose updates for the GBC orchestration.
# Usage (through sudo):  gbc-patch-agent status | apt | docker | all
# Prints readable lines and one RESULT| line per task. Exit codes: 0 fine, 1 rolled back, 2 failed, 3 busy, 4 refused.
set -u
AGENT_VERSION=2
HEALTH_WAIT=${GBC_HEALTH_WAIT:-180}
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 LC_ALL=C
log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }

# shellcheck disable=SC1091
. /etc/os-release
case "${ID:-}" in ubuntu|debian) ;; *) echo "RESULT|refused|not ubuntu or debian"; exit 4 ;; esac
[ "$(id -u)" -eq 0 ] || { echo 'RESULT|refused|must run as root'; exit 4; }
mkdir -p /run/lock
exec 9> /run/lock/gbc-patch-agent.lock
flock -n 9 || { echo 'RESULT|busy'; exit 3; }

# ---------------------------------------------------------------- apt simulation
# Plain 'apt-get upgrade' never installs a NEW package, and a new kernel is a new package, so kernel updates were held back for ever.
# 'full-upgrade' lets them in. The simulation below shows what it would do (nothing is changed by -s).
sim_numbers() {   # reads a simulation from $1 and sets SIM_INST, SIM_REMOVE and SIM_HELD
    local sum
    SIM_INST=$(printf '%s\n' "$1" | grep -c '^Inst ')
    sum=$(printf '%s\n' "$1" | grep -E '^[0-9]+ upgraded, ' | tail -n 1)
    SIM_REMOVE=$(printf '%s' "$sum" | sed -n 's/.* \([0-9][0-9]*\) to remove.*/\1/p')
    SIM_HELD=$(printf '%s' "$sum" | sed -n 's/.* \([0-9][0-9]*\) not upgraded.*/\1/p')
    : "${SIM_REMOVE:=0}" "${SIM_HELD:=0}"
}

# ---------------------------------------------------------------- status
cmd_status() {
    local reb=no
    sim_numbers "$(apt-get -s full-upgrade 2>/dev/null)"
    [ -f /var/run/reboot-required ] && reb=yes
    log "$PRETTY_NAME, kernel $(uname -r), $SIM_INST package(s) waiting (from the last apt update), $SIM_HELD held back, reboot needed: $reb"
    if command -v docker >/dev/null 2>&1; then
        log "docker: $(docker ps -q 2>/dev/null | wc -l) running container(s), $(compose_projects | wc -l) compose project(s)"
    else
        log 'docker: not installed'
    fi
    echo "RESULT|status|ok|version=$AGENT_VERSION|waiting=$SIM_INST|held=$SIM_HELD|reboot=$reb"
    return 0
}

# ---------------------------------------------------------------- apt
cmd_apt() {
    local out rc reb=no sim verb=full-upgrade names
    log 'apt-get update'
    if ! apt-get update -q -o DPkg::Lock::Timeout=300 >/dev/null 2>&1; then
        echo 'RESULT|apt|failed|could not refresh the package lists'
        return 2
    fi
    sim=$(apt-get -s full-upgrade 2>/dev/null)
    sim_numbers "$sim"
    if [ "$SIM_REMOVE" -gt 0 ]; then
        # Never remove packages unattended. Fall back to the plain upgrade and say so, so a person looks at it.
        names=$(printf '%s\n' "$sim" | grep '^Remv ' | awk '{print $2}' | tr '\n' ' ')
        log "full-upgrade would remove $SIM_REMOVE package(s): $names"
        log 'so only the plain upgrade is run; new kernels stay held back until a person has looked at it'
        verb=upgrade
        sim_numbers "$(apt-get -s upgrade 2>/dev/null)"
    fi
    log "$SIM_INST package(s) to install with $verb, $SIM_HELD held back (phased by Ubuntu, held, or needing a removal)"
    if [ "$SIM_INST" -gt 0 ]; then
        out=$(apt-get -y -q -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$verb" 2>&1); rc=$?
        printf '%s\n' "$out" | tail -n 15
        if [ "$rc" -ne 0 ]; then
            echo "RESULT|apt|failed|$verb command failed"
            return 2
        fi
    fi
    [ -f /var/run/reboot-required ] && reb=yes
    echo "RESULT|apt|ok|upgraded=$SIM_INST|held=$SIM_HELD|mode=$verb|reboot=$reb"
    return 0
}

# ---------------------------------------------------------------- docker compose
compose_projects() {
    docker ps -a --filter label=com.docker.compose.project --format '{{.Label "com.docker.compose.project"}}' 2>/dev/null | sort -u
}
project_cids() { docker ps -a -q --filter "label=com.docker.compose.project=$1"; }

# Sets WD (project folder) and FARGS (the -f file arguments) from the labels compose put on the containers.
load_project() {
    local cid cfg f
    cid=$(project_cids "$1" | head -n 1)
    [ -n "$cid" ] || return 1
    WD=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$cid")
    cfg=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$cid")
    FARGS=()
    local IFS=,
    for f in $cfg; do
        [ -f "$f" ] || return 1
        FARGS+=(-f "$f")
    done
    [ "${#FARGS[@]}" -gt 0 ] && [ -d "$WD" ]
}
dcp() {
    local p=$1
    shift
    (cd "$WD" && "${DC[@]}" -p "$p" --project-directory "$WD" "${FARGS[@]}" "$@")
}
# Judges only the services that were running before the update (BASE comes from update_project).
project_ok() {
    local cid st hl rc svc any=0
    for cid in $(project_cids "$1"); do
        svc=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$cid")
        [ -n "${BASE[$svc]:-}" ] || continue
        any=1
        st=$(docker inspect -f '{{.State.Status}}' "$cid")
        hl=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid")
        case "$st" in
            running) case "$hl" in none|healthy) ;; *) return 1 ;; esac ;;
            exited) rc=$(docker inspect -f '{{.State.ExitCode}}' "$cid"); [ "$rc" = 0 ] || return 1 ;;
            *) return 1 ;;
        esac
    done
    [ "$any" = 1 ]
}
restart_sum() {
    local c
    for c in $(project_cids "$1"); do docker inspect -f '{{.RestartCount}}' "$c"; done | awk '{s += $1} END {print s + 0}'
}
wait_project() {
    local p=$1 end=$((SECONDS + HEALTH_WAIT)) r1 r2
    while [ "$SECONDS" -lt "$end" ]; do
        if project_ok "$p"; then
            r1=$(restart_sum "$p"); sleep 20; r2=$(restart_sum "$p")
            if project_ok "$p" && [ "$r1" = "$r2" ]; then return 0; fi
        else
            sleep 5
        fi
    done
    return 1
}
# Returns 0 nothing to do, 10 updated, 1 rolled back, 2 failed and could not roll back, 5 skipped.
update_project() {
    local p=$1 cid ref newid out rc
    local -A OLD=() BASE=()
    local -a changed=()
    load_project "$p" || { log "  $p: compose folder or files not found, skipped"; return 5; }
    for cid in $(docker ps -q --filter "label=com.docker.compose.project=$p"); do
        BASE[$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$cid")]=1
    done
    if [ "${#BASE[@]}" -eq 0 ]; then log "  $p: not running, left alone"; return 0; fi
    for cid in $(project_cids "$p"); do
        ref=$(docker inspect -f '{{.Config.Image}}' "$cid")
        case "$ref" in *@sha256:*|sha256:*) continue ;; esac
        OLD[$ref]=$(docker inspect -f '{{.Image}}' "$cid")
    done
    for ref in "${!OLD[@]}"; do
        if timeout 900 docker pull -q "$ref" >/dev/null 2>&1; then
            newid=$(docker image inspect -f '{{.Id}}' "$ref" 2>/dev/null)
            if [ -n "$newid" ] && [ "$newid" != "${OLD[$ref]}" ]; then changed+=("$ref"); log "  $p: newer image for $ref"; fi
        else
            log "  $p: could not pull $ref (built here, private or offline), left as it is"
        fi
    done
    if [ "${#changed[@]}" -eq 0 ]; then log "  $p: up to date"; return 0; fi
    log "  $p: recreating with the new image(s)"
    out=$(dcp "$p" up -d --no-build 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && wait_project "$p"; then
        log "  $p: healthy after the update"
        docker image prune -f >/dev/null 2>&1
        return 10
    fi
    log "  $p: NOT healthy after the update. Rolling back."
    [ "$rc" -ne 0 ] && printf '%s\n' "$out" | tail -n 8
    for ref in "${changed[@]}"; do docker tag "${OLD[$ref]}" "$ref"; done
    dcp "$p" up -d --no-build --force-recreate >/dev/null 2>&1
    if wait_project "$p"; then log "  $p: rolled back and healthy"; return 1; fi
    log "  $p: STILL NOT HEALTHY after the rollback. Needs a person."
    return 2
}
cmd_docker() {
    local p rc upd=0 rb=0 bad=0 skip=0
    if ! command -v docker >/dev/null 2>&1; then echo 'RESULT|docker|none'; return 0; fi
    if docker compose version >/dev/null 2>&1; then DC=(docker compose)
    elif command -v docker-compose >/dev/null 2>&1; then DC=(docker-compose)
    else echo 'RESULT|docker|nocompose'; return 0; fi
    for p in $(compose_projects); do
        update_project "$p"; rc=$?
        case "$rc" in 10) upd=$((upd + 1)) ;; 1) rb=$((rb + 1)) ;; 2) bad=$((bad + 1)) ;; 5) skip=$((skip + 1)) ;; esac
    done
    if [ "$bad" -gt 0 ]; then echo "RESULT|docker|failed|updated=$upd|rolledback=$rb|failed=$bad|skipped=$skip"; return 2; fi
    if [ "$rb" -gt 0 ]; then echo "RESULT|docker|rolledback|updated=$upd|rolledback=$rb|failed=0|skipped=$skip"; return 1; fi
    echo "RESULT|docker|ok|updated=$upd|rolledback=0|failed=0|skipped=$skip"
    return 0
}

# ---------------------------------------------------------------- run
case "${1:-status}" in
    status) cmd_status; exit $? ;;
    apt)    cmd_apt; exit $? ;;
    docker) cmd_docker; exit $? ;;
    all)    cmd_apt; a=$?; cmd_docker; d=$?; [ "$a" -gt "$d" ] && exit "$a"; exit "$d" ;;
    *)      echo 'RESULT|refused|use: status, apt, docker or all'; exit 4 ;;
esac
AGENT_EOF
chown root:root "$AGENT_PATH"
chmod 755 "$AGENT_PATH"
bash -n "$AGENT_PATH" || die 'the agent program did not pass a syntax check'
good 'installed (root owned, nobody else can change it)'

# ---------------------------------------------------------------- 5 sudo
say '5. Sudo rule'
tmps=$(mktemp)
printf '%s ALL=(root) NOPASSWD: %s\n' "$AGENT_USER" "$AGENT_PATH" > "$tmps"
if visudo -cf "$tmps" >/dev/null 2>&1; then
    install -m 440 -o root -g root "$tmps" "$SUDOERS_FILE"
    good "$AGENT_USER may run only $AGENT_PATH as root, without a password"
else
    rm -f "$tmps"
    die 'the sudo rule did not validate, nothing installed'
fi
rm -f "$tmps"

# ---------------------------------------------------------------- 6 ssh server
say '6. SSH server'
if command -v sshd >/dev/null 2>&1 || [ -x /usr/sbin/sshd ]; then
    cfg=$(/usr/sbin/sshd -T 2>/dev/null || true)
    if [ -z "$cfg" ]; then
        warn 'could not read the sshd settings, check them by hand'
    else
        au=$(printf '%s\n' "$cfg" | grep -i '^allowusers ' || true)
        ag=$(printf '%s\n' "$cfg" | grep -i '^allowgroups ' || true)
        pa=$(printf '%s\n' "$cfg" | grep -i '^passwordauthentication ' || true)
        [ -n "$au" ] && ! printf '%s\n' "$au" | grep -qw "$AGENT_USER" && warn "sshd has AllowUsers without $AGENT_USER: add it, or $AGENT_USER cannot log in ($au)"
        [ -n "$ag" ] && warn "sshd has AllowGroups ($ag): $AGENT_USER must be in one of those groups"
        printf '%s\n' "$pa" | grep -qi 'no' && warn 'sshd has PasswordAuthentication no: the host must log in with a key (paste its public key into PUBKEYS and run this again)'
        [ "$WARNED" -eq 0 ] && good 'sshd settings allow this user'
    fi
    systemctl is-active --quiet ssh 2>/dev/null || systemctl is-active --quiet sshd 2>/dev/null || warn 'the SSH service does not look like it is running'
else
    warn 'no SSH server found. Install openssh-server first: sudo apt install openssh-server'
fi

# ---------------------------------------------------------------- 7 ufw
say '7. Firewall (ufw): tcp/22 from the two Hyper-V hosts only'
if command -v ufw >/dev/null 2>&1; then
    for ip in "${ALLOW_FROM[@]}"; do
        ufw allow from "$ip" to any port 22 proto tcp comment "GBC patch agent from $ip" >/dev/null 2>&1 && good "allowed $ip to port 22"
    done
    if ufw status | head -n 1 | grep -qi inactive; then
        warn 'ufw is installed but switched off. The rules are saved; this script does not switch it on.'
    fi
    ufw status | sed 's/^/    /'
else
    say '  ufw is not installed, nothing to open here'
fi

# ---------------------------------------------------------------- 8 test
say '8. Test as the agent user'
if sudo -u "$AGENT_USER" -- sudo -n "$AGENT_PATH" status; then
    good 'the agent runs through sudo'
else
    warn 'the agent test failed'
fi

say ''
if [ "$WARNED" -eq 0 ]; then say 'Done, no warnings.'; else say 'Done, with warnings above.'; fi
say "Ask it for an update from the Hyper-V hosts with:  ssh $AGENT_USER@$(hostname) sudo $AGENT_PATH all"

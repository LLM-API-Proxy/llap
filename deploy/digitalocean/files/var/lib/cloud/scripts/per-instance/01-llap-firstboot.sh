#!/usr/bin/env bash
# Do not run until the owner confirms the Cloud Firewall and LLAP terms.
set -euo pipefail
umask 077
state=/var/lib/llap-1click
stage=/opt/llap/release
install -d -m 0755 "$state"
exec 9>"$state/lock"
flock -n 9
status() { printf '%s\n' "$1" > "$state/status"; chmod 0644 "$state/status"; }
if [[ -f $state/status && $(<"$state/status") == ok ]]; then exit 0; fi
if ! [[ -f /etc/llap-1click-authorized && ! -L /etc/llap-1click-authorized && $(stat -c '%u:%a:%h' /etc/llap-1click-authorized) == 0:600:1 ]]; then
  status 'awaiting owner authorization'
  echo 'LLAP is not installed yet. Restrict ingress and follow https://llm-api-proxy.com/docs/digitalocean.'
  exit 0
fi
trap 'status failed' EXIT
status running
cd -- "$stage"
read -r tag < VERSION
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
bash /opt/llap/verify-release.sh "$stage"
# In addition to the mandatory Cloud Firewall, deny host-network backend ports.
# UFW does not protect paths Docker publishes through its forwarding chains.
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp
for port in 80 5432 8500 7080 7443 3000 8180 8081 8082 9090; do
  ufw deny "${port}/tcp"
done
ufw --force enable
# Do not send installer output to cloud-init or the console. The local log is root-only.
/usr/bin/bash --noprofile --norc -p ./install.sh install --version="${tag#v}" \
  --non-interactive --no-tls --no-backup --no-monitoring --accept-tos \
  </dev/null >"$state/install.log" 2>&1
# Reject ingress fallback and independently require that inference goes to LLAP.
probe() {
  local health api
  health=$(curl --disable -kfSs --max-time 12 -w $'\n%{http_code}' https://localhost/health) || return 1
  [[ ${health##*$'\n'} == 200 ]] || return 1
  jq -e 'type == "object" and has("circuit_breakers")' <<<"${health%$'\n'*}" >/dev/null || return 1
  api=$(curl --disable -ksS --max-time 12 -w $'\n%{http_code}' https://localhost/v1/models) || return 1
  [[ ${api##*$'\n'} == 401 && ${api%$'\n'*} == *MISSING_PROXY_KEY* ]]
}
for ((attempt=1; attempt<=6; attempt++)); do
  if probe; then break; fi
  if ((attempt==6)); then
    echo 'LLAP did not pass the local health and inference-ingress probes.' >&2
    exit 1
  fi
  sleep 5
done
# Use the installed binary in the running container. It reads the current identity
# and prints only the UUID and hash, not the identity proof or a license secret.
identity=$(/opt/llm-api-proxy/compose-command.sh exec -T proxy /app/proxy-server --license-identity \
  | jq -ce '{installInstanceId,identityProofFingerprint} | select((.installInstanceId|test("^[a-fA-F0-9-]{36}$")) and (.identityProofFingerprint|test("^[A-Za-z0-9_-]{43}$")))')
{
  printf '%s\n' "$identity"
  printf '%s\n' 'Free runs by default, with at most two provider accounts.' \
    'For optional Free registration or a paid plan, sign in at https://llm-api-proxy.com. Select your organization, use Billing for paid plans, then issue a key under Licenses and create a token under Deployment Tokens.' \
    'Apply both values in your Droplet dashboard under Licensing (/dashboard/licensing). Keep access private until trusted TLS and the first server admin are configured.' \
    'See https://llm-api-proxy.com/docs/digitalocean for firewall, DNS, and cleanup.'
} > "$state/welcome.txt"
chmod 0644 "$state/welcome.txt"
status ok
trap - EXIT
cat "$state/welcome.txt"

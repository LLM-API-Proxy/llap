#!/usr/bin/env bash
# Deploy the signed public LLAP server to a private DigitalOcean Droplet.
set -euo pipefail
if [[ $# != 6 || $6 != --accept-llap-terms ]]; then
  echo 'Usage: DIGITALOCEAN_TOKEN=... scripts/deploy-to-digitalocean.sh vMAJOR.MINOR.PATCH REGION NAME SSH_KEY_ID ADMIN_CIDR --accept-llap-terms' >&2
  echo 'Set LLAP_SSH_IDENTITY to the private key for your existing DO SSH key ID. Read LLAP terms first.' >&2
  exit 2
fi
: "${DIGITALOCEAN_TOKEN:?Set the token via your password manager}"
script_dir=$(dirname -- "$(realpath -e -- "$0")")
root="$script_dir/../deploy/digitalocean"
if [[ ! -d "$root" ]]; then
  # Source-checkout compatibility for the engineering fixture layout. Public
  # release assets stage the same helper payload under deploy/digitalocean/.
  root="$script_dir/../marketplace/digitalocean"
fi
exec python3 - "$root" "$@" <<'PY'
import ipaddress
import json
import os
import pathlib
import re
import signal
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

root, tag, region, name, ssh_key, source, _ = sys.argv[1:]
root = pathlib.Path(root)
if not (re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+', tag) and
        re.fullmatch(r'[a-z]+[0-9]+', region) and
        re.fullmatch(r'[a-z][a-z0-9-]{4,38}[a-z0-9]', name) and ssh_key.isascii() and ssh_key.isdecimal()):
    sys.exit('Invalid release tag, region, name or SSH key ID')
cidr = ipaddress.ip_network(source, strict=True)
if cidr.prefixlen < (24 if cidr.version == 4 else 64):
    sys.exit('Use a narrower trusted SSH CIDR (IPv4 /24 or IPv6 /64 minimum)')
identity = pathlib.Path(os.environ.get('LLAP_SSH_IDENTITY', '')).expanduser()
if not identity.is_file():
    sys.exit('Set LLAP_SSH_IDENTITY to a readable private SSH key file')
run_tag = name + '-llap-deploy'
api = 'https://api.digitalocean.com/v2'


def call(method, path, payload=None):
    request = urllib.request.Request(api + path, method=method, headers={
        'Authorization': 'Bearer ' + os.environ['DIGITALOCEAN_TOKEN'], 'Content-Type': 'application/json',
    }, data=None if payload is None else json.dumps(payload).encode())
    try:
        with urllib.request.urlopen(request, timeout=45) as response:
            return json.load(response) if response.status != 204 else {}
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f'DigitalOcean {method} {path}: HTTP {exc.code}') from None


def put(path, content, mode='0700'):
    return {'path': path, 'owner': 'root:root', 'permissions': mode, 'content': content}


firstboot = '/var/lib/cloud/scripts/per-instance/01-llap-firstboot.sh'
cloud = '#cloud-config\n' + json.dumps({
    'write_files': [
        put('/opt/llap/verify-release.sh', (root / 'scripts/verify-release.sh').read_text()),
        put('/opt/llap/stage-release.sh', (root / 'scripts/10-install-llap.sh').read_text()),
        put('/opt/llap/firstboot.sh', (root / ('files' + firstboot)).read_text()),
        put('/etc/update-motd.d/99-llap-readme', (root / 'files/etc/update-motd.d/99-llap-readme').read_text(), '0755'),
        put('/etc/llap-1click-authorized', 'Owner authorized LLAP terms and restricted ingress.\n', '0600'),
    ],
    'runcmd': [[
        '/usr/bin/bash', '-c',
        'set -eu; umask 077; export HOME=/root; '
        'install -d -m 0755 /var/lib/llap-1click; '
        'exec >/var/lib/llap-1click/stage.log 2>&1; '
        'apt-get update; DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl gnupg jq ufw; '
        f'LLAP_VERSION={tag} /opt/llap/stage-release.sh; exec /opt/llap/firstboot.sh',
    ]],
})
if len(cloud.encode()) > 64 * 1024:
    sys.exit('Cloud-init payload is too large')


def interrupted(signum, frame):
    raise KeyboardInterrupt()


signal.signal(signal.SIGTERM, interrupted)
firewall = droplet = None
created_tag = False
creation_attempted = False
keep = False
try:
    # Refuse existing tags so a firewall is never attached to another run's Droplet.
    try:
        call('GET', '/tags/' + run_tag)
    except RuntimeError as exc:
        if not str(exc).endswith('HTTP 404'):
            raise
    else:
        sys.exit('Choose a new name: deployment tag already exists')
    call('POST', '/tags', {'name': run_tag})
    created_tag = True
    firewall = call('POST', '/firewalls', {
        'name': run_tag, 'tags': [run_tag],
        'inbound_rules': [{'protocol': 'tcp', 'ports': '22', 'sources': {'addresses': [str(cidr)]}}],
        'outbound_rules': [
            {'protocol': protocol, 'ports': 'all', 'destinations': {'addresses': ['0.0.0.0/0', '::/0']}}
            for protocol in ('tcp', 'udp')
        ],
    })['firewall']['id']
    print('Created restricted firewall:', firewall, flush=True)
    creation_attempted = True
    droplet = call('POST', '/droplets', {
        'name': name, 'region': region, 'size': 's-2vcpu-4gb', 'image': 'ubuntu-24-04-x64',
        'ssh_keys': [int(ssh_key)], 'ipv6': True, 'backups': False, 'monitoring': False,
        'tags': [run_tag], 'user_data': cloud,
    })['droplet']['id']
    print('Created Droplet:', droplet, flush=True)
    for _ in range(60):
        status = call('GET', f'/droplets/{droplet}')['droplet']
        attached = call('GET', f'/droplets/{droplet}/firewalls')['firewalls']
        fw = next((row for row in attached if row['id'] == firewall), {})
        ipkind = 'v6' if cidr.version == 6 else 'v4'
        addresses = [address['ip_address'] for address in status['networks'][ipkind] if address['type'] == 'public']
        if status['status'] == 'active' and addresses and fw.get('status') == 'succeeded' and not fw.get('pending_changes'):
            addr = addresses[0]
            assert all(any(a['type'] == 'public' for a in status['networks'][kind]) for kind in ('v4', 'v6')), 'Public dual-stack addresses missing'
            ssh = ['ssh', '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes', '-o', 'ConnectTimeout=8',
                   '-o', 'StrictHostKeyChecking=accept-new', '-i', str(identity), f'root@{addr}']
            for _ in range(24):
                if subprocess.run(ssh + ['true'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
                    break
                time.sleep(5)
            else:
                raise RuntimeError('SSH check failed: check the admin CIDR and SSH identity')
            check = ("cloud-init status --wait && test \"$(cat /var/lib/llap-1click/status)\" = ok && "
                     "curl --disable -kfSs --max-time 15 https://localhost/health | jq -e 'type == \"object\" and has(\"circuit_breakers\")' >/dev/null")
            result = subprocess.run(ssh + [check], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=900)
            if result.returncode:
                # Logs and the welcome file can contain credentials or identifiers.
                # Only emit fixed progress markers before automatic teardown.
                probe = '''cd /var/lib/llap-1click || exit 0
test ! -f stage.log || echo stage
test ! -f /opt/llap/release/VERSION || echo verified
test ! -f install.log || echo installer
test ! -f /opt/llm-api-proxy/.version || echo installed
test ! -f welcome.txt || echo welcome
for reason in 'curl:' 'NO_PUBKEY' 'Permission denied' 'not found' 'Unknown option' 'BAD signature' 'checksum' 'timed out' 'failed to fetch' 'unmet dependencies' 'No space left'; do
  grep -qiF -- "$reason" stage.log install.log 2>/dev/null && echo "$reason"
done'''
                markers = subprocess.run(ssh + [probe], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=20).stdout
                phases = [x.decode() for x in markers.splitlines() if x in (b'stage', b'verified', b'installer', b'installed', b'welcome')]
                reasons = [x.decode() for x in markers.splitlines() if x in (b'curl:', b'NO_PUBKEY', b'Permission denied', b'not found', b'Unknown option', b'BAD signature', b'checksum', b'timed out', b'failed to fetch', b'unmet dependencies', b'No space left')]
                raise RuntimeError(f'Cloud-init or LLAP health failed. Last milestone: {phases[-1] if phases else "initialization"}; log categories: {reasons}')
            for port in (80, 443, 8443, 3000, 5432, 7080, 7443, 8081, 8082, 8180, 8500, 9090):
                try:
                    with socket.create_connection((addr, port), timeout=1):
                        raise RuntimeError(f'Unexpected public ingress on TCP {port}')
                except (TimeoutError, ConnectionRefusedError):
                    pass
                except OSError as exc:
                    # Refusal/timeouts mean closed; routing and other probe
                    # errors are inconclusive and must not be treated as safe.
                    raise RuntimeError(f'Could not verify public ingress on TCP {port}') from exc
            print('Cloud-init, private LLAP health, and restricted ingress checks passed.')
            for kind, record in (('v4', 'A'), ('v6', 'AAAA')):
                value = next(a['ip_address'] for a in status['networks'][kind] if a['type'] == 'public')
                print(f'DNS {record} for your chosen hostname: {value}')
            print('Public TLS is not configured. Keep service ports closed. First complete private bootstrap.')
            print('Then follow the guide for DNS-01 TLS, verify A/AAAA and trusted HTTPS, and only then open the required service ports.')
            print('See https://llm-api-proxy.com/docs/digitalocean#dns-and-automated-https')
            print(f'Connect to root@{addr}. Run: cloud-init status --wait')
            print('Then read: /var/lib/llap-1click/status and /var/lib/llap-1click/welcome.txt')
            print('If deployment fails, inspect root-only stage.log and install.log in that directory.')
            print(f'Open the private setup URL through an SSH tunnel: ssh -L 4443:localhost:443 root@{addr}')
            print('On the local machine open https://localhost:4443/setup/bootstrap (initial private TLS is self-signed).')
            print('License: https://llm-api-proxy.com/docs/digitalocean#apply-a-free-or-paid-license')
            print(f'Destroy Droplet {droplet}, firewall {firewall}, and tag {run_tag} when finished. Compute accrues until deletion.')
            keep = True
            break
        time.sleep(5)
    else:
        raise RuntimeError('Droplet and attached firewall did not become ready')
finally:
    if not keep:
        # A timed-out create may succeed after the tag query. Never infer
        # ownership from a shared name, or remove isolation on an unknown VM.
        paths = []
        if creation_attempted and not droplet:
            print(f'Creation uncertain: retained firewall {firewall} and tag {run_tag}.', file=sys.stderr)
            try:
                # Build each URL locally: never forward the bearer to a pagination URL.
                ids = set()
                for page in range(1, 101):
                    result = call('GET', f'/droplets?tag_name={run_tag}&per_page=200&page={page}')
                    entries = result['droplets']
                    total = result['meta']['total']
                    if not isinstance(entries, list) or type(total) is not int:
                        raise ValueError('Incomplete list')
                    for item in entries:
                        if type(item['id']) is not int or item['id'] <= 0 or item['id'] in ids:
                            raise ValueError('Invalid listing')
                        ids.add(item['id'])
                    if not result.get('links', {}).get('pages', {}).get('next'):
                        if len(ids) != total:
                            raise ValueError('Incomplete listing')
                        print(f'Currently tagged Droplets: {total}; IDs: {sorted(ids)}. Tags do not prove ownership.', file=sys.stderr)
                        break
                else:
                    raise ValueError('Listing truncated')
            except Exception:
                print('Currently tagged Droplets: unknown (listing incomplete).', file=sys.stderr)
            print('Creation can still complete later. Check the DigitalOcean create operation and audit trail. Recheck the tag before removing any firewall or tag manually.', file=sys.stderr)
        elif created_tag and not firewall:
            print(f'Firewall creation uncertain: check {run_tag} manually; retained tag.', file=sys.stderr)
        elif created_tag:
            if droplet:
                paths.append(f'/droplets/{droplet}')
            paths.extend([f'/firewalls/{firewall}', '/tags/' + run_tag])
        for path in paths:
            try:
                if path.startswith('/firewalls/'):
                    matches = call('GET', '/droplets?tag_name=' + run_tag)
                    if matches['droplets'] or matches.get('links', {}).get('pages', {}).get('next'):
                        raise RuntimeError('Droplets still associated with deployment tag')
                try:
                    call('DELETE', path)
                except RuntimeError as exc:
                    if not str(exc).endswith('HTTP 404'):
                        raise
                for _ in range(12):
                    try:
                        call('GET', path)
                    except RuntimeError as exc:
                        if str(exc).endswith('HTTP 404'):
                            break
                        raise
                    time.sleep(3)
                else:
                    raise RuntimeError('Deletion not yet confirmed')
            except Exception as exc:
                print(f'Cleanup stopped at {path}: {exc}. Check {run_tag} manually.', file=sys.stderr)
                break
PY

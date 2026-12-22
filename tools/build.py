"""Build the two installers and the Ubuntu agent update script into dist/.

    python3 tools/build.py

Needs only Python 3. Nothing is executed or installed; the sources are joined into text files.
  dist/GBC_Action1_1_DC.ps1          script 1 (run on a domain controller)
  dist/GBC_Action1_2_HV.ps1          script 2 (run on the first Hyper-V host); embeds the service, engine, Veeam helper and website
  dist/gbc_ubuntu_agent_update.sh    replaces only the Ubuntu agent program (generated from src/ubuntu/gbc_ubuntu_agent.sh)
The output is pure ASCII, because Windows PowerShell 5.1 reads a script without a byte-order mark in the local code page.
"""
import os, re, sys

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
dist = os.path.join(root, 'dist')

parts = [
    ('GBC_Action1.cs', 'src/service/GBC_Action1.cs'),
    ('engine.ps1', 'src/engine/engine.ps1'),
    ('veeam.ps1', 'src/engine/veeam.ps1'),
    ('index.html', 'src/web/index.html'),
]

def rd(name):
    with open(os.path.join(root, name), 'r', encoding='utf-8', newline='') as f:
        return f.read().replace('\r\n', '\n')

def ascii_check(text, label):
    bad = [(i + 1, c) for i, line in enumerate(text.split('\n')) for c in line if ord(c) > 127]
    if bad:
        sys.exit('%s: non-ASCII characters: %s' % (label, bad[:5]))

def write(name, text):
    os.makedirs(dist, exist_ok=True)
    with open(os.path.join(dist, name), 'w', encoding='ascii', newline='\n') as f:
        f.write(text)
    print('dist/%s: %d lines, %d bytes' % (name, text.count('\n') + 1, len(text)))

# script 1: the DC script is used as written
dc = rd('src/installers/glue_dc.ps1')
ascii_check(dc, 'glue_dc.ps1')
write('GBC_Action1_1_DC.ps1', dc)

# script 2: embed the four files as top-level single-quoted here-strings
blocks = ['$Files = @{}']
for key, fn in parts:
    t = rd(fn)
    for ln, line in enumerate(t.split('\n'), 1):
        if line.startswith("'@"):
            sys.exit('%s line %d would end the here-string early' % (fn, ln))
    if not t.endswith('\n'):
        t += '\n'
    blocks.append("$Files['%s'] = @'\n%s'@" % (key, t))
hv = rd('src/installers/glue_hv.ps1')
if '#@@FILES@@' not in hv:
    sys.exit('marker missing in glue_hv.ps1')
hv = hv.replace('#@@FILES@@', '\n'.join(blocks))
ascii_check(hv, 'GBC_Action1_2_HV.ps1')
write('GBC_Action1_2_HV.ps1', hv)

# Ubuntu agent update script: the agent program from the setup script, wrapped so it replaces only that one file
setup = rd('src/ubuntu/gbc_ubuntu_agent.sh')
m = re.search(r"cat > \"\$AGENT_PATH\" <<'AGENT_EOF'\n(.*?)\nAGENT_EOF\n", setup, re.S)
if not m:
    sys.exit('could not find the agent program inside gbc_ubuntu_agent.sh')
ver = re.search(r'^AGENT_VERSION=(\d+)', m.group(1), re.M)
upd = """#!/usr/bin/env bash
# GBC Ubuntu patch agent: update ONLY the agent program (to version %s: apt full-upgrade, so new kernels install). Run as root, once per machine:
#     sudo bash gbc_ubuntu_agent_update.sh
# It does not touch the gbcpatch user, its password or keys, sudo, ssh or ufw. Safe to run again.
set -u
AGENT_PATH='/usr/local/sbin/gbc-patch-agent'
[ "$(id -u)" -eq 0 ] || { echo 'Run this as root: sudo bash gbc_ubuntu_agent_update.sh'; exit 1; }
[ -f "$AGENT_PATH" ] || { echo "$AGENT_PATH is not there. Run gbc_ubuntu_agent.sh first (the full setup)."; exit 1; }
tmpa=$(mktemp "${AGENT_PATH}.new.XXXXXX") || { echo 'could not create a temporary file'; exit 1; }
cat > "$tmpa" <<'AGENT_EOF'
%s
AGENT_EOF
if ! bash -n "$tmpa"; then rm -f "$tmpa"; echo 'The new agent failed its syntax check. Nothing was changed.'; exit 1; fi
chown root:root "$tmpa"
chmod 755 "$tmpa"
mv -f "$tmpa" "$AGENT_PATH" || { rm -f "$tmpa"; echo 'could not replace the agent'; exit 1; }
echo "Agent updated on $(hostname). Test:"
"$AGENT_PATH" status
""" % (ver.group(1) if ver else '?', m.group(1))
ascii_check(upd, 'gbc_ubuntu_agent_update.sh')
write('gbc_ubuntu_agent_update.sh', upd)

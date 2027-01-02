#!/bin/bash
set -e

# /root is a Railway volume: empty on first boot, root-owned. Seed dotfiles once
# (flag file, not per-file checks: local docker pre-copies the image's /root into a
# fresh volume, which would otherwise shadow our skel).
# Writes to the volume below may fail on a full one: log it and go on. Exiting would
# crash-loop the redeploy, and a stopped box can't be opened to free the space.
log() { echo "== $*"; }
if [ ! -f /root/.claude-box-seeded ]; then
  { cp -af /opt/skel/. /root/ && touch /root/.claude-box-seeded; } || log "warning: can't write /root (is the volume full?)"
fi
# Volumes seeded before .profile was in skel: login shells (SSH, tmux) never read ~/.bashrc.
[ -s /root/.profile ] || cp /opt/skel/.profile /root/ || log "warning: can't write /root (is the volume full?)"
{ mkdir -p /root/.ssh /root/src && chmod 700 /root/.ssh; } || log "warning: can't write /root (is the volume full?)"

# No SSH server unless the service sets ROOT_PASSWORD or AUTHORIZED_KEYS. Railway's rules
# don't allow SSH daemons, so new deploys use the web terminal and `railway ssh`; deploys
# made before 2026-11-30 carry ROOT_PASSWORD and keep the SSH they had.
if [ -n "${ROOT_PASSWORD:-}${AUTHORIZED_KEYS:-}" ]; then
# Persist SSH host keys on the volume so clients don't see "host key changed" after redeploys.
mkdir -p /root/.ssh-host || true
for t in rsa ed25519; do
  k=/root/.ssh-host/ssh_host_${t}_key
  if [ -s "$k" ] || ssh-keygen -q -t "$t" -N '' -f "$k" </dev/null; then
    cp -f "$k" "$k.pub" /etc/ssh/ || log "warning: could not copy the $t SSH host key"
  else
    log "warning: can't keep the $t SSH host key on the volume, using one for this boot"
    rm -f "$k" "$k.pub" "/etc/ssh/ssh_host_${t}_key" "/etc/ssh/ssh_host_${t}_key.pub"
    ssh-keygen -q -t "$t" -N '' -f "/etc/ssh/ssh_host_${t}_key" </dev/null
  fi
  chmod 600 "/etc/ssh/ssh_host_${t}_key"
done

# Root login: password from ROOT_PASSWORD, optional keys from AUTHORIZED_KEYS.
if [ -n "${ROOT_PASSWORD:-}" ]; then
  printf 'root:%s\n' "$ROOT_PASSWORD" | chpasswd || log "warning: ROOT_PASSWORD could not be set (one line, no newlines)"
fi
if [ -n "${AUTHORIZED_KEYS:-}" ]; then
  { printf '%s\n' "$AUTHORIZED_KEYS" > /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys; } \
    || log "warning: can't write /root/.ssh/authorized_keys (is the volume full?)"
fi
cat > /etc/ssh/sshd_config.d/railway.conf <<CFG
Port 22
ListenAddress 0.0.0.0
ListenAddress ::
PermitRootLogin yes
PasswordAuthentication $([ -n "${ROOT_PASSWORD:-}" ] && echo yes || echo no)
ClientAliveInterval 60
CFG
/usr/sbin/sshd || log "warning: sshd did not start; the web terminal still works"
else
echo "== SSH server off (no ROOT_PASSWORD or AUTHORIZED_KEYS): use the web terminal or \`railway ssh\`"
fi

# Make service variables visible to SSH sessions too (sshd strips the environment).
env | grep -E '^(ANTHROPIC_|CLAUDE_|GH_TOKEN|GITHUB_TOKEN|TZ|PORT)' | sed 's/^/export /; s/=/="/; s/$/"/' > /etc/profile.d/railway-env.sh || true

# Small plans (Free 0.5 GB, Trial 1 GB) cap the whole service's memory. A busy
# claude session grows past that and the kernel OOM-kills it, which Railway counts
# as a failed deploy. Cap Node's heap at 60% of the limit there, so V8 collects
# garbage harder instead. Services over 2 GB, or with NODE_OPTIONS set, keep the default.
mem=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || echo max)
if [ -z "${NODE_OPTIONS:-}" ] && [ "$mem" != max ] && [ "$mem" -le $((2 * 1024 * 1024 * 1024)) ] 2>/dev/null; then
  heap=$((mem * 6 / 10 / 1024 / 1024))
  echo "export NODE_OPTIONS=\"--max-old-space-size=${heap}\"" >> /etc/profile.d/railway-env.sh
  export NODE_OPTIONS="--max-old-space-size=${heap}"
  echo "== memory limit $((mem / 1024 / 1024)) MB: capping Node's heap at ${heap} MB"
fi

# nginx on $PORT: unauthenticated /healthcheck for Railway, everything else to ttyd.
cat > /etc/nginx/sites-enabled/default <<CFG
server {
  listen ${PORT} default_server;
  listen [::]:${PORT} default_server;
  location = /healthcheck { return 200 "ok"; }
  location / {
    proxy_pass http://127.0.0.1:7682;
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host \$host;
    proxy_read_timeout 1d;
  }
}
CFG
nginx

# Railway counts the kernel's cache of files this container has touched as the
# service's memory, and with no memory pressure it is never freed: one npm
# install shows as hundreds of MB. Drop it for the home volume every 15 min.
( while sleep 900; do nice -n 19 drop-file-cache /root /tmp || true; done ) &

echo "== claude-box ready: web terminal on :${PORT}$(pgrep -x sshd >/dev/null && echo ", sshd on :22"), claude $(claude --version 2>/dev/null)"
# Web terminal: ttyd with basic auth, each tab attaches to the same tmux session.
exec ttyd -i 127.0.0.1 -p 7682 -W -c "${WEB_USER:-admin}:${WEB_PASSWORD:?WEB_PASSWORD is required}" \
  -t titleFixed="claude-box" -t fontSize=14 \
  bash -lc 'exec tmux new -A -s main'

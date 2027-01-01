#!/bin/sh
# Installs a worker with Claude Code and Codex on a Debian machine that has Node and is there for nothing else, or brings
# them up to date. As root, with the program `doomspeed` and worker.service next to this file. A run that goes on meanwhile
# ends, and its result is unknown.
set -eu
cd "$(dirname "$0")"
if [ ! -s /etc/doomspeed/worker.env ]; then
	echo "/etc/doomspeed/worker.env is missing. README.md says what is in it." >&2
	exit 1
fi
# It has the worker's token.
chown root:root /etc/doomspeed/worker.env
chmod 600 /etc/doomspeed/worker.env

# In a sandbox of hostile, root takes commands on a port that every process there can reach, also through the gateway. An
# agent could make itself root with it and read the worker's token. Of this network it needs only the proxy. This comes
# before npm, which runs programs of its packages, and again each time before the worker starts.
if [ -d /usr/local/lib/hostile ]; then
	command -v nft >/dev/null || { apt-get update -qq && apt-get install -y -qq --no-install-recommends nftables; }
	cat >/etc/doomspeed/hostile.nft <<'END'
table inet doomspeed
delete table inet doomspeed
table inet doomspeed {
	chain out {
		type filter hook output priority 0
		meta skuid != 0 ip daddr 10.0.2.0/24 tcp dport != 3128 reject
	}
}
END
	nft -f /etc/doomspeed/hostile.nft
	install -D -m 644 /dev/stdin /etc/systemd/system/doomspeed-worker.service.d/hostile.conf <<'END'
# When that service stops, it takes all rules away, and ours too.
[Unit]
PartOf=nftables.service
After=nftables.service

[Service]
ExecStartPre=+/usr/sbin/nft -f /etc/doomspeed/hostile.nft
END
fi

id doomspeed >/dev/null 2>&1 || useradd --create-home --shell /bin/bash doomspeed
home=/home/doomspeed
runuser -u doomspeed -- mkdir -p $home/work $home/.local
runuser -u doomspeed -- env HOME=$home npm install --global --no-fund --no-audit --prefix $home/.local \
	--allow-scripts=@anthropic-ai/claude-code @anthropic-ai/claude-code@latest @openai/codex@latest

# A program that runs can't be written over, but another one can take its place.
install -m 755 doomspeed /usr/local/bin/doomspeed.new
mv /usr/local/bin/doomspeed.new /usr/local/bin/doomspeed
install -m 644 worker.service /etc/systemd/system/doomspeed-worker.service
systemctl daemon-reload
systemctl enable --quiet doomspeed-worker
systemctl restart doomspeed-worker

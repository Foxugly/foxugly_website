#!/usr/bin/env bash
#
# foxugly_website - server preparation, ONCE, as root (safe to re-run).
# The site has its own Unix user, without sudo (OPERATIONS.md §3.31):
#   /srv/foxugly/foxugly_website  code and venv, foxugly:foxugly 750 - unreadable for the other sites
# nginx (www-data) only reads the other folders below.
set -euo pipefail
umask 027
ROOT=/srv/foxugly
APP=$ROOT/foxugly_website
id foxugly >/dev/null 2>&1 || useradd --system --user-group --home-dir "$ROOT" --no-create-home --shell /usr/sbin/nologin foxugly
install -d -m 755 -o root -g root "$ROOT"
install -d -m 750 -o foxugly -g foxugly "$APP"
install -d -m 2750 -o foxugly -g www-data "$ROOT/www"
install -d -m 2750 -o foxugly -g www-data "$ROOT/media"
echo "[box-setup] $(id foxugly) ; $ROOT ready"

#!/bin/sh
# Serves Yeet Remote. On first start it makes the admin key and keeps it in a file only this user can read.
set -eu
if [ ! -f "$YEET_CONFIG_DIR/remote/keys.json" ]; then
  umask 077
  yeet remote key add Admin --allow admin,prompt,approve,manage > /data/admin-key.txt
  echo "Created the admin key in /data/admin-key.txt"
fi
exec yeet remote --bind "0.0.0.0:${YEET_PORT:-7331}"

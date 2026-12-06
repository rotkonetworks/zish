#!/bin/sh
# manifest: "download a URL to stdout". the network access IS the feat.
[ $# -eq 1 ] || { echo "usage: fetch URL" >&2; exit 2; }
exec curl -fsSL -- "$1"

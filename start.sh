#!/usr/bin/env bash
set -euo pipefail

cd "/Users/simonlandsman/Documents/codex projects"
HOST="${HOST:-127.0.0.1}" PORT="${PORT:-4567}" ruby server.rb

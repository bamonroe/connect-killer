#!/usr/bin/env bash
set -e

# Install nvm + Node 20
curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.7/install.sh | bash
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
nvm install 20
nvm use 20

# Install pnpm via npm (reliable in-container; avoids the get.pnpm.io PATH issue)
npm install -g pnpm
pnpm --version

# Build the frontend
cd frontend
pnpm install
pnpm build:production

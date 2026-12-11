#!/bin/bash

# Install or update /etc/nginx/sites-available/jenkins from website-templates/jenkins-vhost.
# Keeps /etc/nginx/secrets/ai-review-tokens.conf untouched if it already exists.
#
# Distributed under the Boost Software License, Version 1.0.
# (See accompanying file LICENSE_1_0.txt or copy at http://boost.org/LICENSE_1_0.txt)

set -euo pipefail

scriptlocation="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"
src="${scriptlocation}/website-templates/jenkins-vhost"
dest="/etc/nginx/sites-available/jenkins"
enabled="/etc/nginx/sites-enabled/jenkins"
secrets_dir="/etc/nginx/secrets"
secrets_file="${secrets_dir}/ai-review-tokens.conf"

SUDO=""
[ "$(id -u)" -eq 0 ] || SUDO="sudo"

$SUDO mkdir -p "${secrets_dir}"
$SUDO chmod 700 "${secrets_dir}"

if ! $SUDO test -f "${secrets_file}"; then
    echo "Creating starter ${secrets_file} (mode 0600)..."
    $SUDO tee "${secrets_file}" > /dev/null <<'EOF'
# Secrets for /ai-review-webhook (kept outside git; mode 0600).
# Reload after editing: sudo nginx -t && sudo systemctl reload nginx

# Jenkins's real Generic Webhook Trigger token (credential ai-pr-reviews-webhook-token):
map "" $ai_review_jenkins_token {
    default "";
    # default "PUT_REAL_JENKINS_WEBHOOK_TOKEN_HERE";
}

# Per-client keys handed to external accounts (?key=<openssl rand -hex 20>):
map $arg_key $ai_review_client {
    default "";
    # "e4b90123456789abcdef0123456789abcdef0123" "jimmy";
}
EOF
    $SUDO chmod 600 "${secrets_file}"
fi

if $SUDO test -f "${dest}"; then
    $SUDO cp -a "${dest}" "${dest}.bak"
fi

$SUDO cp "${src}" "${dest}"
$SUDO ln -snf "${dest}" "${enabled}"

if ! $SUDO nginx -t; then
    echo "ERROR: nginx -t failed; restoring previous ${dest}" >&2
    if $SUDO test -f "${dest}.bak"; then
        $SUDO mv "${dest}.bak" "${dest}"
    fi
    exit 1
fi

$SUDO systemctl reload nginx
echo "Installed ${dest} and reloaded nginx."
echo "External webhook keys live in: ${secrets_file}"

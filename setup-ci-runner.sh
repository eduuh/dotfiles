#!/bin/zsh
# Registers this machine as a self-hosted GitHub Actions runner. Arch only.
#
#   ./setup-ci-runner.sh [repo] [name] [labels]
#
# Defaults: eduuh/wira360, wira360-<host>-1, wira360-vps,ci,<host>. Those labels
# take wira360's PR CI, dep audit and full test suite, but not `vps`, so the
# workflows holding deploy secrets never land here.
#
# Jobs run as a gha-runner user, so a plain file read can't reach your ~/.ssh,
# gh token or browser profile. That is not a sandbox: gha-runner is in the docker
# group (Testcontainers needs a daemon), and docker access is root on the host.
# Use it only for private repos whose PRs you trust.
# Safe to re-run: it stops once the runner is installed.
set -euo pipefail

host=${HOST:-$(hostname)}
repo=${1:-eduuh/wira360}
name=${2:-${repo#*/}-$host-1}
labels=${3:-wira360-vps,ci,$host}
user=gha-runner
dir=/opt/actions-runner/${repo#*/}

[[ -r /etc/arch-release ]] || { echo "✗ Arch only" >&2; exit 1; }
command -v gh >/dev/null || { echo "✗ GitHub CLI (gh) is required" >&2; exit 1; }

# wira360's ci.yml uses the preinstalled .NET 10 SDK (Arch ships ASP.NET Core
# separately; without it every web project fails NETSDK1226) and Testcontainers.
sudo pacman -S --needed --noconfirm dotnet-sdk aspnet-targeting-pack aspnet-runtime docker
sudo systemctl enable --now docker

id "$user" >/dev/null 2>&1 \
  || sudo useradd --system --create-home --home-dir "/var/lib/$user" --shell /bin/bash "$user"
sudo usermod -aG docker "$user"

# wira360's apphost builds with the Aspire CLI bundle (ASPIRE009 without it).
# Microsoft's installer checks the download's checksum.
aspire_bin=/var/lib/$user/.aspire/bin
curl -fsSL https://aspire.dev/install.sh \
  | sudo -u "$user" -H bash -s -- --install-path "$aspire_bin" --skip-path

# Jobs get their PATH from the runner's .path file.
runner_path() {
  sudo grep -q "$aspire_bin" "$dir/.path" \
    || sudo sed -i "1s|\$|:$aspire_bin|" "$dir/.path"
}

if sudo test -f "$dir/.runner"; then
  runner_path
  sudo systemctl restart "actions.runner.${repo/\//-}.$name.service"
  echo "✓ $name is already installed in $dir; its tools are up to date."
  exit 0
fi

# Latest runner release, checked against the digest GitHub publishes for it.
asset=$(gh api repos/actions/runner/releases/latest \
  -q '.assets[] | select(.name | test("^actions-runner-linux-x64-[0-9.]+\\.tar\\.gz$")) | "\(.browser_download_url) \(.digest)"')
url=${asset% *} digest=${asset#* sha256:}
archive=$(mktemp)
trap 'rm -f "$archive"' EXIT
curl -fsSL -o "$archive" "$url"
echo "$digest  $archive" | sha256sum -c -

sudo mkdir -p "$dir"
sudo tar -xzf "$archive" -C "$dir"
sudo chown -R "$user:$user" "$dir"

# A registration token lasts an hour and only registers a runner.
token=$(gh api -X POST "repos/$repo/actions/runners/registration-token" -q .token)
cd "$dir"
sudo -u "$user" ./config.sh --unattended --replace \
  --url "https://github.com/$repo" --token "$token" \
  --name "$name" --labels "$labels" --work _work
# With a system libvips (Omarchy has one), sharp skips its prebuilt binary and
# tries a node-gyp build that fails npm ci. The runner reads .env into each job.
echo SHARP_IGNORE_GLOBAL_LIBVIPS=1 | sudo -u "$user" tee -a .env >/dev/null
runner_path
sudo ./svc.sh install "$user"
sudo ./svc.sh start
echo "✓ $name is installed and running as $user."

gh api "repos/$repo/actions/runners" -q '.runners[] | "\(.name) \(.status) \([.labels[].name] | join(","))"'

#!/usr/bin/env bash
# Runs on an EC2 instance (ec2_up.sh copies it there): installs Ansible and runs the
# playbook for one tier, like Vagrant does locally. The passwords arrive on stdin,
# not the command line.
set -euo pipefail
tier="$1"

sudo cloud-init status --wait >/dev/null 2>&1 || true   # wait for first-boot setup to finish
if ! command -v ansible-playbook >/dev/null; then
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ansible >/dev/null
fi

sudo rm -rf /opt/expense-src
sudo mkdir -p /opt/expense-src
sudo tar -xzf /tmp/expense-src.tgz -C /opt/expense-src
rm -f /tmp/expense-src.tgz

sudo sh -c 'umask 077; cat > /root/expense-secrets.json'
trap 'sudo rm -f /root/expense-secrets.json' EXIT

cd /opt/expense-src/ansible
sudo ansible-playbook -i inventories/aws/hosts.yml site.yml --limit "$tier" -e @/root/expense-secrets.json

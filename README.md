# Expense Tracker

## Setup

Copy the example settings file and set your own passwords.

```
cp .env.example .env
```

On Windows PowerShell use `Copy-Item .env.example .env` instead.

Open `.env` and replace `change-me-db` and `change-me-redis` with your own passwords (letters, numbers, `-` and `_` only).

## Containers (local)

Requires Docker Desktop.

```
docker compose up -d --build --wait
```

Open http://localhost:8080 in a browser.

To stop it, run `docker compose down`. Add `-v` to delete the data too.

## Virtual machines (local)

Requires the following, installed in this order.

1. VMware Workstation
2. Vagrant
3. Vagrant VMware Utility
4. The Vagrant VMware plugin, installed with `vagrant plugin install vagrant-vmware-desktop`

Then start the VMs.

```
cd vagrant
vagrant up
```

Open http://localhost:8081 in a browser.

Other commands, run from the `vagrant` folder:

- `vagrant halt` stops the VMs and keeps the data
- `vagrant provision` runs Ansible again after a code change
- `vagrant destroy -f` deletes the VMs

## AWS

### One-time setup

1. Install the AWS CLI. On Windows, run the scripts from Git Bash. `ecs_up.sh` also needs Docker running.
2. Create an IAM user for the project and give it these AWS managed policies.
   - AmazonEC2FullAccess
   - AmazonECS_FullAccess
   - AmazonEC2ContainerRegistryFullAccess
   - AmazonElasticFileSystemFullAccess
   - CloudWatchLogsFullAccess
   - AmazonSSMFullAccess
   - IAMFullAccess
   - SignInLocalDevelopmentAccess
3. Sign in to the CLI as that user.

```
aws login
aws sts get-caller-identity
```

### Deploy

Run these from the main project folder, after setting up `.env`.

```
bash aws/ec2_up.sh
bash aws/ecs_up.sh
bash aws/teardown.sh
```

`ec2_up.sh` deploys the VM version and `ecs_up.sh` deploys the container version. Each prints the website address when it is ready. If you run both, run `ec2_up.sh` first.

Run `teardown.sh` when you are done to delete everything.

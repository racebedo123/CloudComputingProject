# Expense Tracker

A simple expense tracker web app with four tiers: an Nginx web server, a Flask API, a PostgreSQL database and a Redis cache. The project runs the same app two ways, with Docker containers and with virtual machines, both locally and on AWS.

## Project layout

- `api/` - Flask API and its Dockerfile
- `frontend/` - web page (HTML, JavaScript, Chart.js), Nginx config and Dockerfile
- `db/` - database schema, sample data (300 expenses) and a Dockerfile used on AWS
- `docker-compose.yml` - runs the four tiers as containers
- `vagrant/Vagrantfile` - creates the four tiers as VMs
- `ansible/` - playbook and roles that install and configure each VM
- `aws/` - scripts that deploy to AWS and tear everything down

## Setup

Copy the example settings file and set your own passwords.

```
cp .env.example .env
```

On Windows PowerShell use `Copy-Item .env.example .env` instead.

Open `.env` and replace `change-me-db` and `change-me-redis` with your own passwords (letters, numbers, `-` and `_` only). The `.env` file is not uploaded to GitHub. Docker Compose, Vagrant and the AWS scripts all read it.

## Containers (local)

Requires Docker Desktop.

```
docker compose up -d --build --wait
```

Open http://localhost:8080 in a browser.

To stop it, run `docker compose down`. The data is kept in a Docker volume. Add `-v` to delete the data too.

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

Open http://localhost:8081 in a browser. The first run downloads an Ubuntu image and takes 15 to 30 minutes.

Other commands, run from the `vagrant` folder:

- `vagrant halt` stops the VMs and keeps the data
- `vagrant provision` runs Ansible again after a code change
- `vagrant destroy -f` deletes the VMs

The four VMs use about 3 GB of memory in total. Each VM has a firewall that only allows connections from the tier in front of it.

## AWS

There is one script for each version and one script to delete everything.

- `aws/ec2_up.sh` - VM version on four t3.micro EC2 instances, set up by the same Ansible playbooks (about $0.065 an hour)
- `aws/ecs_up.sh` - container version on ECS Fargate, with the images stored in ECR (about $0.07 an hour)
- `aws/teardown.sh` - deletes everything the two scripts created

Always run the teardown script when you are done, since the AWS resources cost money while they run.

### One-time setup

1. Install the AWS CLI. The scripts are bash scripts, so on Windows run them from Git Bash. `ecs_up.sh` also needs Docker running.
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

Each deploy script takes about 15 minutes and prints the website address when it is ready. If you run both versions, run `ec2_up.sh` first.

The EC2 version copies the project to each instance and runs the Ansible playbook there. The ECS version builds the Docker images, pushes them to ECR and runs each tier as a Fargate service. The database data is stored on EFS. Passwords are stored encrypted in AWS Systems Manager.

The teardown script leaves one free item behind, the ECS Service Connect namespace, which the next deploy reuses. It can be deleted in the AWS Cloud Map console.

## API

- `GET /api/health` - checks that the database and cache are reachable
- `GET /api/categories` - lists the expense categories
- `GET /api/expenses` - lists expenses, with optional `month` and `category_id` filters
- `POST /api/expenses` - adds an expense
- `PUT /api/expenses/<id>` - edits an expense
- `DELETE /api/expenses/<id>` - deletes an expense
- `GET /api/summary` - totals for the dashboard charts, cached in Redis

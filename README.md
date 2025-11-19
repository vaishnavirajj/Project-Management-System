# Project Management System – AWS Deployment Guide

This repository contains a full-stack MERN Project Management System plus the automation needed to deploy it on AWS using infrastructure-as-code and configuration management. The DevOps workflow combines Terraform (for provisioning) and Ansible (for configuration + application deployment).

## Architecture Overview
- **Terraform** builds a single Ubuntu-based EC2 instance, a security group with ingress for SSH/HTTP/app ports, and outputs the instance public IP/DNS (`Terraform/main.tf`, `variables.tf`, `outputs.tf`).
- **Ansible** connects to that instance, installs system dependencies (Node 18, MongoDB, nginx), clones this repo, installs the backend/frontend packages, builds the React app, configures a systemd service for the backend, and sets up nginx as the reverse proxy (`ansible/playbook.yml`).
- **Application**: `Backend` (Express + MongoDB) and `Frontend` (Vite + React). The backend listens on port 5000, MongoDB on 27017, nginx serves the compiled frontend and proxies `/api` to the backend.

```
Infrastructure layer          Configuration layer     Application layer
Terraform  ──────► EC2  ─────► Ansible  ────────► Node/React/Mongo + nginx
```

## Prerequisites
- AWS account with permissions for EC2, VPC (default), IAM key pairs, and security groups.
- Locally installed: [Terraform ≥ 1.6](https://developer.hashicorp.com/terraform/downloads), [Ansible ≥ 2.15](https://docs.ansible.com), Git, and OpenSSH.
- An existing AWS key pair or the ability to create one, with the `.pem` stored at `~/.ssh/<key_name>.pem` and chmod 400 on Unix or appropriate ACL on Windows.
- (Optional) An S3 bucket + DynamoDB table if you want to store Terraform state remotely (not configured by default).

## 1. Clone the repository
```bash
git clone https://github.com/aviralshukla12/Project-Management-System.git
cd Project-Management-System
```
> If you have your own fork or modified code, either push it to GitHub and update the Ansible `git` task or copy the repo to the target server later.

## 2. Provide AWS credentials
Export environment variables or run `aws configure` so Terraform can call AWS APIs. Example:
```bash
export AWS_ACCESS_KEY_ID=AKIA...
export AWS_SECRET_ACCESS_KEY=...
export AWS_DEFAULT_REGION=us-east-1
```
You can also target a named profile via `AWS_PROFILE`.

## 3. Configure Terraform variables
Edit `Terraform/terraform.tfvars` (create it if missing) to reflect your account/region:
```hcl
aws_region    = "us-east-1"
instance_type = "t3.small"
ami_id        = "ami-0c7217cdde317cfec" # Ubuntu 22.04 for us-east-1 by default
key_name      = "my-aws-keypair"
```
Key points:
- `key_name` must match an AWS EC2 key pair in the target region, and the private key must exist locally so Ansible can SSH.
- You may safely keep the provided AMI for Ubuntu 22.04; swap it if deploying in another region.
- Adjust `instance_type` to meet workload needs (MongoDB + Node + build steps typically run fine on `t3.small`/`t3.medium`).

## 4. Provision infrastructure with Terraform
```bash
cd Terraform
terraform init
terraform fmt       # optional but recommended
terraform validate
terraform plan -out tfplan
terraform apply tfplan
```
On success Terraform will:
1. Create the security group with open ingress on 22/80/3000/27017 (see `aws_security_group.mern_sg`).
2. Launch one EC2 instance using your key pair.
3. Output `server_public_ip` and `server_public_dns`.
4. Generate `ansible/inventory.ini` that points to the new instance and references your SSH key:
   ```
   [mern_servers]
   <public_ip> ansible_user=ubuntu ansible_ssh_private_key_file=~/.ssh/<key_name>.pem
   ```

## 5. Configure and deploy with Ansible
From the repo root (or `cd ..` if you are still in `Terraform/`):
```bash
ansible-playbook -i ansible/inventory.ini ansible/playbook.yml
```
What the playbook does:
1. Updates apt cache and installs `nginx`, `git`, `curl`.
2. Installs Node.js 18.x from Nodesource.
3. Installs MongoDB 7.0, enables and starts the service.
4. Clones this repository into `/home/ubuntu/mern-app`.
5. Installs backend dependencies (`npm install` in `Backend/`) and writes a `.env` file with defaults (port 5000, local Mongo).
6. Installs frontend dependencies and builds the production bundle.
7. Creates a `mern-backend` systemd service that runs `node index.js`.
8. Configures nginx to serve the static frontend and proxy `/api` to `http://localhost:5000`.
9. Restarts nginx and prints deployment info (frontend URL + backend API URL).

### Customizing the Ansible run
- **Backend environment variables**: edit the `copy` task that creates `Backend/.env` to set real secrets (SMTP, JWT, etc.). For more advanced setups, store secrets in AWS Systems Manager Parameter Store or AWS Secrets Manager and fetch them during the playbook run.
- **Repository source**: update the `git` module’s `repo` and `version` values if you deploy from a different branch or fork.
- **MongoDB topology**: the default playbook uses MongoDB on the same host. For Atlas or DocumentDB, change `MONGODB_URI` and optionally skip Mongo installation.
- **Scaling**: to deploy multiple instances, switch to an Auto Scaling Group in Terraform and update the Ansible inventory generation (or use AWS Systems Manager + Ansible Dynamic Inventory).

## 6. Verify the deployment
1. Visit `http://<server_public_ip>` to load the React UI.
2. Call the API health check:
   ```bash
   curl http://<server_public_ip>/api/healthcheck
   ```
3. Check system services if something fails:
   ```bash
   ssh -i ~/.ssh/<key_name>.pem ubuntu@<server_public_ip>
   sudo systemctl status mern-backend
   sudo journalctl -u mern-backend -f
   sudo tail -f /var/log/nginx/error.log
   ```

## 7. Updating the application
- **Redeploy latest code**: rerun the Ansible play (it pulls the `main` branch each time). For zero-downtime strategies consider PM2 or containerization.
- **Backend config change**: edit `/home/ubuntu/mern-app/Backend/.env` and restart the service: `sudo systemctl restart mern-backend`.
- **Frontend rebuild only**: `cd /home/ubuntu/mern-app/Frontend && npm run build && sudo systemctl restart nginx`.

## 8. Tear down infrastructure
To avoid ongoing AWS charges:
```bash
cd Terraform
terraform destroy
```
Ensure the EC2 instance and security group terminate successfully. Remove the generated `ansible/inventory.ini` if it contains sensitive IP/key info.

## 9. Security & hardening checklist
- Restrict SSH ingress in `aws_security_group.mern_sg` to trusted CIDRs.
- Use separate private subnets, NAT gateways, and an Application Load Balancer for production-grade deployments.
- Store Terraform state in an S3 bucket with DynamoDB locking.
- Replace hard-coded secrets in Ansible with Ansible Vault, AWS SSM Parameter Store, or Secrets Manager.
- Add HTTPS by provisioning an ACM certificate and terminating TLS on an ALB or by adding Certbot automation for nginx.

## 10. Next steps / CI/CD ideas
- Add a GitHub Actions workflow that runs `terraform fmt`, `terraform validate`, and an Ansible lint job before deployment.
- Use Packer to bake an AMI with Node/Mongo pre-installed to speed up provisioning.
- Containerize the backend/frontend, push to ECR, and use ECS/Fargate or EKS for horizontal scaling.
- Integrate monitoring (CloudWatch Agent, Prometheus, etc.) and logging (CloudWatch Logs, OpenSearch Service).

Following the Terraform → Ansible → Application flow above reproduces the exact automation checked into this repository while leaving room to evolve toward more sophisticated DevOps practices.

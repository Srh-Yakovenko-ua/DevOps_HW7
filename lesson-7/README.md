# Lesson 7. Dealsbe on Kubernetes (EKS) with Helm

This project provisions an Amazon EKS cluster with Terraform inside the existing
VPC, stores the Dealsbe application image (Django) in ECR, and deploys it with a
Helm chart. Dealsbe is an AI tools directory. The chart ships a Deployment, a
LoadBalancer Service, a ConfigMap (environment variables moved over from
theme 4) and a Horizontal Pod Autoscaler that scales from 2 to 6 pods at 70% CPU.

The whole project is account agnostic. Plug in any AWS credentials and it
deploys into that account without editing the code: the Terraform state bucket
is named after the account id, and the ECR registry host and account id are
resolved at runtime.

## Table of contents

1. [Architecture](#architecture)
2. [Project structure](#project-structure)
3. [Prerequisites](#prerequisites)
4. [How grading maps to this repo](#how-grading-maps-to-this-repo)
5. [Step by step deployment](#step-by-step-deployment)
6. [Verifying the acceptance criteria](#verifying-the-acceptance-criteria)
7. [Testing the autoscaler (HPA)](#testing-the-autoscaler-hpa)
8. [Bonus: Ingress and TLS via cert-manager](#bonus-ingress-and-tls-via-cert-manager)
9. [Teardown](#teardown)
10. [Terraform modules](#terraform-modules)
11. [Helm chart values](#helm-chart-values)
12. [Local validation](#local-validation)
13. [Troubleshooting](#troubleshooting)

## Architecture

```
                          Internet
                             |
                     AWS Load Balancer          (Service type: LoadBalancer)
                       (public DNS/IP)
                             |
   VPC 10.0.0.0/16   +-------+--------------------------------+
                     |  Public subnets (x3, tagged for elb)   |
                     |  Internet Gateway + NAT Gateway        |
                     +----------------------------------------+
                     |  Private subnets (x3)                  |
                     |    EKS managed node group (2-4 nodes)  |
                     |      Dealsbe pods (HPA 2-6)            |
                     |        envFrom: ConfigMap              |
                     |        image: <ECR>/lesson-7-ecr       |
                     +----------------------------------------+

  State backend: S3 (versioned, encrypted) + DynamoDB lock table
  Registry:      ECR repository (scan on push, lifecycle policy)
  Control plane: EKS (API_AND_CONFIG_MAP auth, creator is admin)
```

The cluster runs in the same VPC design as lesson 5 and 6 (same module,
`10.0.0.0/16`, 3 public and 3 private subnets across 3 AZs). The public subnets
are tagged `kubernetes.io/role/elb=1` so AWS automatically places the Service's
load balancer there. The worker nodes run in the private subnets and reach the
internet through the NAT Gateway.

## Project structure

```
lesson-7/
├── main.tf                  # Wires s3-backend, vpc, ecr and eks modules
├── backend.tf               # S3 + DynamoDB remote state backend
├── provider.tf              # AWS provider
├── versions.tf              # Terraform and provider version constraints
├── variables.tf             # Root input variables (all have defaults)
├── locals.tf                # Tags, AZs, account-based bucket and cluster name
├── outputs.tf               # Aggregated outputs (ECR URL, kubeconfig command)
├── Makefile                 # Shortcuts: bootstrap, apply, kubeconfig, helm
│
├── modules/
│   ├── s3-backend/          # S3 bucket + DynamoDB table for remote state
│   ├── vpc/                 # VPC, subnets, IGW, NAT, routes (+ EKS subnet tags)
│   ├── ecr/                 # ECR repository, access and lifecycle policy
│   └── eks/                 # EKS cluster, IAM roles, node group, add-ons
│       ├── eks.tf           #   cluster + node group + vpc-cni/coredns/kube-proxy
│       ├── iam.tf           #   control-plane and node IAM roles
│       ├── variables.tf
│       └── outputs.tf
│
├── charts/
│   └── django-app/          # Helm chart (deploys Dealsbe; resources named "dealsbe")
│       ├── Chart.yaml
│       ├── values.yaml       # image, service, config (env), autoscaling, ingress
│       └── templates/
│           ├── configmap.yaml       # env vars from theme 4
│           ├── deployment.yaml      # Dealsbe image from ECR + envFrom ConfigMap
│           ├── service.yaml         # type LoadBalancer
│           ├── hpa.yaml             # 2-6 pods at 70% CPU
│           ├── ingress.yaml         # bonus: Ingress + TLS (cert-manager)
│           ├── serviceaccount.yaml
│           ├── _helpers.tpl
│           └── NOTES.txt
│
├── app/                     # Dealsbe application (Django), source for the ECR image
│   ├── Dockerfile
│   ├── entrypoint.sh
│   ├── requirements.txt
│   ├── manage.py
│   └── config/{settings,urls,wsgi,asgi}.py
│
└── scripts/
    └── push-to-ecr.sh       # Build and push the Dealsbe image to ECR
```

The Helm chart folder stays `charts/django-app` (the app is a Django app and the
task asks for this path). The `nameOverride: dealsbe` value brands the
Kubernetes resources as `dealsbe`, so a `helm upgrade --install dealsbe` produces
`dealsbe`, `dealsbe-config` and so on.

## Prerequisites

| Tool      | Version | Purpose                              |
|-----------|---------|--------------------------------------|
| Terraform | >= 1.5  | Provision AWS infrastructure         |
| AWS CLI   | >= 2.x  | Credentials, ECR login, kubeconfig   |
| kubectl   | >= 1.28 | Talk to the cluster                  |
| Helm      | >= 3.x  | Deploy the chart                     |
| Docker    | >= 20.x | Build and push the image             |

Configure credentials once:

```bash
aws configure                 # access key, secret, default region (e.g. us-west-2)
aws sts get-caller-identity    # sanity check
```

Everything else (region, project prefix, node sizes) has a default and can be
overridden on the command line, for example `make apply REGION=eu-central-1`.

## How grading maps to this repo

| Criterion (points)                                        | Where                                              |
|-----------------------------------------------------------|----------------------------------------------------|
| EKS module (30)                                           | `modules/eks/` (cluster, IAM, node group, add-ons) |
| ECR module (20)                                           | `modules/ecr/` (repository, policy, lifecycle)     |
| Helm chart: Deployment, Service, ConfigMap, HPA (40)      | `charts/django-app/templates/`                     |
| README (10)                                               | this file                                          |
| Bonus: Ingress + TLS (cert-manager)                       | `charts/django-app/templates/ingress.yaml`         |

## Step by step deployment

Run everything from the `lesson-7/` directory. The `Makefile` wraps every
command; the raw equivalents are shown too.

### 1. Provision the infrastructure (VPC + ECR + EKS)

The S3 state backend is created by this same project, so the very first run
uses a one time bootstrap that creates the bucket, migrates the state into it,
then builds everything else.

```bash
make bootstrap        # first run only: backend + full apply
# day to day afterwards:
make plan
make apply
```

Raw Terraform equivalent:

```bash
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
terraform init -backend=false
terraform apply -target=module.s3_backend            # create the state backend
terraform init -migrate-state -force-copy \
  -backend-config="bucket=lesson-7-tfstate-$ACCOUNT" -backend-config="region=us-west-2"
terraform apply                                      # VPC + ECR + EKS
```

Creating an EKS control plane and node group takes about 12 to 18 minutes.

Useful outputs after apply:

```bash
terraform output ecr_repository_url          # image repository for Helm
terraform output update_kubeconfig_command   # ready to run kubeconfig command
```

### 2. Point kubectl at the cluster

```bash
make kubeconfig
# same as: aws eks update-kubeconfig --name lesson-7-eks --region us-west-2

kubectl get nodes            # should list the worker nodes as Ready
```

The `terraform apply` created the cluster with
`bootstrap_cluster_creator_admin_permissions = true`, so the identity that ran
Terraform already has cluster admin. There is no need to edit the aws-auth
ConfigMap by hand.

### 3. Build and push the Dealsbe image to ECR

```bash
make docker-push
# or directly:
./scripts/push-to-ecr.sh us-west-2 lesson-7-ecr latest
```

The script logs in to ECR, builds the image from `app/` for `linux/amd64` (so
it runs on the x86_64 nodes even from an Apple Silicon laptop) and pushes it. It
prints the final image URI.

### 4. Install metrics-server (required by the HPA)

The HPA reads CPU metrics from `metrics.k8s.io`, which EKS does not ship by
default:

```bash
make metrics-server
# same as: kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl -n kube-system rollout status deploy/metrics-server
```

### 5. Deploy Dealsbe with Helm

Point the chart at your ECR repository (from step 1):

```bash
ECR=$(terraform output -raw ecr_repository_url)

helm upgrade --install dealsbe charts/django-app \
  --namespace default \
  --set image.repository=$ECR \
  --set image.tag=latest
# or: make helm-install IMAGE=$ECR
```

### 6. Get the public address

```bash
kubectl get svc dealsbe \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}{"\n"}'
```

Open `http://<that-address>/`. The Dealsbe landing page shows the pod name and
the DB status, which proves the deployment, ConfigMap and pods are live.

## Verifying the acceptance criteria

```bash
# 1. Cluster created via Terraform and working
kubectl get nodes

# 2. ECR contains the image
aws ecr list-images --repository-name lesson-7-ecr --region us-west-2

# 3. Deployment, Service, HPA running via Helm
helm list
kubectl get deploy,svc,hpa -l app.kubernetes.io/instance=dealsbe
#   or: make status

# 4. ConfigMap created and used by the app
kubectl get configmap dealsbe-config -o yaml
kubectl exec deploy/dealsbe -- printenv | grep -E 'ALLOWED_HOSTS|USE_SQLITE|POSTGRES_DB'

# 5. Public access through the LoadBalancer
curl http://$(kubectl get svc dealsbe -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')/healthz/
```

## Testing the autoscaler (HPA)

The HPA scales from 2 to 6 pods when average CPU passes 70%.

```bash
# Watch the HPA and pods in one terminal
kubectl get hpa dealsbe -w

# Generate CPU load from another terminal
kubectl run load --image=busybox --restart=Never -- \
  /bin/sh -c "while true; do wget -q -O- http://dealsbe/ >/dev/null; done"
# For heavier load, run several of these.

# After a minute the REPLICAS column climbs toward 6.
# Stop the load and it scales back down to 2:
kubectl delete pod load
```

`resources.requests.cpu` is set on the container (100m), which is what the 70%
target is measured against. Without it the HPA cannot compute utilization.

## Bonus: Ingress and TLS via cert-manager

Disabled by default. To expose Dealsbe on its domain with automatic Let's
Encrypt certificates:

```bash
# 1. An ingress controller (once per cluster)
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
  -n ingress-nginx --create-namespace

# 2. cert-manager and a ClusterIssuer named letsencrypt-prod (once per cluster)
helm repo add jetstack https://charts.jetstack.io
helm upgrade --install cert-manager jetstack/cert-manager \
  -n cert-manager --create-namespace --set crds.enabled=true

# 3. Enable the ingress in this chart
helm upgrade --install dealsbe charts/django-app \
  --set image.repository=$ECR \
  --set ingress.enabled=true \
  --set ingress.host=dealsbe.com \
  --set ingress.tls=true \
  --set ingress.className=nginx
```

The template adds the `cert-manager.io/cluster-issuer: letsencrypt-prod`
annotation and a `tls` block, matching the task example. Point a DNS record for
`dealsbe.com` at the ingress controller's load balancer.

## Teardown

Order matters. Remove the Helm release first so AWS deletes the LoadBalancer (an
ELB that Terraform does not manage). Then destroy the infrastructure.

```bash
make helm-uninstall        # deletes Dealsbe and its LoadBalancer/ELB
make destroy               # EKS + VPC + ECR, then the state backend
```

An EKS control plane, worker nodes, the NAT Gateway and any LoadBalancer are
billed per hour. Always tear the stack down after the review.

## Terraform modules

### eks (30 pts)

Self contained EKS module built from raw resources:

- IAM (`iam.tf`): a control plane role (`AmazonEKSClusterPolicy`) and a node
  role with `AmazonEKSWorkerNodePolicy`, `AmazonEKS_CNI_Policy` and
  `AmazonEC2ContainerRegistryReadOnly` (so nodes pull from ECR with no pull
  secret). ARNs use the caller's partition, so it also works in GovCloud/China.
- Control plane (`aws_eks_cluster`): runs in the supplied subnets, public and
  private API endpoint, `authentication_mode = API_AND_CONFIG_MAP` with the
  creator bootstrapped as admin, control plane logs to CloudWatch.
- Managed node group (`aws_eks_node_group`): 2 desired / 2 min / 4 max
  `t3.medium` nodes in the private subnets, `AL2023` AMI, rolling updates,
  `ignore_changes` on desired size so the autoscaler is not fought.
- Add-ons: managed `vpc-cni`, `coredns`, `kube-proxy`.

Outputs the cluster name, endpoint, version, CA data, OIDC issuer, node role and
a ready to run `aws eks update-kubeconfig` command.

### ecr (20 pts)

- Repository with scan on push and AES256 encryption at rest.
- Access policy scoped to the owning account (push/pull).
- Lifecycle policy keeping only the most recent images.
- `force_delete` so `terraform destroy` works even with images present.

Outputs the repository URL, ARN and name.

### vpc

Reused lesson 5 and 6 network with one addition: subnets are tagged for
Kubernetes load balancer discovery (`kubernetes.io/role/elb` on public,
`kubernetes.io/role/internal-elb` on private, plus
`kubernetes.io/cluster/<name>=shared`).

### s3-backend

S3 bucket (versioned, encrypted, public access blocked) plus a DynamoDB lock
table. The bucket name is derived from the account id for global uniqueness.

## Helm chart values

| Key                                          | Default             | Description                                     |
|----------------------------------------------|---------------------|-------------------------------------------------|
| `image.repository`                           | `REPLACE_WITH_ECR`  | ECR repository URL (set at install time)        |
| `image.tag`                                  | `latest`            | Image tag                                       |
| `nameOverride`                               | `dealsbe`           | Brands the Kubernetes resources                 |
| `replicaCount`                               | `2`                 | Replicas when autoscaling is off                |
| `config.*`                                   | theme-4 env         | Rendered into the ConfigMap, injected via envFrom |
| `service.type`                               | `LoadBalancer`      | External access                                 |
| `service.port`                               | `80`                | LB port to container http (8000)                |
| `autoscaling.enabled`                        | `true`              | Create the HPA                                  |
| `autoscaling.minReplicas` / `maxReplicas`    | `2` / `6`           | HPA bounds                                       |
| `autoscaling.targetCPUUtilizationPercentage` | `70`                | Scale up threshold                              |
| `resources.requests.cpu`                     | `100m`              | Basis for the HPA percentage                    |
| `ingress.enabled`                            | `false`             | Bonus Ingress + TLS                             |

The `config` block is the ConfigMap with the environment variables from theme 4
(`DEBUG`, `SECRET_KEY`, `ALLOWED_HOSTS`, `POSTGRES_*`). It is injected into the
container with `envFrom: configMapRef`.

Database mode. The image defaults to `USE_SQLITE=1`, so it runs in the cluster
with only the ConfigMap, no database pod required, and the app reports
`Database (sqlite): connected`. The full set of theme-4 `POSTGRES_*` variables
is still carried in the ConfigMap; set `USE_SQLITE=0` and point `POSTGRES_HOST`
at a real PostgreSQL (in-cluster or RDS) to switch to Postgres.

Note: `SECRET_KEY` lives in the ConfigMap because the task asks for the theme-4
env to be moved there. In a real production setup a sensitive value like this
belongs in a Kubernetes Secret.

## Local validation

Everything was validated statically so the code is known good before any real
deploy:

```bash
# Terraform: formatting + full validation of root and all 4 modules
terraform fmt -recursive -check
terraform init -backend=false && terraform validate     # Success! The configuration is valid.

# Helm: lint + render + schema validate every resource against the k8s API
helm lint charts/django-app
helm template dealsbe charts/django-app --set image.repository=example.com/repo \
  | kubeconform -strict -summary -kubernetes-version 1.31.0     # all resources Valid

# Docker image: built and run locally, both endpoints return HTTP 200
docker build -t dealsbe app/
docker run -p 8000:8000 -e USE_SQLITE=1 dealsbe
curl localhost:8000/healthz/     # {"status": "ok"}
```

The committed `.terraform.lock.hcl` carries provider checksums for Linux, macOS
and Windows (amd64 and arm64), so `terraform init` works on any of them without
a checksum error.

## Troubleshooting

| Symptom                                   | Fix                                                                 |
|-------------------------------------------|---------------------------------------------------------------------|
| `helm install` uses the placeholder image | Pass `--set image.repository=$(terraform output -raw ecr_repository_url)` |
| HPA shows `<unknown>/70%`                  | Install metrics-server (`make metrics-server`) and wait about a minute |
| Pods `ImagePullBackOff`                    | Make sure the image was pushed and the tag matches `image.tag`      |
| Service has no external address           | Wait 1 to 2 min; check the public subnets carry `kubernetes.io/role/elb=1` |
| `terraform destroy` stuck on the VPC       | Run `make helm-uninstall` first so the LoadBalancer/ELB is deleted  |
| kubectl `Unauthorized`                     | Re-run `make kubeconfig` with the same identity that ran Terraform  |

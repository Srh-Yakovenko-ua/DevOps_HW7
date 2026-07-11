# DevOps HW7. Dealsbe on Kubernetes (EKS) with Helm

Homework for the "Learning Helm" topic. It deploys Dealsbe, an AI tools
directory, on an Amazon EKS cluster provisioned with Terraform inside the
existing VPC. The image is stored in ECR and the app is deployed with a Helm
chart (Deployment, LoadBalancer Service, ConfigMap and a Horizontal Pod
Autoscaler).

Everything lives in [`lesson-7/`](./lesson-7/). Full documentation and step by
step commands are in [`lesson-7/README.md`](./lesson-7/README.md).

```
lesson-7/
├── *.tf                 # Terraform root (VPC + ECR + EKS)
├── modules/             # s3-backend, vpc, ecr, eks
├── charts/django-app/   # Helm chart: deployment, service, configmap, hpa (+ ingress bonus)
├── app/                 # Dealsbe application (Django), source for the ECR image
├── scripts/             # push-to-ecr.sh
└── Makefile             # bootstrap / apply / kubeconfig / helm / destroy
```

Quick start:

```bash
cd lesson-7
make bootstrap        # Terraform: S3 backend + VPC + ECR + EKS
make kubeconfig       # point kubectl at the cluster
make docker-push      # build and push the Dealsbe image to ECR
make metrics-server   # required by the HPA
helm upgrade --install dealsbe charts/django-app \
  --set image.repository=$(terraform output -raw ecr_repository_url)
```

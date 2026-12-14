# oficina-mecanica-infra

Infraestrutura do projeto Oficina Mecânica, em Terraform no Google Cloud.

Este repositório cria a rede (VPC e sub-redes), o cluster GKE, o Artifact Registry e a instância do Cloud SQL. O usuário e o banco da aplicação são criados pelo repositório `oficina-mecanica-db`, que lê as saídas daqui por `terraform_remote_state`.

## Ciclo de vida

Projeto de estudo: a infraestrutura é criada para testes e destruída em seguida, para evitar custo.

O workflow `Infrastructure` (manual) executa `apply` ou `destroy` da stack inteira. Ao criar, verifica se os nós do GKE estão prontos.

## Credenciais

Nenhum valor sensível fica no repositório. O workflow lê os secrets do GitHub (`GCP_PROJECT_ID`, `DB_PASSWORD`, `GCP_WORKLOAD_IDENTITY_PROVIDER`, `GCP_SERVICE_ACCOUNT`) e as variáveis do ambiente (`GCP_REGION`).

## Uso local

```bash
terraform init
terraform plan -var="project_id=<projeto>" -var="db_password=<senha>"
```

O state fica no bucket GCS definido em `backend.tf`.

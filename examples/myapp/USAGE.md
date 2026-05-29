# Guia end-to-end — do zero ao deploy em prod

Tutorial completo usando o exemplo `examples/myapp`. Aplica o padrão da skill **helm-best-practices**:
chart production-grade + CD push-based em GitHub Actions + secrets com **SOPS/helm-secrets**, multi-cloud (EKS/GKE/AKS).

> Convenção: valores por ambiente em `environments/<env>/values.yaml`; secrets cifrados em `environments/<env>/secrets.yaml`. O chart fica em `charts/myapp`.

---

## 0. Pré-requisitos

```bash
helm version            # >= 4.1 (ou 3.16+)
sops --version          # 3.9+
helm plugin install https://github.com/jkroepke/helm-secrets   # plugin SOPS
# opcional (validação local): kubeconform, kube-score, trivy
brew install kubeconform kube-score trivy   # macOS
```

---

## 1. Estrutura

```
examples/myapp/
├── .sops.yaml                      # regras de criptografia (key por env)
├── charts/myapp/                   # o chart (templates, values, schema, README)
├── environments/
│   ├── dev/{values.yaml, secrets.yaml(cifrado), secrets.example.yaml}
│   ├── hml/...
│   └── prod/...
└── .github/workflows/{helm-ci.yml, helm-cd.yml}
```

A ordem dos `-f` importa: **o último vence**. Sempre `values.yaml` (chart) → `environments/<env>/values.yaml` → `secrets.yaml`.

---

## 2. Validar o chart localmente

```bash
cd examples/myapp
CHART=charts/myapp

# lint estrito em cada ambiente
for e in dev hml prod; do helm lint $CHART --strict -f environments/$e/values.yaml; done

# renderizar e inspecionar (use o secrets.example p/ teste local)
helm template myapp $CHART \
  -f $CHART/values.yaml \
  -f environments/prod/values.yaml \
  -f environments/prod/secrets.example.yaml \
  --set image.digest=sha256:0000000000000000000000000000000000000000000000000000000000000000 \
  --namespace myapp | tee /tmp/rendered.yaml

# validar schema da API + best practices + segurança
kubeconform -strict -summary -kubernetes-version 1.30.0 -ignore-missing-schemas /tmp/rendered.yaml
kube-score score /tmp/rendered.yaml
trivy config /tmp/rendered.yaml --severity CRITICAL,HIGH
```

> Este chart foi validado: `helm lint` passa nos 3 ambientes e `trivy config` reporta 0 CRITICAL/HIGH (41/42 testes; o único MEDIUM é "untrusted registry" do nome de exemplo).

---

## 3. Secrets com SOPS

### 3.1 Escolher a key (uma vez)

Edite `.sops.yaml`. **Preferir KMS cloud** — assim o CI decripta pela mesma identidade OIDC, sem chave estática:

```yaml
creation_rules:
  - path_regex: environments/(dev|hml)/secrets\.yaml$
    encrypted_regex: ^(secrets|data|stringData)$
    kms: arn:aws:kms:us-east-1:SEU_ACCOUNT:alias/sops-nonprod
  - path_regex: environments/prod/secrets\.yaml$
    encrypted_regex: ^(secrets|data|stringData)$
    kms: arn:aws:kms:us-east-1:SEU_ACCOUNT:alias/sops-prod
```

Alternativas: `gcp_kms:`, `azure_keyvault:`, ou `age:` (sem cloud — a chave privada vira o único secret no CI, menos ideal).

Crie a KMS key e a permissão de decrypt no Terraform (skill **terraform-sre-sec**).

### 3.2 Cifrar

```bash
cp environments/prod/secrets.example.yaml environments/prod/secrets.yaml
# edite os valores reais:
vim environments/prod/secrets.yaml
# cifre in-place (usa a key do .sops.yaml conforme o path):
sops -e -i environments/prod/secrets.yaml
# commite o arquivo CIFRADO (chaves legíveis, valores cifrados):
git add environments/prod/secrets.yaml
```

Para editar depois (decripta no editor, recifra ao salvar):
```bash
sops environments/prod/secrets.yaml
```

> **Nunca** commite `secrets.yaml` em claro. O `.gitignore` cobre `*.dec.yaml`. Adicione um hook de pre-commit que rejeite valores legíveis em `secrets.yaml`.

---

## 4. Deploy local (manual) com helm-secrets

```bash
helm secrets upgrade --install myapp charts/myapp \
  --namespace myapp --create-namespace \
  -f charts/myapp/values.yaml \
  -f environments/prod/values.yaml \
  -f environments/prod/secrets.yaml \          # helm-secrets decripta sozinho
  --set image.digest=sha256:SEU_DIGEST \
  --atomic --wait --timeout 10m

helm test myapp -n myapp
kubectl rollout status deploy/myapp -n myapp
```

`--atomic` faz **rollback automático** se o rollout não convergir no `--timeout`.

---

## 5. Configurar o pipeline (CI/CD)

### 5.1 OIDC no provider (sem chave estática)

| Cloud | O que criar |
|---|---|
| **AWS/EKS** | OIDC provider + IAM role com trust `sub=repo:ORG/REPO:environment:<env>`; permissões: acesso ao EKS (access entry) + `kms:Decrypt` na key do SOPS. |
| **GCP/GKE** | Workload Identity Federation provider + SA com `container.developer` + `cloudkms.cryptoKeyDecrypter`. |
| **Azure/AKS** | App registration com federated credential + `AKS Cluster User` + Key Vault `Decrypt`. |
| **Oracle/OKE** | Identity Domain com Identity Propagation Trust (GitHub OIDC → UPST) **ou** OIDC nativo do OKE; policy `use clusters` + OCIR `read repos`. **SOPS via age/Vault** — OCI KMS não é suportado. |

Tudo provisionável no Terraform (skill **terraform-sre-sec**). A trust policy OIDC do `sub` precisa refletir o `environment:` (ver skill **github-actions-best-practices**).

### 5.2 Secrets/vars no repo

```bash
gh secret set AWS_DEPLOY_ROLE_ARN --body "arn:aws:iam::...:role/myapp-deploy"
gh variable set AWS_REGION --body "us-east-1"
gh variable set EKS_CLUSTER --body "meu-cluster"
```

> Acima é o caso **single-cluster** (variáveis de repositório). Para **múltiplos ambientes em clusters/contas diferentes** (dev e prod separados), defina essas vars/secrets **por Environment** (`gh variable set ... --env production`) — o escopo de Environment vence o de repositório, então a mesma referência `${{ vars.EKS_CLUSTER }}` resolve para o cluster certo. O passo a passo para os quatro providers (EKS/GKE/AKS/OKE), incluindo identidade OIDC e registry cross-account, está em [references/ci-cd-pipeline.md §4](../../skills/helm-best-practices/references/ci-cd-pipeline.md).

### 5.3 Environments + gates (Settings → Environments)

- `dev` — sem gate (deploy automático).
- `hml` — 1 required reviewer.
- `prod` — required reviewers + wait timer + deployment branch policy (`main`).

### 5.4 Disparar

- **CI** (`helm-ci.yml`): roda sozinho em PR/push — lint, kubeconform, trivy, package.
- **CD** (`helm-cd.yml`): `workflow_dispatch` informando `env` e `image_digest`. O gate do Environment segura prod até a aprovação.

```bash
gh workflow run helm-cd.yml -f env=prod -f image_digest=sha256:SEU_DIGEST
```

---

## 6. Pipeline ponta-a-ponta (build → prod)

1. **Build** da imagem em job separado → push → captura o **digest** imutável.
2. **CI** do chart valida com o digest.
3. **CD dev** automático após merge.
4. **CD hml** com 1 aprovação; mesmo digest.
5. **CD prod** com required reviewers; **mesmo digest** promovido (nunca rebuild por tag).

Promova sempre o **digest** que passou pelos gates anteriores — não uma tag mutável.

---

## 7. Rollback e operação

```bash
helm history myapp -n myapp                  # revisões
helm rollback myapp <revisão> -n myapp       # volta pra revisão boa
kubectl get pods -n myapp -w                 # acompanha
```

Release presa em `pending-upgrade` (run abortado):
```bash
helm rollback myapp -n myapp        # volta pra última revisão deployed
# ou no próximo upgrade: --cleanup-on-fail
```

---

## 8. Checklist antes do primeiro prod

- [ ] `image.digest` setado (não tag) no deploy de prod
- [ ] `secrets.yaml` de prod cifrado com a key **prod** do SOPS
- [ ] Role OIDC com `kms:Decrypt` na key + acesso ao cluster
- [ ] Environment `prod` com required reviewers
- [ ] `helm lint`/`kubeconform`/`trivy` verdes no CI
- [ ] PDB + HPA + anti-affinity ativos (já no `environments/prod/values.yaml`)
- [ ] Runbook de rollback conhecido pelo on-call

Detalhes e racional em `../../skills/helm-best-practices/SKILL.md` e no `references/checklist.md`.

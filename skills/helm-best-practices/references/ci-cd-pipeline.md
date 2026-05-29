# CI/CD push-based — GitHub Actions + Helm (multi-cloud)

Pipeline em dois workflows: **CI** (valida o chart em todo PR/push) e **CD** (faz `helm upgrade --install` no cluster, com gate por GitHub Environment). Auth no cluster sempre por **OIDC / Workload Identity**.

> O hardening do *workflow em si* (bloco `permissions`, action pinning por SHA, `pull_request_target`, input injection, Dependabot) é responsabilidade da skill **github-actions-best-practices**. Aqui foco nos passos **helm-específicos** e na autenticação multi-cloud. Cruze as duas.

---

## 1. CI — validação do chart (`.github/workflows/helm-ci.yml`)

Roda em PR e push. Falha o merge se o chart não passar no gate.

```yaml
name: Helm CI

on:
  pull_request:
    paths: ["charts/**", "environments/**", ".github/workflows/helm-ci.yml"]
  push:
    branches: [main]
    paths: ["charts/**", "environments/**"]

permissions:
  contents: read        # mínimo; CI não precisa de id-token

concurrency:
  group: helm-ci-${{ github.ref }}
  cancel-in-progress: true     # CI pode cancelar runs antigos do mesmo PR

env:
  CHART: charts/myapp
  K8S_VERSION: "1.30.0"        # versão do cluster alvo (kubeconform valida contra ela)

jobs:
  validate:
    runs-on: ubuntu-latest
    timeout-minutes: 15
    steps:
      - uses: actions/checkout@v6

      - uses: azure/setup-helm@v4
        with:
          version: v4.1.3

      - name: Helm dependency build
        run: helm dependency build "$CHART"

      - name: Helm lint (strict, todos os ambientes)
        run: |
          set -e
          for env in dev hml prod; do
            echo "::group::lint $env"
            helm lint "$CHART" --strict -f "environments/$env/values.yaml"
            echo "::endgroup::"
          done

      - name: Render (prod values)
        run: |
          helm template myapp "$CHART" \
            -f "$CHART/values.yaml" \
            -f environments/prod/values.yaml \
            --namespace myapp > /tmp/rendered.yaml
          echo "rendered $(grep -c '^kind:' /tmp/rendered.yaml) manifests"

      - name: kubeconform (schema da API k8s)
        run: |
          curl -sSLo /tmp/kc.tar.gz \
            https://github.com/yannh/kubeconform/releases/download/v0.6.7/kubeconform-linux-amd64.tar.gz
          tar -xzf /tmp/kc.tar.gz -C /usr/local/bin kubeconform
          kubeconform -strict -summary \
            -kubernetes-version "$K8S_VERSION" \
            -ignore-missing-schemas \
            /tmp/rendered.yaml

      - name: kube-score (best practices)
        continue-on-error: true     # report-only; vire gate quando o chart estabilizar
        run: |
          curl -sSLo /tmp/ks.tar.gz \
            https://github.com/zegl/kube-score/releases/download/v1.18.0/kube-score_1.18.0_linux_amd64.tar.gz
          tar -xzf /tmp/ks.tar.gz -C /usr/local/bin kube-score
          kube-score score /tmp/rendered.yaml --output-format ci | tee /tmp/kube-score.txt

      - name: Trivy config (misconfig do chart)
        uses: aquasecurity/trivy-action@0.28.0
        with:
          scan-type: config
          scan-ref: charts/myapp
          severity: CRITICAL,HIGH
          exit-code: "1"           # falha em CRITICAL/HIGH de misconfig

      - name: helm-unittest
        run: |
          helm plugin install https://github.com/helm-unittest/helm-unittest || true
          helm unittest "$CHART"

      - name: Package chart
        run: helm package "$CHART" --destination /tmp/pkg

      - uses: actions/upload-artifact@v7
        with:
          name: chart-${{ github.sha }}
          path: |
            /tmp/pkg/*.tgz
            /tmp/rendered.yaml
            /tmp/kube-score.txt
          retention-days: 14

      - name: CI summary
        if: always()
        run: |
          {
            echo "## Helm CI — \`$CHART\`"
            echo ""
            echo "| Check | Status |"
            echo "|---|---|"
            echo "| helm lint (dev/hml/prod) | ${{ job.status }} |"
            echo "| kubeconform (k8s $K8S_VERSION) | see logs |"
            echo "| trivy config | see logs |"
            echo "| helm-unittest | see logs |"
          } >> "$GITHUB_STEP_SUMMARY"
```

### Opcional: `helm diff` no PR (mostra o que mudaria sem aplicar)

Requer credenciais read-only do cluster (mesma auth da seção 3, com role só-leitura). Adicione um job com `permissions: id-token: write`, autentique no cluster e:

```yaml
      - run: helm plugin install https://github.com/databus23/helm-diff
      - name: Plan (diff)
        run: |
          helm diff upgrade myapp "$CHART" \
            -f environments/${{ inputs.env }}/values.yaml \
            --namespace myapp --allow-unreleased --no-color > /tmp/diff.txt || true
          {
            echo "## Helm diff — ${{ inputs.env }}"
            echo '```diff'
            cat /tmp/diff.txt
            echo '```'
          } >> "$GITHUB_STEP_SUMMARY"
```

### Opcional: chart-testing (`ct`) em cluster kind efêmero

```yaml
  ct-install:
    runs-on: ubuntu-latest
    timeout-minutes: 20
    steps:
      - uses: actions/checkout@v6
        with: { fetch-depth: 0 }
      - uses: helm/kind-action@v1
      - uses: helm/chart-testing-action@v2
      - run: ct lint --target-branch main
      - run: ct install --target-branch main   # instala de verdade no kind e roda helm test
```

---

## 2. CD — deploy push-based (`.github/workflows/helm-cd.yml`)

`helm upgrade --install --atomic` no cluster, com gate humano via Environment. **Não usa `cancel-in-progress: true`** — cancelar um upgrade no meio deixa a release num estado ruim.

```yaml
name: Helm CD

on:
  workflow_dispatch:
    inputs:
      env:
        description: Ambiente alvo
        required: true
        type: choice
        options: [dev, hml, prod]
      image_digest:
        description: "Digest da imagem (sha256:...)"
        required: true
        type: string

permissions:
  id-token: write       # OIDC p/ assumir credencial cloud
  contents: read

concurrency:
  group: helm-cd-${{ inputs.env }}-myapp
  cancel-in-progress: false      # NUNCA cancelar um upgrade em andamento

env:
  CHART: charts/myapp
  RELEASE: myapp
  NAMESPACE: myapp

jobs:
  deploy:
    runs-on: ubuntu-latest
    environment: ${{ inputs.env }}    # gate: required reviewers em prod
    timeout-minutes: 20
    steps:
      - uses: actions/checkout@v6

      - uses: azure/setup-helm@v4
        with:
          version: v4.1.3

      # ---- AUTH NO CLUSTER (escolha UMA das três seções abaixo) ----
      # (ver seção 3 para EKS / GKE / AKS)

      # input livre vai por env var, nunca direto em ${{ }} no run: (anti script-injection)
      - name: Validate image digest
        env:
          IMAGE_DIGEST: ${{ inputs.image_digest }}
        run: |
          case "$IMAGE_DIGEST" in
            sha256:*) ;;
            *) echo "::error::image_digest deve ser sha256:..."; exit 1 ;;
          esac

      - name: Helm deps + plugins (SOPS)
        run: |
          helm dependency build "$CHART"
          helm plugin install https://github.com/jkroepke/helm-secrets || true
          # sops já vem no ubuntu-latest? senão:
          command -v sops >/dev/null || {
            curl -sSLo /usr/local/bin/sops \
              https://github.com/getsops/sops/releases/download/v3.9.4/sops-v3.9.4.linux.amd64
            chmod +x /usr/local/bin/sops
          }

      # helm-secrets decripta environments/<env>/secrets.yaml (SOPS) em memória.
      # A key do SOPS é cloud KMS -> a identidade OIDC autenticada acima já tem kms:Decrypt.
      - name: Deploy (helm secrets upgrade --install --atomic)
        env:
          IMAGE_DIGEST: ${{ inputs.image_digest }}
          TARGET_ENV: ${{ inputs.env }}          # type:choice já restringe, mas mantém o padrão
        run: |
          helm secrets upgrade --install "$RELEASE" "$CHART" \
            --namespace "$NAMESPACE" --create-namespace \
            -f "$CHART/values.yaml" \
            -f "environments/$TARGET_ENV/values.yaml" \
            -f "environments/$TARGET_ENV/secrets.yaml" \
            --set image.digest="$IMAGE_DIGEST" \
            --atomic --wait --timeout 10m \
            --history-max 10 \
            --description "CI ${{ github.run_id }} by @${{ github.actor }}"

      - name: Helm test
        run: helm test "$RELEASE" --namespace "$NAMESPACE" --logs || true

      - name: Deploy summary
        if: always()
        run: |
          {
            echo "## Deploy — ${{ inputs.env }}"
            echo ""
            echo "| Field | Value |"
            echo "|---|---|"
            echo "| Release | \`$RELEASE\` |"
            echo "| Namespace | \`$NAMESPACE\` |"
            echo "| Image digest | \`${{ inputs.image_digest }}\` |"
            echo "| Revision | \`$(helm history "$RELEASE" -n "$NAMESPACE" --max 1 -o json | jq -r '.[0].revision' 2>/dev/null)\` |"
            echo "| Triggered by | @${{ github.actor }} |"
          } >> "$GITHUB_STEP_SUMMARY"
```

`--atomic` já faz **rollback automático** se o rollout não convergir dentro do `--timeout`. Pra rollback manual posterior: `helm rollback $RELEASE <rev> -n $NAMESPACE`.

### Duas formas de SOPS no deploy (equivalentes)

O exemplo acima usa o **plugin helm-secrets** (`helm secrets upgrade ... -f secrets.yaml`), que decripta automático. A outra forma — comum em pipelines GKE — é o **decrypt explícito**, sem plugin:

```yaml
      - name: Deploy (sops --decrypt + helm upgrade --atomic)
        env:
          IMAGE_TAG: ${{ inputs.image_tag }}
          TARGET_ENV: ${{ inputs.env }}
        run: |
          set -euo pipefail
          DEC=$(mktemp)
          trap 'rm -f "$DEC"' EXIT                  # limpa o secret decriptado SEMPRE
          sops --decrypt "$ROOT/environments/$TARGET_ENV/secrets.yaml" > "$DEC"
          helm upgrade --install "$RELEASE" "$CHART" \
            --namespace "$NAMESPACE" --create-namespace \
            -f "$CHART/values.yaml" \
            -f "$ROOT/environments/$TARGET_ENV/values.yaml" \
            -f "$DEC" \
            --set image.tag="$IMAGE_TAG" \
            --atomic --wait --timeout 10m --history-max 10
```

Quando usar cada uma:
- **`sops --decrypt > tmp` (sem plugin)**: zero dependência extra, transparente, fácil de debugar. **Sempre** use `mktemp` + `trap rm` pra não deixar o arquivo decriptado no runner.
- **`helm secrets` (plugin)**: menos boilerplate, decripta em memória (não toca disco), e integra `helm diff secrets`. Exige instalar o plugin no runner.

Ambas dependem de o CI ter `decrypt` na key do SOPS (KMS) via a identidade OIDC — não há chave estática.

---

## 3. Autenticação no cluster por provider (OIDC / Workload Identity)

Insira o bloco do seu provider no lugar marcado no workflow CD. **Nenhum** usa kubeconfig estático em secret.

### EKS (AWS) — OIDC + IRSA

```yaml
      - uses: aws-actions/configure-aws-credentials@v6
        with:
          role-to-assume: ${{ secrets.AWS_DEPLOY_ROLE_ARN }}   # trust policy OIDC
          aws-region: ${{ vars.AWS_REGION }}
      - name: Kubeconfig (EKS)
        run: aws eks update-kubeconfig --name ${{ vars.EKS_CLUSTER }} --region ${{ vars.AWS_REGION }}
```
A role precisa de acesso ao cluster via **EKS access entries** (recomendado) ou `aws-auth` ConfigMap. Trust policy OIDC: `sub` = `repo:ORG/REPO:environment:<env>` (ver skill github-actions-best-practices).

### GKE (GCP) — Workload Identity Federation

```yaml
      - uses: google-github-actions/auth@v2
        with:
          workload_identity_provider: ${{ vars.GCP_WIF_PROVIDER }}   # projects/.../providers/github
          service_account: ${{ vars.GCP_DEPLOY_SA }}
      - uses: google-github-actions/setup-gcloud@v2
      - name: Kubeconfig (GKE)
        run: |
          gcloud components install gke-gcloud-auth-plugin --quiet
          gcloud container clusters get-credentials ${{ vars.GKE_CLUSTER }} \
            --region ${{ vars.GCP_REGION }} --project ${{ vars.GCP_PROJECT }}
        env:
          USE_GKE_GCLOUD_AUTH_PLUGIN: "True"
```
A SA precisa de `roles/container.developer` (ou mais fino) no cluster.

### AKS (Azure) — OIDC federated credential

```yaml
      - uses: azure/login@v2
        with:
          client-id: ${{ secrets.AZURE_CLIENT_ID }}        # app registration c/ federated credential
          tenant-id: ${{ secrets.AZURE_TENANT_ID }}
          subscription-id: ${{ secrets.AZURE_SUBSCRIPTION_ID }}
      - name: Kubeconfig (AKS)
        run: |
          az aks get-credentials --resource-group ${{ vars.AKS_RG }} \
            --name ${{ vars.AKS_CLUSTER }} --overwrite-existing
          kubelogin convert-kubeconfig -l azurecli   # converte p/ token OIDC
```
A identidade precisa de `Azure Kubernetes Service Cluster User Role` + RBAC do k8s no namespace.

### OKE (Oracle/OCI) — OIDC (token exchange / WIF) ou OIDC nativo do OKE

Duas formas keyless (sem API key estática em secret):

- **OCI Workload Identity Federation (token exchange).** Um *Identity Propagation Trust* no Identity Domain valida o JWT do GitHub e o troca por um **UPST** (User Principal Session Token, ~60 min) de um service user (impersonation). Use quando também precisar chamar APIs OCI (ex.: OCIR, `oci ce ...`).
- **OIDC nativo do OKE.** O API server do cluster confia direto no issuer do GitHub; o token OIDC vira o bearer do `kubectl`, mapeado por RBAC do k8s. Mais simples quando só vai dar deploy.

```yaml
      # JWT OIDC do GitHub (audience = a config do seu Identity Domain / OKE)
      - name: GitHub OIDC token
        id: oidc
        run: |
          T=$(curl -sS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
            "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=${{ vars.OCI_TOKEN_AUDIENCE }}" | jq -r '.value')
          echo "::add-mask::$T"; echo "token=$T" >> "$GITHUB_OUTPUT"

      # Troca JWT -> UPST (grant urn:ietf:params:oauth:grant-type:token-exchange,
      # requested_token_type oci-upst) e configura o oci cli com security_token.
      # Fluxo completo do token-exchange nos guias da Oracle (links abaixo).
      - name: OCI auth (UPST) + kubeconfig do OKE
        env:
          OCI_CLI_AUTH: security_token
        run: |
          oci ce cluster create-kubeconfig \
            --cluster-id "${{ vars.OKE_CLUSTER_OCID }}" \
            --region "${{ vars.OCI_REGION }}" \
            --file "$HOME/.kube/config" \
            --token-version 2.0.0 --kube-endpoint PUBLIC_ENDPOINT
```

A identidade precisa de policy `use clusters` (ou `manage cluster-family`) no compartment do cluster + `read repos` no OCIR. O kubeconfig `--token-version 2.0.0` usa um exec credential que chama `oci ce cluster generate-token`, então a auth OCI precisa estar presente no runner (UPST acima). O cluster é endereçado por **OCID + region** — não por nome + location como nas outras clouds.

> ⚠️ **SOPS no OKE é diferente.** O SOPS **não** suporta OCI KMS/Vault ([getsops/sops#981](https://github.com/getsops/sops/issues/981)). Use **age** (chave privada como `SOPS_AGE_KEY` por Environment) ou **HashiCorp Vault transit**. Logo, ao contrário das outras três clouds, aqui a key do SOPS **não** está atrelada à identidade OIDC — é uma credencial à parte. Separe a recipient age non-prod/prod por blast-radius.

Fontes (OKE): [OIDC Token Exchange GitHub↔OCI (A-team)](https://www.ateam-oracle.com/github-actions-oci-a-guide-to-secure-oidc-token-exchange) · [OIDC nativo no OKE (Oracle blog)](https://blogs.oracle.com/cloud-infrastructure/announcing-oidc-in-oke) · [GitHub Actions → OKE via OIDC (Oracle Learn)](https://docs.oracle.com/en/learn/gaw-oke-odic/index.html) · [`oci ce cluster create-kubeconfig`](https://docs.oracle.com/en-us/iaas/tools/oci-cli/latest/oci_cli_docs/cmdref/ce/cluster/create-kubeconfig.html).

### Decrypt do SOPS na mesma identidade OIDC

Como a key do SOPS é cloud KMS (ver chart-skeleton.md → `.sops.yaml`), o helm-secrets decripta usando a **mesma credencial** assumida acima — sem chave estática no CI. Garanta a permissão de decrypt na identidade:

| Cloud | Permissão necessária na key do SOPS |
|---|---|
| **AWS KMS** | `kms:Decrypt` (e `kms:DescribeKey`) na key, na role OIDC. Key separada non-prod/prod. |
| **GCP KMS** | `roles/cloudkms.cryptoKeyDecrypter` na cryptoKey, na SA do WIF. |
| **Azure Key Vault** | permissão **Decrypt** na key, na federated identity. |
| **OCI (Oracle)** | ❌ OCI KMS **não** é suportado pelo SOPS → use **age** (`SOPS_AGE_KEY`, por Environment) ou HashiCorp Vault transit. |

Provisione a key e a permissão no Terraform (skill **terraform-sre-sec**). Se usar **age** em vez de KMS, a chave privada vira um GitHub Secret (`SOPS_AGE_KEY`) exposto via `env` no step de deploy — menos ideal que KMS, pois é credencial estática.

---

## 4. Multi-ambiente / multi-cluster (N ambientes → N clusters)

Os blocos da seção 3 assumem **um cluster**. Quando cada ambiente vive num cluster — e quase sempre numa **conta/projeto/subscription** — diferente, **não duplique workflows**: parametrize por **GitHub Environment** e deixe um único job de deploy resolver as coordenadas em runtime.

### 4.1 A regra que sustenta tudo: Environment vence Repository

Com `environment: ${{ inputs.env }}` (ou um job derivado do branch/tag) no deploy, o GitHub resolve `vars.*`/`secrets.*` nesta ordem:

```
Environment var/secret (development | production | ...)   ← vence
        ↓ (se não existir no Environment)
Repository var/secret                                      ← fallback
```

Assim **a mesma referência** `${{ vars.EKS_CLUSTER }}` aponta para clusters diferentes conforme o `environment:` do job. Defina as coordenadas **no nível do Environment**, não do repo.

> ⚠️ **Erro silencioso mais comum.** `EKS_CLUSTER`/`GKE_CLUSTER`/`AKS_CLUSTER` (e a credencial OIDC) definidos como *Repository variable*. O deploy "funciona", mas **dev e prod sobem no mesmo cluster** — ou pior, a credencial de um ambiente autentica na conta do outro. Sempre confira o escopo em **Settings → Environments → \<env\> → Variables/Secrets**.

### 4.2 Coordenadas que identificam um cluster (por cloud)

Cada cloud endereça um cluster por uma "trinca". Trocar de ambiente = trocar a trinca inteira, **incluindo a conta/projeto** (que muda a identidade, não só um flag):

| Cloud | Trinca de endereçamento | Conta/projeto vem de |
|---|---|---|
| **EKS** | `region` + `cluster name` + **account** | implícito no **role ARN** (`arn:aws:iam::<ACCOUNT>:role/...`) |
| **GKE** | `location` + `cluster name` + **project** | flag `--project` |
| **AKS** | `resource group` + `cluster name` + **subscription** | `--subscription` / `subscription-id` |
| **OKE** | `region` + `cluster OCID` + **tenancy/compartment** | OCID embute region+tenancy; identidade scoped por **policy** no compartment |

### 4.3 Vars/secrets por Environment (`gh ... --env <env>`)

Os nomes abaixo batem com os blocos de auth da seção 3. Repita o bloco para cada ambiente trocando `--env` e os valores.

**EKS** (account dev ≠ account prod → role ARN diferente):
```bash
gh secret   set AWS_DEPLOY_ROLE_ARN --env development --body "arn:aws:iam::111111111111:role/deploy"
gh variable set AWS_REGION          --env development --body "us-east-1"
gh variable set EKS_CLUSTER         --env development --body "eks-dev"

gh secret   set AWS_DEPLOY_ROLE_ARN --env production  --body "arn:aws:iam::222222222222:role/deploy"
gh variable set AWS_REGION          --env production  --body "us-east-1"
gh variable set EKS_CLUSTER         --env production  --body "eks-prod"
```

**GKE** (project dev ≠ project prod → WIF provider + SA diferentes):
```bash
gh variable set GCP_WIF_PROVIDER --env development --body "projects/N-dev/locations/global/workloadIdentityPools/POOL/providers/github"
gh variable set GCP_DEPLOY_SA    --env development --body "deploy@proj-dev.iam.gserviceaccount.com"
gh variable set GKE_CLUSTER      --env development --body "gke-dev"
gh variable set GCP_REGION       --env development --body "us-central1"
gh variable set GCP_PROJECT      --env development --body "proj-dev"
# ...idem --env production com os valores de prod
```

**AKS** (subscription dev ≠ prod → app/federated credential diferente):
```bash
gh secret   set AZURE_CLIENT_ID       --env development --body "<app-dev-client-id>"
gh secret   set AZURE_SUBSCRIPTION_ID --env development --body "<sub-dev>"
gh variable set AKS_RG                --env development --body "rg-dev"
gh variable set AKS_CLUSTER           --env development --body "aks-dev"
# AZURE_TENANT_ID costuma ser igual nos dois → pode ficar como Repository secret
# ...idem --env production
```

**OKE** (cluster por OCID; SOPS via **age** — OCI KMS não é suportado):
```bash
gh variable set OKE_CLUSTER_OCID  --env development --body "ocid1.cluster.oc1.sa-saopaulo-1.aaaa...dev"
gh variable set OCI_REGION        --env development --body "sa-saopaulo-1"
gh variable set OCI_TOKEN_AUDIENCE --env development --body "<audience-do-identity-domain>"
gh secret   set SOPS_AGE_KEY      --env development --body "AGE-SECRET-KEY-1...nonprod"
# ...idem --env production (OCID prod, region, SOPS_AGE_KEY da recipient prod)
```

### 4.4 Identidade OIDC por ambiente (blast-radius isolado)

Cada ambiente tem a **sua própria** identidade, e o trust/federation só confia no `environment:` correspondente — a credencial de dev **não** consegue tocar prod:

| Cloud | Uma identidade por ambiente | Trust/subject deve casar |
|---|---|---|
| **EKS** | IAM role por account | `sub = repo:ORG/REPO:environment:<env>` |
| **GKE** | SA por project | attribute condition no claim `environment` do WIF |
| **AKS** | federated credential por app registration | `subject = repo:ORG/REPO:environment:<env>` |
| **OKE** | service user (impersonation) por trust config — ou OIDC do API server | Identity Propagation Trust: `sub = repo:ORG/REPO:environment:<env>` |

E cada identidade precisa de acesso **ao seu** cluster **e** decrypt **na sua** key do SOPS:

| Cloud | Acesso ao cluster | Decrypt do SOPS |
|---|---|---|
| **EKS** | EKS **access entry** (ou `aws-auth`) mapeando o role → grupo RBAC | `kms:Decrypt` na KMS do ambiente |
| **GKE** | `roles/container.developer` no cluster | `roles/cloudkms.cryptoKeyDecrypter` na cryptoKey |
| **AKS** | `AKS Cluster User` (+ RBAC k8s) ou `AKS RBAC Writer` | Key Vault **Decrypt** |
| **OKE** | policy `use clusters`/`manage cluster-family` no compartment, ou RBAC k8s via OIDC | ⚠️ **age**/Vault — SOPS **não** suporta OCI KMS |

> O `.sops.yaml` já separa as keys por `path_regex` (non-prod vs prod). Garanta que a identidade **de cada ambiente** tenha decrypt **só** na key do seu blast-radius.

### 4.5 Registry cross-account / cross-project

A imagem costuma viver num registry **central** (uma conta/projeto), enquanto os clusters estão em contas/projetos diferentes. A identidade de cada cluster precisa de **pull cross-account/project**, e o registry precisa **liberar** essa identidade — os dois lados:

| Cloud | No lado do cluster (pull) | No lado do registry (liberar) |
|---|---|---|
| **EKS / ECR** | role com `ecr:GetDownloadUrlForLayer` + `ecr:BatchGetImage` | **repository policy** do ECR liberando a account do cluster |
| **GKE / Artifact Registry** | SA com `roles/artifactregistry.reader` no projeto do registry | IAM binding cross-project no repositório |
| **AKS / ACR** | `AcrPull` na identidade do kubelet | role assignment no ACR para essa identidade |
| **OKE / OCIR** | policy `read repos` na identidade (ou image pull secret) | policy IAM cross-compartment/tenancy no OCIR |

### 4.6 Dois jeitos de mapear ambiente → cluster

1. **`environment:` + vars scoped (recomendado).** O nome do cluster **não** aparece no código; trocar de cluster = mudar a var no GitHub. Casa com o gate por Environment.
   ```yaml
   deploy:
     environment: ${{ inputs.env }}   # ou derivado do branch/tag (ver seção 6)
     steps:
       - run: aws eks update-kubeconfig --name "${{ vars.EKS_CLUSTER }}" --region "${{ vars.AWS_REGION }}"
   ```
2. **Matrix com coordenadas explícitas.** Clusters hardcoded no workflow (visível no diff, menos config no GitHub). Bom quando os ambientes são poucos e estáveis. Exemplo em `examples/go-api/.github/workflows/ci-cd.yaml` (GKE, matrix dev/prod).

> O **trigger** (push `develop`→dev / push `main`→prod, tag semver→prod, ou `workflow_dispatch`) é ortogonal: ele só decide **qual `environment:`** o job assume. As coordenadas vêm sempre do Environment resolvido.

---

## 5. Pipeline ponta-a-ponta (build → deploy)

Ordem recomendada num release real:

1. **Build & push da imagem** (job separado): builda, escaneia com `trivy image`, faz push pro registry e **captura o digest** (`docker buildx ... --metadata-file`).
2. **CI do chart** (helm-ci.yml): valida o chart com a imagem nova.
3. **CD dev** (automático após merge): `helm upgrade` em dev com o digest.
4. **CD hml** (gate leve): aprovação de 1 reviewer.
5. **CD prod** (gate forte): required reviewers + janela de mudança; `--atomic` garante rollback.

O digest viaja entre jobs por `outputs` (mesmo workflow) ou pelo input `image_digest` (workflow_dispatch). **Nunca** redeploye por tag mutável — sempre pelo digest imutável que passou pelos gates anteriores.

### Dockerfile do app (boas práticas — entra antes do deploy)

A imagem é o início da cadeia. Um Dockerfile bem feito reflete no chart (roda como não-root, rootfs read-only). Checklist:

- **Multi-stage**: stage builder compila; runtime separado só com o binário.
- **Runtime mínimo**: distroless (`gcr.io/distroless/static…:nonroot`), `scratch` ou alpine — sem shell/package manager. Roda como **não-root** (`USER` numérico que bate com `podSecurityContext.runAsUser`).
- **Binário estático/enxuto** (Go): `CGO_ENABLED=0`, `-trimpath`, `-ldflags="-s -w"`. Compatível com `readOnlyRootFilesystem: true` (só escreve em volume montado, ex.: `/tmp`).
- **Multi-arch**: `TARGETOS`/`TARGETARCH` do buildx; **cache** via `--mount=type=cache`.
- **Segredos no build**: `--mount=type=ssh`/`type=secret` (BuildKit) — **nunca** `GITHUB_TOKEN`/credencial como `ARG` (fica nas layers).
- **Pin da base** por tag e, em prod, por `@sha256:<digest>`. Escaneie a imagem (`trivy image`) no pipeline.
- **`.dockerignore`** barrando `.git`, `secrets*.yaml`, `.env`.

Exemplo completo (Dockerfile + .dockerignore + alinhamento com o chart) em `examples/go-api/` no repo de skills.

## 6. Gates por ambiente (resumo)

| Ambiente | Trigger | Gate |
|---|---|---|
| dev | push em `main` (automático) | nenhum |
| hml | workflow_dispatch ou após dev OK | 1 reviewer (Environment) |
| prod | workflow_dispatch | required reviewers + branch protegida + janela |

Configure os gates em **Settings → Environments** do repo (required reviewers, wait timer, deployment branch policy). A trust policy OIDC deve refletir o `environment:` no `sub` claim.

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

### Decrypt do SOPS na mesma identidade OIDC

Como a key do SOPS é cloud KMS (ver chart-skeleton.md → `.sops.yaml`), o helm-secrets decripta usando a **mesma credencial** assumida acima — sem chave estática no CI. Garanta a permissão de decrypt na identidade:

| Cloud | Permissão necessária na key do SOPS |
|---|---|
| **AWS KMS** | `kms:Decrypt` (e `kms:DescribeKey`) na key, na role OIDC. Key separada non-prod/prod. |
| **GCP KMS** | `roles/cloudkms.cryptoKeyDecrypter` na cryptoKey, na SA do WIF. |
| **Azure Key Vault** | permissão **Decrypt** na key, na federated identity. |

Provisione a key e a permissão no Terraform (skill **terraform-sre-sec**). Se usar **age** em vez de KMS, a chave privada vira um GitHub Secret (`SOPS_AGE_KEY`) exposto via `env` no step de deploy — menos ideal que KMS, pois é credencial estática.

---

## 4. Pipeline ponta-a-ponta (build → deploy)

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

## 5. Gates por ambiente (resumo)

| Ambiente | Trigger | Gate |
|---|---|---|
| dev | push em `main` (automático) | nenhum |
| hml | workflow_dispatch ou após dev OK | 1 reviewer (Environment) |
| prod | workflow_dispatch | required reviewers + branch protegida + janela |

Configure os gates em **Settings → Environments** do repo (required reviewers, wait timer, deployment branch policy). A trust policy OIDC deve refletir o `environment:` no `sub` claim.

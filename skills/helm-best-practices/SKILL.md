---
name: helm-best-practices
description: Audita, cria e revisa Helm charts e pipelines de deploy aplicando boas práticas de SRE (probes, resources, HA, rollout, PDB/HPA) e segurança (securityContext restricted, image digest pinning, RBAC mínimo, secrets externos, NetworkPolicy). Implementa CD push-based via GitHub Actions (helm upgrade --install --atomic) multi-cloud (EKS/GKE/AKS). Use quando o usuário pedir review/criação de charts (Chart.yaml, values.yaml, templates/), mencionar helm lint/template/upgrade, deploy em Kubernetes, ou pipeline de CD para k8s. Orquestra ferramentas da comunidade (helm lint, kubeconform, kube-score, polaris, trivy, helm-unittest, helm-docs, conftest) e aplica um checklist curado baseado na doc oficial do Helm, Kubernetes Configuration Best Practices e Pod Security Standards.
---

# helm-best-practices

Skill para criação, revisão e hardening de **Helm charts** e do **pipeline de entrega contínua** que os instala em Kubernetes, com foco em **confiabilidade operacional (SRE)** e **segurança**.

Modelo de CD assumido: **push-based** — o GitHub Actions roda `helm upgrade --install` direto no cluster, com gate humano via GitHub Environments. Cobertura multi-cloud (EKS / GKE / AKS), autenticando sempre por OIDC / Workload Identity (sem kubeconfig estático em secret).

Esta skill é irmã de:
- **github-actions-best-practices** — hardening do workflow em si (OIDC, permissions, pinning, concurrency). Quando o foco for o YAML do Actions, delegue pra ela; aqui tratamos os passos *helm-específicos* do pipeline.
- **terraform-sre-sec** — o cluster, node groups, IAM/IRSA, secret stores e a OIDC provider tipicamente vêm do Terraform. Cruze as duas ao montar a stack ponta-a-ponta.

## Documentação de referência

- **Helm docs oficiais**: https://helm.sh/docs — fonte primária pra sintaxe de template, hooks, lifecycle de release, dependencies. Prefira sobre conhecimento interno em caso de dúvida de semântica.
- **Helm Best Practices**: https://helm.sh/docs/chart_best_practices/ — convenções de values, labels, templates, dependencies.
- **Kubernetes Configuration Best Practices**: https://kubernetes.io/docs/concepts/configuration/overview/
- **Pod Security Standards (restricted)**: https://kubernetes.io/docs/concepts/security/pod-security-standards/
- **Recommended Labels**: https://kubernetes.io/docs/concepts/overview/working-with-objects/common-labels/
- **kubeconform**: https://github.com/yannh/kubeconform — validação de schema contra a API do k8s.
- **kube-score / Polaris**: https://github.com/zegl/kube-score • https://www.fairwinds.com/polaris — scoring de best practices.
- **SOPS**: https://github.com/getsops/sops — criptografia de secrets (padrão deste repo).
- **helm-secrets**: https://github.com/jkroepke/helm-secrets — integra SOPS ao helm (`helm secrets upgrade`).
- **External Secrets Operator**: https://external-secrets.io — alternativa: secrets a partir de stores cloud.

## Quando aplicar

Invoque quando o usuário:
- Pedir "review", "audit", "lint" de um chart ou de `Chart.yaml` / `values.yaml` / `templates/*.yaml`
- Criar chart novo ou um app novo pra deployar em Kubernetes
- Mencionar `helm lint`, `helm template`, `helm upgrade`, `helm install`, `helm rollback`, subchart/dependency
- Pedir um pipeline de deploy pra k8s (CI valida o chart, CD faz `helm upgrade`)
- Falar em probes, resources/limits, HPA, PDB, securityContext, RBAC, NetworkPolicy
- Reportar deploy travado, pod CrashLoopBackOff por config, OOMKilled, rollout que não converge
- Mencionar External Secrets, Sealed Secrets, SOPS pra k8s

## Versões recomendadas (revisar trimestralmente)

Última revisão: **2026-05-29**. Confirme sempre com `helm version` / `<tool> --version` antes de assumir comportamento.

| Ferramenta | Versão alvo | Notas |
|---|---|---|
| `helm` | `4.1+` | **Helm 4 é GA** (esta máquina: v4.1.3). Mantém compatibilidade de template com v3; OCI é o default de registry. Charts continuam `apiVersion: v2`. Se um cluster/CI ainda usa Helm 3.x, fixe a versão no runner. Confirme com `helm version`. |
| `kubeconform` | `0.6+` | Valida manifests renderizados contra schema da versão do k8s alvo (`-kubernetes-version`). |
| `kube-score` | `1.18+` | Scoring de resources, probes, securityContext, anti-affinity. |
| `polaris` | `9+` | Audita charts/manifests contra políticas; tem dashboard e admission webhook. |
| `trivy` | `0.5x` | `trivy config` (misconfig do chart) + `trivy image` (CVE da imagem). |
| `helm-unittest` (plugin) | `0.6+` | Testes unitários de template (`helm plugin install`). |
| `helm-docs` | `1.14+` | Gera README.md do chart a partir de comentários no values.yaml. |
| `conftest` / OPA | `0.5x` | Policy-as-code (Rego) sobre manifests renderizados. |
| `chart-testing` (`ct`) | `3.x` | lint+install em cluster efêmero (kind) no CI. |
| `helm/kind-action` | `v1` | Cluster kind efêmero pra testes de integração. |
| `azure/setup-helm` | `v4` | Instala helm no runner. |
| `helm/chart-testing-action` | `v2` | `ct lint`/`ct install`. |
| `sops` | `3.9+` | Criptografia de secrets (KMS/age/PGP). **Padrão deste repo.** |
| `helm-secrets` (plugin) | `4.x` | Integra SOPS ao helm (`helm secrets upgrade`), decripta values em runtime. |

## Fluxo de trabalho

### 1. Descobrir o terreno
```bash
# Charts no repo
find . -name "Chart.yaml" -not -path "*/charts/*" -not -path "*/.git/*"
# Estrutura de um chart
ls -R <chart>/
# Versão do chart e do app
grep -E "^(version|appVersion|apiVersion):" <chart>/Chart.yaml
# Dependencies declaradas
yq '.dependencies' <chart>/Chart.yaml 2>/dev/null || grep -A20 "dependencies:" <chart>/Chart.yaml
# Values por ambiente
ls <chart>/values*.yaml environments/*/values.yaml 2>/dev/null
```

### 2. Renderizar e rodar a suíte da comunidade

Sempre renderize primeiro — a maioria dos problemas só aparece no manifest final:
```bash
helm dependency build <chart>
helm template <release> <chart> -f <chart>/values.yaml -f environments/prod/values.yaml > /tmp/rendered.yaml
```

Execute o que estiver instalado. Se faltar ferramenta, sugira instalação (`brew install …` / `helm plugin install …`) mas **não instale sem aprovação**.

| Ferramenta | Comando | Foco |
|---|---|---|
| `helm lint` | `helm lint <chart> --strict -f environments/prod/values.yaml` | Sintaxe + values obrigatórios |
| `kubeconform` | `helm template … \| kubeconform -strict -summary -kubernetes-version <ver>` | Schema da API k8s |
| `kube-score` | `helm template … \| kube-score score -` | Probes, resources, securityContext |
| `polaris` | `polaris audit --helm-chart <chart> --helm-values <values>` | Políticas de best practice |
| `trivy config` | `trivy config <chart>` | Misconfig do chart |
| `trivy image` | `trivy image <repo>@<digest>` | CVE da imagem do app |
| `helm-unittest` | `helm unittest <chart>` | Testes de template |
| `conftest` | `helm template … \| conftest test -` | Policy-as-code (Rego) |
| `helm-docs` | `helm-docs --chart-search-root <chart>` | Documentação do values |

Pra validar instalação real no cluster, use `helm upgrade --install --dry-run=server` (valida contra admission webhooks, ao contrário de `--dry-run=client`).

### 3. Aplicar o checklist curado

Use [references/checklist.md](references/checklist.md) — percorra cada seção contra o chart revisado.

Esqueletos prontos pra copiar/adaptar:
- [references/chart-skeleton.md](references/chart-skeleton.md) — estrutura de chart, `_helpers.tpl`, deployment com probes/securityContext/resources, HPA, PDB, NetworkPolicy, values.schema.json, secrets via SOPS/helm-secrets (e External Secrets como alternativa).
- [references/ci-cd-pipeline.md](references/ci-cd-pipeline.md) — workflow GitHub Actions push-based completo: CI (lint→template→kubeconform→kube-score→trivy→unittest→package) e CD multi-cloud (EKS/GKE/AKS) com `helm secrets upgrade --install --atomic`.

**Exemplos materializados e rodáveis** (validados com Helm 4.1.3, `helm lint` + `trivy config` verdes) no repo s3b4hjr/sre-skills:
- `examples/myapp/` — genérico, **multi-cloud** (EKS/GKE/AKS), CD push-based, secrets via SOPS (helm-secrets) **ou** External Secrets. Tem [USAGE.md](../../../examples/myapp/USAGE.md) end-to-end.
- `examples/go-api/` — **API Go em GKE** (gcr.io, WIF, SOPS/GCP-KMS, ambientes development/pre-production/production, Istio, NATS). Padrão `app.envs`/`app.secrets`, secrets via `sops --decrypt`. Dois modelos de pipeline: self-contained e central (consome workflows reutilizáveis do repo `ci-workflows`).

Use como ponto de partida em vez de montar do zero.

### 4. Reportar

Agrupe achados por severidade:

- **🔴 BLOQUEIA DEPLOY**: imagem `:latest` ou sem digest, container roda como root / `privileged`, secret em plaintext no values/git, sem resource limits (risco de noisy-neighbor / OOM no node), RBAC `cluster-admin`, `hostNetwork`/`hostPath` sem justificativa, sem probes em serviço de tráfego.
- **🟠 CORRIGIR ANTES DO MERGE**: sem PDB/HPA em prod, sem `topologySpreadConstraints`/anti-affinity, `readOnlyRootFilesystem: false` sem motivo, replicas=1 em prod, sem `values.schema.json`, dependencies sem pin de versão, sem `--atomic`/`--wait` no upgrade.
- **🟡 MELHORIA**: labels recomendadas faltando, sem helm-docs, NOTES.txt vazio, values sem `description`, sem helm-unittest.

Formato:
```
## Helm SRE/Sec Review — <chart>

### 🔴 Bloqueadores (N)
- [templates/deployment.yaml:linha] descrição + remediação concreta

### 🟠 Correções (N)
- ...

### 🟡 Sugestões (N)
- ...

### ✅ Ferramentas executadas
- helm lint: pass | N issues
- kubeconform: pass | N issues
- kube-score: grade
- trivy: N criticals / N highs

### 📋 Próximos passos
1. ...
```

## Princípios não-negociáveis

1. **Imagens imutáveis** — pin por **digest** (`repo@sha256:…`) ou no mínimo tag SemVer fixa. **Nunca** `:latest` em ambiente compartilhado. `imagePullPolicy: IfNotPresent` com tag fixa (ou `Always` só se a tag for mutável — o que você deve evitar).
2. **Roda como não-root, sem privilégio** — `securityContext` restricted: `runAsNonRoot: true`, `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `capabilities.drop: [ALL]`, `seccompProfile.type: RuntimeDefault`. Alinhe ao Pod Security Standard **restricted**.
3. **Todo container tem requests E limits** — CPU/memória. Sem isso, um pod pode estourar o node (OOM/eviction em cascata). Memory request == limit é a regra segura; CPU limit é opcional/controverso, mas request é obrigatório.
4. **Todo serviço de tráfego tem probes** — `readinessProbe` (tira do LB enquanto não pronto), `livenessProbe` (reinicia se travar), `startupProbe` pra apps de boot lento. Probes mal calibradas causam mais downtime que ausência — calibre `initialDelay`/`failureThreshold`.
5. **Secrets nunca em git em claro** — **padrão: SOPS** (`secrets.<env>.yaml` cifrado, decriptado em runtime no deploy; preferir KMS cloud sobre age/PGP pra CI autenticar via OIDC). Duas formas equivalentes de aplicar: (a) **`sops --decrypt > tmp` + `helm upgrade -f tmp` + `rm`** (sem plugin; use `mktemp`+`trap rm` pra não deixar o arquivo no runner); (b) **plugin `helm-secrets`** (`helm secrets upgrade -f secrets.yaml`, decripta em memória). Valor em claro nunca entra em `values.yaml`. Alternativas: External Secrets Operator, Sealed Secrets. Detalhe em [references/chart-skeleton.md](references/chart-skeleton.md#secrets-com-sops-helm-secrets--padrão-deste-repo) e [references/ci-cd-pipeline.md](references/ci-cd-pipeline.md#duas-formas-de-sops-no-deploy-equivalentes).
6. **HA por padrão em prod** — `replicas >= 2`, `PodDisruptionBudget` (`minAvailable`), `topologySpreadConstraints` ou `podAntiAffinity` pra espalhar entre nós/zonas, rollout `RollingUpdate` com `maxUnavailable: 0` em serviços críticos.
7. **Deploy atômico e observável** — `helm upgrade --install --atomic --wait --timeout 10m`. `--atomic` faz rollback automático se o rollout falhar. `revisionHistoryLimit` controlado pra permitir `helm rollback`.
8. **Versionamento SemVer** — `version` do chart sobe a cada mudança; `appVersion` acompanha o app. Dependencies pinadas em `Chart.yaml` e `Chart.lock` commitado.
9. **Least privilege no cluster** — ServiceAccount dedicada por app, `automountServiceAccountToken: false` salvo se o app fala com a API; RBAC com Role/RoleBinding mínimos (nunca ClusterRoleBinding pra `cluster-admin`).
10. **Plan antes de apply** — `helm diff upgrade` (plugin) ou `--dry-run=server` no PR; `upgrade` real só após merge + aprovação no Environment.

## Anti-padrões para sinalizar imediatamente

- `image: app:latest` ou tag mutável (`:main`, `:dev`) — irreprodutível, viola imutabilidade.
- Container sem `resources` — bloqueia o scheduling QoS e arrisca o node inteiro.
- `securityContext.privileged: true`, `hostNetwork: true`, `hostPath` mounts — escape de container; exige justificativa explícita.
- Secret em `values.yaml` commitado, ou `stringData` com valor literal no template.
- `helm upgrade` sem `--atomic`/`--wait` — deixa release num estado meio-aplicado se o rollout falha.
- `helm upgrade --force` rotineiro — recria recursos, derruba o serviço; só em recuperação pontual.
- `helm install` no CD (em vez de `upgrade --install`) — quebra no segundo deploy.
- Dependencies sem versão pinada / sem `Chart.lock` commitado.
- `replicas: 1` + sem PDB em prod — qualquer drain de nó derruba o serviço.
- `livenessProbe` agressiva apontando pro mesmo endpoint da readiness, sem `startupProbe` — mata o pod durante boot lento (loop de restart).
- `kubectl apply` manual misturado com releases Helm no mesmo namespace — drift e ownership conflitante.
- Templates com namespace hardcoded em vez de `.Release.Namespace`.
- Hooks `pre-install`/`pre-upgrade` (migrations) sem `helm.sh/hook-delete-policy` — Jobs órfãos acumulam.

## Notas multi-cloud (auth no CI)

O `helm upgrade` precisa de credenciais do cluster. **Sempre via OIDC/Workload Identity**, nunca kubeconfig estático em secret. O passo varia por provider:

| Cloud | Auth no Actions | Obter kubeconfig |
|---|---|---|
| **EKS** (AWS) | `aws-actions/configure-aws-credentials@v6` (`role-to-assume` OIDC) | `aws eks update-kubeconfig --name <cluster> --region <r>` |
| **GKE** (GCP) | `google-github-actions/auth@v2` (Workload Identity Federation) + `setup-gcloud@v2` | `gcloud container clusters get-credentials <c> --region <r>` (requer `gke-gcloud-auth-plugin`) |
| **AKS** (Azure) | `azure/login@v2` (OIDC federated credential) | `az aks get-credentials --resource-group <rg> --name <c>` |
| **OKE** (Oracle/OCI) | OIDC token exchange → UPST, ou OIDC nativo do OKE (sem API key estática) | `oci ce cluster create-kubeconfig --cluster-id <OCID> --region <r> --token-version 2.0.0` |

Detalhes e o YAML completo dos quatro em [references/ci-cd-pipeline.md](references/ci-cd-pipeline.md) (§3 auth por provider, §4 multi-ambiente/multi-cluster). A trust policy / federation identity é provisionada no Terraform — cruze com a skill **terraform-sre-sec**.

> **SOPS no OKE:** o SOPS não suporta OCI KMS — use **age** ou HashiCorp Vault (a key fica desacoplada da identidade OIDC). Nas outras três clouds a mesma credencial OIDC do deploy já faz o decrypt (cloud KMS).

## Erros comuns e fix rápido

| Erro | Causa | Fix |
|---|---|---|
| `UPGRADE FAILED: another operation in progress` | Release travada (`pending-upgrade`) de run anterior abortado. | `helm rollback <rel>` ou, se preso, `--cleanup-on-fail` no próximo upgrade. Prevenir com `--atomic`. |
| Pod `CrashLoopBackOff` logo após deploy | livenessProbe mata antes do app subir. | Adicionar `startupProbe` ou aumentar `initialDelaySeconds`/`failureThreshold` da liveness. |
| Pod `OOMKilled` | `memory.limit` baixo demais. | Subir limit; setar request==limit; investigar leak. |
| `Error: INSTALLATION FAILED: ... exceeded its progress deadline` | `--wait` estourou o `--timeout` (rollout não convergiu). | Ver `kubectl rollout status`/eventos; ajustar probes/recursos; `--atomic` já fez rollback. |
| `forbidden: User ... cannot get resource` no CD | RBAC da identidade OIDC insuficiente. | Ajustar Role/ClusterRole mapeada (EKS: aws-auth/access entries; GKE/AKS: IAM role). |
| `no matches for kind "X" in version "Y"` no kubeconform | `-kubernetes-version` errado ou CRD ausente. | Passar a versão do cluster; usar `-ignore-missing-schemas` ou registrar schema do CRD. |
| values de prod não aplicados | ordem de `-f` errada (último vence). | `-f values.yaml -f environments/prod/values.yaml` (env por último). |

## Como manter atualizado

- **Dependabot/Renovate** pra bumps de subcharts (`Chart.yaml`) e da imagem base.
- `helm dependency update` + commit do `Chart.lock` ao mudar dependency.
- Rodar `helm-docs` no pre-commit pra README do chart não defasar.
- Revisar versões deste skill trimestralmente; confirmar com `helm version`.
- Ao reportar bug de deploy, sempre confirmar a versão do helm e do cluster alvo.

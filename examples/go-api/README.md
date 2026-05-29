# go-api — exemplo de API Go em GKE (Helm + SOPS)

Exemplo **rodável** de uma API Go deployada em GKE, endurecido conforme a skill `helm-best-practices`. Validado com Helm 4.1.3 (`helm lint --strict` nos 3 ambientes; `trivy config` 0 CRITICAL/HIGH).

Demonstra um layout comum de chart Go (`app.envs`/`app.secrets`) e **dois modelos de pipeline** que consomem secrets cifrados com SOPS.

## Stack assumido

GKE • registry `gcr.io` • auth **WIF/OIDC** (`google-github-actions/auth`) • secrets **SOPS com GCP KMS** • ambientes `development` / `pre-production` / `production` • app Go na porta **5055** com health em `/health` (ping) e `/health/check` (dependências).

## Estrutura

```
go-api/
├── Dockerfile  .dockerignore    # imagem: multi-stage + distroless non-root (boas práticas)
├── helm/                        # o chart
│   ├── Chart.yaml  values.yaml  values? (helm-docs)
│   ├── templates/               # deployment, service, secret, hpa, pdb, networkpolicy, sa, virtualservice...
│   └── environments/
│       ├── development/{values.yaml, secrets.yaml(SOPS), secrets.example.yaml, .sops.yaml}
│       ├── pre-production/...
│       └── production/...
├── scripts/ct.yaml              # chart-testing
└── .github/workflows/
    ├── ci-cd.yaml               # modelo A: self-contained (build+scan+deploy num arquivo)
    └── pipeline-reusable.yml    # modelo B: consome o repo central s3b4hjr/ci-workflows
```

## Padrão do chart

- **`app.envs`** (map) → vira env `UPPER_CASE` no container (config não-sensível). Definido por ambiente.
- **`app.secrets`** (map) → vira um `Secret` Opaque, populado em runtime pelo `secrets.yaml` **decriptado via SOPS**. Consumido via `envFrom: secretRef`.
- **`environments/<env>/`** layeriza values + secrets por ambiente. A ordem dos `-f` importa (último vence).
- Istio (`virtualservice`, anotações de sidecar), NATS secure, affinity spot (GKE) — opcionais via values.

### Endurecimento aplicado (vs um chart Go "template" comum)

| # | Antes (comum) | go-api (endurecido) |
|---|---|---|
| 🔴 | `image.tag: "latest"` + `pullPolicy: Always` | tag injetada pelo CI (`<branch>-<sha>` ou semver) imutável; `IfNotPresent`; helper exige `repository`, sem latent latest |
| 🔴 | `securityContext: {}` vazio (roda como root) | restricted: `runAsNonRoot`, `runAsUser`, `drop ALL`, `readOnlyRootFilesystem`, `seccomp RuntimeDefault` |
| 🔴 | Sem probes | `livenessProbe` (/health), `readinessProbe` (/health/check), `startupProbe` |
| 🟠 | Sem PDB | `PodDisruptionBudget` (prod `minAvailable: 50%`) |
| 🟠 | Sem NetworkPolicy | default-deny + allow (ingress Istio, egress DNS/MySQL/Mongo) |
| 🟠 | `maxUnavailable: 25%` | `maxUnavailable: 0` (não derruba pod antes do novo ficar pronto) |
| 🟠 | Service sem `targetPort` (porta != porta do app) | `targetPort: http` (5055) |
| 🟡 | Secret via `data`/`b64enc` de valor `null` | `stringData`; base `app.secrets: {}` (lintável); valores vêm do SOPS |
| 🟡 | `automountServiceAccountToken` montado | `false` por padrão |

## Dockerfile (boas práticas)

`Dockerfile` + `.dockerignore` incluídos. Princípios aplicados:

- **Multi-stage**: stage `builder` (golang-alpine) compila; runtime separado só com o binário.
- **Runtime distroless** (`gcr.io/distroless/static-debian12:nonroot`): sem shell, sem package manager, sem libc — superfície de ataque mínima. Roda como **uid 65532** (`USER 65532`), batendo com o `podSecurityContext.runAsUser` do chart.
- **Binário estático e enxuto**: `CGO_ENABLED=0`, `-trimpath`, `-ldflags="-s -w"`. Compatível com `readOnlyRootFilesystem: true` (só escreve em `/tmp`, montado como `emptyDir`).
- **Multi-arch**: usa `TARGETOS`/`TARGETARCH` do buildx.
- **Cache do BuildKit**: `--mount=type=cache` para `/go/pkg/mod` e build-cache; `go.mod`/`go.sum` em camada separada.
- **Módulos privados sem vazar segredo**: `--mount=type=ssh` (agent forwarding via `ssh: default` no build-go) em vez de `GITHUB_TOKEN` como build-arg (que ficaria nas layers).
- **Pin**: base por tag (comente o pin por `@sha256:<digest>` em prod). Imagem escaneada por `docker-image-security-scan` no pipeline.
- **`.dockerignore`** enxuga o context e barra `secrets*.yaml`, `.env`, `.git` de irem pro build.

> Anti-padrões evitados (comuns no template original): `FROM alpine` único rodando como root, `ENTRYPOINT` via shell, `GITHUB_TOKEN` em build-arg, sem `.dockerignore`, tag de base flutuante.

## Dois modelos de pipeline (escolha um)

### A) Self-contained — `ci-cd.yaml`
Build + scan + deploy no próprio repo, matrix por ambiente. Usa a forma SOPS explícita (`sops --decrypt`). Não depende de repo central. Defina as Variables `WIF_PROVIDER`, `WIF_SERVICE_ACCOUNT`, `GCP_PROJECT_ID`.

### B) Central — `pipeline-reusable.yml`
Consome workflows reutilizáveis do repo **`s3b4hjr/ci-workflows`** via `uses: s3b4hjr/ci-workflows/.github/workflows/<x>.yml@main` (`pr-check-go`, `release-branch-automation`, `build-go`, `docker-image-security-scan`, `deploy-helm`, `retag-image`). Centraliza SAST/scan/build/deploy. **Assume o chart em `./helm` na raiz do repo de app** (aqui está em `examples/go-api/helm` só para organização). Ver o README do `s3b4hjr/ci-workflows` para o contrato (inputs/secrets).

## Forma de SOPS

Decrypt explícito, sem plugin — o CI autentica no GCP (WIF) e a Service Account tem `decrypt` na key do KMS:
```bash
sops --decrypt helm/environments/<env>/secrets.yaml > /tmp/dec.yaml
helm upgrade --install <app> ./helm \
  -f helm/environments/<env>/values.yaml -f /tmp/dec.yaml \
  --set image.tag=<tag> --atomic --wait --timeout 10m
rm -f /tmp/dec.yaml
```
Cifrar/editar local: `sops -e -i helm/environments/production/secrets.yaml` / `sops helm/environments/production/secrets.yaml`. A `.sops.yaml` de cada env aponta a key GCP KMS (prod separada de não-prod).

> Alternativa com plugin (`helm secrets upgrade ... -f secrets.yaml`) faz o mesmo automaticamente — ver `examples/myapp` e a skill.

## Validar localmente

```bash
cd examples/go-api
for e in development pre-production production; do
  helm lint helm --strict -f helm/environments/$e/values.yaml
done
helm template go-api helm \
  -f helm/environments/production/values.yaml \
  -f helm/environments/production/secrets.example.yaml \
  --set image.tag=v1.0.0 --namespace apps | trivy config -
```

> `secrets.example.yaml` é o conteúdo em claro de referência. O real é `secrets.yaml` **cifrado com SOPS**, commitado cifrado. Troque o registry (`gcr.io/PROJECT_ID`), projetos GCP, WIF provider e KMS keys pelos seus.

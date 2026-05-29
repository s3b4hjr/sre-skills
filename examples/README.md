# examples/

Exemplos materializados e **rodáveis** das skills deste repo.

## myapp/

Aplicação de referência completa da skill `helm-best-practices`:

- `charts/myapp/` — chart production-grade (templates `.yaml` reais, `values.yaml` comentado, `values.schema.json`, `README.md` no formato helm-docs).
- `environments/{dev,hml,prod}/` — values por ambiente + secrets (SOPS).
- `.sops.yaml` — regras de criptografia dos secrets.
- `.github/workflows/` — `helm-ci.yml` (lint/template/kubeconform/trivy) e `helm-cd.yml` (deploy push-based via `helm secrets upgrade`, auth OIDC EKS).
- `USAGE.md` — **guia end-to-end**: do zero ao deploy em prod.

Validado com Helm 4.1.3: `helm lint --strict` passa nos 3 ambientes; `trivy config` reporta 0 CRITICAL/HIGH no manifest renderizado.

### Começar

```bash
cd myapp
cat USAGE.md          # o passo a passo completo
helm lint charts/myapp --strict -f environments/dev/values.yaml
```

> É um exemplo — troque `registry.example.com/myapp`, os ARNs de IAM/KMS e o `org/repo` pelos seus.

## go-api/

Exemplo de **API Go em GKE** (gcr.io, WIF, SOPS/GCP-KMS, ambientes development/pre-production/production, Istio, NATS):
- chart endurecido com padrão `app.envs`/`app.secrets`;
- **pipeline central** (`pipeline-reusable.yml`) que consome os workflows reutilizáveis do repo `s3b4hjr/ci-workflows` (`pr-check-go`, `build-go`, `deploy-helm`, `retag-image`…);
- **pipeline self-contained** (`ci-cd.yaml`) com a forma SOPS **`sops --decrypt > tmp ; helm -f tmp ; rm`**.

Inclui uma tabela do que foi **endurecido vs um chart Go comum** (securityContext, probes, PDB, NetworkPolicy, tag imutável). Validado com Helm 4.1.3. Ver `go-api/README.md`.

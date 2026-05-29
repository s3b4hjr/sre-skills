# Helm SRE + Security Checklist

Percorra cada item no chart revisado. Marque ✅/❌/N/A. Sempre revise sobre o **manifest renderizado** (`helm template … -f <values-do-ambiente>`), não só o template cru.

## 1. Estrutura do chart
- [ ] `Chart.yaml` com `apiVersion: v2`
- [ ] `version` (SemVer do chart) sobe a cada mudança
- [ ] `appVersion` reflete a versão do app empacotado (entre aspas)
- [ ] `description`, `maintainers`, `home`/`sources` preenchidos
- [ ] `.helmignore` cobre `*.md`, `ci/`, `tests/`, `.git`
- [ ] `templates/_helpers.tpl` define name/fullname/labels/selectorLabels
- [ ] `templates/NOTES.txt` com instruções pós-install úteis
- [ ] `values.schema.json` valida os values (tipos + required)
- [ ] `README.md` gerado por helm-docs e atualizado

## 2. Versionamento & dependencies
- [ ] Subcharts em `dependencies:` com `version` pinada (range `~>`/`^` ou exata)
- [ ] `repository` das dependencies definido (HTTP ou `oci://`)
- [ ] `Chart.lock` commitado e atualizado (`helm dependency update`)
- [ ] `condition`/`tags` nas dependencies opcionais
- [ ] Sem dependency apontando pra branch/latest

## 3. Imagem & supply chain
- [ ] Imagem pinada por **digest** (`repo@sha256:…`) ou tag SemVer fixa
- [ ] **Nenhum** `:latest` ou tag mutável (`:main`, `:dev`)
- [ ] `imagePullPolicy` coerente (`IfNotPresent` com tag fixa)
- [ ] `imagePullSecrets` referenciado quando registry privado
- [ ] Imagem escaneada (`trivy image`) — sem CRITICAL conhecido sem waiver
- [ ] Registry confiável (não Docker Hub público pra prod sem mirror/pull-through)

## 4. SecurityContext (Pod Security Standard: restricted)
- [ ] `runAsNonRoot: true` + `runAsUser`/`runAsGroup` não-zero
- [ ] `allowPrivilegeEscalation: false`
- [ ] `readOnlyRootFilesystem: true` (+ `emptyDir` pros paths graváveis)
- [ ] `capabilities.drop: ["ALL"]` (e `add` só o estritamente necessário)
- [ ] `seccompProfile.type: RuntimeDefault`
- [ ] **Sem** `privileged: true`, `hostNetwork`, `hostPID`, `hostIPC`, `hostPath`
- [ ] `automountServiceAccountToken: false` salvo se o app fala com a API k8s

## 5. RBAC & ServiceAccount
- [ ] ServiceAccount dedicada por app (não usa `default`)
- [ ] Role/RoleBinding com verbs/resources mínimos
- [ ] **Nenhum** ClusterRoleBinding pra `cluster-admin`
- [ ] Annotations de identidade cloud na SA quando aplicável (IRSA / WI / Azure WI)

## 6. Recursos & QoS (SRE)
- [ ] `resources.requests` (CPU + memória) em **todo** container
- [ ] `resources.limits` de memória definido (request == limit → QoS Guaranteed)
- [ ] CPU limit avaliado conscientemente (request sempre; limit opcional/discutível)
- [ ] Initcontainers e sidecars também com resources
- [ ] `ephemeral-storage` request/limit onde houver escrita local relevante

## 7. Probes & lifecycle
- [ ] `readinessProbe` em serviço de tráfego (gate do endpoint no Service)
- [ ] `livenessProbe` distinta da readiness (não no mesmo endpoint pesado)
- [ ] `startupProbe` em app de boot lento (protege a liveness durante o boot)
- [ ] `initialDelaySeconds`/`periodSeconds`/`failureThreshold` calibrados (não agressivos)
- [ ] `terminationGracePeriodSeconds` >= tempo de drain do app
- [ ] `lifecycle.preStop` (sleep/drain) pra evitar erro 5xx durante o shutdown

## 8. Disponibilidade & rollout
- [ ] `replicas >= 2` em prod (vem do values do ambiente)
- [ ] `PodDisruptionBudget` com `minAvailable`/`maxUnavailable` (sobrevive a drain de nó)
- [ ] `topologySpreadConstraints` ou `podAntiAffinity` (espalha entre nós/zonas)
- [ ] Strategy `RollingUpdate` com `maxUnavailable: 0` em serviço crítico
- [ ] `HorizontalPodAutoscaler` quando a carga varia (min/max/target sensatos)
- [ ] `revisionHistoryLimit` definido (permite rollback, evita acúmulo)
- [ ] `priorityClassName` em workloads críticos

## 9. Rede & exposição
- [ ] `NetworkPolicy` default-deny + allow explícito (ingress/egress mínimos)
- [ ] `Service` do tipo certo (`ClusterIP` salvo necessidade real de LB/NodePort)
- [ ] `Ingress` com TLS (cert-manager/ACM) e host explícito
- [ ] Sem `Service` `type: LoadBalancer` exposto sem WAF/allowlist em prod
- [ ] Portas nomeadas (`name: http`) pra probes/HPA referenciarem

## 10. Secrets & config (padrão: SOPS + helm-secrets)
- [ ] Secrets cifrados com **SOPS** (`secrets.<env>.yaml`); deploy via `helm secrets upgrade`
- [ ] `.sops.yaml` com `creation_rules` por path/env; key **KMS cloud** (não age estático no CI) — ou age justificado
- [ ] Key do SOPS separada por blast-radius (non-prod vs prod)
- [ ] Identidade OIDC do CI tem **decrypt** na key (`kms:Decrypt` / cloudkms decrypter / KV Decrypt)
- [ ] **Nenhum** valor sensível em claro em `values.yaml`, `secrets.yaml` não-cifrado, ou `stringData` literal
- [ ] `git diff`/pre-commit garante que `secrets.yaml` commitado está cifrado
- [ ] `.gitignore` cobre `*.dec.yaml`, `*.decrypted.yaml`, `values-local.yaml`
- [ ] Consumo via `secretKeyRef` (env) ou volume — não env em claro
- [ ] Ciente: secret renderizado fica na release secret do Helm (RBAC restrito) — ou use ESO se não quiser no histórico
- [ ] Alternativa documentada se usar External Secrets / Sealed Secrets em vez de SOPS
- [ ] `ConfigMap` pra config não-sensível; mudança gera rollout (`checksum/config` annotation)

## 11. Labels & observabilidade
- [ ] Labels recomendadas: `app.kubernetes.io/{name,instance,version,component,part-of,managed-by}`
- [ ] `selectorLabels` é um subconjunto **estável** (não inclui `version` — senão quebra rollout)
- [ ] Annotations de scrape Prometheus ou `ServiceMonitor`/`PodMonitor` quando há métricas
- [ ] Logs pra stdout/stderr (não arquivo dentro do container)
- [ ] `checksum/config` annotation no pod template pra rollar em mudança de ConfigMap/Secret

## 12. Templating (qualidade)
- [ ] `_helpers.tpl` evita repetição de name/labels
- [ ] `{{- … -}}` controla whitespace; render limpo
- [ ] `required "msg" .Values.x` em values obrigatórios (sem default seguro)
- [ ] `nindent`/`toYaml` pra blocos; `quote` em strings que podem ser ambíguas
- [ ] `.Release.Namespace` em vez de namespace hardcoded
- [ ] Sem lógica de negócio no template — values controlam comportamento
- [ ] Hooks (`pre-upgrade` migration) com `hook-weight` + `hook-delete-policy`

## 13. CI/CD (push-based)
- [ ] `helm lint --strict` por ambiente no CI
- [ ] `helm template | kubeconform -strict` contra a versão do cluster
- [ ] `kube-score` / `polaris` no CI (gate ou report)
- [ ] `trivy config` (chart) + `trivy image` (app) no CI
- [ ] `helm-unittest` cobrindo templates críticos
- [ ] `helm diff upgrade` ou `--dry-run=server` no PR
- [ ] CD usa `helm upgrade --install --atomic --wait --timeout`
- [ ] Gate humano via GitHub Environment + required reviewers em prod
- [ ] Auth no cluster via OIDC/WI (sem kubeconfig em secret)
- [ ] `concurrency` por (env, release) com `cancel-in-progress: false`

## 14. Operação & rollback
- [ ] Runbook de `helm rollback <rel> <rev>` documentado
- [ ] `helm history <rel>` consultável (revisionHistoryLimit > 0)
- [ ] Migrations idempotentes / reversíveis (hook de DB não destrói no rollback)
- [ ] Procedimento pra release presa (`pending-upgrade`) documentado
- [ ] Alertas de rollout falho / pods não-ready ligados ao on-call

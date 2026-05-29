<!--
Este README segue o formato do helm-docs (https://github.com/norwoodj/helm-docs).
Para regenerar a partir do values.yaml comentado:
  helm-docs --chart-search-root .
NÃO edite a tabela de values à mão — edite os comentários "# --" no values.yaml.
-->
# myapp

![Version: 0.1.0](https://img.shields.io/badge/Version-0.1.0-informational?style=flat-square)
![Type: application](https://img.shields.io/badge/Type-application-informational?style=flat-square)
![AppVersion: 1.4.2](https://img.shields.io/badge/AppVersion-1.4.2-informational?style=flat-square)

API de exemplo — chart de referência da skill helm-best-practices.

Aplica as boas práticas de SRE+Sec: securityContext restricted, image digest pinning, requests/limits, probes (liveness/readiness/startup), HA (PDB, HPA, topologySpread/anti-affinity), NetworkPolicy default-deny e secrets via SOPS/helm-secrets.

## Maintainers

| Name | Email |
| ---- | ----- |
| SRE Team | <sre@example.com> |

## Source Code

* <https://github.com/s3b4hjr/sre-skills>

## Instalação

```bash
helm secrets upgrade --install myapp ./charts/myapp \
  --namespace myapp --create-namespace \
  -f charts/myapp/values.yaml \
  -f environments/prod/values.yaml \
  -f environments/prod/secrets.yaml \
  --set image.digest=sha256:... \
  --atomic --wait --timeout 10m
```

Ver [../../USAGE.md](../../USAGE.md) para o fluxo completo (SOPS, OIDC, gates por ambiente, rollback).

## Values

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| replicaCount | int | `2` | Número de réplicas (prod >= 2). Ignorado quando autoscaling.enabled=true. |
| image.repository | string | `""` | Repositório da imagem (obrigatório) |
| image.digest | string | `""` | Pin por digest (preferível). Vence a tag quando setado. Ex.: sha256:abc... |
| image.tag | string | `""` | Tag SemVer (fallback p/ .Chart.AppVersion quando digest vazio). Nunca :latest |
| image.pullPolicy | string | `"IfNotPresent"` | Política de pull |
| imagePullSecrets | list | `[]` | Secrets para registries privados (lista de {name}) |
| nameOverride | string | `""` | Override do nome base do chart |
| fullnameOverride | string | `""` | Override do fullname (nome dos recursos) |
| serviceAccount.create | bool | `true` | Cria uma ServiceAccount dedicada |
| serviceAccount.annotations | object | `{}` | Annotations p/ identidade cloud (IRSA / GKE WI / Azure WI) |
| serviceAccount.automountServiceAccountToken | bool | `false` | Monta o token da SA (true só se o app fala com a API do k8s) |
| podAnnotations | object | `{}` | Annotations extras nos pods |
| podLabels | object | `{}` | Labels extras nos pods |
| podSecurityContext | object | runAsNonRoot, runAsUser 10001, seccomp RuntimeDefault | securityContext do POD (Pod Security Standard: restricted) |
| securityContext | object | drop ALL caps, readOnlyRootFilesystem, no privilege escalation | securityContext do CONTAINER (restricted) |
| service.type | string | `"ClusterIP"` | Tipo do Service (prefira ClusterIP) |
| service.port | int | `80` | Porta do Service |
| service.targetPort | string | `"http"` | Porta alvo no container (nome da porta) |
| resources.requests | object | `{cpu: 100m, memory: 256Mi}` | requests obrigatórios |
| resources.limits.memory | string | `"256Mi"` | memory request==limit => QoS Guaranteed |
| livenessProbe | object | httpGet /healthz | reinicia se travar |
| readinessProbe | object | httpGet /readyz | gate do endpoint no Service |
| startupProbe | object | httpGet /healthz, failureThreshold 30 | protege a liveness durante boot lento |
| terminationGracePeriodSeconds | int | `30` | Tempo de drain antes do SIGKILL |
| lifecycle.preStop | object | sleep 5 | drena conexões no shutdown |
| autoscaling.enabled | bool | `false` | Habilita HPA (assume replicas) |
| autoscaling.minReplicas | int | `2` | Mínimo de réplicas |
| autoscaling.maxReplicas | int | `10` | Máximo de réplicas |
| autoscaling.targetCPUUtilizationPercentage | int | `70` | Alvo de utilização de CPU (%) |
| pdb.enabled | bool | `true` | Habilita PodDisruptionBudget |
| pdb.minAvailable | int/string | `1` | Pods mínimos durante disruption (número ou "50%") |
| topologySpreadConstraints | list | maxSkew 1 por zone | Espalha pods entre nós/zonas |
| networkPolicy.enabled | bool | `true` | NetworkPolicy default-deny + allow explícito |
| networkPolicy.ingress | list | `[]` | Regras de ingress (vazio => deny all) |
| networkPolicy.egress | list | `[]` | Regras de egress extras (DNS já liberado pelo template) |
| secrets | object | `{}` | Secrets (SOPS via helm-secrets). Populado em runtime. NUNCA valores em claro aqui. |
| externalSecrets.enabled | bool | `false` | Alternativa ao SOPS: External Secrets Operator |
| env | list | `[]` | Env não-sensíveis ([{name,value}]). Sensíveis via secretKeyRef. |
| config | object | `{}` | Config não-sensível -> ConfigMap (ex.: { LOG_LEVEL: info }) |
| nodeSelector | object | `{}` | nodeSelector |
| tolerations | list | `[]` | tolerations |
| affinity | object | `{}` | affinity (prod usa podAntiAffinity por nó) |

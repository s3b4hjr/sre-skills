# Chart skeleton — templates production-grade

Esqueleto consolidado de um chart de aplicação seguindo o checklist. Copie/adapte. Os valores marcados `# REQUIRED` não têm default seguro e devem vir do values do ambiente.

## Estrutura de diretórios

```
charts/myapp/
├── Chart.yaml
├── Chart.lock                # commitado; gerado por `helm dependency update`
├── values.yaml               # defaults seguros
├── values.schema.json        # valida tipos + required
├── .helmignore
├── README.md                 # gerado por helm-docs
├── templates/
│   ├── _helpers.tpl
│   ├── NOTES.txt
│   ├── serviceaccount.yaml
│   ├── deployment.yaml
│   ├── service.yaml
│   ├── hpa.yaml
│   ├── pdb.yaml
│   ├── networkpolicy.yaml
│   ├── configmap.yaml
│   ├── secret.yaml           # consome .Values.secrets (preenchido pelo SOPS/helm-secrets)
│   ├── externalsecret.yaml   # alternativa: External Secrets Operator
│   └── tests/
│       └── test-connection.yaml
└── ci/                       # values de teste pro chart-testing (ct)
    └── ci-values.yaml

# Values e SECRETS por ambiente ficam FORA do chart, no repo de deploy:
.sops.yaml                    # regras de criptografia (quais chaves p/ secrets.*.yaml)
environments/
├── dev/
│   ├── values.yaml
│   └── secrets.yaml          # SOPS-encrypted (commitável; só valores cifrados)
├── hml/{values.yaml,secrets.yaml}
└── prod/
    ├── values.yaml           # replicas>=2, limits, HPA, PDB, etc.
    └── secrets.yaml          # SOPS-encrypted
```

## Secrets com SOPS (helm-secrets) — padrão deste repo

Fluxo: você cifra `environments/<env>/secrets.yaml` com **SOPS** (commitável, pois só os *valores* ficam cifrados — chaves em claro pro diff legível). No deploy, o plugin **helm-secrets** descriptografa em memória e injeta como values, alimentando o `templates/secret.yaml`.

**`.sops.yaml`** (raiz do repo) — preferir **KMS cloud** (CI autentica pela mesma identidade OIDC, sem chave estática):
```yaml
creation_rules:
  # AWS KMS — CI decripta via a role OIDC (precisa de kms:Decrypt na key)
  - path_regex: environments/(dev|hml)/secrets\.yaml$
    kms: arn:aws:kms:us-east-1:123456789:alias/sops-nonprod
  - path_regex: environments/prod/secrets\.yaml$
    kms: arn:aws:kms:us-east-1:123456789:alias/sops-prod
  # GCP KMS:  gcp_kms: projects/p/locations/l/keyRings/r/cryptoKeys/sops
  # Azure KV: azure_keyvault: https://vault.vault.azure.net/keys/sops/<ver>
  # age (alternativa sem cloud; a chave privada vira o único secret no CI):
  #   age: age1qx...
```

**Cifrar / editar** (local, com a chave que a `.sops.yaml` aponta):
```bash
sops -e -i environments/prod/secrets.yaml      # cifra in-place
sops environments/prod/secrets.yaml            # abre o editor já decriptado
```

Conteúdo de `secrets.yaml` (antes de cifrar) — vira `.Values.secrets`:
```yaml
secrets:
  DB_PASSWORD: troque-isto
  API_TOKEN: troque-isto
```

**Deploy** com helm-secrets (decripta na hora, nada em claro em disco):
```bash
helm plugin install https://github.com/jkroepke/helm-secrets
helm secrets upgrade --install myapp charts/myapp \
  --namespace myapp --create-namespace \
  -f charts/myapp/values.yaml \
  -f environments/prod/values.yaml \
  -f environments/prod/secrets.yaml \      # SOPS — helm-secrets decripta sozinho
  --set image.digest="$IMAGE_DIGEST" \
  --atomic --wait --timeout 10m
```

Regras:
- **Nunca** commite `secrets.yaml` em claro — `pre-commit` com SOPS ou `git diff` checando ausência de valores legíveis.
- `.gitignore`: `secrets.dec.yaml`, `*.decrypted.yaml`, qualquer arquivo de decriptação temporário.
- Em prod, KMS key separada da non-prod (blast-radius). Rotação de key documentada.
- A identidade OIDC do CI precisa de **decrypt** na key (`kms:Decrypt` / `cloudkms...decrypt` / Key Vault decrypt) — provisione no Terraform.

## Chart.yaml

```yaml
apiVersion: v2
name: myapp
description: API do serviço X
type: application
version: 0.1.0          # SemVer do chart — sobe a cada mudança
appVersion: "1.4.2"     # versão do app (string, entre aspas)
maintainers:
  - name: SRE Team
    email: sre@example.com
sources:
  - https://github.com/org/myapp
# dependencies:
#   - name: postgresql
#     version: "15.5.x"          # pinado; nunca latest/branch
#     repository: oci://registry-1.docker.io/bitnamicharts
#     condition: postgresql.enabled
```

## values.yaml (defaults seguros + comentados pra helm-docs)

```yaml
# -- Número de réplicas (sobrescrito por ambiente; prod >= 2)
replicaCount: 2

image:
  # -- Repositório da imagem
  repository: REQUIRED              # ex.: 123456789.dkr.ecr.us-east-1.amazonaws.com/myapp
  # -- Pin por digest (preferível) OU tag SemVer. NUNCA :latest
  digest: ""                        # ex.: sha256:abc123...  (vence a tag se setado)
  tag: ""                           # ex.: "1.4.2"           (fallback p/ .Chart.AppVersion)
  pullPolicy: IfNotPresent
imagePullSecrets: []

nameOverride: ""
fullnameOverride: ""

serviceAccount:
  create: true
  # -- Annotations p/ identidade cloud (IRSA / GKE WI / Azure WI)
  annotations: {}
  automountServiceAccountToken: false   # true só se o app fala com a API do k8s

podAnnotations: {}
podLabels: {}

# securityContext do POD
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 10001
  runAsGroup: 10001
  fsGroup: 10001
  seccompProfile:
    type: RuntimeDefault

# securityContext do CONTAINER (Pod Security Standard: restricted)
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  runAsNonRoot: true
  capabilities:
    drop: ["ALL"]

service:
  type: ClusterIP
  port: 80
  targetPort: http

# -- requests/limits obrigatórios (memory request==limit → QoS Guaranteed)
resources:
  requests:
    cpu: 100m
    memory: 256Mi
  limits:
    memory: 256Mi          # == request. CPU limit omitido de propósito (evita throttling)

livenessProbe:
  httpGet: { path: /healthz, port: http }
  initialDelaySeconds: 10
  periodSeconds: 15
  failureThreshold: 3
readinessProbe:
  httpGet: { path: /readyz, port: http }
  initialDelaySeconds: 5
  periodSeconds: 10
  failureThreshold: 3
startupProbe:                # protege a liveness durante boot lento
  httpGet: { path: /healthz, port: http }
  periodSeconds: 5
  failureThreshold: 30       # 30*5s = 150s de margem de boot

terminationGracePeriodSeconds: 30
lifecycle:
  preStop:
    exec:
      command: ["/bin/sh", "-c", "sleep 5"]   # drena conexões antes do SIGTERM

autoscaling:
  enabled: false
  minReplicas: 2
  maxReplicas: 10
  targetCPUUtilizationPercentage: 70

pdb:
  enabled: true
  minAvailable: 1            # em prod: "50%" ou (replicas-1)

# Espalha entre nós/zonas
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: topology.kubernetes.io/zone
    whenUnsatisfiable: ScheduleAnyway
    labelSelector: {}        # preenchido no template com selectorLabels

networkPolicy:
  enabled: true              # default-deny + allow explícito
  ingress: []                # ex.: from namespaceSelector do ingress-controller
  egress: []                 # ex.: DNS + banco

# Secrets — PADRÃO: SOPS via helm-secrets.
# Este map é populado em runtime pelo arquivo secrets.<env>.yaml DECRIPTADO pelo
# helm-secrets (SOPS). NUNCA defina valores reais aqui no values.yaml em claro.
secrets: {}                  # { DB_PASSWORD: ..., API_TOKEN: ... } -> vira um Secret Opaque

# Alternativa: External Secrets Operator (puxa do store cloud). Off por padrão.
externalSecrets:
  enabled: false
  secretStoreRef:
    name: cluster-secret-store
    kind: ClusterSecretStore
  data: []                   # [{ secretKey: DB_PASSWORD, remoteRef: { key: prod/myapp, property: db_password } }]

env: []                      # [{ name: LOG_LEVEL, value: info }]  (use secretKeyRef p/ valores sensíveis)
config: {}                   # config não-sensível -> ConfigMap (ex.: { LOG_LEVEL: info })
nodeSelector: {}
tolerations: []
affinity: {}
```

## templates/_helpers.tpl

```gotemplate
{{- define "myapp.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "myapp.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name (include "myapp.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "myapp.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* Labels completas (vão em metadata.labels) */}}
{{- define "myapp.labels" -}}
helm.sh/chart: {{ include "myapp.chart" . }}
{{ include "myapp.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/component: api
app.kubernetes.io/part-of: myapp
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/* selectorLabels: subconjunto ESTÁVEL — NÃO inclui version (senão quebra rollout) */}}
{{- define "myapp.selectorLabels" -}}
app.kubernetes.io/name: {{ include "myapp.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "myapp.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "myapp.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{/* Imagem: digest vence tag; tag faz fallback p/ appVersion */}}
{{- define "myapp.image" -}}
{{- $repo := required "image.repository é obrigatório" .Values.image.repository -}}
{{- if .Values.image.digest -}}
{{- printf "%s@%s" $repo .Values.image.digest -}}
{{- else -}}
{{- printf "%s:%s" $repo (default .Chart.AppVersion .Values.image.tag) -}}
{{- end -}}
{{- end -}}
```

## templates/deployment.yaml

```gotemplate
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ include "myapp.fullname" . }}
  namespace: {{ .Release.Namespace }}
  labels: {{- include "myapp.labels" . | nindent 4 }}
spec:
  {{- if not .Values.autoscaling.enabled }}
  replicas: {{ .Values.replicaCount }}
  {{- end }}
  revisionHistoryLimit: 5
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxUnavailable: 0          # serviço crítico: não derruba pod antes do novo subir
      maxSurge: 1
  selector:
    matchLabels: {{- include "myapp.selectorLabels" . | nindent 6 }}
  template:
    metadata:
      labels: {{- include "myapp.labels" . | nindent 8 }}
        {{- with .Values.podLabels }}{{- toYaml . | nindent 8 }}{{- end }}
      annotations:
        # força rollout quando config/secret muda
        checksum/config: {{ include (print $.Template.BasePath "/configmap.yaml") . | sha256sum | trunc 16 }}
        {{- with .Values.podAnnotations }}{{- toYaml . | nindent 8 }}{{- end }}
    spec:
      serviceAccountName: {{ include "myapp.serviceAccountName" . }}
      automountServiceAccountToken: {{ .Values.serviceAccount.automountServiceAccountToken }}
      {{- with .Values.imagePullSecrets }}
      imagePullSecrets: {{- toYaml . | nindent 8 }}
      {{- end }}
      securityContext: {{- toYaml .Values.podSecurityContext | nindent 8 }}
      terminationGracePeriodSeconds: {{ .Values.terminationGracePeriodSeconds }}
      {{- with .Values.topologySpreadConstraints }}
      topologySpreadConstraints:
        {{- range . }}
        - maxSkew: {{ .maxSkew }}
          topologyKey: {{ .topologyKey }}
          whenUnsatisfiable: {{ .whenUnsatisfiable }}
          labelSelector:
            matchLabels: {{- include "myapp.selectorLabels" $ | nindent 14 }}
        {{- end }}
      {{- end }}
      {{- with .Values.nodeSelector }}
      nodeSelector: {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with .Values.tolerations }}
      tolerations: {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with .Values.affinity }}
      affinity: {{- toYaml . | nindent 8 }}
      {{- end }}
      containers:
        - name: {{ .Chart.Name }}
          image: {{ include "myapp.image" . | quote }}
          imagePullPolicy: {{ .Values.image.pullPolicy }}
          securityContext: {{- toYaml .Values.securityContext | nindent 12 }}
          ports:
            - name: http
              containerPort: 8080
              protocol: TCP
          {{- with .Values.env }}
          env: {{- toYaml . | nindent 12 }}
          {{- end }}
          {{- with .Values.livenessProbe }}
          livenessProbe: {{- toYaml . | nindent 12 }}
          {{- end }}
          {{- with .Values.readinessProbe }}
          readinessProbe: {{- toYaml . | nindent 12 }}
          {{- end }}
          {{- with .Values.startupProbe }}
          startupProbe: {{- toYaml . | nindent 12 }}
          {{- end }}
          {{- with .Values.lifecycle }}
          lifecycle: {{- toYaml . | nindent 12 }}
          {{- end }}
          resources: {{- toYaml .Values.resources | nindent 12 }}
          volumeMounts:
            - name: tmp
              mountPath: /tmp          # readOnlyRootFilesystem exige paths graváveis explícitos
      volumes:
        - name: tmp
          emptyDir: {}
```

## templates/service.yaml

```gotemplate
apiVersion: v1
kind: Service
metadata:
  name: {{ include "myapp.fullname" . }}
  namespace: {{ .Release.Namespace }}
  labels: {{- include "myapp.labels" . | nindent 4 }}
spec:
  type: {{ .Values.service.type }}
  ports:
    - port: {{ .Values.service.port }}
      targetPort: {{ .Values.service.targetPort }}   # nome da porta do container (http)
      protocol: TCP
      name: http
  selector: {{- include "myapp.selectorLabels" . | nindent 4 }}
```

## templates/hpa.yaml

```gotemplate
{{- if .Values.autoscaling.enabled }}
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: {{ include "myapp.fullname" . }}
  namespace: {{ .Release.Namespace }}
  labels: {{- include "myapp.labels" . | nindent 4 }}
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: {{ include "myapp.fullname" . }}
  minReplicas: {{ .Values.autoscaling.minReplicas }}
  maxReplicas: {{ .Values.autoscaling.maxReplicas }}
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: {{ .Values.autoscaling.targetCPUUtilizationPercentage }}
{{- end }}
```

## templates/pdb.yaml

```gotemplate
{{- if .Values.pdb.enabled }}
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ include "myapp.fullname" . }}
  namespace: {{ .Release.Namespace }}
  labels: {{- include "myapp.labels" . | nindent 4 }}
spec:
  {{- if .Values.pdb.minAvailable }}
  minAvailable: {{ .Values.pdb.minAvailable }}
  {{- else }}
  maxUnavailable: {{ .Values.pdb.maxUnavailable }}
  {{- end }}
  selector:
    matchLabels: {{- include "myapp.selectorLabels" . | nindent 6 }}
{{- end }}
```

## templates/networkpolicy.yaml (default-deny + allow)

```gotemplate
{{- if .Values.networkPolicy.enabled }}
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: {{ include "myapp.fullname" . }}
  namespace: {{ .Release.Namespace }}
  labels: {{- include "myapp.labels" . | nindent 4 }}
spec:
  podSelector:
    matchLabels: {{- include "myapp.selectorLabels" . | nindent 6 }}
  policyTypes: [Ingress, Egress]
  # ingress vazio => default-deny de entrada (comportamento desejado)
  ingress:
    {{- with .Values.networkPolicy.ingress }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
  egress:
    # DNS sempre liberado; o resto vem do values
    - to: []
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
    {{- with .Values.networkPolicy.egress }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
{{- end }}
```

## templates/secret.yaml (consumido pelo SOPS/helm-secrets — PADRÃO)

Renderiza um `Secret` Opaque a partir de `.Values.secrets`, que o **helm-secrets** preenche descriptografando o arquivo `secrets.<env>.yaml` (SOPS) em runtime. Com `secrets` vazio, nada é renderizado.

```gotemplate
{{- with .Values.secrets }}
apiVersion: v1
kind: Secret
metadata:
  name: {{ include "myapp.fullname" $ }}
  namespace: {{ $.Release.Namespace }}
  labels: {{- include "myapp.labels" $ | nindent 4 }}
type: Opaque
stringData:
  {{- range $k, $v := . }}
  {{ $k }}: {{ $v | quote }}
  {{- end }}
{{- end }}
```

Consuma no `deployment.yaml` via `secretKeyRef` (não via env em claro):
```gotemplate
          env:
            - name: DB_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: {{ include "myapp.fullname" . }}
                  key: DB_PASSWORD
```

> Nota honesta: secrets renderizados pelo chart ficam (base64) no manifest e na **release secret** do Helm no namespace. Restrinja RBAC de leitura dessa secret. Se não quiser segredo no histórico de release, use External Secrets (abaixo), que só referencia o store.

## templates/externalsecret.yaml (External Secrets Operator — alternativa)

```gotemplate
{{- if .Values.externalSecrets.enabled }}
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: {{ include "myapp.fullname" . }}
  namespace: {{ .Release.Namespace }}
  labels: {{- include "myapp.labels" . | nindent 4 }}
spec:
  refreshInterval: 1h
  secretStoreRef:
    name: {{ .Values.externalSecrets.secretStoreRef.name }}
    kind: {{ .Values.externalSecrets.secretStoreRef.kind }}
  target:
    name: {{ include "myapp.fullname" . }}
    creationPolicy: Owner
  data:
    {{- toYaml .Values.externalSecrets.data | nindent 4 }}
{{- end }}
```

## templates/configmap.yaml (config não-sensível; gera rollout via checksum)

O `deployment.yaml` referencia este arquivo no `checksum/config` — mantenha-o existindo (mesmo vazio) pra annotation funcionar. Secrets **não** vão aqui.

```gotemplate
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ include "myapp.fullname" . }}
  namespace: {{ .Release.Namespace }}
  labels: {{- include "myapp.labels" . | nindent 4 }}
data:
  {{- with .Values.config }}
  {{- toYaml . | nindent 2 }}
  {{- end }}
```

## templates/serviceaccount.yaml

```gotemplate
{{- if .Values.serviceAccount.create }}
apiVersion: v1
kind: ServiceAccount
metadata:
  name: {{ include "myapp.serviceAccountName" . }}
  namespace: {{ .Release.Namespace }}
  labels: {{- include "myapp.labels" . | nindent 4 }}
  {{- with .Values.serviceAccount.annotations }}
  annotations: {{- toYaml . | nindent 4 }}
  {{- end }}
automountServiceAccountToken: {{ .Values.serviceAccount.automountServiceAccountToken }}
{{- end }}
```

## values.schema.json (recorte — força tipos e required)

```json
{
  "$schema": "https://json-schema.org/draft-07/schema#",
  "type": "object",
  "required": ["image", "resources"],
  "properties": {
    "replicaCount": { "type": "integer", "minimum": 1 },
    "image": {
      "type": "object",
      "required": ["repository"],
      "properties": {
        "repository": { "type": "string", "minLength": 1 },
        "tag": { "type": "string" },
        "digest": { "type": "string", "pattern": "^(sha256:[a-f0-9]{64})?$" },
        "pullPolicy": { "enum": ["Always", "IfNotPresent", "Never"] }
      }
    },
    "resources": {
      "type": "object",
      "required": ["requests"],
      "properties": {
        "requests": {
          "type": "object",
          "required": ["cpu", "memory"]
        }
      }
    }
  }
}
```

## environments/prod/values.yaml (overlay aplicado por último)

```yaml
replicaCount: 3
image:
  repository: 123456789.dkr.ecr.us-east-1.amazonaws.com/myapp
  digest: sha256:REPLACE_WITH_REAL_DIGEST    # CI injeta o digest do build
resources:
  requests: { cpu: 250m, memory: 512Mi }
  limits:   { memory: 512Mi }
autoscaling:
  enabled: true
  minReplicas: 3
  maxReplicas: 20
pdb:
  enabled: true
  minAvailable: "50%"
serviceAccount:
  annotations:
    eks.amazonaws.com/role-arn: arn:aws:iam::123456789:role/myapp-prod   # IRSA
externalSecrets:
  enabled: true
  data:
    - secretKey: DB_PASSWORD
      remoteRef: { key: prod/myapp, property: db_password }
networkPolicy:
  enabled: true
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: { kubernetes.io/metadata.name: ingress-nginx }
      ports:
        - { protocol: TCP, port: 8080 }
```

## templates/tests/test-connection.yaml (helm test)

```gotemplate
apiVersion: v1
kind: Pod
metadata:
  name: "{{ include "myapp.fullname" . }}-test"
  namespace: {{ .Release.Namespace }}
  labels: {{- include "myapp.labels" . | nindent 4 }}
  annotations:
    "helm.sh/hook": test
    "helm.sh/hook-delete-policy": hook-succeeded,before-hook-creation
spec:
  restartPolicy: Never
  containers:
    - name: wget
      image: busybox@sha256:REPLACE   # pin também no teste
      command: ["wget"]
      args: ["{{ include "myapp.fullname" . }}:{{ .Values.service.port }}/readyz"]
```

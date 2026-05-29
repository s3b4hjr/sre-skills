# s3b4hjr/sre-skills

Fonte versionada das **skills** e **agentes** do Claude Code. Espelha o layout de `~/.claude`
para permitir review/CI em git e sincronizar de volta para a máquina.

## Estrutura

```
skills/
├── helm-best-practices/        # criação/review de Helm charts + CD push-based (EKS/GKE/AKS)
│   ├── SKILL.md
│   └── references/
│       ├── checklist.md        # checklist SRE+Sec (14 seções)
│       ├── chart-skeleton.md   # templates production-grade prontos
│       └── ci-cd-pipeline.md   # workflows GitHub Actions CI + CD multi-cloud
agents/
└── sre.md                      # agente SRE que orquestra as 3 skills
examples/
└── myapp/                      # exemplo RODÁVEL da skill helm (validado c/ Helm 4.1.3)
    ├── charts/myapp/           # chart real: templates .yaml, values comentado, schema, README helm-docs
    ├── environments/           # values + secrets (SOPS) por ambiente
    ├── .sops.yaml              # regras de criptografia
    ├── .github/workflows/      # helm-ci.yml + helm-cd.yml reais
    └── USAGE.md                # guia end-to-end: do zero ao deploy em prod
```

> As skills **github-actions-best-practices** e **terraform-sre-sec** já vivem em `~/.claude/skills`.
> O agente `sre` orquestra as três. Para versioná-las aqui também, copie-as para `skills/`.

## Skills incluídas

| Artefato | O que faz |
|---|---|
| `skills/helm-best-practices` | Audita/cria charts e o pipeline de deploy. Probes, resources, HA (PDB/HPA/topologySpread), securityContext restricted, image digest pinning, RBAC mínimo, secrets externos, NetworkPolicy. CD push-based via `helm upgrade --install --atomic`. Multi-cloud. |
| `agents/sre` | Engenheiro SRE/Platform que leva apps até produção em k8s ponta-a-ponta, orquestrando `helm-best-practices` + `github-actions-best-practices` + `terraform-sre-sec`. Não aplica em prod sem aprovação. |

## Sincronizar com `~/.claude`

```bash
# Skills (preserva as já existentes; --update para não sobrescrever versões mais novas)
rsync -av skills/ ~/.claude/skills/

# Agentes
mkdir -p ~/.claude/agents
rsync -av agents/ ~/.claude/agents/
```

Depois, em qualquer projeto:
- a skill é invocada automaticamente quando o contexto bate (ou via `/helm-best-practices`);
- o agente via `@sre` / Task tool (`subagent_type: sre`).

## Convenções (seguidas por todas as skills deste autor)

- SKILL.md em **português**, frontmatter com `name` + `description` rica (gatilhos de quando usar).
- Foco **AWS/OIDC** historicamente; `helm-best-practices` estende para multi-cloud.
- Checklists e templates em `references/` (carregados sob demanda, mantêm o SKILL.md enxuto).
- Achados reportados por severidade: 🔴 bloqueador / 🟠 corrigir antes do merge / 🟡 melhoria.
- Orquestra ferramentas da comunidade; **nunca** instala nada sem aprovação.

## Manutenção

Tabelas de versões de ferramentas têm data de "última revisão" — revisar trimestralmente e
confirmar com `helm version` / `<tool> --version` antes de assumir comportamento.

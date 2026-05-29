# syntax=docker/dockerfile:1
# Dockerfile de referência (Go) — multi-stage, binário estático, runtime distroless non-root.
# Num repo de app real, este arquivo fica na RAIZ do repo.

# ---------- build ----------
ARG GO_VERSION=1.22
FROM golang:${GO_VERSION}-alpine AS builder

# git/ssh só p/ baixar módulos privados; ca-certificates p/ HTTPS
RUN apk add --no-cache git openssh-client ca-certificates

WORKDIR /src

# Módulos privados (opcional): passe GOPRIVATE e use SSH agent forwarding no build.
ARG GOPRIVATE=""
ENV GOPRIVATE=${GOPRIVATE} \
    GOFLAGS=-buildvcs=false
RUN if [ -n "$GOPRIVATE" ]; then \
      mkdir -p ~/.ssh && ssh-keyscan github.com >> ~/.ssh/known_hosts 2>/dev/null; \
      git config --global url."git@github.com:".insteadOf "https://github.com/"; \
    fi

# 1) baixa deps em camada separada (cache de imagem) — cache mounts do BuildKit
COPY go.mod go.sum ./
RUN --mount=type=ssh \
    --mount=type=cache,target=/go/pkg/mod \
    go mod download

# 2) compila estático e enxuto. TARGETOS/TARGETARCH vêm do buildx (multi-arch).
COPY . .
ARG TARGETOS=linux
ARG TARGETARCH=amd64
ARG GIT_COMMIT=dev
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w -X main.commit=${GIT_COMMIT}" -o /out/app .

# ---------- runtime ----------
# distroless static: sem shell, sem package manager, sem libc -> superfície mínima.
# :nonroot roda como uid 65532. Pin por digest em prod (comentário abaixo).
FROM gcr.io/distroless/static-debian12:nonroot
# FROM gcr.io/distroless/static-debian12:nonroot@sha256:<DIGEST>   # prod: pin por digest

WORKDIR /app
# binário estático com permissão de execução p/ qualquer uid (compat com runAsUser do chart)
COPY --from=builder --chmod=0555 /out/app /app/app

USER 65532:65532
EXPOSE 5055
ENTRYPOINT ["/app/app"]

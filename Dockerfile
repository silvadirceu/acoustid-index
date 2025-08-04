# Etapa 1: baixar Zig binário oficial
FROM alpine:3.13 AS zig-downloader

ARG ZIGVER=0.14.1

RUN apk add --no-cache curl xz \
 && mkdir -p /zig \
 && ARCH=$(uname -m) \
 && if [ "$ARCH" = "x86_64" ]; then ARCH="x86_64"; fi \
 && curl -fSL "https://ziglang.org/download/$ZIGVER/zig-$ARCH-linux-$ZIGVER.tar.xz" -o zig.tar.xz \
 && tar -xf zig.tar.xz -C /zig --strip-components=1


# Etapa 2: build do fpindex com Zig
FROM ubuntu:24.04 AS builder

RUN apt-get update && \
    apt-get install -y build-essential curl xz-utils git cmake

# Copia o Zig baixado na etapa anterior
COPY --from=zig-downloader /zig /opt/zig
ENV PATH="/opt/zig:$PATH"

WORKDIR /app
COPY . .

RUN zig build -Doptimize=ReleaseSafe

# Etapa 3: imagem final para execução
FROM ubuntu:24.04

RUN apt-get update && \
    apt-get install -y glibc-tools && \
    rm -rf /var/lib/apt/lists/*

# Criação do usuário 'acoustid' com UID fixo
RUN useradd -m -s /bin/bash -u 6081 acoustid

# Copia o binário compilado
COPY --from=builder /app/zig-out/bin/fpindex /usr/local/bin/fpindex

# Criação do diretório de dados e atribuição de permissões
RUN mkdir -p /var/lib/acoustid-index && \
    chown -R acoustid /var/lib/acoustid-index


USER acoustid
EXPOSE 8006

CMD ["fpindex", "--dir", "/var/lib/acoustid-index", "--address", "0.0.0.0", "--port", "8006"]

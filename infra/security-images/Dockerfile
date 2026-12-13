FROM golang:1.27.4-alpine@sha256:70bd7ddea8b6cbe5d6943cde279d6b67feb10cc924fb9100d1d8757c1575b280 AS gosu-build
WORKDIR /build
RUN wget -q https://github.com/tianon/gosu/archive/refs/tags/1.19.tar.gz -O /tmp/gosu.tar.gz \
    && echo 'cd9719b775dbfedae53923c9b0dc792b66d42c51e0b36652ed6f747fbadc0164  /tmp/gosu.tar.gz' | sha256sum -c - \
    && tar -xzf /tmp/gosu.tar.gz --strip-components=1 \
    && CGO_ENABLED=0 GOTOOLCHAIN=local go build -trimpath -ldflags='-s -w -X main.Version=1.19' -o /out/gosu .

FROM mariadb:11.4@sha256:a8992b5e5404d11e03c54a31d0c1bdea3fd116d283aa6d1a627551f29045309b AS mariadb
# Same upstream gosu source and interface; replace only the vulnerable old Go build.
COPY --from=gosu-build /out/gosu /usr/local/bin/gosu

FROM postgres:17-bookworm@sha256:1eff563f6c868b9b433566e9f3cf6e5c79fbd3b95bf70ec7277d376cdbfc50d7 AS postgres17
COPY --from=gosu-build /out/gosu /usr/local/bin/gosu

FROM ghcr.io/immich-app/postgres:14-vectorchord1.1.1-pgvector0.8.7@sha256:a363c71004f469d61b049703935da4725f90db793ba2efa7e451e6313f0e8dac AS postgres14
COPY --from=gosu-build /out/gosu /usr/local/bin/gosu

FROM ghcr.io/immich-app/immich-server:v3.4.2@sha256:fc880c1bf665b4aab1e74c15e56ab871225989cd546536e6b77e771869af06bd AS image-server
# Debian's security update preserves the existing library ABI (DSA-6618-1).
RUN apt-get update \
    && apt-get install -y --no-install-recommends --only-upgrade libopenexr-3-1-30=3.2.12-1~deb13u2 \
    && rm -rf /var/lib/apt/lists/* \
    && node -e 'require("/usr/src/app/server/node_modules/sharp")({create:{width:8,height:8,channels:3,background:"white"}}).resize(4).png().toBuffer().then(b=>{if(!b.length)process.exit(1)}).catch(()=>process.exit(1))'

FROM ghcr.io/immich-app/immich-machine-learning:v3.4.2@sha256:739405742a79bd7447227c553bb62ed5491aa36acf00bc667af7f9c93b6fae91 AS image-ml
RUN printf '%s\n' 'pip==26.3 --hash=sha256:f3b60b20ffaadd4415ed7957212a38ac63fa4c5fa375bd0f4a797777940fad13' > /tmp/pip-security.txt \
    && /usr/local/bin/python -m pip install --no-cache-dir --no-deps --require-hashes -r /tmp/pip-security.txt \
    && rm /tmp/pip-security.txt \
    && /usr/local/bin/python -c 'import pip._vendor.certifi as c; assert c.__version__ == "2026.10.23"' \
    && /usr/local/bin/pip --python /opt/venv/bin/python install --no-cache-dir --no-deps --upgrade anyio==4.14.2 certifi==2026.10.19 \
    && /opt/venv/bin/python -c 'import importlib.metadata as m; import immich_ml.main; assert m.version("anyio")=="4.14.2"; assert m.version("certifi")=="2026.10.19"'

FROM louislam/uptime-kuma:2.5.12-slim@sha256:f2a9bc853deb2a6f37df229649f96d62efc3cb24e38b08eee79234f76613d063 AS kuma-source
FROM golang:1.27.4-alpine@sha256:70bd7ddea8b6cbe5d6943cde279d6b67feb10cc924fb9100d1d8757c1575b280 AS kuma-health-build
COPY --from=kuma-source /app/extra/healthcheck.go /src/healthcheck.go
RUN CGO_ENABLED=0 GOTOOLCHAIN=local go build -trimpath -ldflags='-s -w' -o /out/healthcheck /src/healthcheck.go

FROM kuma-source AS uptime-kuma
WORKDIR /app
# Preserve the application's native SQLite binary and skip dependency lifecycle scripts.
RUN npm pkg set dependencies.jsonata=2.2.1 dependencies.protobufjs=7.5.5 dependencies.tar=7.5.19 overrides.tar=7.5.19 \
       dependencies.mongodb=7.8.0 overrides.cross-spawn=7.1.2 \
    && npm install --omit=dev --ignore-scripts --no-audit --no-fund \
    && bundled_spawn="$(npm root -g)/npm/node_modules/cross-spawn" \
    && test -f "$bundled_spawn/package.json" \
    && rm -rf "$bundled_spawn" \
    && cp -a /app/node_modules/cross-spawn "$bundled_spawn" \
    && npm --version \
    && rm -rf /root/.npm \
    && node -e 'const db=new (require("@louislam/sqlite3").Database)(":memory:");db.close()'
COPY --from=kuma-health-build /out/healthcheck /app/extra/healthcheck
COPY infra/security-images/test-kuma.cjs /tmp/test-kuma.cjs
RUN node /tmp/test-kuma.cjs && rm /tmp/test-kuma.cjs

# syntax=docker/dockerfile:1.7
# Base images are pinned by digest; Dependabot bumps tag and digest together
# (it can't follow a FROM ${ARG}, hence the named base stage).
FROM node:26.14.0-alpine3.23@sha256:b8c56f4bf34a261b6f580d6b0bc56cee3bd0271208a8457935d47d5778b411cc AS node-base

# Node 26 images no longer bundle yarn; pin the version older images shipped.
RUN npm install -g --no-fund --no-audit yarn@1.22.22

# Alpine has no postgresql19-client for 3.23, so the backup/migrate tools are
# taken from the server image. Keep in sync with the db image in docker-compose.yml.
FROM postgres:19.0-alpine3.23@sha256:40ad7e457013448b5522c6c5d30dccb8248959c41adc0e56c1785be4293bbd67 AS pg-client

# Build frontend
FROM node-base AS frontend-builder

WORKDIR /app/fe

COPY fe/package.json fe/yarn.lock fe/.yarnrc ./

RUN --mount=type=cache,id=yarn-fe,target=/usr/local/share/.cache/yarn \
    yarn install --frozen-lockfile

COPY fe/tsconfig.json fe/vite.config.ts fe/index.html ./
COPY fe/src/ ./src/

RUN yarn run build

# Build backend
FROM node-base AS backend-builder

WORKDIR /app/api

COPY packages/backend-common/ /app/packages/backend-common/
COPY api/package.json api/yarn.lock ./

RUN --mount=type=cache,id=yarn-api,target=/usr/local/share/.cache/yarn \
    yarn install --frozen-lockfile

COPY api/tsconfig.json ./
COPY api/src/ ./src/

# ncc compiles the TypeScript entry point itself; CI runs type-check and lint.
RUN yarn run ncc build src/server.ts -o dist -q

# Build notification service
FROM node-base AS notification-builder

WORKDIR /app/service

COPY packages/backend-common/ /app/packages/backend-common/
COPY notification-service/package.json notification-service/yarn.lock ./

RUN --mount=type=cache,id=yarn-service,target=/usr/local/share/.cache/yarn \
    yarn install --frozen-lockfile

COPY notification-service/tsconfig.json ./
COPY notification-service/src/ ./src/

RUN yarn run ncc build src/index.ts -o dist -q && \
    mkdir -p dist/templates && \
    cp -r src/templates/* dist/templates/

# Final image
FROM nginx:1.31.2-alpine3.23@sha256:54f2a904c251d5a34adf545a72d32515a15e08418dae0266e23be2e18c66fefa

WORKDIR /app

# One image, one process per compose service: nginx (default CMD), the API,
# the notification service and the one-shot db migration (db/migrate.sh).
# Node comes from the builder base so build and runtime share a version.
COPY --from=backend-builder /usr/local/bin/node /usr/local/bin/node
COPY --from=pg-client /usr/local/bin/pg_dump /usr/local/bin/pg_restore /usr/local/bin/psql /usr/local/bin/pg_isready /usr/local/bin/
COPY --from=pg-client /usr/local/lib/libpq.so.5* /usr/local/lib/

# apk upgrade pulls in patched packages released after the base image was
# built (curl, libexpat, libssl3, libuuid CVEs), since the base image tag
# itself doesn't get rebuilt for every alpine security patch.
RUN apk upgrade --no-cache && \
    apk add --no-cache \
    libatomic \
    libstdc++ \
    keyutils-libs krb5-libs libcom_err libedit libldap libsasl \
    libncursesw lz4-libs zlib zstd-libs && \
    mkdir -p api service uploads && \
    chown nginx:nginx /app/uploads && \
    chown -R nginx:nginx /var/cache/nginx

# Database migrations and helper scripts
COPY db/init/ ./db/init/
COPY --chmod=755 db/migrate.sh db/seed-admin.sh db/backup.sh db/backup-scheduler.sh ./db/
COPY db/pgpass.sh db/app-role.sql ./db/

# Copy built applications
COPY --from=frontend-builder /app/fe/build /usr/share/nginx/html
COPY --from=backend-builder /app/api/dist/index.js ./api/
COPY --from=notification-builder /app/service/dist/index.js ./service/
COPY --from=notification-builder /app/service/dist/templates/ ./service/templates/

# Copy NGINX configuration
COPY fe/nginx.conf /etc/nginx/nginx.conf
COPY fe/snippets/ /etc/nginx/snippets/

# Volume-backed: the rest of the filesystem is read-only at runtime.
ENV UPLOADS_DIR=/app/uploads
ENV TEMPLATES_PATH=/app/service/templates

# 8080 nginx, 5000 api, 5001 notification service
EXPOSE 8080 5000 5001

USER nginx

CMD ["nginx", "-g", "daemon off;"]

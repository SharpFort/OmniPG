# =============================================================================
# Build-time pinned & patched Logto image (replaces :latest & runtime patching)
# Build from gateway/ directory:
#   docker build -f gateway/logto/Dockerfile gateway/
# Fails the build immediately if CSP/XFO patch targets drift (--strict).
# =============================================================================
FROM ghcr.io/logto-io/logto:1.47.0@sha256:178f43826ac7fca253e1bb730ad6b18a969bec17894fd462ad655f8de4cd8bbf

ARG LOGTO_EXTRA_FRAME_ANCESTOR="https://admin.example.com"

COPY logto-patch/logto-csp-patch.js /tmp/logto-csp-patch.js
RUN LOGTO_EXTRA_FRAME_ANCESTOR="${LOGTO_EXTRA_FRAME_ANCESTOR}" node /tmp/logto-csp-patch.js --strict \
    && rm -f /tmp/logto-csp-patch.js \
    && chown -R node:node /etc/logto/packages/core/build

# Run as non-root user (Trivy DS-0002)
USER node

# Production command starts Logto directly without `db seed --swe`
CMD ["npm", "start"]

# The backlog poller's image: ravel-cli from a Ravel server image, which is
# distroless and has no shell, on a slim Debian base that has one for the poll
# loop. RAVEL_IMAGE should be pinned by digest.
ARG RAVEL_IMAGE
FROM ${RAVEL_IMAGE} AS ravel
FROM debian:12-slim
COPY --from=ravel /usr/local/bin/ravel-cli /usr/local/bin/ravel-cli
USER 65532:65532

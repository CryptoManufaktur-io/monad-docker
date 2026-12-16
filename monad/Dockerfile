# Monad full node image: runs every Monad process (bft, execution, rpc) plus the
# one-shot host/prepare helpers. Based on the official bare-metal install guide:
# https://docs.monad.xyz/node-ops/full-node-installation
FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
# Exact package version from the Category Labs APT repository (pin it, no "latest").
ARG MONAD_VERSION=0.17.1
# From 0.17.0 monad-rpc ships in the separate monad-services package, versioned on its own (0.17.1 pairs with 0.1.1).
# Leave empty for 0.16.x images.
ARG MONAD_SERVICES_VERSION=0.1.1

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg \
      util-linux nvme-cli fio \
      aria2 zstd tar xz-utils jq rsync \
      procps iproute2 tzdata \
    && rm -rf /var/lib/apt/lists/*

RUN install -d -m 0755 /etc/apt/keyrings \
    && curl -fsSL https://bucket.monadinfra.com/config/category-labs-apt-key.asc \
       | gpg --dearmor --yes -o /etc/apt/keyrings/category-labs.gpg \
    && printf 'Types: deb\nURIs: https://pkg.category.xyz/\nSuites: noble\nComponents: main\nSigned-By: /etc/apt/keyrings/category-labs.gpg\n' \
       > /etc/apt/sources.list.d/category-labs.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends "monad=${MONAD_VERSION}" ${MONAD_SERVICES_VERSION:+"monad-services=${MONAD_SERVICES_VERSION}"} \
    && rm -rf /var/lib/apt/lists/*

# Same layout as the bare-metal install, so docs and scripts map 1:1.
# The uid is fixed so the data volume ownership is predictable.
RUN useradd -m -u 10001 -s /bin/bash monad \
    && install -d -o monad -g monad /home/monad/monad-bft/ledger \
         /home/monad/monad-bft/config/forkpoint /home/monad/monad-bft/config/validators

COPY entrypoint.sh /usr/local/sbin/monad-entrypoint
RUN chmod 0755 /usr/local/sbin/monad-entrypoint

WORKDIR /home/monad
ENTRYPOINT ["/usr/local/sbin/monad-entrypoint"]
CMD ["shell"]

# Amazon::Lambda::Runtime - base image
# Has Perl, Amazon::Lambda::Runtime and the modules that it needs. Your
# handler goes on top of it, with a Dockerfile of your own.
#
# Build: docker build -t perl-lambda-base - < Dockerfile
# Usage: FROM perl-lambda-base
#
# See "Building an Image" in the documentation of Amazon::Lambda::Runtime.

########################################################################
FROM debian:trixie-slim AS builder
########################################################################

# the oldest version to install
ARG ALR_VERSION="0"

# cpm looks here first, then on CPAN
ARG RESOLVER=""
ARG EXTRA_BUILD_PACKAGES=""

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        perl libssl3 libexpat1 zlib1g ca-certificates \
        gcc make libssl-dev libexpat-dev zlib1g-dev libperl-dev curl \
        ${EXTRA_BUILD_PACKAGES} && \
    curl -fsSL https://raw.githubusercontent.com/skaji/cpm/main/cpm | perl - install -g App::cpm && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /usr/src/app
RUN mkdir -p /usr/src/app/local

RUN echo "requires 'Amazon::Lambda::Runtime', '${ALR_VERSION}';" > cpanfile

# Only downloads are cached. If installed modules were, the image would have
# old versions, and modules that it doesn't need. cpm runs a distribution's
# postamble only if it has --use-install-command.
RUN --mount=type=cache,target=/root/.perl-cpm/cache \
  cpm install --show-build-log-on-failure --use-install-command \
    -L /usr/src/app/local ${RESOLVER:+--resolver "${RESOLVER}"}

########################################################################
FROM debian:trixie-slim
########################################################################

ARG EXTRA_RUNTIME_PACKAGES=""

WORKDIR /usr/src/app

COPY --from=builder /usr/src/app/local /usr/src/app/local
COPY --from=builder /usr/src/app/local/bin/bootstrap  /usr/local/bin/bootstrap
COPY --from=builder /usr/src/app/local/bin/plambda.pl /usr/local/bin/plambda.pl

RUN apt-get update --fix-missing && \
    apt-get install -y --no-install-recommends \
       perl libssl3 libexpat1 zlib1g ca-certificates \
    ${EXTRA_RUNTIME_PACKAGES} && \
    apt-get autoremove -y && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/* /root/.cpanm /tmp/*.tar.gz

ENV PERL5LIB=/usr/src/app/local/lib/perl5

ENTRYPOINT ["/usr/local/bin/bootstrap"]

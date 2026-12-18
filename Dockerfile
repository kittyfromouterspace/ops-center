ARG ELIXIR_VERSION=1.18.3
ARG OTP_VERSION=27.2
ARG DEBIAN_VERSION=bookworm-20240130

FROM hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION} AS builder

WORKDIR /app

RUN apt-get update && apt-get install -y --no-install-recommends \
    git \
    curl \
    build-essential \
    python3 \
    python3-pip \
    python3-venv \
    ssh-client \
    openssh-client \
    && rm -rf /var/lib/apt/lists/*

RUN python3 -m venv /opt/ansible-venv
ENV PATH="/opt/ansible-venv/bin:$PATH"
RUN pip install --no-cache-dir ansible-core==2.16.3 ansible

RUN mix local.hex --force && mix local.rebar --force

ENV MIX_ENV=prod

COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV

RUN mkdir config
COPY config/config.exs config/${MIX_ENV}.exs config/runtime.exs config/
RUN mix deps.compile

COPY priv priv
COPY lib lib
COPY assets assets
RUN mix assets.deploy
RUN mix compile

COPY rel rel
RUN mix release

FROM debian:${DEBIAN_VERSION}-slim AS runner

RUN apt-get update && apt-get install -y --no-install-recommends \
    python3 \
    python3-pip \
    python3-venv \
    ssh-client \
    openssh-client \
    curl \
    ca-certificates \
    git \
    wget \
    gnupg \
    lsb-release \
    postgresql-client \
    bzip2 \
    gzip \
    xz-utils \
    zstd \
    && rm -rf /var/lib/apt/lists/*

RUN ARCH=$(dpkg --print-architecture) && \
    wget -q https://www.tarsnap.com/download/tarsnap-debian-${ARCH}.deb && \
    dpkg -i tarsnap-debian-${ARCH}.deb || apt-get install -fy && \
    rm tarsnap-debian-${ARCH}.deb

RUN python3 -m venv /opt/ansible-venv
ENV PATH="/opt/ansible-venv/bin:$PATH"
RUN pip install --no-cache-dir ansible-core==2.16.3 ansible

WORKDIR /app

RUN groupadd -r ops && useradd -r -g ops ops

RUN mkdir -p /app/infrastructure /app/secrets /tmp/backups /tmp/tarsnap-cache /home/ops/.ssh && \
    chown -R ops:ops /app /tmp/backups /tmp/tarsnap-cache /home/ops && \
    chmod 700 /home/ops/.ssh

COPY --from=builder --chown=ops:ops /app/_build/prod/rel/ops_center ./
COPY --chown=ops:ops infrastructure/ /app/infrastructure/

RUN mkdir -p /app/infrastructure/.ssh && \
    chown -R ops:ops /app/infrastructure

USER ops

ENV HOME=/home/ops
ENV MIX_ENV=prod
ENV ANSIBLE_HOST_KEY_CHECKING=False
ENV ANSIBLE_STDOUT_CALLBACK=yaml

EXPOSE 4000

COPY --chmod=0755 docker/entrypoint.sh /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
CMD ["start"]

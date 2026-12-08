FROM ubuntu:24.04@sha256:78d4744ead1f5b19b04d0df558ab182a5300903900755e515b2ca4d10eb2044d

ENV DEBIAN_FRONTEND=noninteractive \
    POWERSHELL_TELEMETRY_OPTOUT=1 \
    AZURE_CORE_COLLECT_TELEMETRY=no \
    PATH=/opt/azure-cli/bin:/opt/powershell/7:$PATH \
    HOME=/home/worker \
    AZURE_CONFIG_DIR=/home/worker/.azure

COPY containers/group-usage/requirements.txt /tmp/requirements.txt
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl python3-venv tzdata libicu74 libssl3t64 libgssapi-krb5-2 \
    && curl --fail --location --silent --show-error https://github.com/PowerShell/PowerShell/releases/download/v7.6.8/powershell-7.6.8-linux-x64.tar.gz --output /tmp/powershell.tar.gz \
    && echo '59112e38ad83350e4f6dc0195953c66b5926792f300ca2e7691b8242e7a16e7f  /tmp/powershell.tar.gz' | sha256sum --check \
    && mkdir -p /opt/powershell/7 \
    && tar -xzf /tmp/powershell.tar.gz -C /opt/powershell/7 \
    && chmod +x /opt/powershell/7/pwsh \
    && python3 -m venv /opt/azure-cli \
    && /opt/azure-cli/bin/pip install --no-cache-dir --requirement /tmp/requirements.txt \
    && pwsh -NoLogo -NoProfile -NonInteractive -Command 'if ($PSVersionTable.PSVersion.ToString() -ne "7.6.8") { throw "Unexpected runtime" }' \
    && az version --only-show-errors \
    && useradd --create-home --uid 10001 --shell /usr/sbin/nologin worker \
    && apt-get clean \
    && rm /tmp/powershell.tar.gz /tmp/requirements.txt

WORKDIR /opt/worker
COPY scripts/manual-policy-rollout-helpers.ps1 scripts/apim-tier-consistency.ps1 scripts/apim-group-usage.ps1 scripts/apim-group-notifications.ps1 scripts/apim-group-notification-job.ps1 scripts/run-apim-group-notification-job.ps1 ./scripts/
COPY monitoring/kql/monthly-group-token-usage.kql ./monitoring/kql/
COPY monitoring/schemas/group-notification-config.schema.json monitoring/schemas/group-notification-summary.schema.json monitoring/schemas/group-notification-mail.schema.json monitoring/schemas/group-notification-job.schema.json ./monitoring/schemas/
USER 10001:10001
ENTRYPOINT ["pwsh", "-NoLogo", "-NoProfile", "-NonInteractive", "-File", "/opt/worker/scripts/run-apim-group-notification-job.ps1"]

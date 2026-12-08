FROM codercom/code-server:latest

USER root

# Install system packages + AWS CLI
# Note: Base image is Debian Bookworm with Python 3.11. EFS packages are compiled
# for Python 3.10. We copy Python 3.10 binaries from official image.
RUN apt-get update && apt-get install -y \
    git \
    curl \
    unzip \
    nginx \
    rsync \
    openssh-server \
    procps \
    && rm -rf /var/lib/apt/lists/*

# SSH access goes through the SSH gateway only (see start.sh "SSH ACCESS").
# Host keys are created per container at start, so no two sandboxes share them.
RUN rm -f /etc/ssh/ssh_host_* \
    && rm -f /etc/ssh/sshd_config.d/* \
    && mkdir -p /run/sshd

# Copy Python 3.10 from official image
COPY --from=python:3.10-slim-bookworm /usr/local/bin/python3.10 /usr/local/bin/python3.10
COPY --from=python:3.10-slim-bookworm /usr/local/lib/python3.10 /usr/local/lib/python3.10
COPY --from=python:3.10-slim-bookworm /usr/local/lib/libpython3.10.so.1.0 /usr/local/lib/
# The EFS venv (pyvenv.cfg home = /usr/bin) links to /usr/bin/python3; point it here.
RUN ldconfig && ln -sf /usr/local/bin/python3.10 /usr/local/bin/python3 \
    && ln -sf /usr/local/bin/python3.10 /usr/bin/python3

# Install AWS CLI v2
RUN curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o /tmp/awscliv2.zip && \
    unzip -q /tmp/awscliv2.zip -d /tmp && \
    /tmp/aws/install && \
    rm -rf /tmp/awscliv2.zip /tmp/aws

# Create workspace (USER FILES ONLY)
RUN mkdir -p /workspace && \
    chown -R coder:coder /workspace && \
    chmod 700 /workspace

# Create app directory (execute only for coder - can run scripts but not list/read)
RUN mkdir -p /app && \
    chown -R root:root /app && \
    chmod 711 /app

# Fix coder home permissions
RUN mkdir -p /home/coder/.config/code-server/User && \
    mkdir -p /home/coder/.local/share/code-server/User && \
    chown -R coder:coder /home/coder

# Disable trust & telemetry + configure Python interpreter + restrict file access
RUN echo '{ \
  "security.workspace.trust.enabled": false, \
  "security.workspace.trust.startupPrompt": "never", \
  "security.workspace.trust.banner": "never", \
  "workbench.startupEditor": "none", \
  "workbench.colorTheme": "Default Dark Modern", \
  "telemetry.telemetryLevel": "off", \
  "update.mode": "none", \
  "extensions.autoUpdate": false, \
  "extensions.autoInstallRecommendations": false, \
  "files.autoSave": "afterDelay", \
  "files.autoSaveDelay": 1000, \
  "github.copilot.enable": { "*": false }, \
  "github.copilot.inlineSuggest.enable": false, \
  "github.copilot.editor.enableAutoCompletions": false, \
  "python.defaultInterpreterPath": "/efs/auto/dev_ops/python/release_20231208.1.0.0/bin/python3.10", \
  "python.pythonPath": "/efs/auto/dev_ops/python/release_20231208.1.0.0/bin/python3.10", \
  "python.envFile": "${workspaceFolder}/.env", \
  "files.exclude": { \
    "/app/**": true, \
    "/etc/**": true, \
    "/root/**": true, \
    "/var/**": true, \
    "/usr/**": true, \
    "/opt/**": true, \
    "/bin/**": true, \
    "/sbin/**": true, \
    "/lib/**": true, \
    "/lib64/**": true, \
    "/sys/**": true, \
    "/proc/**": true, \
    "/run/**": true, \
    "/boot/**": true, \
    "/dev/**": true, \
    "/tmp/**": true, \
    "/mnt/**": true, \
    "/media/**": true, \
    "/srv/**": true \
  }, \
  "terminal.integrated.cwd": "/workspace", \
  "terminal.integrated.allowWorkspaceConfiguration": false \
}' > /home/coder/.config/code-server/User/settings.json && \
cp /home/coder/.config/code-server/User/settings.json /home/coder/.local/share/code-server/User/settings.json && \
chown -R coder:coder /home/coder/.config && \
chown -R coder:coder /home/coder/.local

# Install Python extension in code-server so Run appears for Python files
USER coder
RUN code-server --install-extension ms-python.python && \
    code-server --uninstall-extension GitHub.copilot || true && \
    code-server --uninstall-extension GitHub.copilot-chat || true && \
    code-server --uninstall-extension github.copilot || true && \
    code-server --uninstall-extension github.copilot-chat || true
USER root

# Bundled .vsix extensions; start.sh installs every file here on each session start
COPY folder-zip-download-0.0.1.vsix /opt/sandbox-extensions/folder-zip-download-0.0.1.vsix
# Jupyter from Open VSX (universal build, includes linux-x64 binaries). It is installed at
# session start, not here: the S3 restore replaces extensions.json, which would hide a
# build-time install. The 10- prefix installs the pack members before Jupyter itself,
# so the startup install needs no network.
RUN set -e; cd /opt/sandbox-extensions; \
    for spec in \
      "10-keymap jupyter-keymap 1.1.2" \
      "10-renderers jupyter-renderers 1.3.0" \
      "10-cell-tags vscode-jupyter-cell-tags 0.1.9" \
      "10-slideshow vscode-jupyter-slideshow 0.1.6" \
      "20-jupyter jupyter 2025.9.1"; do \
      set -- $spec; \
      curl -fsSL --retry 3 -o "$1-ms-toolsai.$2-$3.vsix" \
        "https://open-vsx.org/api/ms-toolsai/$2/$3/file/ms-toolsai.$2-$3.vsix"; \
    done
RUN chown -R root:root /opt/sandbox-extensions && \
    chmod 755 /opt/sandbox-extensions && \
    chmod 644 /opt/sandbox-extensions/*.vsix

# Copy internal archive API to app folder (root-only read, not readable by coder)
COPY internal_api.py /app/internal_api.py
RUN chown root:root /app/internal_api.py && \
    chmod 600 /app/internal_api.py

# Copy setup script to app folder (root-only read, not readable by coder)
COPY setup.sh /app/setup.sh
RUN chown root:root /app/setup.sh && \
    chmod 600 /app/setup.sh

# Copy startup script to app folder (executable by all, but runs as root via entrypoint)
COPY start.sh /app/start.sh
RUN chown root:root /app/start.sh && \
    chmod 755 /app/start.sh

# Configure nginx as the public entrypoint on 8080
RUN rm -f /etc/nginx/sites-enabled/default
COPY nginx.conf /etc/nginx/conf.d/default.conf
RUN chown root:root /etc/nginx/conf.d/default.conf && \
    chmod 644 /etc/nginx/conf.d/default.conf

# Claude keeps memory, history, settings, and login here. /home/coder is wiped
# on restart; /workspace is restored from S3. Must be set before Claude starts.
ENV CLAUDE_CONFIG_DIR=/workspace/.claude
RUN printf '\nCLAUDE_CONFIG_DIR=/workspace/.claude\n' >> /etc/environment \
    && printf 'export CLAUDE_CONFIG_DIR=/workspace/.claude\n' > /etc/profile.d/claude-config.sh \
    && chmod 644 /etc/profile.d/claude-config.sh \
    && grep -q 'CLAUDE_CONFIG_DIR=' /etc/bash.bashrc \
    || printf '\nexport CLAUDE_CONFIG_DIR=/workspace/.claude\n' >> /etc/bash.bashrc

# Run entrypoint as root (start.sh will drop to coder for code-server)
USER root
WORKDIR /workspace

EXPOSE 8080
EXPOSE 8081
EXPOSE 8001
EXPOSE 22

ENTRYPOINT ["/app/start.sh"]
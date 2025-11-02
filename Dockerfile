# Name of container image
ENV CONTAINER_NAME=ncr.io/nvidia/pytorch:25.06-py3

FROM localhost/${CONTAINER_NAME}

# Colored prompt: default name, green path, yellow #
ENV PS1='${CONTAINER_NAME:-\h}:\[\033[1;32m\]\w\[\033[0;33m\]#\[\033[0m\] '

# Set prompt in bashrc
RUN echo "export PS1=\"\${CONTAINER_NAME:-\\h}:\[\033[1;32m\]\\w\[\033[0;33m\]#\[\033[0m\] \"" \
    | tee -a /etc/bash.bashrc /root/.bashrc

# Set tab title with expanded variable at runtime
RUN echo "echo -ne \"\033]0;container:\${CONTAINER_NAME}\007\"" \
    >> /etc/bash.bashrc


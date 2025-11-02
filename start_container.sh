#!/bin/bash
# ====== Parse arguments ======
while [[ "$#" -gt 0 ]]; do
    case $1 in
        --image) IMAGE_NAME="$2"; shift ;;
        --name) CONTAINER_NAME="$2"; shift ;;
        *) echo "Unknown parameter: $1"; exit 1 ;;
    esac
    shift
done

# ====== Prompt if missing ======
if [ -z "$IMAGE_NAME" ]; then
    read -p "Enter Docker image name: " IMAGE_NAME
fi
if [ -z "$CONTAINER_NAME" ]; then
    read -p "Enter container name: " CONTAINER_NAME
fi

# ====== Run container ======
MOUNT_DIR="$(pwd)"

docker run -it \
  --gpus all --ipc=host --network host --ulimit memlock=-1 -it --ulimit stack=67108864 --entrypoint /bin/sh \
  --name "$CONTAINER_NAME" \
  -v "$MOUNT_DIR":/workspace \
  -e CONTAINER_NAME="$CONTAINER_NAME" \
  "$IMAGE_NAME" \
   -c "
    # Inject prompt customization
    echo 'export PS1=\"\${CONTAINER_NAME:-\\h}:\[\033[1;32m\]\\w\[\033[0;33m\]#\[\033[0m\] \"' >> /root/.bashrc
    # Inject tab title customization
    echo 'echo -ne \"\033]0;container:\${CONTAINER_NAME}\007\"' >> /root/.bashrc
    exec bash
  "

# ====== Cleanup ======
unset IMAGE_NAME CONTAINER_NAME MOUNT_DIR


#!/bin/bash
LIST=(
  "/home/michael/.vimrc"
  "/home/michael/.tmux.conf"
)
REMOTE="michael@mk-spark2:/home/michael/"

for file in "${LIST[@]}"; do
  echo "Copying $file to $REMOTE..."
  scp "$file" "$REMOTE" || { echo "Failed to copy $file"; exit 1; }
done

echo "All files copied successfully!"

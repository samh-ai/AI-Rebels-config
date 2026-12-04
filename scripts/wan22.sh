#!/bin/bash
set -euo pipefail

LOG_FILE="/workspace/wan22-background.log"

(
  set -euo pipefail

  COMFY_ROOT="/workspace/runpod-slim/ComfyUI"
  CUSTOM_NODES_DIR="$COMFY_ROOT/custom_nodes"
  VIDEOHELPER_NODE_DIR="$CUSTOM_NODES_DIR/ComfyUI-VideoHelperSuite"
  RGTHREE_NODE_DIR="$CUSTOM_NODES_DIR/rgthree-comfy"
  DIFFUSION_MODELS_DIR="$COMFY_ROOT/models/diffusion_models"
  LORAS_DIR="$COMFY_ROOT/models/loras"
  TEXT_ENCODERS_DIR="$COMFY_ROOT/models/text_encoders"
  VAE_DIR="$COMFY_ROOT/models/vae"
  CLIP_VISION_DIR="$COMFY_ROOT/models/clip_vision"
  TMP_DIR="/workspace/hf-downloads"
  HEALTH_URL="http://127.0.0.1:8188"

  source <(curl -fsSL "https://raw.githubusercontent.com/samh-ai/AI-Rebels-config/main/registry.sh")

  export HF_HUB_ENABLE_HF_TRANSFER=1
  export HF_XET_HIGH_PERFORMANCE=1
  export HF_HUB_DOWNLOAD_TIMEOUT=60

  # Dec 2026: HF's Xet path (what `hf download` uses) dropped to ~20 MB/s per file,
  # while plain HTTPS on the same resolve URL with parallel connections measured
  # 261 MB/s from the same pod. So model files come down via aria2c, 8 connections
  # per file, 3 attempts each. Falls back to `hf download` only if aria2c is missing.
  ARIA2_OPTS=(-x 8 -s 8 -k 16M -c --file-allocation=none --auto-file-renaming=false
    --allow-overwrite=true --connect-timeout=30 --timeout=60 --max-tries=5 --retry-wait=3
    --summary-interval=0 --console-log-level=warn --download-result=hide --show-console-readout=false)

  download_hf_file() {
    local url="$1"
    local dest_dir="$2"
    local repo repo_path filename dl_tmp attempt start
    repo="$(echo "$url" | sed -E 's#https://huggingface.co/([^/]+/[^/]+)/.*#\1#')"
    repo_path="$(echo "$url" | sed -E 's#https://huggingface.co/[^/]+/[^/]+/resolve/[^/]+/##')"
    filename="$(basename "$url")"
    dl_tmp="$TMP_DIR/$filename"
    mkdir -p "$dest_dir" "$dl_tmp"
    for attempt in 1 2 3; do
      start=$SECONDS
      if command -v aria2c >/dev/null 2>&1; then
        echo "Downloading: $url (attempt $attempt/3, via aria2c)"
        # Spaces in filenames must be encoded for aria2c. -c resumes a partial file on retry.
        if timeout --kill-after=30 600 aria2c "${ARIA2_OPTS[@]}" -d "$dl_tmp" -o "$filename" "${url// /%20}"; then
          mv -f "$dl_tmp/$filename" "$dest_dir/$filename"
          echo "Finished: $filename in $((SECONDS - start))s (attempt $attempt/3)."
          return 0
        fi
      else
        echo "Downloading: $url (attempt $attempt/3, via hf)"
        # All models are public: ignore any HF token so a dead or throttled one can't break downloads.
        if timeout --kill-after=30 600 env -u HF_TOKEN -u HUGGING_FACE_HUB_TOKEN HF_HUB_DISABLE_IMPLICIT_TOKEN=1 hf download "$repo" "$repo_path" --local-dir "$dl_tmp"; then
          mv -f "$dl_tmp/$repo_path" "$dest_dir/$filename"
          echo "Finished: $filename in $((SECONDS - start))s (attempt $attempt/3)."
          return 0
        fi
      fi
      echo "Download of $filename FAILED after $((SECONDS - start))s (attempt $attempt/3)."
    done
    echo "DOWNLOAD FAILED: $filename after 3 attempts."
    return 1
  }

  echo "-------------------------------------------------------"
  echo "BACKGROUND WATCHER STARTED: WAN 2.2 CONFIG"
  echo "-------------------------------------------------------"

  echo "Waiting for ComfyUI root to exist..."
  for i in $(seq 1 300); do
    if [ -d "$COMFY_ROOT" ]; then break; fi
    sleep 2
  done

  if [ ! -d "$COMFY_ROOT" ]; then
    echo "Timed out waiting for ComfyUI root: $COMFY_ROOT"
    exit 1
  fi

  echo "Waiting for ComfyUI server on 8188..."
  for i in $(seq 1 600); do
    if curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then break; fi
    sleep 2
  done

  if ! curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then
    echo "Timed out waiting for ComfyUI server: $HEALTH_URL"
    exit 1
  fi

  echo "ComfyUI is live. Installing custom node and downloading models..."

  if ! command -v hf >/dev/null 2>&1; then
    pip install -U "huggingface_hub[hf_transfer]"
  fi

  # aria2c is not in the image yet. Install it; if apt fails, downloads fall back to hf.
  if ! command -v aria2c >/dev/null 2>&1; then
    echo "Installing aria2c for fast parallel model downloads..."
    if (apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq aria2) >/dev/null 2>&1; then
      echo "aria2c installed."
    else
      echo "aria2c install FAILED, falling back to hf download (slower)."
    fi
  fi

  # Install custom node
  if [ ! -d "$VIDEOHELPER_NODE_DIR" ]; then
    echo "Cloning ComfyUI-VideoHelperSuite..."
    git clone "${CUSTOM_NODES[videohelper]}" "$VIDEOHELPER_NODE_DIR"
  else
    echo "Custom node already present, skipping clone."
  fi

  if [ -f "$VIDEOHELPER_NODE_DIR/requirements.txt" ]; then
    echo "Installing requirements..."
    pip install -q -r "$VIDEOHELPER_NODE_DIR/requirements.txt"
  fi

  # Install rgthree-comfy
  if [ ! -d "$RGTHREE_NODE_DIR" ]; then
    echo "Cloning rgthree-comfy..."
    git clone --branch "${CUSTOM_NODE_BRANCH[rgthree]}" "${CUSTOM_NODES[rgthree]}" "$RGTHREE_NODE_DIR"
  else
    # Move an existing copy off rgthree-comfy's stale default branch (dev, frozen at 2023,
    # breaks on current ComfyUI) onto the branch pinned in the registry.
    echo "rgthree already present, switching to ${CUSTOM_NODE_BRANCH[rgthree]}."
    git -C "$RGTHREE_NODE_DIR" fetch --quiet origin "${CUSTOM_NODE_BRANCH[rgthree]}" \
      && git -C "$RGTHREE_NODE_DIR" checkout --quiet -B "${CUSTOM_NODE_BRANCH[rgthree]}" "origin/${CUSTOM_NODE_BRANCH[rgthree]}" \
      || echo "WARNING: could not update rgthree, keeping the existing copy."
  fi

  if [ -f "$RGTHREE_NODE_DIR/requirements.txt" ]; then
    echo "Installing rgthree requirements..."
    pip install -q -r "$RGTHREE_NODE_DIR/requirements.txt"
  fi

  # Download models (parallel)
  rm -rf "$TMP_DIR"
  mkdir -p "$TMP_DIR"

  download_hf_file "${HF_MODELS[wan2.2_i2v_low_noise_14B_fp8_scaled.safetensors]}" "$DIFFUSION_MODELS_DIR" &
  download_hf_file "${HF_MODELS[wan2.2_i2v_high_noise_14B_fp8_scaled.safetensors]}" "$DIFFUSION_MODELS_DIR" &
  download_hf_file "${HF_MODELS[Wan22_I2V_VBVR_HIGH_rank_64_fp16.safetensors]}" "$LORAS_DIR" &
  download_hf_file "${HF_MODELS[wan2.2_i2v_A14b_high_noise_lora_rank64_lightx2v_4step_1022.safetensors]}" "$LORAS_DIR" &
  download_hf_file "${HF_MODELS[wan2.2_i2v_A14b_low_noise_lora_rank64_lightx2v_4step_1022.safetensors]}" "$LORAS_DIR" &
  download_hf_file "${HF_MODELS[wan2.2_i2v_high_ulitmate_pussy_asshole.safetensors]}" "$LORAS_DIR" &
  download_hf_file "${HF_MODELS[wan2.2_i2v_low_ulitmate_pussy_asshole.safetensors]}" "$LORAS_DIR" &
  download_hf_file "${HF_MODELS[umt5_xxl_fp8_e4m3fn_scaled.safetensors]}" "$TEXT_ENCODERS_DIR" &
  download_hf_file "${HF_MODELS[wan_2.1_vae.safetensors]}" "$VAE_DIR" &
  wait

  rm -rf "$TMP_DIR"

  echo "Downloads complete. Restarting ComfyUI to load node..."
  pkill -f "python main.py" || true
  sleep 3
  cd /workspace/runpod-slim/ComfyUI && .venv-cu128/bin/python main.py --listen 0.0.0.0 --port 8188 >> /proc/1/fd/1 2>> /proc/1/fd/2 &

  echo "Waiting for ComfyUI to come back online..."
  for i in $(seq 1 300); do
    if curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then break; fi
    sleep 2
  done

  if ! curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then
    echo "Timed out waiting for ComfyUI to restart."
    exit 1
  fi

  echo "-------------------------------------------------------"
  echo "DOWNLOAD COMPLETE - WAN 2.2 INSTALLED"
  echo "-------------------------------------------------------"

) >> /proc/1/fd/1 2>> /proc/1/fd/2 &

echo "wan22.sh: background watcher started, main boot can continue"
echo "wan22.sh: tail -f $LOG_FILE"
exit 0

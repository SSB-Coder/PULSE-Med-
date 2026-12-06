#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

python_bin="${PULSE_PYTHON:-}"
if [[ -z "$python_bin" ]]; then
    python_bin=.venv/bin/python
    if [[ -x .venv/pulse-runtime/bin/python ]]; then
        python_bin=.venv/pulse-runtime/bin/python
    fi
fi
model_dir="${MEDGEMMA_DIR:-$HOME/Models/MedGemma2}"
model="$model_dir/medgemma-2-E4B-it-Q4_K_M.gguf"
projector="$model_dir/mmproj-medgemma-2-E4B-it-Q8_0.gguf"
app_port="${PULSE_PORT:-7860}"
model_port="${LLAMA_PORT:-8081}"
app_url="http://127.0.0.1:$app_port"
model_url="http://127.0.0.1:$model_port"

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

[[ -x "$python_bin" ]] || die "Set up the Python environment in README.md or set PULSE_PYTHON."
[[ -r "$model" && -r "$projector" ]] || die "Place the E4B Q4 model and Q8 projector in $model_dir."
command -v curl >/dev/null || die "Install curl to check startup."

llama_server="${LLAMA_SERVER:-}"
if [[ -z "$llama_server" ]]; then
    for candidate in .venv/llama.cpp/*/llama-server; do
        if [[ -x "$candidate" ]]; then
            llama_server="$candidate"
            break
        fi
    done
    if [[ -z "$llama_server" ]]; then
        llama_server="$(command -v llama-server || true)"
    fi
fi
[[ -x "$llama_server" ]] || die "Install a recent llama.cpp release or set LLAMA_SERVER to its executable."

"$python_bin" - "$app_port" "$model_port" <<'PY'
import socket
import sys

app_port, model_port = map(int, sys.argv[1:])
if app_port == model_port or not all(1024 <= port <= 65535 for port in (app_port, model_port)):
    raise SystemExit("Use two distinct ports between 1024 and 65535.")
for port in (app_port, model_port):
    with socket.socket() as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("127.0.0.1", port))
        except OSError:
            raise SystemExit(f"Port {port} is unavailable. Set PULSE_PORT or LLAMA_PORT to a free port.") from None
PY

device="${LLAMA_DEVICE:-}"
if [[ -z "$device" ]]; then
    # Prefer the discrete NVIDIA GPU when the runtime also detects an integrated GPU.
    device="$("$llama_server" --list-devices 2>/dev/null | awk '/^[[:space:]]*[^:]+: NVIDIA/ && !seen {sub(/:$/, "", $1); print $1; seen=1}' || true)"
fi
device_args=()
if [[ -n "$device" ]]; then
    device_args=(--device "$device")
fi

model_pid=
app_pid=
cleanup() {
    for pid in "$app_pid" "$model_pid"; do
        if [[ -n "$pid" ]]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

wait_until_ready() {
    local label="$1" pid="$2" health_url="$3" seconds="$4"
    for ((attempt = 0; attempt < seconds; attempt++)); do
        kill -0 "$pid" 2>/dev/null || die "$label exited. See the log above."
        if curl --noproxy '*' --max-time 1 --silent --fail "$health_url" >/dev/null; then
            return
        fi
        sleep 1
    done
    die "$label did not become ready. See the log above."
}

printf 'Starting MedGemma 2 E4B Q4 at %s\n' "$model_url"
model_key="${PULSE_LLAMA_KEY:-$("$python_bin" -c 'import secrets; print(secrets.token_urlsafe(32))')}"
LLAMA_API_KEY="$model_key" "$llama_server" --host 127.0.0.1 --port "$model_port" --model "$model" \
    --mmproj "$projector" --no-mmproj-offload --alias medgemma-2-e4b \
    --ctx-size "${LLAMA_CONTEXT:-4096}" --parallel 1 --threads "${LLAMA_THREADS:-6}" \
    --n-gpu-layers "${LLAMA_GPU_LAYERS:-auto}" "${device_args[@]}" --reasoning off --no-ui &
model_pid=$!
wait_until_ready MedGemma "$model_pid" "$model_url/health" 150

PULSE_LLAMA_URL="$model_url" PULSE_LLAMA_KEY="$model_key" AI_MODEL=medgemma-2-e4b \
    "$python_bin" -m uvicorn main:app --host 127.0.0.1 --port "$app_port" &
app_pid=$!
wait_until_ready PULSE "$app_pid" "$app_url/health" 30

printf '\nPULSE is ready at %s/\nPress Ctrl+C to stop PULSE and MedGemma.\n' "$app_url"
if [[ "${PULSE_OPEN_BROWSER:-1}" == "1" ]] && command -v xdg-open >/dev/null; then
    xdg-open "$app_url/" >/dev/null 2>&1 &
fi
wait -n "$model_pid" "$app_pid"

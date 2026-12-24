#!/bin/bash
# vllm-health - runs INSIDE CT 101. host-update reads it: `requests` and `busy` decide whether the
# box is quiet (nobody is using the model, no test is running), `health` is the postboot check
# (`http=200` must be in its output or a trial kernel is not confirmed). The API key is read in
# this process - from the LLM stack's own env file, or from the config mounted into the serving
# container - and never printed.
#   vllm-health.sh                  health: HTTP code of /v1/models, the container, the KV pool
#   vllm-health.sh requests <min>   one number: model requests in the access log of the last <min> minutes
#   vllm-health.sh busy             exit 0 when a benchmark/test is running in this CT
#
# The stack since 2026-12-20: container mistral5-nano (NemoChonk), the key in /root/.nemochonk_env
# as NEMOCHONK_API_KEY. Before it: qwen-intel, the key in the file mounted as /opt/stack.yml (still
# read when such a mount exists). LLM_CONTAINER / LLM_ENV_FILE / LLM_PORT follow the stack.
PORT=${LLM_PORT:-8080}
C=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -m1 -x "${LLM_CONTAINER:-mistral5-nano}")
[ -n "$C" ] || C=$(docker ps --filter publish="$PORT" -q 2>/dev/null | head -1)
key_of() {     # the key of the stack: its env file, else the config mounted into the serving container
    local k cfg
    k=$(grep -m1 -E '^(export[[:space:]]+)?NEMOCHONK_API_KEY=' "${LLM_ENV_FILE:-/root/.nemochonk_env}" 2>/dev/null \
        | sed -E 's/^[^=]+=[[:space:]]*//; s/["'"'"']//g' | tr -d '[:space:]')
    [ -z "$k" ] || { printf '%s' "$k"; return 0; }
    cfg=$(docker inspect "$C" --format '{{range .Mounts}}{{if eq .Destination "/opt/stack.yml"}}{{.Source}}{{end}}{{end}}' 2>/dev/null)
    grep -m1 -E '^api-key:' "$cfg" 2>/dev/null | sed -E 's/^[^:]+:[[:space:]]*//; s/["'"'"']//g' | tr -d '[:space:]'
}
case "${1:-health}" in
    requests)
        # methods and paths only are ever matched; nothing from the log is printed
        docker logs --since "${2:-15}m" "$C" 2>&1 | grep -c -E '"(POST|GET) /v1/((chat/)?completions|responses)' || true ;;
    busy)
        # a second running container is a lane or a test (the serving container is the only permanent one)
        [ "$(docker ps -q 2>/dev/null | wc -l)" -le 1 ] || exit 0
        pgrep -f 'ab_(run|batt|turns|recall|stress)|sd_bench|needle_|std_battery|bench_|prof_steps|upload_(probe|only)|post-deploy[0-9]*\.sh' >/dev/null 2>&1 ;;
    health)
        [ -n "$C" ] || echo "no serving container: neither ${LLM_CONTAINER:-mistral5-nano} nor a publisher of port $PORT"
        KEY=$(key_of)
        body=$(curl -s -m 10 -w '\n%{http_code}' -H "Authorization: Bearer $KEY" "http://127.0.0.1:$PORT/v1/models" 2>/dev/null) || body=""
        code=${body##*$'\n'}
        json=${body%$'\n'*}
        echo "vLLM /v1/models http=$code model=$(printf '%s' "$json" | sed -n 's/.*"id":[[:space:]]*"\([^"]*\)".*/\1/p' | head -1 | cut -c1-60)"
        docker ps --format '{{.Names}} {{.Image}} {{.Status}}' 2>/dev/null | grep -m1 "^$C "
        docker logs "$C" 2>&1 | grep -E "GPU KV cache size|kv cache group|Application startup complete" | tail -3 | cut -c1-200
        exit 0 ;;
    *) echo "usage: vllm-health.sh [health|requests <min>|busy]" >&2; exit 2 ;;
esac

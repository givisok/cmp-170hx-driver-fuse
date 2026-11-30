#!/bin/bash
# vllm-health - runs INSIDE CT 101. The API key is read from the config that is mounted into the
# serving container (never printed).
#   vllm-health.sh                  health: HTTP code of /v1/models, container, PLE residency, KV pool
#   vllm-health.sh requests <min>   one number: model requests in the access log of the last <min> minutes
#   vllm-health.sh busy             exit 0 when benchmark/test processes are running in this CT
C=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -m1 -x qwen-intel)
[ -n "$C" ] || C=$(docker ps --filter publish=8080 -q 2>/dev/null | head -1)
CFG=$(docker inspect "$C" --format '{{range .Mounts}}{{if eq .Destination "/opt/stack.yml"}}{{.Source}}{{end}}{{end}}' 2>/dev/null)
case "${1:-health}" in
    requests)
        docker logs --since "${2:-15}m" "$C" 2>&1 | grep -c -E '"(POST|GET) /v1/(chat/)?completions' || true ;;
    busy)
        pgrep -f 'ab_(run|batt|turns|recall|stress)|sd_bench|needle_|std_battery|deep_|jump-trial|bench_' >/dev/null 2>&1 ;;
    health)
        KEY=$(grep -m1 -E '^api-key:' "$CFG" 2>/dev/null | sed -E "s/^[^:]+:[[:space:]]*//; s/[\"']//g" | tr -d '[:space:]')
        code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $KEY" http://127.0.0.1:8080/v1/models)
        echo "vLLM /v1/models http=$code"
        docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | grep -m1 "^$C "
        echo "ple-autowarm: $(systemctl is-active ple-autowarm) | tripwire timer: $(systemctl is-active tripwire-log.timer)"
        python3 /root/qwen38fn/tools/ple_resident.py 2>&1 | tail -1
        docker logs "$C" 2>&1 | grep -E "GPU KV cache size|kv cache group|Application startup complete" | tail -3 | cut -c1-200
        tail -1 /root/qwen38fn/runs/tripwire.log; tail -2 /root/qwen38fn/runs/ple-autowarm.log
        ;;
    *) echo "usage: vllm-health.sh [health|requests <min>|busy]" >&2; exit 2 ;;
esac

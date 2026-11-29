#!/bin/bash
# Inside CT 101: vLLM health without exposing the key. Prints HTTP code, model, container state.
CFG=/root/qwen38fn/configs/jump-1m-fp8-ssmbf16-mtp4-ngram.yml
KEY=$(grep -m1 -E '^api-key:' "$CFG" | sed -E "s/^[^:]+:[[:space:]]*//; s/[\"']//g" | tr -d '[:space:]')
code=$(curl -s -m 10 -o /tmp/h.json -w '%{http_code}' -H "Authorization: Bearer $KEY" http://127.0.0.1:8080/v1/models); rm -f /tmp/h.json
echo "vLLM /v1/models http=$code"
docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | grep qwen-intel
echo "ple-autowarm: $(systemctl is-active ple-autowarm) | tripwire timer: $(systemctl is-active tripwire-log.timer)"
python3 /root/qwen38fn/tools/ple_resident.py 2>&1 | tail -1
docker logs qwen-intel 2>&1 | grep -E "GPU KV cache size|Available KV cache memory|kv cache group|Starting vLLM API server|Application startup complete|Error|Traceback" | tail -6 | cut -c1-220
tail -1 /root/qwen38fn/runs/tripwire.log; tail -3 /root/qwen38fn/runs/ple-autowarm.log

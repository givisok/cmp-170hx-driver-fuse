import torch, ctypes, time
n = torch.cuda.device_count()
print("device_count:", n)
for i in range(n):
    p = torch.cuda.get_device_properties(i)
    print(f"  cuda[{i}] {p.name} SM={p.multi_processor_count} mem={p.total_memory/2**30:.1f}GiB")
try:
    rt = ctypes.CDLL("libcudart.so")
except OSError:
    rt = ctypes.CDLL("libcudart.so.13")

# enable all peer access
pairs = []
for i in range(n):
    for j in range(n):
        if i != j and torch.cuda.can_device_access_peer(i, j):
            torch.cuda.set_device(i)
            rc = rt.cudaDeviceEnablePeerAccess(j, 0)
            pairs.append((i, j))
            print(f"enablePeer {i}->{j} rc={rc}")
torch.cuda.synchronize()
if not pairs:
    print("RESULT: NO_PEER_ACCESS"); raise SystemExit(0)

N = 1 << 26  # 256 MiB of int32
iters = 30
print(f"\n=== P2P bandwidth, {N*4/2**20:.0f} MiB copies x{iters} ===")
results = []
for (i, j) in pairs:
    src = torch.arange(N, dtype=torch.int32, device=f"cuda:{i}")
    dst = torch.full((N,), -12345, dtype=torch.int32, device=f"cuda:{j}")
    torch.cuda.synchronize()
    for _ in range(5):
        dst.copy_(src)
    torch.cuda.synchronize(j)
    t0 = time.time()
    for _ in range(iters):
        dst.copy_(src)
    torch.cuda.synchronize(j)
    dt = (time.time() - t0) / iters
    match = torch.equal(dst.cpu(), src.cpu())
    gbps = (N * 4) / dt / 1e9
    results.append((i, j, match, gbps))
    print(f"peer {i}->{j}: {'MATCH' if match else 'MISMATCH'} {gbps:.2f} GB/s")
    del src, dst
    torch.cuda.empty_cache()

ok = all(m for _, _, m, _ in results)
avg = sum(g for _, _, _, g in results) / len(results)
print(f"\nRESULT: {'P2P_OK' if ok else 'P2P_CORRUPT'}  avg {avg:.2f} GB/s over {len(results)} pairs")
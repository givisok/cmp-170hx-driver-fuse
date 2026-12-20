import torch, ctypes, time, sys
n = torch.cuda.device_count()
print("device_count:", n)
for i in range(n):
    p = torch.cuda.get_device_properties(i)
    print(f"  cuda[{i}] {p.name} SM={p.multi_processor_count} mem={p.total_memory/2**30:.1f}GiB")

ok = []
for i in range(n):
    for j in range(n):
        if i == j:
            continue
        try:
            a = torch.cuda.can_device_access_peer(i, j)
        except Exception as e:
            a = f"ERR {e}"
        print(f"canAccessPeer {i}->{j}: {a}")
        if a is True:
            ok.append((i, j))
if not ok:
    print("RESULT: NO_PEER_ACCESS (caps still unsupported)")
    sys.exit(0)

# Enable peer access through cudart and check the return code (0 = really enabled).
try:
    rt = ctypes.CDLL("libcudart.so")
except OSError:
    rt = ctypes.CDLL("libcudart.so.13")
i, j = ok[0]
torch.cuda.set_device(i); e1 = rt.cudaDeviceEnablePeerAccess(j, 0)
torch.cuda.set_device(j); e2 = rt.cudaDeviceEnablePeerAccess(i, 0)
print(f"cudaDeviceEnablePeerAccess {i}->{j} rc={e1}, {j}->{i} rc={e2}")

# Alias-proof peer copy: seed the destination with a value absent from the source.
N = 1 << 22  # 16 MiB of int32
src = torch.arange(N, dtype=torch.int32, device=f"cuda:{i}")
dst = torch.full((N,), -12345, dtype=torch.int32, device=f"cuda:{j}")
torch.cuda.synchronize()
t0 = time.time()
for _ in range(20):
    dst.copy_(src)
torch.cuda.synchronize(j)
dt = (time.time() - t0) / 20
match = torch.equal(dst.cpu(), src.cpu())
gbps = (N * 4) / dt / 1e9
print(f"peer copy {i}->{j}: {'MATCH' if match else 'MISMATCH'} {gbps:.2f} GB/s")
print("RESULT:", "PEER_ACCESS_OK" if (match and e1 == 0 and e2 == 0) else "PEER_COPY_FAILED")
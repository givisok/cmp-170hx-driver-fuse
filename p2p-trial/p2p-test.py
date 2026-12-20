import torch, sys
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

# Alias-proof peer copy on the first accessible pair: seed the destination with a
# value absent from the source, so a silent local alias cannot fake a match.
i, j = ok[0]
N = 1 << 20  # 4 MiB of int32
src = torch.arange(N, dtype=torch.int32, device=f"cuda:{i}")
dst = torch.full((N,), -12345, dtype=torch.int32, device=f"cuda:{j}")
dst.copy_(src)
torch.cuda.synchronize(j)
match = torch.equal(dst.cpu(), src.cpu())
print(f"peer copy {i}->{j}: {'MATCH' if match else 'MISMATCH'}")
print("RESULT:", "PEER_ACCESS_OK" if match else "PEER_COPY_FAILED")
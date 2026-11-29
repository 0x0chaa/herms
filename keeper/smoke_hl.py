"""Read-only check that the SDK can see trade.xyz markets and prices. No keys, no orders."""
from hyperliquid.info import Info
from hyperliquid.utils import constants

info = Info(constants.MAINNET_API_URL, skip_ws=True, perp_dexs=["", "xyz"])
meta, ctxs = info.post("/info", {"type": "metaAndAssetCtxs", "dex": "xyz"})
names = {u["name"]: c for u, c in zip(meta["universe"], ctxs)}
for sym in ["NVDA", "GOOGL", "SP500", "XYZ100", "MU", "SNDK"]:
    c = names.get(f"xyz:{sym}")
    print(f"xyz:{sym}", "MISSING" if c is None else c["markPx"])
print("HYPE", info.all_mids()["HYPE"])
missing = [s for s in ["NVDA", "GOOGL", "SP500", "XYZ100", "MU", "SNDK"] if f"xyz:{s}" not in names]
assert not missing, f"markets not found on xyz: {missing}"

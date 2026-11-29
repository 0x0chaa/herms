# Herms keeper

Settles `HermsVault` requests on Elysium against longs on Hyperliquid (trade.xyz markets, dex `xyz`).

- **Mint:** checks the price, opens a long for `HYPE in × HYPE price ÷ stock price`, then calls `fulfillMint` with exactly the filled size as tokens. If the price moved past the user's limit, or the order only partly fills, it unwinds and cancels so the user gets their HYPE back.
- **Redeem:** closes the long, pays `proceeds ÷ HYPE price` to the user through `fulfillRedeem`.
- After each settlement it reports the Hyperliquid position to `reportPosition`, which feeds `reserves()`.
- Requests older than 10 minutes are cancelled instead of traded.
- A journal file records every trade before settlement, so a crash never trades the same request twice. If the keeper stops while an order is in flight, it halts that request and logs it for a manual check.

## What you need before running it

| | |
|---|---|
| `KEEPER_KEY` | private key of the vault's `keeper` address. Holds HYPE on Elysium for gas and to pay redemptions. |
| `HL_ACCOUNT` | Hyperliquid account that holds the longs. Fund it with USDC margin on the `xyz` dex. |
| `HL_API_KEY` | an API (agent) wallet approved for `HL_ACCOUNT` on app.hyperliquid.xyz, so the main key never sits on the server. |
| `VAULT` | deployed `HermsVault` address. |
| `ELYSIUM_RPC` | defaults to the public RPC; use a private endpoint in production. |
| `HL_TESTNET=1` | trade on Hyperliquid testnet. |

Keep these in a `.env` on the server only. Never commit them.

## Run

```bash
cd keeper
pip install -r requirements.txt
export VAULT=0x... KEEPER_KEY=0x... HL_ACCOUNT=0x... HL_API_KEY=0x...
python keeper.py
```

## Money flow to manage by hand (for now)

1. Minted HYPE goes to the vault's `treasury`. Sell it for USDC and move it to `HL_ACCOUNT` as margin.
2. Keep enough HYPE in the keeper wallet on Elysium to pay redemptions.

## Tests

CI deploys the real vault on anvil and runs the keeper against a fake Hyperliquid (`tests/test_keeper.py`), then does a read-only check that the SDK sees the trade.xyz markets (`smoke_hl.py`).

"""Trading venue adapters. The keeper only talks to the `Venue` interface, so tests can swap in a fake."""
from __future__ import annotations

import math
from dataclasses import dataclass
from typing import Protocol


@dataclass
class Fill:
    size: float  # units of the underlying actually filled
    avg_px: float  # USD per unit


class Venue(Protocol):
    def mark_price(self, symbol: str) -> float: ...
    def hype_price(self) -> float: ...
    def size_step(self, symbol: str) -> float: ...
    def open_long(self, symbol: str, size: float) -> Fill: ...
    def close_long(self, symbol: str, size: float) -> Fill: ...
    def position(self, symbol: str) -> float: ...


def round_down(x: float, step: float) -> float:
    return math.floor(x / step + 1e-9) * step


class HyperliquidVenue:
    """Trades trade.xyz markets (HIP-3 dex `xyz`) through the official hyperliquid-python-sdk.

    `key` signs orders. It can be an API (agent) wallet approved for `account`, so the
    main account key never sits on the keeper server.
    """

    def __init__(self, key: str, account: str, dex: str = "xyz", testnet: bool = False,
                 slippage: float = 0.01, leverage: int = 1, native: str = "HYPE"):
        from eth_account import Account
        from hyperliquid.exchange import Exchange
        from hyperliquid.info import Info
        from hyperliquid.utils import constants

        base = constants.TESTNET_API_URL if testnet else constants.MAINNET_API_URL
        self.dex = dex
        self.account = account
        self.slippage = slippage
        self.leverage = leverage
        self.native = native  # the chain's gas coin, priced from Hyperliquid mids (HYPE on Elysium, ETH on Robinhood Chain)
        self.info = Info(base, skip_ws=True, perp_dexs=["", dex])
        self.ex = Exchange(Account.from_key(key), base, account_address=account, perp_dexs=["", dex])
        self._leverage_set: set[str] = set()
        self._steps: dict[str, float] = {}

    def coin(self, symbol: str) -> str:
        return f"{self.dex}:{symbol}"

    def _ctxs(self) -> dict[str, dict]:
        meta, ctxs = self.info.post("/info", {"type": "metaAndAssetCtxs", "dex": self.dex})
        out = {}
        for u, c in zip(meta["universe"], ctxs):
            out[u["name"]] = {**c, "szDecimals": u["szDecimals"]}
        return out

    def mark_price(self, symbol: str) -> float:
        c = self._ctxs().get(self.coin(symbol))
        if not c or not float(c.get("markPx") or 0):
            raise RuntimeError(f"no market for {symbol}")
        return float(c["markPx"])

    def hype_price(self) -> float:
        return float(self.info.all_mids()[self.native])

    def size_step(self, symbol: str) -> float:
        if symbol not in self._steps:
            c = self._ctxs()[self.coin(symbol)]
            self._steps[symbol] = 10 ** -int(c["szDecimals"])
        return self._steps[symbol]

    def _ensure_leverage(self, symbol: str) -> None:
        if symbol in self._leverage_set:
            return
        res = self.ex.update_leverage(self.leverage, self.coin(symbol), is_cross=False)
        if res.get("status") != "ok":
            raise RuntimeError(f"update_leverage failed: {res}")
        self._leverage_set.add(symbol)

    @staticmethod
    def _fill(res: dict) -> Fill:
        if res.get("status") != "ok":
            raise RuntimeError(f"order rejected: {res}")
        for st in res["response"]["data"]["statuses"]:
            if "filled" in st:
                f = st["filled"]
                return Fill(float(f["totalSz"]), float(f["avgPx"]))
            if "error" in st:
                raise RuntimeError(st["error"])
        return Fill(0.0, 0.0)

    def open_long(self, symbol: str, size: float) -> Fill:
        self._ensure_leverage(symbol)
        return self._fill(self.ex.market_open(self.coin(symbol), True, size, None, self.slippage))

    def close_long(self, symbol: str, size: float) -> Fill:
        return self._fill(self.ex.market_close(self.coin(symbol), size, None, self.slippage))

    def position(self, symbol: str) -> float:
        st = self.info.post("/info", {"type": "clearinghouseState", "user": self.account, "dex": self.dex})
        for ap in st.get("assetPositions", []):
            p = ap.get("position", {})
            if p.get("coin") == self.coin(symbol):
                return float(p.get("szi") or 0)
        return 0.0

"""Watcher: $ZAPS milestone alerts and keeper health alerts over Telegram.

- Once per hour it samples the $ZAPS market cap (price from its pool on Elysium x total supply, priced in USD).
  When an hourly close is at or above a milestone whose market is still closed on the vault, it sends one alert
  telling the owner to open that market in /admin. It never opens markets itself: only the owner can.
- It also warns when the keeper wallet runs low on HYPE or USDC, or when the keeper keeps failing.

Everything is optional: with no ZAPS_TOKEN set (HERMS_TOKEN also accepted) it only does health alerts, and with no Telegram settings it only logs.
"""
from __future__ import annotations

import json
import logging
import time
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

from web3 import Web3

log = logging.getLogger("watch")

# Keep in sync with the ladder on the website (index.html).
MILESTONES: list[tuple[str, float]] = [
    ("NVDA", 10_000), ("XYZ100", 20_000), ("SP500", 35_000), ("SNDK", 50_000), ("GOOGL", 85_000), ("MU", 120_000),
    ("AMZN", 150_000), ("MSFT", 250_000), ("AMD", 400_000), ("COIN", 600_000), ("HOOD", 800_000),
    ("PLTR", 1_000_000), ("TSLA", 1_500_000), ("AAPL", 2_500_000), ("META", 4_000_000),
]

ERC20 = [
    {"type": "function", "name": n, "stateMutability": "view", "inputs": [], "outputs": [{"name": "", "type": t}]}
    for n, t in (("decimals", "uint8"), ("totalSupply", "uint256"))
]
V2 = [
    {"type": "function", "name": "token0", "stateMutability": "view", "inputs": [], "outputs": [{"name": "", "type": "address"}]},
    {"type": "function", "name": "token1", "stateMutability": "view", "inputs": [], "outputs": [{"name": "", "type": "address"}]},
    {"type": "function", "name": "getReserves", "stateMutability": "view", "inputs": [],
     "outputs": [{"name": "r0", "type": "uint112"}, {"name": "r1", "type": "uint112"}, {"name": "ts", "type": "uint32"}]},
]
UNLOCKER = [
    {"type": "function", "name": "due", "stateMutability": "view", "inputs": [{"name": "marketCap", "type": "uint256"}],
     "outputs": [{"name": "", "type": "bytes32[]"}]},
    {"type": "function", "name": "unlock", "stateMutability": "nonpayable",
     "inputs": [{"name": "id", "type": "bytes32"}, {"name": "marketCap", "type": "uint256"}], "outputs": []},
]
V3 = V2[:2] + [
    {"type": "function", "name": "slot0", "stateMutability": "view", "inputs": [],
     "outputs": [{"name": "sqrtPriceX96", "type": "uint160"}, {"name": "tick", "type": "int24"},
                 {"name": "a", "type": "uint16"}, {"name": "b", "type": "uint16"}, {"name": "c", "type": "uint16"},
                 {"name": "d", "type": "uint8"}, {"name": "e", "type": "bool"}]},
]


def telegram_sender(token: str, chat_id: str) -> Callable[[str], None]:
    def send(text: str) -> None:
        data = urllib.parse.urlencode({"chat_id": chat_id, "text": text, "disable_web_page_preview": "true"}).encode()
        with urllib.request.urlopen(f"https://api.telegram.org/bot{token}/sendMessage", data=data, timeout=10) as r:
            r.read()
    return send


@dataclass
class WatchConfig:
    herms_token: str | None = None
    herms_pool: str | None = None
    quote: str = "HYPE"  # what the pool prices $ZAPS in: HYPE (WHYPE) or USDC
    state_path: str = "watch-state.json"
    low_hype: float = 0.5
    low_usdc: float = 50.0
    admin_url: str = "/admin"
    unlocker: str | None = None  # HermsUnlocker address: when set, milestones open markets automatically
    milestones: list[tuple[str, float]] = field(default_factory=lambda: list(MILESTONES))


class Watcher:
    def __init__(self, keeper, cfg: WatchConfig, notify: Callable[[str], None] | None = None,
                 clock: Callable[[], float] = time.time):
        self.k = keeper
        self.w3: Web3 = keeper.w3
        self.cfg = cfg
        self.notify = notify or (lambda t: log.info("alert (no Telegram configured): %s", t))
        self.clock = clock
        self.path = Path(cfg.state_path)
        self.state = json.loads(self.path.read_text()) if self.path.exists() else {"hour": None, "alerted": [], "warn": {}}
        self.failures = 0
        self.token = self.pool = None
        self.unlocker = None
        if cfg.unlocker:
            self.unlocker = self.w3.eth.contract(address=Web3.to_checksum_address(cfg.unlocker), abi=UNLOCKER)
        if cfg.herms_token and cfg.herms_pool:
            self.token = self.w3.eth.contract(address=Web3.to_checksum_address(cfg.herms_token), abi=ERC20)
            self.pool_addr = Web3.to_checksum_address(cfg.herms_pool)

    def _save(self) -> None:
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.state))
        tmp.replace(self.path)

    def _say(self, text: str) -> None:
        try:
            self.notify(text)
        except Exception:
            log.exception("telegram send failed")

    # ------------------------------------------------------------- price
    def herms_price_in_quote(self) -> float:
        """Price of 1 $ZAPS in the pool's quote token. Works with Uniswap v3 pools and v2 pairs."""
        me = self.token.address.lower()
        try:
            pool = self.w3.eth.contract(address=self.pool_addr, abi=V3)
            sqrt = pool.functions.slot0().call()[0]
            t0, t1 = pool.functions.token0().call(), pool.functions.token1().call()
            d0 = self.w3.eth.contract(address=t0, abi=ERC20).functions.decimals().call()
            d1 = self.w3.eth.contract(address=t1, abi=ERC20).functions.decimals().call()
            p = (sqrt / 2**96) ** 2 * 10 ** (d0 - d1)  # token1 per token0
            return p if t0.lower() == me else 1 / p
        except Exception:
            pool = self.w3.eth.contract(address=self.pool_addr, abi=V2)
            r0, r1, _ = pool.functions.getReserves().call()
            t0, t1 = pool.functions.token0().call(), pool.functions.token1().call()
            d0 = self.w3.eth.contract(address=t0, abi=ERC20).functions.decimals().call()
            d1 = self.w3.eth.contract(address=t1, abi=ERC20).functions.decimals().call()
            a0, a1 = r0 / 10**d0, r1 / 10**d1
            return a1 / a0 if t0.lower() == me else a0 / a1

    def market_cap(self) -> float:
        px = self.herms_price_in_quote()
        native = getattr(self.k.venue, "native", "HYPE").upper()
        usd = px * (self.k.venue.hype_price() if self.cfg.quote.upper() in ("HYPE", "ETH", "WETH", "NATIVE", native) else 1.0)
        supply = self.token.functions.totalSupply().call() / 10 ** self.token.functions.decimals().call()
        return usd * supply

    # ------------------------------------------------------------- checks
    def check_milestones(self) -> None:
        if not self.token:
            return
        hour = int(self.clock() // 3600)
        if self.state["hour"] == hour:
            return
        self.state["hour"] = hour
        mcap = self.market_cap()
        log.info("$ZAPS hourly close: $%.0f", mcap)
        if self.unlocker:
            for mid in self.unlocker.functions.due(int(mcap)).call():
                sym = mid.rstrip(b"\x00").decode()
                try:
                    self.k._send(self.unlocker.functions.unlock(mid, int(mcap)))
                    self._say(f"🔓 $ZAPS closed the hour at ${mcap:,.0f}. e{sym} is now open on Zapstocks.")
                except Exception:
                    log.exception("unlock %s failed", sym)
                    self._say(f"🚨 $ZAPS reached the e{sym} milestone but the unlock transaction failed. Check the keeper log.")
            self._save()
            return
        for sym, target in self.cfg.milestones:
            if sym in self.state["alerted"] or mcap < target:
                continue
            mid = sym.encode().ljust(32, b"\x00")
            try:
                token_addr, is_open, _ = self.k.vault.functions.markets(mid).call()
            except Exception:
                token_addr, is_open = "0x" + "0" * 40, False
            if is_open:
                self.state["alerted"].append(sym)
                continue
            exists = int(token_addr, 16) != 0
            step = f"open e{sym} in {self.cfg.admin_url}" if exists else f"add market {sym} in {self.cfg.admin_url}, then open it"
            self._say(f"🔓 $ZAPS closed the hour at ${mcap:,.0f}, above the ${target:,.0f} milestone for e{sym}. Next: {step}.")
            self.state["alerted"].append(sym)
        self._save()

    def _warn_once(self, key: str, text: str, every: float = 6 * 3600) -> None:
        last = self.state["warn"].get(key)
        if last is None or self.clock() - last >= every:
            self.state["warn"][key] = self.clock()
            self._save()
            self._say(text)

    def check_health(self) -> None:
        hype = self.w3.eth.get_balance(self.k.acct.address) / 1e18
        usdc = self.k.usdc.functions.balanceOf(self.k.acct.address).call() / 1e6
        if hype < self.cfg.low_hype:
            self._warn_once("hype", f"⚠️ Keeper wallet is low on HYPE: {hype:.4f} HYPE. Top up for gas and HYPE redemptions.")
        if usdc < self.cfg.low_usdc:
            self._warn_once("usdc", f"⚠️ Keeper wallet holds {usdc:.2f} USDC. USDC redemptions need USDC here.", every=24 * 3600)

    def loop_result(self, ok: bool) -> None:
        self.failures = 0 if ok else self.failures + 1
        if self.failures == 5:
            self._warn_once("fail", "🚨 Keeper loop failed 5 times in a row. Check: journalctl -u herms-keeper -n 50", every=3600)

    def tick(self) -> None:
        for fn in (self.check_milestones, self.check_health):
            try:
                fn()
            except Exception:
                log.exception("watch %s failed", fn.__name__)

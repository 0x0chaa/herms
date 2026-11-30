"""Herms keeper: settles HermsVault mint/redeem requests on Elysium against longs on Hyperliquid.

Loop:
  1. read pending requests from the vault (by id, no log scanning)
  2. mint   -> price check -> open long on Hyperliquid -> fulfillMint(tokens = filled size)
     redeem -> price check -> close long on Hyperliquid -> fulfillRedeem(HYPE = proceeds / HYPE price)
  3. report the Hyperliquid position for each market touched

Each request is written to a journal before and after the trade, so a crash between the trade
and the on-chain settlement never trades the same request twice.
"""
from __future__ import annotations

import json
import logging
import os
import time
from dataclasses import dataclass
from pathlib import Path

from web3 import Web3

from abi import ERC20_ABI, HYPE, MINT, PENDING, REDEEM, USDC, VAULT_ABI
from venue import Venue, round_down

log = logging.getLogger("keeper")
WAD = 10**18


def market_symbol(market: bytes) -> str:
    return market.rstrip(b"\x00").decode()


class Journal:
    """Tiny JSON file: request id -> {"state": "trading"|"filled"|"done", ...}."""

    def __init__(self, path: str | Path):
        self.path = Path(path)
        self.data: dict = json.loads(self.path.read_text()) if self.path.exists() else {"next": 0, "req": {}}

    def get(self, rid: int) -> dict | None:
        return self.data["req"].get(str(rid))

    def put(self, rid: int, **v) -> None:
        self.data["req"][str(rid)] = v
        self._save()

    def drop(self, rid: int) -> None:
        self.data["req"].pop(str(rid), None)
        self._save()

    @property
    def next(self) -> int:
        return self.data["next"]

    @next.setter
    def next(self, v: int) -> None:
        self.data["next"] = v
        self._save()

    def _save(self) -> None:
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.data))
        tmp.replace(self.path)


@dataclass
class Config:
    rpc: str
    vault: str
    keeper_key: str
    journal: str = "keeper-journal.json"
    max_age: int = 10 * 60  # cancel (refund) requests older than this instead of trading


class Keeper:
    def __init__(self, cfg: Config, venue: Venue, w3: Web3 | None = None):
        self.cfg = cfg
        self.venue = venue
        self.w3 = w3 or Web3(Web3.HTTPProvider(cfg.rpc))
        self.acct = self.w3.eth.account.from_key(cfg.keeper_key)
        self.vault = self.w3.eth.contract(address=Web3.to_checksum_address(cfg.vault), abi=VAULT_ABI)
        self.journal = Journal(cfg.journal)
        onchain_keeper = self.vault.functions.keeper().call()
        if onchain_keeper.lower() != self.acct.address.lower():
            raise SystemExit(f"keeper key {self.acct.address} is not the vault keeper {onchain_keeper}")
        self.usdc = self.w3.eth.contract(address=self.vault.functions.usdc().call(), abi=ERC20_ABI)
        # USDC redemptions are pulled from the keeper wallet by the vault
        if self.usdc.functions.allowance(self.acct.address, self.vault.address).call() < 2**200:
            log.info("approving vault to pull USDC for redemptions")
            self._send(self.usdc.functions.approve(self.vault.address, 2**256 - 1))
        hype = self.w3.eth.get_balance(self.acct.address) / 1e18
        usdc_bal = self.usdc.functions.balanceOf(self.acct.address).call() / 1e6
        log.info("keeper ready | vault %s | keeper %s | %.4f %s | %.2f stable | next request %s",
                 self.vault.address, self.acct.address, hype, getattr(self.venue, "native", "HYPE"), usdc_bal, self.journal.next)

    # ------------------------------------------------------------- tx helper
    def _send(self, fn, value: int = 0) -> str:
        tx = fn.build_transaction({
            "from": self.acct.address,
            "nonce": self.w3.eth.get_transaction_count(self.acct.address, "pending"),
            "value": value,
            "chainId": self.w3.eth.chain_id,
        })
        signed = self.acct.sign_transaction(tx)
        h = self.w3.eth.send_raw_transaction(signed.raw_transaction)
        rcpt = self.w3.eth.wait_for_transaction_receipt(h, timeout=120)
        if rcpt.status != 1:
            raise RuntimeError(f"tx reverted {h.hex()}")
        return h.hex()

    # ------------------------------------------------------------- loop
    def run_once(self) -> int:
        """Process every pending request once. Returns how many were settled or cancelled."""
        count = self.vault.functions.requestCount().call()
        done = 0
        rid = self.journal.next
        first_open = None
        while rid < count:
            r = self.vault.functions.getRequest(rid).call()
            if r[3] == PENDING:
                try:
                    if self.process(rid, r):
                        done += 1
                    elif first_open is None:
                        first_open = rid
                except Exception as e:  # keep going; the request stays pending and is retried
                    log.exception("request %s failed: %s", rid, e)
                    if first_open is None:
                        first_open = rid
            rid += 1
        self.journal.next = first_open if first_open is not None else count
        return done

    def run_forever(self, interval: float = 3.0, watcher=None) -> None:
        last_watch = 0.0
        while True:
            ok = True
            try:
                n = self.run_once()
                if n:
                    log.info("settled %d request(s)", n)
            except Exception:
                ok = False
                log.exception("loop error")
            if watcher:
                watcher.loop_result(ok)
                if time.time() - last_watch >= 60:
                    last_watch = time.time()
                    watcher.tick()
            time.sleep(interval)

    # ------------------------------------------------------------- one request
    def process(self, rid: int, r) -> bool:
        user, market, kind, _status, asset, created_at, amount_in, min_out = r
        sym = market_symbol(market)
        j = self.journal.get(rid)

        # Crash recovery: the trade happened but settlement did not.
        if j and j.get("state") == "filled":
            return self._settle(rid, kind, asset, market, sym, j)
        if j and j.get("state") == "trading":
            # We cannot know whether the order filled; stop and let an operator check Hyperliquid.
            log.error("request %s was mid-trade at last shutdown; check the position and fix the journal", rid)
            return False

        if time.time() - created_at > self.cfg.max_age:
            log.info("request %s too old, cancelling", rid)
            self._send(self.vault.functions.cancel(rid))
            return True

        fee_bps = self.vault.functions.feeBps().call()
        unit = 10**18 if asset == HYPE else 10**6
        asset_px = self.venue.hype_price() if asset == HYPE else 1.0
        px = self.venue.mark_price(sym)
        step = self.venue.size_step(sym)

        if kind == MINT:
            net_usd = amount_in * (10_000 - fee_bps) / 10_000 / unit * asset_px
            size = round_down(net_usd / px, step)
            if size <= 0 or size * WAD < min_out:
                log.info("mint %s: price moved past limit, cancelling", rid)
                self._send(self.vault.functions.cancel(rid))
                return True
            self.journal.put(rid, state="trading")
            fill = self.venue.open_long(sym, size)
            tokens = int(round(fill.size / step)) * int(round(step * WAD))
            if tokens < min_out:
                if fill.size > 0:
                    self.venue.close_long(sym, fill.size)
                self.journal.drop(rid)
                self._send(self.vault.functions.cancel(rid))
                return True
            self.journal.put(rid, state="filled", tokens=tokens)
            return self._settle(rid, kind, asset, market, sym, self.journal.get(rid))

        if kind == REDEEM:
            size = round_down(amount_in / WAD, step)
            est = size * px / asset_px * (10_000 - fee_bps) / 10_000
            if size <= 0 or est * unit < min_out:
                log.info("redeem %s: price below limit, cancelling", rid)
                self._send(self.vault.functions.cancel(rid))
                return True
            self.journal.put(rid, state="trading")
            fill = self.venue.close_long(sym, size)
            out_px = self.venue.hype_price() if asset == HYPE else 1.0
            amount_out = int(fill.size * fill.avg_px / out_px * unit)
            net = amount_out * (10_000 - fee_bps) // 10_000
            if fill.size < size * 0.999 or net < min_out:
                if fill.size > 0:
                    self.venue.open_long(sym, fill.size)
                self.journal.drop(rid)
                self._send(self.vault.functions.cancel(rid))
                return True
            self.journal.put(rid, state="filled", amount_out=amount_out)
            return self._settle(rid, kind, asset, market, sym, self.journal.get(rid))

        return False

    def _settle(self, rid: int, kind: int, asset: int, market: bytes, sym: str, j: dict) -> bool:
        if kind == MINT:
            self._send(self.vault.functions.fulfillMint(rid, j["tokens"]))
        else:
            v = j["amount_out"]
            if asset == HYPE:
                if self.w3.eth.get_balance(self.acct.address) < v:
                    log.error("keeper needs %s wei HYPE on Elysium to pay redeem %s", v, rid)
                    return False
                self._send(self.vault.functions.fulfillRedeem(rid, v), value=v)
            else:
                if self.usdc.functions.balanceOf(self.acct.address).call() < v:
                    log.error("keeper needs %s USDC units on Elysium to pay redeem %s", v, rid)
                    return False
                self._send(self.vault.functions.fulfillRedeem(rid, v))
        self.journal.put(rid, state="done")
        try:
            pos = self.venue.position(sym)
            self._send(self.vault.functions.reportPosition(market, int(max(pos, 0) * WAD)))
        except Exception:
            log.exception("position report failed for %s", sym)
        log.info("settled request %s (%s)", rid, "mint" if kind == MINT else "redeem")
        return True


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    from venue import HyperliquidVenue

    cfg = Config(
        rpc=os.environ.get("RPC") or os.environ.get("ELYSIUM_RPC", "https://rpc.elysium.kinetiq.xyz"),
        vault=os.environ["VAULT"],
        keeper_key=os.environ["KEEPER_KEY"],
        journal=os.environ.get("JOURNAL", "keeper-journal.json"),
    )
    venue = HyperliquidVenue(
        key=os.environ["HL_API_KEY"],
        account=os.environ["HL_ACCOUNT"],
        testnet=os.environ.get("HL_TESTNET") == "1",
        native=os.environ.get("NATIVE", "HYPE"),
    )
    keeper = Keeper(cfg, venue)

    from watch import WatchConfig, Watcher, telegram_sender
    tg_token, tg_chat = os.environ.get("TELEGRAM_BOT_TOKEN"), os.environ.get("TELEGRAM_CHAT_ID")
    notify = telegram_sender(tg_token, tg_chat) if tg_token and tg_chat else None
    watcher = Watcher(keeper, WatchConfig(
        herms_token=os.environ.get("ZAPS_TOKEN") or os.environ.get("HERMS_TOKEN") or None,
        herms_pool=os.environ.get("ZAPS_POOL") or os.environ.get("HERMS_POOL") or None,
        quote=os.environ.get("ZAPS_QUOTE") or os.environ.get("HERMS_QUOTE", "HYPE"),
        state_path=os.environ.get("WATCH_STATE", "watch-state.json"),
        admin_url=os.environ.get("ADMIN_URL", "the vault"),
        unlocker=os.environ.get("UNLOCKER") or None,
    ), notify)
    if notify:
        try:
            notify("✅ Zapstocks keeper started" + ("" if watcher.token else " ($ZAPS not set yet: milestone alerts off)"))
        except Exception:
            log.exception("telegram test message failed")
    keeper.run_forever(float(os.environ.get("INTERVAL", "3")), watcher)


if __name__ == "__main__":
    main()

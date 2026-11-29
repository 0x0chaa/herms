"""End-to-end keeper tests against a real HermsVault on a local anvil chain, with a fake Hyperliquid."""
import json
import os
import sys
from pathlib import Path

import pytest
from web3 import Web3

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from abi import VAULT_ABI  # noqa: E402
from keeper import Config, Keeper  # noqa: E402
from venue import Fill  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
ART = ROOT / "contracts" / "out" / "HermsVault.sol" / "HermsVault.json"
TOKEN_ART = ROOT / "contracts" / "out" / "HermsToken.sol" / "HermsToken.json"
USDC_ART = ROOT / "contracts" / "out" / "HermsVault.t.sol" / "MockUSDC.json"
RPC = os.environ.get("ANVIL_RPC", "http://127.0.0.1:8545")
# anvil default keys
OWNER_KEY = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
KEEPER_KEY = "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d"
USER_KEY = "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a"
NVDA = b"NVDA".ljust(32, b"\x00")


class FakeVenue:
    def __init__(self, px=200.0, hype=40.0, step=0.001):
        self.px, self.hype, self.step = px, hype, step
        self.pos = 0.0
        self.fill_ratio = 1.0
        self.slip = 0.0

    def mark_price(self, s):
        return self.px

    def hype_price(self):
        return self.hype

    def size_step(self, s):
        return self.step

    def open_long(self, s, size):
        f = size * self.fill_ratio
        self.pos += f
        return Fill(f, self.px * (1 + self.slip))

    def close_long(self, s, size):
        f = min(size, self.pos)
        self.pos -= f
        return Fill(f, self.px * (1 - self.slip))

    def position(self, s):
        return self.pos


@pytest.fixture
def env(tmp_path):
    w3 = Web3(Web3.HTTPProvider(RPC))
    assert w3.is_connected(), "start anvil first"
    owner = w3.eth.account.from_key(OWNER_KEY)
    keeper = w3.eth.account.from_key(KEEPER_KEY)
    user = w3.eth.account.from_key(USER_KEY)
    art = json.loads(ART.read_text())

    # every compiled function the keeper ABI uses must exist with the same signature
    names = {(f["name"], tuple(i["type"] for i in f["inputs"])) for f in art["abi"] if f["type"] == "function"}
    for f in VAULT_ABI:
        assert (f["name"], tuple(i["type"] for i in f["inputs"])) in names, f["name"]

    def send(acct, fn, value=0):
        tx = fn.build_transaction({"from": acct.address, "nonce": w3.eth.get_transaction_count(acct.address), "value": value})
        h = w3.eth.send_raw_transaction(acct.sign_transaction(tx).raw_transaction)
        r = w3.eth.wait_for_transaction_receipt(h)
        assert r.status == 1
        return r

    ua = json.loads(USDC_ART.read_text())
    U = w3.eth.contract(abi=ua["abi"], bytecode=ua["bytecode"]["object"])
    usdc = w3.eth.contract(address=send(owner, U.constructor()).contractAddress, abi=ua["abi"])
    send(owner, usdc.functions.mint(user.address, 10_000 * 10**6))
    send(owner, usdc.functions.mint(keeper.address, 10_000 * 10**6))
    C = w3.eth.contract(abi=art["abi"], bytecode=art["bytecode"]["object"])
    r = send(owner, C.constructor(keeper.address, owner.address, owner.address, usdc.address))
    vault = w3.eth.contract(address=r.contractAddress, abi=art["abi"])
    send(owner, vault.functions.addMarket(NVDA, "Herms NVIDIA", "eNVDA"))
    send(owner, vault.functions.setMarketOpen(NVDA, True))
    token = w3.eth.contract(address=vault.functions.tokenOf(NVDA).call(), abi=json.loads(TOKEN_ART.read_text())["abi"])

    venue = FakeVenue()
    k = Keeper(Config(rpc=RPC, vault=vault.address, keeper_key=KEEPER_KEY, journal=str(tmp_path / "j.json")), venue, w3)
    return dict(w3=w3, vault=vault, token=token, user=user, keeper=keeper, venue=venue, k=k, send=send, usdc=usdc, owner=owner)


def test_mint_then_redeem(env):
    w3, vault, token, user, venue, k, send = (env[x] for x in ("w3", "vault", "token", "user", "venue", "k", "send"))
    # 10 HYPE @ $40 = $400, minus 0.10% fee -> 399.6 / 200 = 1.998 NVDA
    send(user, vault.functions.requestMint(NVDA, Web3.to_wei(1.99, "ether")), value=Web3.to_wei(10, "ether"))
    assert k.run_once() == 1
    assert token.functions.balanceOf(user.address).call() == Web3.to_wei(1.998, "ether")
    assert venue.pos == pytest.approx(1.998)
    supply, position, _ = vault.functions.reserves(NVDA).call()
    assert supply == position == Web3.to_wei(1.998, "ether")

    # redeem 1 NVDA -> $200 / $40 = 5 HYPE, user gets 5 * 0.999
    one = Web3.to_wei(1, "ether")
    send(user, token.functions.approve(vault.address, one))
    send(user, vault.functions.requestRedeem(NVDA, one, Web3.to_wei(4.9, "ether"), 0))
    before = w3.eth.get_balance(user.address)
    assert k.run_once() == 1
    assert w3.eth.get_balance(user.address) - before == Web3.to_wei(4.995, "ether")
    assert venue.pos == pytest.approx(0.998)
    assert token.functions.totalSupply().call() == Web3.to_wei(0.998, "ether")


def test_mint_cancelled_when_price_moved(env):
    w3, vault, user, venue, k, send = (env[x] for x in ("w3", "vault", "user", "venue", "k", "send"))
    send(user, vault.functions.requestMint(NVDA, Web3.to_wei(1.99, "ether")), value=Web3.to_wei(10, "ether"))
    venue.px = 250.0  # now only ~1.6 NVDA, below the limit
    before = w3.eth.get_balance(user.address)
    assert k.run_once() == 1
    assert w3.eth.get_balance(user.address) - before == Web3.to_wei(10, "ether")
    assert venue.pos == 0


def test_partial_fill_is_unwound(env):
    w3, vault, user, venue, k, send = (env[x] for x in ("w3", "vault", "user", "venue", "k", "send"))
    send(user, vault.functions.requestMint(NVDA, Web3.to_wei(1.99, "ether")), value=Web3.to_wei(10, "ether"))
    venue.fill_ratio = 0.5
    assert k.run_once() == 1
    assert venue.pos == pytest.approx(0)
    assert vault.functions.getRequest(0).call()[3] == 3  # Cancelled


def test_crash_after_fill_settles_without_retrading(env):
    vault, token, user, venue, k, send = (env[x] for x in ("vault", "token", "user", "venue", "k", "send"))
    send(user, vault.functions.requestMint(NVDA, 1), value=Web3.to_wei(10, "ether"))
    # simulate: trade done and journaled, process died before fulfill
    venue.open_long("NVDA", 1.998)
    k.journal.put(0, state="filled", tokens=Web3.to_wei(1.998, "ether"))
    assert k.run_once() == 1
    assert token.functions.balanceOf(user.address).call() == Web3.to_wei(1.998, "ether")
    assert venue.pos == pytest.approx(1.998)  # not traded twice


def test_wrong_keeper_key_refuses_to_start(env):
    from keeper import Config, Keeper
    with pytest.raises(SystemExit):
        Keeper(Config(rpc=RPC, vault=env["vault"].address, keeper_key=USER_KEY, journal="/tmp/x.json"), env["venue"], env["w3"])


def test_usdc_mint_and_usdc_redeem(env):
    w3, vault, token, user, venue, k, send, usdc, owner = (env[x] for x in ("w3", "vault", "token", "user", "venue", "k", "send", "usdc", "owner"))
    # 400 USDC minus 0.10% = 399.6 / $200 = 1.998 NVDA
    send(user, usdc.functions.approve(vault.address, 400 * 10**6))
    send(user, vault.functions.requestMintUsdc(NVDA, 400 * 10**6, Web3.to_wei(1.99, "ether")))
    assert k.run_once() == 1
    assert token.functions.balanceOf(user.address).call() == Web3.to_wei(1.998, "ether")
    assert usdc.functions.balanceOf(owner.address).call() == 399_600_000  # treasury got USDC minus fee
    assert venue.pos == pytest.approx(1.998)

    # redeem 1 NVDA for USDC: $200, user gets 199.8
    one = Web3.to_wei(1, "ether")
    send(user, token.functions.approve(vault.address, one))
    send(user, vault.functions.requestRedeem(NVDA, one, 190 * 10**6, 1))
    before = usdc.functions.balanceOf(user.address).call()
    assert k.run_once() == 1
    assert usdc.functions.balanceOf(user.address).call() - before == 199_800_000
    assert venue.pos == pytest.approx(0.998)


def test_usdc_mint_cancelled_refunds_usdc(env):
    vault, user, venue, k, send, usdc = (env[x] for x in ("vault", "user", "venue", "k", "send", "usdc"))
    send(user, usdc.functions.approve(vault.address, 400 * 10**6))
    send(user, vault.functions.requestMintUsdc(NVDA, 400 * 10**6, Web3.to_wei(1.99, "ether")))
    venue.px = 250.0
    assert k.run_once() == 1
    assert usdc.functions.balanceOf(user.address).call() == 10_000 * 10**6

"""Browser end-to-end test: the real index.html, a real HermsVault on anvil (chain id 99901),
a wallet shim that forwards to anvil, the real keeper loop, and a fake Hyperliquid."""
import json
import re
import sys
from pathlib import Path

import pytest
from playwright.sync_api import sync_playwright
from web3 import Web3

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "keeper"))
sys.path.insert(0, str(ROOT / "keeper" / "tests"))
from keeper import Config, Keeper  # noqa: E402
from test_keeper import FakeVenue  # noqa: E402

RPC = "http://127.0.0.1:8545"
OWNER_KEY = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
KEEPER_KEY = "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d"
USER = "0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC"  # anvil account #2 (unlocked)
NVDA = b"NVDA".ljust(32, b"\x00")
ETHERS = ROOT / "webtest" / "node_modules" / "ethers" / "dist" / "ethers.umd.min.js"


def art(path):
    return json.loads((ROOT / "contracts" / "out" / path).read_text())


@pytest.fixture(scope="module")
def chain(tmp_path_factory):
    w3 = Web3(Web3.HTTPProvider(RPC))
    assert w3.eth.chain_id == 99901, "run anvil --chain-id 99901"
    owner = w3.eth.account.from_key(OWNER_KEY)
    keeper = w3.eth.account.from_key(KEEPER_KEY)

    def send(fn, value=0):
        tx = fn.build_transaction({"from": owner.address, "nonce": w3.eth.get_transaction_count(owner.address), "value": value})
        r = w3.eth.wait_for_transaction_receipt(w3.eth.send_raw_transaction(owner.sign_transaction(tx).raw_transaction))
        assert r.status == 1
        return r

    ua = art("HermsVault.t.sol/MockUSDC.json")
    usdc = w3.eth.contract(address=send(w3.eth.contract(abi=ua["abi"], bytecode=ua["bytecode"]["object"]).constructor()).contractAddress, abi=ua["abi"])
    send(usdc.functions.mint(USER, 1_000 * 10**6))
    send(usdc.functions.mint(keeper.address, 1_000 * 10**6))
    va = art("HermsVault.sol/HermsVault.json")
    vault = w3.eth.contract(address=send(w3.eth.contract(abi=va["abi"], bytecode=va["bytecode"]["object"]).constructor(keeper.address, owner.address, owner.address, usdc.address)).contractAddress, abi=va["abi"])
    send(vault.functions.addMarket(NVDA, "Herms NVIDIA", "eNVDA"))
    send(vault.functions.setMarketOpen(NVDA, True))
    token = w3.eth.contract(address=vault.functions.tokenOf(NVDA).call(), abi=art("HermsToken.sol/HermsToken.json")["abi"])
    venue = FakeVenue(px=200.0, hype=40.0)
    k = Keeper(Config(rpc=RPC, vault=vault.address, keeper_key=KEEPER_KEY, journal=str(tmp_path_factory.mktemp("j") / "j.json")), venue, w3)
    return dict(w3=w3, vault=vault, usdc=usdc, token=token, venue=venue, k=k)


def fake_hl(route):
    b = json.loads(route.request.post_data or "{}")
    if b.get("type") == "metaAndAssetCtxs":
        names = ["NVDA", "GOOGL", "SP500", "XYZ100", "MU", "SNDK", "TSLA"]
        body = [{"universe": [{"name": "xyz:" + n} for n in names]},
                [{"markPx": "200", "prevDayPx": "198", "openInterest": "1", "dayNtlVlm": "1"} for _ in names]]
    elif b.get("type") == "allMids":
        body = {"ETH": "40"}
    else:
        body = [{"c": "200"} for _ in range(10)]
    route.fulfill(status=200, content_type="application/json", body=json.dumps(body), headers={"access-control-allow-origin": "*"})


SHIM = """
window.ethereum = {
  request: async ({method, params}) => {
    if (method === 'eth_requestAccounts' || method === 'eth_accounts') return ['%s'];
    if (method === 'wallet_switchEthereumChain' || method === 'wallet_addEthereumChain') return null;
    if (method === 'personal_sign') { window.__signs = (window.__signs || 0) + 1; return '0x' + '11'.repeat(65); }
    const r = await fetch('%s', {method: 'POST', headers: {'content-type': 'application/json'},
      body: JSON.stringify({jsonrpc: '2.0', id: 1, method, params: params || []})});
    const j = await r.json();
    if (j.error) { const e = new Error(j.error.message); e.code = j.error.code; throw e; }
    return j.result;
  },
  on() {}
};
""" % (USER, "http://localhost:8123/rpc")


@pytest.fixture(scope="module")
def page(chain):
    html = (ROOT / "index.html").read_text()
    html = re.sub(r"const VAULT_ADDR='[^']*';", f"const VAULT_ADDR='{chain['vault'].address}';", html)
    html = re.sub(r"const USDC_ADDR='[^']*';", f"const USDC_ADDR='{chain['usdc'].address}';", html)
    html = html.replace("https://rpc.mainnet.chain.robinhood.com", "http://localhost:8123/rpc")
    html = html.replace("chainId:'0x1237'", "chainId:'0x1863d'").replace("rpcUrls[0],4663)", "rpcUrls[0],99901)")  # the site targets Robinhood Chain; anvil runs as 99901
    with sync_playwright() as p:
        b = p.chromium.launch()
        pg = b.new_page(viewport={"width": 390, "height": 844})
        errors = []
        pg.on("pageerror", lambda e: errors.append(str(e)))
        pg.on("console", lambda m: print("console:", m.type, m.text))
        pg.route("https://cdn.jsdelivr.net/npm/ethers@6.13.4/dist/ethers.umd.min.js",
                 lambda r: r.fulfill(status=200, content_type="application/javascript", body=ETHERS.read_text()))
        pg.route("https://api.hyperliquid.xyz/**", fake_hl)
        pg.route("https://fonts.googleapis.com/**", lambda r: r.abort())
        pg.route("http://localhost:8123/rpc", lambda r: r.fulfill(response=r.fetch(url=RPC)))
        pg.route("http://localhost:8123/", lambda r: r.fulfill(status=200, content_type="text/html", body=html))
        def serve(name):
            data = (ROOT / name).read_bytes()
            return lambda route: route.fulfill(status=200, body=data)
        for asset in ("hero.jpg", "logo-dark.png", "logo-light.png", "wallet.js"):
            pg.route(f"http://localhost:8123/{asset}", serve(asset))
        pg.add_init_script(SHIM)
        pg.goto("http://localhost:8123/")
        try:
            pg.wait_for_function("document.getElementById('qPx').textContent.includes('200')")
            pg.wait_for_timeout(500)
            assert pg.inner_text("#qBal") == "Not connected", "wallet must not auto-connect"
            pg.click("#navW")
            pg.click(".hw-w[data-wallet]")  # pick the injected wallet in the chooser
            pg.wait_for_function("document.getElementById('qBal').textContent.includes('USDG')")
            assert pg.evaluate("window.__signs") == 1, "connect must ask for one sign-in signature"
        except Exception:
            print("qPx:", pg.inner_text("#qPx"), "| qBal:", pg.inner_text("#qBal"), "| qGo:", pg.inner_text("#qGo"), "| qMsg:", pg.inner_text("#qMsg"), "| errors:", errors)
            raise
        yield pg
        assert not errors, errors
        b.close()


def settle(page, chain, expect="Filled"):
    page.wait_for_function("document.getElementById('qMsg').textContent.includes('filed')", timeout=30000)
    assert chain["k"].run_once() == 1
    page.wait_for_function(f"document.getElementById('qMsg').textContent.includes('{expect}')", timeout=30000)


def test_mint_with_usdc_from_web(page, chain):
    page.fill("#qAmt", "400")
    page.dispatch_event("#qAmt", "input")
    assert "Mint eNVDA with USDG" in page.inner_text("#qGo")
    page.click("#qGo")
    settle(page, chain)
    # 400 USDC - 0.10% = 399.6 / 200 = 1.998 eNVDA
    assert chain["token"].functions.balanceOf(USER).call() == Web3.to_wei(1.998, "ether")
    assert chain["usdc"].functions.balanceOf(USER).call() == 600 * 10**6


def test_redeem_to_usdc_from_web(page, chain):
    page.click("#qmR")
    page.fill("#qAmt", "1")
    page.dispatch_event("#qAmt", "input")
    # the token balance refreshes a moment after the mint settles
    page.wait_for_function("document.getElementById('qGo').textContent.includes('Redeem to USDG')", timeout=15000)
    assert not page.is_visible("#qaH"), "ETH payment must be hidden"
    before = chain["usdc"].functions.balanceOf(USER).call()
    page.click("#qGo")
    settle(page, chain)
    assert chain["usdc"].functions.balanceOf(USER).call() - before == 199_800_000


def test_mint_cancelled_when_price_moves(page, chain):
    page.click("#qmM")
    page.fill("#qAmt", "100")
    page.dispatch_event("#qAmt", "input")
    page.click("#qGo")
    page.wait_for_function("document.getElementById('qMsg').textContent.includes('filed')", timeout=30000)
    chain["venue"].px = 260.0  # price jumps past the 1% limit
    assert chain["k"].run_once() == 1
    page.wait_for_function("document.getElementById('qMsg').textContent.includes('Cancelled')", timeout=30000)
    chain["venue"].px = 200.0

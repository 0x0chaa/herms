"""Browser test for admin.html against a real vault on anvil (chain id 99901)."""
import json
from pathlib import Path

import pytest
from playwright.sync_api import sync_playwright
from web3 import Web3

ROOT = Path(__file__).resolve().parents[1]
RPC = "http://127.0.0.1:8545"
OWNER_KEY = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
OWNER = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"
STRANGER = "0x90F79bf6EB2c4f870365E785982E1f101E93b906"  # anvil #3
NVDA = b"NVDA".ljust(32, b"\x00")
ETHERS = ROOT / "webtest" / "node_modules" / "ethers" / "dist" / "ethers.umd.min.js"
LIVE = "0x123fa5d1206D249bBa12bC398F5F1a16A53C4345"


def art(p):
    return json.loads((ROOT / "contracts" / "out" / p).read_text())


@pytest.fixture(scope="module")
def vault():
    w3 = Web3(Web3.HTTPProvider(RPC))
    o = w3.eth.account.from_key(OWNER_KEY)

    def send(fn):
        tx = fn.build_transaction({"from": o.address, "nonce": w3.eth.get_transaction_count(o.address)})
        r = w3.eth.wait_for_transaction_receipt(w3.eth.send_raw_transaction(o.sign_transaction(tx).raw_transaction))
        assert r.status == 1
        return r

    ua = art("HermsVault.t.sol/MockUSDC.json")
    usdc = send(w3.eth.contract(abi=ua["abi"], bytecode=ua["bytecode"]["object"]).constructor()).contractAddress
    va = art("HermsVault.sol/HermsVault.json")
    addr = send(w3.eth.contract(abi=va["abi"], bytecode=va["bytecode"]["object"]).constructor(o.address, o.address, o.address, usdc)).contractAddress
    v = w3.eth.contract(address=addr, abi=va["abi"])
    send(v.functions.addMarket(NVDA, "Herms NVIDIA", "eNVDA"))
    return v


def shim(account):
    return """
window.ethereum = {
  request: async ({method, params}) => {
    if (method === 'eth_requestAccounts' || method === 'eth_accounts') return ['%s'];
    if (method === 'wallet_switchEthereumChain') return null;
    const r = await fetch('http://localhost:8124/rpc', {method: 'POST', headers: {'content-type': 'application/json'},
      body: JSON.stringify({jsonrpc: '2.0', id: 1, method, params: params || []})});
    const j = await r.json();
    if (j.error) { const e = new Error(j.error.message); e.code = j.error.code; throw e; }
    return j.result;
  },
  on() {}
};""" % account


def open_admin(p, vault, account):
    html = (ROOT / "admin.html").read_text().replace(LIVE, vault.address).replace("https://rpc.elysium.kinetiq.xyz", "http://localhost:8124/rpc")
    b = p.chromium.launch()
    pg = b.new_page(viewport={"width": 390, "height": 844})
    errors = []
    pg.on("pageerror", lambda e: errors.append(str(e)))
    pg.route("http://localhost:8124/rpc", lambda r: r.fulfill(response=r.fetch(url=RPC)))
    pg.route("http://localhost:8124/admin", lambda r: r.fulfill(status=200, content_type="text/html", body=html))
    pg.route("http://localhost:8124/logo-light.png", lambda r: r.fulfill(status=200, body=(ROOT / "logo-light.png").read_bytes()))
    pg.route("https://cdn.jsdelivr.net/npm/ethers@6.13.4/dist/ethers.umd.min.js",
             lambda r: r.fulfill(status=200, content_type="application/javascript", body=ETHERS.read_text()))
    pg.route("https://fonts.googleapis.com/**", lambda r: r.abort())
    pg.add_init_script(shim(account))
    pg.goto("http://localhost:8124/admin")
    pg.wait_for_selector(".tog")
    pg.click("#conn")
    return b, pg, errors


def wait_msg(pg, text):
    pg.wait_for_function(f"document.getElementById('msg').textContent.includes({json.dumps(text)})", timeout=30000)


def test_owner_can_open_add_pause_and_propose(vault):
    with sync_playwright() as p:
        b, pg, errors = open_admin(p, vault, OWNER)
        pg.wait_for_function("document.getElementById('who').textContent.includes('as owner')")
        pg.click(".tog")
        wait_msg(pg, "Open eNVDA: done")
        assert vault.functions.markets(NVDA).call()[1] is True
        pg.click(".tog")
        wait_msg(pg, "Close eNVDA: done")
        assert vault.functions.markets(NVDA).call()[1] is False

        pg.fill("#amId", "amzn")
        pg.fill("#amName", "Herms Amazon")
        pg.click("#amGo")
        wait_msg(pg, "Add eAMZN: done")
        assert vault.functions.marketCount().call() == 2
        assert vault.functions.markets(b"AMZN".ljust(32, b"\x00")).call()[1] is False

        pg.click("#pause")
        wait_msg(pg, "Pause: done")
        assert vault.functions.paused().call() is True
        pg.click("#pause")
        wait_msg(pg, "Unpause: done")

        pg.fill("#newOwner", STRANGER)
        pg.click("#propose")
        wait_msg(pg, "done")
        assert vault.functions.pendingOwner().call() == STRANGER
        assert vault.functions.owner().call() == OWNER
        assert not errors, errors
        b.close()


def test_stranger_is_read_only(vault):
    with sync_playwright() as p:
        b, pg, errors = open_admin(p, vault, "0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65")
        pg.wait_for_function("document.getElementById('who').textContent.includes('not the owner')")
        assert pg.is_disabled(".tog") and pg.is_disabled("#amGo") and pg.is_disabled("#propose")
        assert not errors, errors
        b.close()


def test_pending_owner_can_accept(vault):
    with sync_playwright() as p:
        b, pg, errors = open_admin(p, vault, STRANGER)
        pg.wait_for_function("document.getElementById('who').textContent.includes('pending owner')")
        pg.click("#accept")
        wait_msg(pg, "Accept ownership: done")
        assert vault.functions.owner().call() == STRANGER
        assert not errors, errors
        b.close()

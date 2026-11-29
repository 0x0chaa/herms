"""Watcher tests on anvil: market cap from v2/v3 pools, one alert per milestone, health warnings."""
import json
import math
import sys
from pathlib import Path

import pytest
from web3 import Web3

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from keeper import Config, Keeper  # noqa: E402
from watch import WatchConfig, Watcher  # noqa: E402
from test_keeper import KEEPER_KEY, OWNER_KEY, RPC, NVDA, FakeVenue  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]


def art(p):
    return json.loads((ROOT / "contracts" / "out" / p).read_text())


@pytest.fixture
def setup(tmp_path):
    w3 = Web3(Web3.HTTPProvider(RPC))
    o = w3.eth.account.from_key(OWNER_KEY)
    keeper = w3.eth.account.from_key(KEEPER_KEY)

    def deploy(path, *args):
        a = art(path)
        tx = w3.eth.contract(abi=a["abi"], bytecode=a["bytecode"]["object"]).constructor(*args).build_transaction(
            {"from": o.address, "nonce": w3.eth.get_transaction_count(o.address)})
        r = w3.eth.wait_for_transaction_receipt(w3.eth.send_raw_transaction(o.sign_transaction(tx).raw_transaction))
        return w3.eth.contract(address=r.contractAddress, abi=a["abi"])

    def send(fn):
        tx = fn.build_transaction({"from": o.address, "nonce": w3.eth.get_transaction_count(o.address)})
        w3.eth.wait_for_transaction_receipt(w3.eth.send_raw_transaction(o.sign_transaction(tx).raw_transaction))

    usdc = deploy("HermsVault.t.sol/MockUSDC.json")
    vault = deploy("HermsVault.sol/HermsVault.json", keeper.address, o.address, o.address, usdc.address)
    send(vault.functions.addMarket(NVDA, "Herms NVIDIA", "eNVDA"))
    herms = deploy("Mocks.sol/MockERC20.json", 18, 10**9 * 10**18)  # 1B supply
    whype = deploy("Mocks.sol/MockERC20.json", 18, 0)
    k = Keeper(Config(rpc=RPC, vault=vault.address, keeper_key=KEEPER_KEY, journal=str(tmp_path / "j.json")), FakeVenue(hype=40.0), w3)
    return dict(w3=w3, deploy=deploy, send=send, vault=vault, herms=herms, whype=whype, k=k, tmp=tmp_path)


def make(setup, pool, msgs, t):
    return Watcher(setup["k"], WatchConfig(herms_token=setup["herms"].address, herms_pool=pool.address,
                                           state_path=str(setup["tmp"] / "w.json"), low_usdc=0),
                   notify=msgs.append, clock=lambda: t[0])


def test_v2_pool_alerts_once_per_milestone(setup):
    pair = setup["deploy"]("Mocks.sol/MockPairV2.json", setup["herms"].address, setup["whype"].address)
    # price 2e-7 HYPE x $40 x 1B = $8,000 -> above eNVDA $7K, below eXYZ100 $15K
    setup["send"](pair.functions.set(10**8 * 10**18, 20 * 10**18))
    msgs, t = [], [3600 * 1000]
    w = make(setup, pair, msgs, t)
    assert w.market_cap() == pytest.approx(8000, rel=1e-6)
    w.check_milestones()
    assert len(msgs) == 1 and "eNVDA" in msgs[0] and "open eNVDA" in msgs[0]
    w.check_milestones()  # same hour: nothing
    t[0] += 3600
    w.check_milestones()  # next hour, same level: no repeat
    assert len(msgs) == 1
    # pump to $16K: eXYZ100 milestone, market not added yet -> tells to add it
    setup["send"](pair.functions.set(10**8 * 10**18, 40 * 10**18))
    t[0] += 3600
    w.check_milestones()
    assert len(msgs) == 2 and "eXYZ100" in msgs[1] and "add market XYZ100" in msgs[1]


def test_v3_pool_and_open_market_is_skipped(setup):
    pool = setup["deploy"]("Mocks.sol/MockPoolV3.json", setup["herms"].address, setup["whype"].address)
    sqrt = int(math.sqrt(2e-7) * 2**96)
    setup["send"](pool.functions.set(sqrt))
    setup["send"](setup["vault"].functions.setMarketOpen(NVDA, True))
    msgs, t = [], [3600 * 2000]
    w = make(setup, pool, msgs, t)
    assert w.market_cap() == pytest.approx(8000, rel=1e-6)
    w.check_milestones()
    assert msgs == []  # eNVDA already open


def test_v3_pool_with_herms_as_token1(setup):
    pool = setup["deploy"]("Mocks.sol/MockPoolV3.json", setup["whype"].address, setup["herms"].address)
    sqrt = int(math.sqrt(1 / 2e-7) * 2**96)  # token1 (HERMS) per token0 (WHYPE)
    setup["send"](pool.functions.set(sqrt))
    w = make(setup, pool, [], [0])
    assert w.market_cap() == pytest.approx(8000, rel=1e-6)


def test_health_warns_low_hype_once(setup):
    msgs, t = [], [10_000]
    w = Watcher(setup["k"], WatchConfig(state_path=str(setup["tmp"] / "h.json"), low_hype=10**9, low_usdc=0),
                notify=msgs.append, clock=lambda: t[0])
    w.check_health()
    w.check_health()
    assert len(msgs) == 1 and "low on HYPE" in msgs[0]
    for _ in range(5):
        w.loop_result(False)
    assert any("failed 5 times" in m for m in msgs)

"""Minimal HermsVault ABI used by the keeper. CI checks it against the compiled contract."""

_REQUEST = {
    "type": "tuple",
    "name": "",
    "components": [
        {"name": "user", "type": "address"},
        {"name": "market", "type": "bytes32"},
        {"name": "kind", "type": "uint8"},
        {"name": "status", "type": "uint8"},
        {"name": "asset", "type": "uint8"},
        {"name": "createdAt", "type": "uint64"},
        {"name": "amountIn", "type": "uint256"},
        {"name": "minOut", "type": "uint256"},
    ],
}


def _fn(name, inputs, outputs=(), mutability="nonpayable"):
    return {
        "type": "function",
        "name": name,
        "stateMutability": mutability,
        "inputs": [{"name": n, "type": t} for n, t in inputs],
        "outputs": list(outputs),
    }


VAULT_ABI = [
    _fn("requestCount", [], [{"name": "", "type": "uint256"}], "view"),
    _fn("getRequest", [("id", "uint256")], [_REQUEST], "view"),
    _fn("feeBps", [], [{"name": "", "type": "uint256"}], "view"),
    _fn("keeper", [], [{"name": "", "type": "address"}], "view"),
    _fn("marketCount", [], [{"name": "", "type": "uint256"}], "view"),
    _fn("marketIds", [("i", "uint256")], [{"name": "", "type": "bytes32"}], "view"),
    _fn("tokenOf", [("market", "bytes32")], [{"name": "", "type": "address"}], "view"),
    _fn("usdc", [], [{"name": "", "type": "address"}], "view"),
    _fn("markets", [("id", "bytes32")], [{"name": "token", "type": "address"}, {"name": "open", "type": "bool"},
                                         {"name": "position", "type": "uint256"}], "view"),
    _fn("fulfillMint", [("id", "uint256"), ("tokensOut", "uint256")]),
    _fn("fulfillRedeem", [("id", "uint256"), ("amountOut", "uint256")], mutability="payable"),
    _fn("cancel", [("id", "uint256")]),
    _fn("reportPosition", [("market", "bytes32"), ("position", "uint256")]),
]

ERC20_ABI = [
    _fn("balanceOf", [("a", "address")], [{"name": "", "type": "uint256"}], "view"),
    _fn("allowance", [("o", "address"), ("s", "address")], [{"name": "", "type": "uint256"}], "view"),
    _fn("approve", [("s", "address"), ("v", "uint256")], [{"name": "", "type": "bool"}]),
]

MINT, REDEEM = 0, 1
PENDING = 1
HYPE, USDC = 0, 1

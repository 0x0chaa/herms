// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// Test-only mocks for the keeper watcher tests.
contract MockERC20 {
    uint8 public immutable decimals;
    uint256 public totalSupply;

    constructor(uint8 d, uint256 supply) {
        decimals = d;
        totalSupply = supply;
    }
}

contract MockPairV2 {
    address public token0;
    address public token1;
    uint112 r0;
    uint112 r1;

    constructor(address a, address b) {
        token0 = a;
        token1 = b;
    }

    function set(uint112 a, uint112 b) external {
        r0 = a;
        r1 = b;
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (r0, r1, uint32(block.timestamp));
    }
}

contract MockPoolV3 {
    address public token0;
    address public token1;
    uint160 sqrtP;

    constructor(address a, address b) {
        token0 = a;
        token1 = b;
    }

    function set(uint160 s) external {
        sqrtP = s;
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (sqrtP, 0, 0, 0, 0, 0, true);
    }
}

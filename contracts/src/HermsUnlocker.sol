// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IHermsVault {
    function acceptOwnership() external;
    function markets(bytes32 id) external view returns (address token, bool open, uint256 position);
    function addMarket(bytes32 id, string calldata name_, string calldata symbol_) external returns (address);
    function setMarketOpen(bytes32 id, bool open) external;
}

/// @title HermsUnlocker
/// @notice Owns the Herms vault and opens markets as $HERMS crosses its market-cap milestones.
///         The keeper reports the hourly close; the contract only opens a market whose milestone is met,
///         never closes one, and creates the market token first if it does not exist yet.
///         The admin keeps an escape hatch (`execute`) for emergencies such as pausing the vault.
contract HermsUnlocker {
    struct Milestone {
        uint256 target; // $HERMS market cap in whole USD
        string name; // token name, e.g. "Herms Amazon"
        bool done;
    }

    IHermsVault public immutable vault;
    address public admin;
    address public pendingAdmin;
    address public keeper;

    bytes32[] public ids;
    mapping(bytes32 => Milestone) public milestones;

    event Unlocked(bytes32 indexed id, uint256 marketCap, uint256 target);
    event MilestoneSet(bytes32 indexed id, uint256 target, string name);
    event KeeperSet(address keeper);
    event AdminTransferStarted(address to);
    event AdminTransferred(address from, address to);
    event Executed(address target, bytes data);

    error NotAdmin();
    error NotKeeper();
    error NotPendingAdmin();
    error UnknownMilestone();
    error AlreadyUnlocked();
    error BelowTarget();
    error BadInput();
    error CallFailed(bytes reason);

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    constructor(address vault_, address keeper_, address admin_, bytes32[] memory ids_, uint256[] memory targets_, string[] memory names_) {
        if (vault_ == address(0) || keeper_ == address(0) || admin_ == address(0)) revert BadInput();
        if (ids_.length != targets_.length || ids_.length != names_.length) revert BadInput();
        vault = IHermsVault(vault_);
        keeper = keeper_;
        admin = admin_;
        for (uint256 i; i < ids_.length; i++) _set(ids_[i], targets_[i], names_[i]);
    }

    /// @notice Finish the vault handover (the old owner calls vault.transferOwnership(this) first). Anyone may call.
    function acceptVault() external {
        vault.acceptOwnership();
    }

    /// @notice Keeper: $HERMS closed the hour at `marketCap` USD. Opens market `id` if its milestone is met.
    function unlock(bytes32 id, uint256 marketCap) external {
        if (msg.sender != keeper) revert NotKeeper();
        Milestone storage m = milestones[id];
        if (m.target == 0) revert UnknownMilestone();
        if (m.done) revert AlreadyUnlocked();
        if (marketCap < m.target) revert BelowTarget();
        m.done = true;
        (address token,,) = vault.markets(id);
        if (token == address(0)) vault.addMarket(id, m.name, string.concat("e", _sym(id)));
        vault.setMarketOpen(id, true);
        emit Unlocked(id, marketCap, m.target);
    }

    // ---------------------------------------------------------------- views
    function milestoneCount() external view returns (uint256) {
        return ids.length;
    }

    /// @notice Milestones that are met at `marketCap` and not yet unlocked.
    function due(uint256 marketCap) external view returns (bytes32[] memory out) {
        uint256 n;
        for (uint256 i; i < ids.length; i++) {
            Milestone storage m = milestones[ids[i]];
            if (!m.done && marketCap >= m.target) n++;
        }
        out = new bytes32[](n);
        n = 0;
        for (uint256 i; i < ids.length; i++) {
            Milestone storage m = milestones[ids[i]];
            if (!m.done && marketCap >= m.target) out[n++] = ids[i];
        }
    }

    // ---------------------------------------------------------------- admin
    function setMilestone(bytes32 id, uint256 target, string calldata name) external onlyAdmin {
        _set(id, target, name);
    }

    function setKeeper(address k) external onlyAdmin {
        if (k == address(0)) revert BadInput();
        keeper = k;
        emit KeeperSet(k);
    }

    /// @notice Emergency escape hatch: call the vault (or anything) as its owner, e.g. setPaused(true).
    function execute(address target, bytes calldata data) external onlyAdmin returns (bytes memory) {
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) revert CallFailed(ret);
        emit Executed(target, data);
        return ret;
    }

    function transferAdmin(address to) external onlyAdmin {
        pendingAdmin = to;
        emit AdminTransferStarted(to);
    }

    function acceptAdmin() external {
        if (msg.sender != pendingAdmin) revert NotPendingAdmin();
        emit AdminTransferred(admin, msg.sender);
        admin = msg.sender;
        pendingAdmin = address(0);
    }

    // ---------------------------------------------------------------- internal
    function _set(bytes32 id, uint256 target, string memory name) internal {
        if (id == bytes32(0) || target == 0 || bytes(name).length == 0) revert BadInput();
        if (milestones[id].target == 0) ids.push(id);
        milestones[id].target = target;
        milestones[id].name = name;
        emit MilestoneSet(id, target, name);
    }

    function _sym(bytes32 id) internal pure returns (string memory) {
        uint256 n;
        while (n < 32 && id[n] != 0) n++;
        bytes memory b = new bytes(n);
        for (uint256 i; i < n; i++) b[i] = id[i];
        return string(b);
    }
}

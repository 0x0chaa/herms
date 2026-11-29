// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {HermsToken} from "./HermsToken.sol";

interface IERC20Min {
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
    function balanceOf(address a) external view returns (uint256);
}

/// @title HermsVault
/// @notice Users pay HYPE or USDC to mint market tokens (eNVDA, eSP500, ...) and burn them to get HYPE or USDC back.
///         Orders are two-step: the user files a request on Elysium, then the keeper opens or closes the
///         matching long on Hyperliquid and settles the request here. If the keeper does not settle in time,
///         the user can cancel and take their HYPE, USDC or tokens back.
/// @dev    Trust model: the keeper and the Hyperliquid account it trades from are operated by the team.
///         `position` is reported by the keeper; it is not proven on-chain. Audit before mainnet use.
contract HermsVault {
    // ------------------------------------------------------------------ types
    enum Kind {
        Mint,
        Redeem
    }

    enum Status {
        None,
        Pending,
        Filled,
        Cancelled
    }

    enum Asset {
        HYPE,
        USDC
    }

    struct Market {
        HermsToken token;
        bool open;
        uint256 position; // size held on Hyperliquid, 1e18 units, reported by keeper
    }

    struct Request {
        address user;
        bytes32 market;
        Kind kind;
        Status status;
        Asset asset; // what the user pays with (mint) or is paid in (redeem)
        uint64 createdAt;
        uint256 amountIn; // HYPE/USDC in for Mint, tokens in for Redeem
        uint256 minOut; // min tokens out for Mint, min HYPE/USDC out for Redeem
    }

    // ------------------------------------------------------------------ storage
    uint256 public constant MAX_FEE_BPS = 100; // 1%
    uint256 public constant MIN_CANCEL_DELAY = 5 minutes;

    IERC20Min public immutable usdc;

    address public owner;
    address public pendingOwner;
    address public keeper;
    address public treasury; // receives minted HYPE/USDC to fund Hyperliquid margin
    address public hlAccount; // Hyperliquid account that holds the positions (for reserves view)
    uint256 public feeBps = 10; // 0.10%
    uint256 public cancelDelay = 15 minutes;
    uint256 public feesHype;
    uint256 public feesUsdc;
    bool public paused;

    bytes32[] public marketIds;
    mapping(bytes32 => Market) public markets;
    Request[] internal _requests;

    uint256 private _lock = 1;

    // ------------------------------------------------------------------ events
    event MarketAdded(bytes32 indexed id, address token);
    event MarketOpen(bytes32 indexed id, bool open);
    event MintRequested(uint256 indexed id, address indexed user, bytes32 indexed market, Asset asset, uint256 amountIn, uint256 minTokensOut);
    event RedeemRequested(uint256 indexed id, address indexed user, bytes32 indexed market, Asset asset, uint256 tokensIn, uint256 minOut);
    event MintFilled(uint256 indexed id, uint256 tokensOut, uint256 fee);
    event RedeemFilled(uint256 indexed id, uint256 amountOut, uint256 fee);
    event Cancelled(uint256 indexed id, address by);
    event PositionReported(bytes32 indexed market, uint256 position);
    event KeeperSet(address keeper);
    event TreasurySet(address treasury);
    event HlAccountSet(address account);
    event FeeSet(uint256 bps);
    event CancelDelaySet(uint256 delay);
    event Paused(bool paused);
    event OwnershipTransferStarted(address indexed to);
    event OwnershipTransferred(address indexed from, address indexed to);
    event FeesWithdrawn(address to, uint256 hype, uint256 usdcAmount);

    // ------------------------------------------------------------------ errors
    error NotOwner();
    error NotKeeper();
    error NotPendingOwner();
    error IsPaused();
    error Reentrancy();
    error ZeroAddress();
    error ZeroAmount();
    error UnknownMarket();
    error MarketExists();
    error MarketClosed();
    error BadRequest();
    error NotPending();
    error Slippage();
    error WrongValue();
    error TooEarly();
    error NotAllowed();
    error FeeTooHigh();
    error DelayTooShort();
    error TransferFailed();
    error NoDirectHype();

    // ------------------------------------------------------------------ modifiers
    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyKeeper() {
        if (msg.sender != keeper) revert NotKeeper();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert IsPaused();
        _;
    }

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(address keeper_, address treasury_, address hlAccount_, address usdc_) {
        if (keeper_ == address(0) || treasury_ == address(0) || usdc_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
        keeper = keeper_;
        treasury = treasury_;
        hlAccount = hlAccount_;
        if (usdc_.code.length == 0) revert ZeroAddress();
        usdc = IERC20Min(usdc_);
        emit OwnershipTransferred(address(0), msg.sender);
    }

    receive() external payable {
        if (msg.sender != keeper) revert NoDirectHype();
    }

    // ------------------------------------------------------------------ user: mint
    /// @notice Pay HYPE to mint `market` tokens. `minTokensOut` is your price limit.
    function requestMint(bytes32 market, uint256 minTokensOut)
        external
        payable
        whenNotPaused
        nonReentrant
        returns (uint256 id)
    {
        _checkOpen(market);
        if (msg.value == 0) revert ZeroAmount();
        id = _push(market, Kind.Mint, Asset.HYPE, msg.value, minTokensOut);
        emit MintRequested(id, msg.sender, market, Asset.HYPE, msg.value, minTokensOut);
    }

    /// @notice Pay USDC to mint `market` tokens. Approve the vault for `amount` USDC first.
    function requestMintUsdc(bytes32 market, uint256 amount, uint256 minTokensOut)
        external
        whenNotPaused
        nonReentrant
        returns (uint256 id)
    {
        _checkOpen(market);
        if (amount == 0) revert ZeroAmount();
        id = _push(market, Kind.Mint, Asset.USDC, amount, minTokensOut);
        _pullUsdc(msg.sender, amount);
        emit MintRequested(id, msg.sender, market, Asset.USDC, amount, minTokensOut);
    }

    // ------------------------------------------------------------------ user: redeem
    /// @notice Escrow `amount` market tokens to redeem them for HYPE or USDC. Approve the vault first.
    function requestRedeem(bytes32 market, uint256 amount, uint256 minOut, Asset payout)
        external
        whenNotPaused
        nonReentrant
        returns (uint256 id)
    {
        Market storage m = markets[market];
        if (address(m.token) == address(0)) revert UnknownMarket();
        if (amount == 0) revert ZeroAmount();
        id = _push(market, Kind.Redeem, payout, amount, minOut);
        if (!m.token.transferFrom(msg.sender, address(this), amount)) revert TransferFailed();
        emit RedeemRequested(id, msg.sender, market, payout, amount, minOut);
    }

    // ------------------------------------------------------------------ cancel
    /// @notice Keeper can cancel any pending request. The user can cancel their own after `cancelDelay`.
    function cancel(uint256 id) external nonReentrant {
        if (id >= _requests.length) revert BadRequest();
        Request storage r = _requests[id];
        if (r.status != Status.Pending) revert NotPending();
        if (msg.sender != keeper) {
            if (msg.sender != r.user) revert NotAllowed();
            if (block.timestamp < uint256(r.createdAt) + cancelDelay) revert TooEarly();
        }
        r.status = Status.Cancelled;
        emit Cancelled(id, msg.sender);
        if (r.kind == Kind.Mint) {
            _send(r.asset, r.user, r.amountIn);
        } else {
            if (!markets[r.market].token.transfer(r.user, r.amountIn)) revert TransferFailed();
        }
    }

    // ------------------------------------------------------------------ keeper: settle
    /// @notice Settle a mint after the Hyperliquid long is open. Payment minus fee goes to the treasury.
    function fulfillMint(uint256 id, uint256 tokensOut) external onlyKeeper nonReentrant {
        Request storage r = _pending(id, Kind.Mint);
        if (tokensOut == 0 || tokensOut < r.minOut) revert Slippage();
        r.status = Status.Filled;
        uint256 fee = (r.amountIn * feeBps) / 10_000;
        _addFee(r.asset, fee);
        markets[r.market].token.mint(r.user, tokensOut);
        emit MintFilled(id, tokensOut, fee);
        _send(r.asset, treasury, r.amountIn - fee);
    }

    /// @notice Settle a redemption after the Hyperliquid long is closed.
    ///         HYPE payout: keeper sends it as msg.value. USDC payout: keeper must have approved the vault.
    function fulfillRedeem(uint256 id, uint256 amountOut) external payable onlyKeeper nonReentrant {
        Request storage r = _pending(id, Kind.Redeem);
        if (r.asset == Asset.HYPE) {
            if (msg.value != amountOut) revert WrongValue();
        } else {
            if (msg.value != 0) revert WrongValue();
        }
        uint256 fee = (amountOut * feeBps) / 10_000;
        uint256 net = amountOut - fee;
        if (net == 0 || net < r.minOut) revert Slippage();
        r.status = Status.Filled;
        _addFee(r.asset, fee);
        markets[r.market].token.burn(address(this), r.amountIn);
        emit RedeemFilled(id, net, fee);
        if (r.asset == Asset.USDC) _pullUsdc(msg.sender, amountOut);
        _send(r.asset, r.user, net);
    }

    function reportPosition(bytes32 market, uint256 position) external onlyKeeper {
        Market storage m = markets[market];
        if (address(m.token) == address(0)) revert UnknownMarket();
        m.position = position;
        emit PositionReported(market, position);
    }

    // ------------------------------------------------------------------ views
    /// @notice Tokens out on Elysium, size held on Hyperliquid, and the account that holds it.
    function reserves(bytes32 market) external view returns (uint256 supply, uint256 position, address account) {
        Market storage m = markets[market];
        if (address(m.token) == address(0)) revert UnknownMarket();
        return (m.token.totalSupply(), m.position, hlAccount);
    }

    function getRequest(uint256 id) external view returns (Request memory) {
        if (id >= _requests.length) revert BadRequest();
        return _requests[id];
    }

    function requestCount() external view returns (uint256) {
        return _requests.length;
    }

    function marketCount() external view returns (uint256) {
        return marketIds.length;
    }

    function tokenOf(bytes32 market) external view returns (address) {
        return address(markets[market].token);
    }

    // ------------------------------------------------------------------ admin
    function addMarket(bytes32 id, string calldata name_, string calldata symbol_) external onlyOwner returns (address) {
        if (address(markets[id].token) != address(0)) revert MarketExists();
        HermsToken t = new HermsToken(name_, symbol_, address(this));
        markets[id].token = t;
        marketIds.push(id);
        emit MarketAdded(id, address(t));
        return address(t);
    }

    function setMarketOpen(bytes32 id, bool open) external onlyOwner {
        if (address(markets[id].token) == address(0)) revert UnknownMarket();
        markets[id].open = open;
        emit MarketOpen(id, open);
    }

    function setKeeper(address k) external onlyOwner {
        if (k == address(0)) revert ZeroAddress();
        keeper = k;
        emit KeeperSet(k);
    }

    function setTreasury(address t) external onlyOwner {
        if (t == address(0)) revert ZeroAddress();
        treasury = t;
        emit TreasurySet(t);
    }

    function setHlAccount(address a) external onlyOwner {
        hlAccount = a;
        emit HlAccountSet(a);
    }

    function setFeeBps(uint256 bps) external onlyOwner {
        if (bps > MAX_FEE_BPS) revert FeeTooHigh();
        feeBps = bps;
        emit FeeSet(bps);
    }

    function setCancelDelay(uint256 d) external onlyOwner {
        if (d < MIN_CANCEL_DELAY) revert DelayTooShort();
        cancelDelay = d;
        emit CancelDelaySet(d);
    }

    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit Paused(p);
    }

    function withdrawFees(address to) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        uint256 h = feesHype;
        uint256 u = feesUsdc;
        feesHype = 0;
        feesUsdc = 0;
        emit FeesWithdrawn(to, h, u);
        _send(Asset.HYPE, to, h);
        _send(Asset.USDC, to, u);
    }

    function transferOwnership(address to) external onlyOwner {
        pendingOwner = to;
        emit OwnershipTransferStarted(to);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    // ------------------------------------------------------------------ internal
    function _checkOpen(bytes32 market) internal view {
        Market storage m = markets[market];
        if (address(m.token) == address(0)) revert UnknownMarket();
        if (!m.open) revert MarketClosed();
    }

    function _push(bytes32 market, Kind kind, Asset asset, uint256 amountIn, uint256 minOut) internal returns (uint256 id) {
        id = _requests.length;
        _requests.push(Request(msg.sender, market, kind, Status.Pending, asset, uint64(block.timestamp), amountIn, minOut));
    }

    function _pending(uint256 id, Kind kind) internal view returns (Request storage r) {
        if (id >= _requests.length) revert BadRequest();
        r = _requests[id];
        if (r.status != Status.Pending || r.kind != kind) revert NotPending();
    }

    function _addFee(Asset a, uint256 fee) internal {
        if (a == Asset.HYPE) feesHype += fee;
        else feesUsdc += fee;
    }

    function _send(Asset a, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (a == Asset.HYPE) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else {
            (bool ok, bytes memory data) = address(usdc).call(abi.encodeCall(IERC20Min.transfer, (to, amount)));
            if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
        }
    }

    function _pullUsdc(address from, uint256 amount) internal {
        (bool ok, bytes memory data) =
            address(usdc).call(abi.encodeCall(IERC20Min.transferFrom, (from, address(this), amount)));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }
}

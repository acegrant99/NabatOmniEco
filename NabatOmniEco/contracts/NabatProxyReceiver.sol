// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*
  Remix-safe NabatProxyReceiver + Auto-LP
  - Minimal interfaces to avoid duplicate-import issues in Remix
  - Per-chain config for swapRouter/nativeToken/autoLP/slippage
  - Auto-LP: swap half NABAT -> native via exactInputSingle, then mint Uniswap V3 LP
  - Tracks tokenIds per chain
  - simulateCredit(...) helper (owner-only) to test auto-LP locally
  - Minimal Ownable + UUPS (lightweight)
*/

/// ----------------- Minimal ERC20 interface -----------------
interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// ----------------- Minimal OFTAdapter interface (v2-ish) -----------------
interface IOFTAdapter {
    function sendFrom(
        address _from,
        uint32 _dstEid,
        bytes calldata _to,
        uint256 _amount,
        address payable _refund,
        address _zroPaymentAddress,
        bytes calldata _adapterParams
    ) external payable;
}

/// ----------------- Minimal LayerZero endpoint interface (if needed) -------------
interface ILZEndpoint {
    // minimal placeholder; used only if needed externally
    function getSendLibrary(uint32 dst) external view returns (address);
}

/// ----------------- Minimal Uniswap V3 SwapRouter (subset) ----------------
interface ISwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }
    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

/// ----------------- Minimal Uniswap NonfungiblePositionManager subset -------------
interface INonfungiblePositionManager {
    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }
    struct CollectParams {
        uint256 tokenId;
        address recipient;
        uint128 amount0Max;
        uint128 amount1Max;
    }
    function mint(MintParams calldata params) external payable returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
    function collect(CollectParams calldata params) external payable returns (uint256 amount0, uint256 amount1);
}

/// ----------------- Minimal Ownable & UUPS ----------------
abstract contract Ownable {
    address public owner;
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    constructor() { owner = msg.sender; emit OwnershipTransferred(address(0), msg.sender); }
    modifier onlyOwner() { require(msg.sender == owner, "Ownable: caller is not the owner"); _; }
    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "Ownable: new owner is zero");
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }
}

abstract contract UUPS {
    // Minimal placeholder for upgrade hook in Remix; does not perform real proxy logic
    function upgradeTo(address) external virtual;
}

/// ----------------- Main contract ----------------
contract NabatProxyReceiver is Ownable, UUPS {
    // Immutable core addresses set at construction (implementation-level)
    IERC20 public immutable NABAT;
    IOFTAdapter public immutable OFT;
    ILZEndpoint public immutable ENDPOINT;
    INonfungiblePositionManager public immutable POSITION_MANAGER;

    // local chain id for this deployment (set during initialize)
    uint32 public localChainEid;
    bool public initialized;

    // Chain config
    struct ChainConfig {
        address swapRouter;    // router used for swaps on that chain
        address nativeToken;   // wrapped native token (WETH/WBNB)
        uint256 autoLPBps;     // auto LP percent (bps)
        uint256 slippageBps;   // slippage for swaps (bps)
        bool enableAutoLP;     // toggle auto LP
    }
    mapping(uint32 => ChainConfig) public chainConfig;

    // allowed/trusted remotes (contract-level registry)
    mapping(uint32 => bool) public allowedChains;
    mapping(uint32 => bytes32) public trustedRemote; // bytes32-encoded remote address

    // track LP tokenIds created on this chain per chainEid
    mapping(uint32 => uint256[]) public chainTokenIds;

    // constants
    uint24 public constant DEFAULT_FEE_TIER = 3000;
    uint256 public constant DEFAULT_AUTO_LP_BPS = 7000; // 70%
    uint256 public constant DEFAULT_SLIPPAGE_BPS = 50; // 0.5%

    // events
    event ChainAdded(uint32 indexed eid, bytes32 remote, address router, address nativeToken);
    event ChainConfigUpdated(uint32 indexed eid);
    event AutoLPExecuted(uint32 indexed eid, uint256 nabatUsed, uint256 nativeOut, uint256 tokenId);
    event SimulateCredit(address indexed to, uint256 amount);

    // constructor sets immutable addresses for implementation artifact
    constructor(address _nabat, address _oftAdapter, address _endpoint, address _positionManager) {
        require(_nabat != address(0) && _oftAdapter != address(0) && _endpoint != address(0) && _positionManager != address(0), "zero addr");

        NABAT = IERC20(_nabat);
        OFT = IOFTAdapter(_oftAdapter);
        ENDPOINT = ILZEndpoint(_endpoint);
        POSITION_MANAGER = INonfungiblePositionManager(_positionManager);
    }

    // initialize called post-deploy (Remix): set local EID and owner optionally (owner already set in Ownable constructor)
    function initialize(uint32 _localEid) external onlyOwner {
        require(!initialized, "already init");
        require(_localEid != 0, "bad eid");
        localChainEid = _localEid;
        initialized = true;
    }

    /// ---------------- Admin / registry ----------------

    function addChain(
        uint32 eid,
        bytes32 remote,
        address swapRouter,
        address nativeToken,
        uint256 autoLPBps,
        uint256 slippageBps,
        bool enableAutoLP
    ) external onlyOwner {
        require(eid != 0, "bad eid");
        allowedChains[eid] = true;
        trustedRemote[eid] = remote;
        chainConfig[eid] = ChainConfig({
            swapRouter: swapRouter,
            nativeToken: nativeToken,
            autoLPBps: autoLPBps == 0 ? DEFAULT_AUTO_LP_BPS : autoLPBps,
            slippageBps: slippageBps == 0 ? DEFAULT_SLIPPAGE_BPS : slippageBps,
            enableAutoLP: enableAutoLP
        });
        emit ChainAdded(eid, remote, swapRouter, nativeToken);
    }

    function updateChainConfig(uint32 eid, address swapRouter, address nativeToken, uint256 autoLPBps, uint256 slippageBps, bool enableAutoLP) external onlyOwner {
        require(eid != 0, "bad eid");
        ChainConfig storage cfg = chainConfig[eid];
        cfg.swapRouter = swapRouter;
        cfg.nativeToken = nativeToken;
        cfg.autoLPBps = autoLPBps;
        cfg.slippageBps = slippageBps;
        cfg.enableAutoLP = enableAutoLP;
        emit ChainConfigUpdated(eid);
    }

    /// ---------------- Simulate credit (testing helper for Remix) ----------------
    /// Owner-only helper: transfers NABAT into contract for `to` and runs auto-LP as if _credit was called.
    function simulateCredit(address to, uint256 amount) external onlyOwner {
        require(initialized, "not init");
        require(amount > 0, "zero amount");

        // pull NABAT from owner to contract (owner must approve beforehand)
        bool ok = NABAT.transferFrom(msg.sender, address(this), amount);
        require(ok, "transferFrom failed");

        // deliver token to 'to' (simulate _credit behavior)
        bool ok2 = NABAT.transfer(to, amount);
        require(ok2, "transfer to recipient failed");

        // run auto-LP using localChainEid config
        ChainConfig storage cfg = chainConfig[localChainEid];
        if (cfg.enableAutoLP) {
            _executeAutoLP(localChainEid, amount);
        }

        emit SimulateCredit(to, amount);
    }

    /// ---------------- Auto-LP core ----------------
    function _executeAutoLP(uint32 eid, uint256 amount) internal {
        ChainConfig storage cfg = chainConfig[eid];
        if (!cfg.enableAutoLP) return;

        uint256 lpBps = cfg.autoLPBps == 0 ? DEFAULT_AUTO_LP_BPS : cfg.autoLPBps;
        uint256 lpAmount = (amount * lpBps) / 10000;
        if (lpAmount == 0) return;

        uint256 half = lpAmount / 2;

        address routerAddr = cfg.swapRouter;
        require(routerAddr != address(0), "no swap router");

        // approve NABAT -> router for swap
        require(NABAT.approve(routerAddr, 0), "approve zero failed");
        require(NABAT.approve(routerAddr, half), "approve swap failed");

        // swap half NABAT -> nativeToken
        uint256 minOut = _calcMinOut(half, cfg.slippageBps);
        ISwapRouter(routerAddr).exactInputSingle(
            ISwapRouter.ExactInputSingleParams({
                tokenIn: address(NABAT),
                tokenOut: cfg.nativeToken,
                fee: DEFAULT_FEE_TIER,
                recipient: address(this),
                deadline: block.timestamp + 300,
                amountIn: half,
                amountOutMinimum: minOut,
                sqrtPriceLimitX96: 0
            })
        );

        // now prepare to mint LP with position manager
        IERC20 native = IERC20(cfg.nativeToken);
        uint256 nativeReceived = native.balanceOf(address(this));
        uint256 nabatForLP = lpAmount - half;

        // approve both tokens for position manager
        address pm = address(POSITION_MANAGER);
        require(NABAT.approve(pm, 0), "approve pm0");
        require(NABAT.approve(pm, nabatForLP), "approve pm nabat");
        require(native.approve(pm, 0), "approve native0");
        require(native.approve(pm, nativeReceived), "approve native");

        (int24 lower, int24 upper) = _getDynamicRange();

        INonfungiblePositionManager.MintParams memory params = INonfungiblePositionManager.MintParams({
            token0: address(NABAT) < cfg.nativeToken ? address(NABAT) : cfg.nativeToken,
            token1: address(NABAT) < cfg.nativeToken ? cfg.nativeToken : address(NABAT),
            fee: DEFAULT_FEE_TIER,
            tickLower: lower,
            tickUpper: upper,
            amount0Desired: address(NABAT) < cfg.nativeToken ? nabatForLP : nativeReceived,
            amount1Desired: address(NABAT) < cfg.nativeToken ? nativeReceived : nabatForLP,
            amount0Min: 0,
            amount1Min: 0,
            recipient: address(this),
            deadline: block.timestamp + 300
        });

        (uint256 tokenId, , , ) = POSITION_MANAGER.mint(params);

        chainTokenIds[eid].push(tokenId);

        emit AutoLPExecuted(eid, nabatForLP, nativeReceived, tokenId);
    }

    // helper to calculate minOut given slippage (bps)
    function _calcMinOut(uint256 amountIn, uint256 slippageBps) internal pure returns (uint256) {
        if (slippageBps >= 10000) return 0;
        return (amountIn * (10000 - slippageBps)) / 10000;
    }

    // simplified wide dynamic range
    function _getDynamicRange() internal pure returns (int24 lower, int24 upper) {
        lower = -887220;
        upper = 887220;
    }

    // getter for tokenIds
    function getChainTokenIds(uint32 eid) external view returns (uint256[] memory) {
        return chainTokenIds[eid];
    }

    // minimal UUPS upgrade placeholder for Remix (owner-only)
    function upgradeTo(address newImpl) external override onlyOwner {
        // In Remix this is just a stub so you can call it; real UUPS proxy upgrades require OpenZeppelin Upgrades plugin
        require(newImpl != address(0), "bad impl");
        // no-op in this simple example
        (newImpl);
    }
}

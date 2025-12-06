// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "@uniswap/v3-periphery/contracts/interfaces/ISwapRouter.sol";
import "@uniswap/v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import "@uniswap/v3-core/contracts/interfaces/IUniswapV3Factory.sol";
import "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";

contract NabatOFTReceiver is ERC20 {
    using SafeERC20 for IERC20;

    IERC20 public constant NATIVE_TOKEN =
        IERC20(0x4200000000000000000000000000000000000006); // WETH (Base Chain)
    ISwapRouter public constant SWAP_ROUTER =
        ISwapRouter(0x2626664c2603336E57B271c5C0b26F421741e481);
    INonfungiblePositionManager public constant POSITION_MANAGER =
        INonfungiblePositionManager(0x03a520B32C04Bf3bEef7BeB5a21B84708ec506fC);
    IUniswapV3Factory public constant FACTORY =
        IUniswapV3Factory(0x33128a8fC17869897dcE68Ed026d694621f6FDfD);

    uint24 public constant FEE_TIER = 3000;
    uint256 public constant AUTO_LP_BPS = 7000;        // 70% of received NABAT used for LP
    uint256 public constant MAX_SLIPPAGE_BPS = 50;     // 0.5% slippage

    event AutoLPExecuted(uint256 wNabatIn, uint256 nativeOut, uint256 tokenId);

    constructor() ERC20("Wrapped NABAT", "wNABAT") {}

    // --------------------------------------------------
    // RECEIVE WRAPPED NABAT + AUTO LP FUNCTIONALITY
    // --------------------------------------------------
    function receiveNabat(address to, uint256 amount) external {
        _mint(to, amount);
        _executeAutoLP(amount);
    }

    // --------------------------------------------------
    // AUTO-LP ENGINE
    // --------------------------------------------------
    function _executeAutoLP(uint256 amount) internal {
        uint256 lpAmount = (amount * AUTO_LP_BPS) / 10000;
        if (lpAmount == 0) return;

        uint256 half = lpAmount / 2;

        // -----------------------------
        // 1. Swap HALF of wNABAT → WETH
        // -----------------------------
        if (half > 0) {
            IERC20(address(this)).forceApprove(address(SWAP_ROUTER), half);

            SWAP_ROUTER.exactInputSingle(
                ISwapRouter.ExactInputSingleParams({
                    tokenIn: address(this),
                    tokenOut: address(NATIVE_TOKEN),
                    fee: FEE_TIER,
                    recipient: address(this),
                    deadline: block.timestamp + 300,
                    amountIn: half,
                    amountOutMinimum: _getMinOut(half),
                    sqrtPriceLimitX96: 0
                })
            );
        }

        uint256 nativeReceived = NATIVE_TOKEN.balanceOf(address(this));
        uint256 nabatForLP = lpAmount - half;

        // -----------------------------
        // 2. Approve LP MINTING
        // -----------------------------
        IERC20(address(this)).forceApprove(address(POSITION_MANAGER), nabatForLP);
        NATIVE_TOKEN.forceApprove(address(POSITION_MANAGER), nativeReceived);

        // -----------------------------
        // 3. Dynamic LP Tick Range
        // -----------------------------
        (int24 lower, int24 upper) = _getDynamicRange();

        // token ordering
        address token0 = address(this) < address(NATIVE_TOKEN)
            ? address(this)
            : address(NATIVE_TOKEN);

        address token1 = address(this) < address(NATIVE_TOKEN)
            ? address(NATIVE_TOKEN)
            : address(this);

        uint256 amount0 = token0 == address(this) ? nabatForLP : nativeReceived;
        uint256 amount1 = token1 == address(this) ? nabatForLP : nativeReceived;

        // -----------------------------
        // 4. Mint UniV3 LP NFT Position
        // -----------------------------
        (uint256 tokenId, , , ) = POSITION_MANAGER.mint(
            INonfungiblePositionManager.MintParams({
                token0: token0,
                token1: token1,
                fee: FEE_TIER,
                tickLower: lower,
                tickUpper: upper,
                amount0Desired: amount0,
                amount1Desired: amount1,
                amount0Min: 0,
                amount1Min: 0,
                recipient: address(this),
                deadline: block.timestamp + 300
            })
        );

        emit AutoLPExecuted(nabatForLP, nativeReceived, tokenId);
    }

    // --------------------------------------------------
    // PRICE + MIN OUTPUT CALCULATOR
    // --------------------------------------------------
    function _getMinOut(uint256 amountIn) internal view returns (uint256) {
        address poolAddr =
            FACTORY.getPool(address(this), address(NATIVE_TOKEN), FEE_TIER);
        if (poolAddr == address(0)) return 0;

        (uint160 sqrtPriceX96, , , , , , ) =
            IUniswapV3Pool(poolAddr).slot0();

        uint256 price = (uint256(sqrtPriceX96) * sqrtPriceX96) >> 192;

        if (address(this) > address(NATIVE_TOKEN))
            price = (1e36) / price;

        uint256 expected = (amountIn * price) / 1e18;

        return (expected * (10000 - MAX_SLIPPAGE_BPS)) / 10000;
    }

    // --------------------------------------------------
    // DYNAMIC TICK RANGE CALCULATOR
    // --------------------------------------------------
    function _getDynamicRange() internal view returns (int24 lower, int24 upper) {
        address poolAddr =
            FACTORY.getPool(address(this), address(NATIVE_TOKEN), FEE_TIER);

        if (poolAddr != address(0)) {
            (, int24 tick, , , , , ) = IUniswapV3Pool(poolAddr).slot0();
            int24 spacing = IUniswapV3Pool(poolAddr).tickSpacing();

            lower = ((tick / spacing) - 80) * spacing;
            upper = ((tick / spacing) + 80) * spacing;
        } else {
            lower = -887220;  // full-range default
            upper = 887220;
        }
    }
}

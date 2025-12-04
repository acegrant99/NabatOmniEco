// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/security/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC20/utils/SafeERC20Upgradeable.sol";

import "@uniswap/v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import "@uniswap/v3-periphery/contracts/interfaces/ISwapRouter.sol";
import "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import "@uniswap/v3-core/contracts/interfaces/IUniswapV3Factory.sol";
import "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";

interface INabatStaking {
    function distributeRewards(uint256 wethAmount) external;
}

interface INUSD {
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
}

contract NabatOmniVaultBridge is Initializable, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuardUpgradeable {
    using SafeERC20Upgradeable for IERC20Upgradeable;

    IERC20Upgradeable public constant WETH = IERC20Upgradeable(0x4200000000000000000000000000000000000006);
    IERC20Upgradeable public immutable NABAT;
    INUSD public immutable nusd;
    INonfungiblePositionManager public immutable positionManager;
    ISwapRouter public immutable swapRouter;
    IUniswapV3Factory public immutable factory;
    INabatStaking public immutable staking;

    address public immutable CREATOR;

    uint256 public constant CREATOR_BPS = 500;     // 5%
    uint24 public constant FEE_TIER = 3000;        // 0.3%
    uint256 public constant AUTO_LP_BPS = 7000;    // 70%

    mapping(address => uint256) public collateralETH;
    mapping(address => uint256) public nusdDebt;
    mapping(address => uint256) public pairTokenId;

    event NUSDMinted(address indexed user, uint256 ethIn, uint256 nusdOut);
    event NUSDBurned(address indexed user, uint256 nusdAmount, uint256 ethOut);
    event Harvested(uint256 wethAmount, uint256 creatorCut, uint256 stakerAmount);

    constructor(
        IERC20Upgradeable _nabat,
        INUSD _nusd,
        INonfungiblePositionManager _positionManager,
        ISwapRouter _swapRouter,
        IUniswapV3Factory _factory,
        INabatStaking _staking,
        address _creator
    ) {
        NABAT = _nabat;
        nusd = _nusd;
        positionManager = _positionManager;
        swapRouter = _swapRouter;
        factory = _factory;
        staking = _staking;
        CREATOR = _creator;
        _disableInitializers();
    }

    function initialize() external initializer {
        __Ownable_init(msg.sender);
        __UUPSUpgradeable_init();
        __ReentrancyGuard_init();
    }

    /// @notice Mint NUSD with ETH collateral + 70% auto-LP
    function mintNUSD(uint256 minNusdOut) external payable nonReentrant {
        require(msg.value > 0, "No ETH");

        uint256 ethAmount = msg.value;
        uint256 nusdToMint = (ethAmount * 150) / 100; // 150% collateral
        require(nusdToMint >= minNusdOut, "Slippage");

        collateralETH[msg.sender] += ethAmount;
        nusdDebt[msg.sender] += nusdToMint;

        nusd.mint(msg.sender, nusdToMint);

        // 70% auto-LP
        uint256 lpNusd = (nusdToMint * AUTO_LP_BPS) / 10000;
        uint256 lpWeth = (ethAmount * AUTO_LP_BPS) / 10000;

        nusd.mint(address(this), lpNusd);
        WETH.deposit{value: lpWeth}();

        _addLiquidityNusdWeth(lpNusd, lpWeth);

        emit NUSDMinted(msg.sender, ethAmount, nusdToMint);
    }

    /// @notice Repay NUSD and get ETH back
    function repayNUSD(uint256 nusdAmount) external nonReentrant {
        require(nusdDebt[msg.sender] >= nusdAmount, "No debt");

        uint256 ethToReturn = (nusdAmount * 150) / 100;
        require(collateralETH[msg.sender] >= ethToReturn, "No collateral");

        nusd.burn(msg.sender, nusdAmount);

        nusdDebt[msg.sender] -= nusdAmount;
        collateralETH[msg.sender] -= ethToReturn;

        payable(msg.sender).transfer(ethToReturn);

        emit NUSDBurned(msg.sender, nusdAmount, ethToReturn);
    }

    function _addLiquidityNusdWeth(uint256 amountNusd, uint256 amountWeth) internal {
        nusd.approve(address(positionManager), amountNusd);
        WETH.safeApprove(address(positionManager), amountWeth);

        (int24 tickLower, int24 tickUpper) = _getDynamicRange();

        positionManager.mint(
            INonfungiblePositionManager.MintParams({
                token0: address(nusd) < address(WETH) ? address(nusd) : address(WETH),
                token1: address(nusd) < address(WETH) ? address(WETH) : address(nusd),
                fee: FEE_TIER,
                tickLower: tickLower,
                tickUpper: tickUpper,
                amount0Desired: address(nusd) < address(WETH) ? amountNusd : amountWeth,
                amount1Desired: address(nusd) < address(WETH) ? amountWeth : amountNusd,
                amount0Min: 0,
                amount1Min: 0,
                recipient: address(this),
                deadline: block.timestamp + 300
            })
        );
    }

    function _getDynamicRange() internal view returns (int24 lower, int24 upper) {
        address pool = factory.getPool(address(nusd), address(WETH), FEE_TIER);
        if (pool == address(0)) {
            lower = -887220;
            upper = 887220;
        } else {
            (, int24 tick, , , , , ) = IUniswapV3Pool(pool).slot0();
            int24 spacing = IUniswapV3Pool(pool).tickSpacing();
            lower = ((tick / spacing) - 80) * spacing;
            upper = ((tick / spacing) + 80) * spacing;
        }
    }

    /// @notice Harvest fees → 5% creator, 95% buy NABAT → staking
    function harvestAndReward() external nonReentrant {
        positionManager.collectAllFees(); // from all pools

        uint256 wethBalance = WETH.balanceOf(address(this));
        if (wethBalance == 0) return;

        uint256 creatorCut = (wethBalance * CREATOR_BPS) / 10000;
        uint256 stakerAmount = wethBalance - creatorCut;

        if (creatorCut > 0) WETH.safeTransfer(CREATOR, creatorCut);

        if (stakerAmount > 0) {
            WETH.safeApprove(address(swapRouter), stakerAmount);
            swapRouter.exactInputSingle(
                ISwapRouter.ExactInputSingleParams({
                    tokenIn: address(WETH),
                    tokenOut: address(NABAT),
                    fee: FEE_TIER,
                    recipient: address(staking),
                    deadline: block.timestamp + 300,
                    amountIn: stakerAmount,
                    amountOutMinimum: 0
                })
            );
            staking.distributeRewards(stakerAmount);
        }

        emit Harvested(wethBalance, creatorCut, stakerAmount);
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    receive() external payable {}
}
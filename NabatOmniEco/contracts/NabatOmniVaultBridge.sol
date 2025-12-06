// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/security/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC20/utils/SafeERC20Upgradeable.sol";

import "@uniswap/v3-periphery/contracts/interfaces/INonfungiblePositionManager.sol";
import "@uniswap/v3-periphery/contracts/interfaces/ISwapRouter.sol";

interface INabatStaking {
    function distributeRewards(uint256 nabatAmount) external;
}

interface INUSD {
    function mint(address to, uint256 amount) external;
}

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address owner) external view returns (uint256);
}

contract NabatOmniVaultBridge is Initializable, UUPSUpgradeable, Ownable2StepUpgradeable, ReentrancyGuardUpgradeable {
    using SafeERC20Upgradeable for IERC20Upgradeable;

    IWETH public WETH;
    IERC20Upgradeable public NABAT;
    INUSD public nusd;
    INonfungiblePositionManager public positionManager;
    ISwapRouter public swapRouter;
    INabatStaking public staking;

    address public CREATOR;

    uint256 public constant CREATOR_BPS = 500;     // 5%
    uint24 public constant FEE_TIER = 3000;        // 0.3%
    uint256 public constant AUTO_LP_BPS = 7000;    // 70%

    mapping(address => uint256) public collateralETH;
    mapping(address => uint256) public nusdDebt;
    mapping(address => uint256[]) public userLPs; // track user LP tokenIds

    event NUSDMinted(address indexed user, uint256 ethIn, uint256 nusdOut);
    event Harvested(address indexed user, uint256 wethAmount, uint256 creatorCut, uint256 stakerAmount);
    event LPMinted(address indexed user, uint256 tokenId, uint256 amount0, uint256 amount1);

    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _weth,
        address _nabat,
        address _nusd,
        address _positionManager,
        address _swapRouter,
        address _staking,
        address _creator
    ) external initializer {
        require(_weth != address(0), "WETH zero address");
        require(_nabat != address(0), "NABAT zero address");
        require(_nusd != address(0), "NUSD zero address");
        require(_positionManager != address(0), "PositionManager zero address");
        require(_swapRouter != address(0), "SwapRouter zero address");
        require(_staking != address(0), "Staking zero address");
        require(_creator != address(0), "Creator zero address");

        WETH = IWETH(_weth);
        NABAT = IERC20Upgradeable(_nabat);
        nusd = INUSD(_nusd);
        positionManager = INonfungiblePositionManager(_positionManager);
        swapRouter = ISwapRouter(_swapRouter);
        staking = INabatStaking(_staking);
        CREATOR = _creator;

        __Ownable2Step_init();
        __UUPSUpgradeable_init();
        __ReentrancyGuard_init();
    }

    function mintNUSD(uint256 minNusdOut) external payable nonReentrant {
        require(msg.value > 0, "No ETH");

        uint256 ethAmount = msg.value;
        uint256 nusdToMint = (ethAmount * 150) / 100;
        require(nusdToMint >= minNusdOut, "Slippage");

        collateralETH[msg.sender] += ethAmount;
        nusdDebt[msg.sender] += nusdToMint;

        nusd.mint(msg.sender, nusdToMint);

        uint256 lpNusd = (nusdToMint * AUTO_LP_BPS) / 10000;
        uint256 lpWeth = (ethAmount * AUTO_LP_BPS) / 10000;

        nusd.mint(address(this), lpNusd);
        WETH.deposit{value: lpWeth}();

        uint256 tokenId = _addLiquidityNusdWeth(lpNusd, lpWeth);
        userLPs[msg.sender].push(tokenId);

        uint256 userNusd = nusdToMint - lpNusd;
        if (userNusd > 0) nusd.mint(msg.sender, userNusd);

        emit NUSDMinted(msg.sender, ethAmount, nusdToMint);
    }

    function _addLiquidityNusdWeth(uint256 amountNusd, uint256 amountWeth) internal returns (uint256) {
        IERC20Upgradeable(address(nusd)).safeApprove(address(positionManager), 0);
        IERC20Upgradeable(address(nusd)).safeApprove(address(positionManager), amountNusd);

        IERC20Upgradeable(address(WETH)).safeApprove(address(positionManager), 0);
        IERC20Upgradeable(address(WETH)).safeApprove(address(positionManager), amountWeth);

        (int24 lower, int24 upper) = _getDynamicRange();

        INonfungiblePositionManager.MintParams memory params = INonfungiblePositionManager.MintParams({
            token0: address(nusd) < address(WETH) ? address(nusd) : address(WETH),
            token1: address(nusd) < address(WETH) ? address(WETH) : address(nusd),
            fee: FEE_TIER,
            tickLower: lower,
            tickUpper: upper,
            amount0Desired: address(nusd) < address(WETH) ? uint128(amountNusd) : uint128(amountWeth),
            amount1Desired: address(nusd) < address(WETH) ? uint128(amountWeth) : uint128(amountNusd),
            amount0Min: 0,
            amount1Min: 0,
            recipient: address(this),
            deadline: block.timestamp + 300
        });

        (uint256 tokenId, , , ) = positionManager.mint(params);

        emit LPMinted(msg.sender, tokenId, params.amount0Desired, params.amount1Desired);
        return tokenId;
    }

    function _getDynamicRange() internal pure returns (int24 lower, int24 upper) {
        lower = -887220;
        upper = 887220;
    }

    /// @notice Harvest fees for a single user
    function harvestAndRewardForUser(address user) public nonReentrant {
        _harvestAndReward(user);
    }

    /// @notice Harvest fees for multiple users in a batch
    function batchHarvestAndReward(address[] calldata userList) external nonReentrant onlyOwner {
        uint256 length = userList.length;
        require(length != 0, "No users provided");

        for (uint256 i = 0; i < length; ) {
            _harvestAndReward(userList[i]);
            unchecked { ++i; }
        }
    }

    /// @dev Internal function to handle fee collection and distribution
    function _harvestAndReward(address user) internal {
        uint256[] storage lpIds = userLPs[user];
        if (lpIds.length == 0) return;

        uint256 wethBalanceBefore = WETH.balanceOf(address(this));

        for (uint256 i = 0; i < lpIds.length; ) {
            uint256 tokenId = lpIds[i];
            INonfungiblePositionManager.CollectParams memory collectParams = INonfungiblePositionManager.CollectParams({
                tokenId: tokenId,
                recipient: address(this),
                amount0Max: type(uint128).max,
                amount1Max: type(uint128).max
            });
            positionManager.collect(collectParams);
            unchecked { ++i; }
        }

        uint256 wethBalance = WETH.balanceOf(address(this)) - wethBalanceBefore;
        if (wethBalance == 0) return;

        uint256 creatorCut = (wethBalance * CREATOR_BPS) / 10000;
        uint256 stakerAmount = wethBalance - creatorCut;

        if (creatorCut != 0) WETH.transfer(CREATOR, creatorCut);

        if (stakerAmount != 0) {
            WETH.approve(address(swapRouter), 0);
            WETH.approve(address(swapRouter), stakerAmount);

            swapRouter.exactInputSingle(
                ISwapRouter.ExactInputSingleParams({
                    tokenIn: address(WETH),
                    tokenOut: address(NABAT),
                    fee: FEE_TIER,
                    recipient: address(staking),
                    deadline: block.timestamp + 300,
                    amountIn: stakerAmount,
                    amountOutMinimum: 0,
                    sqrtPriceLimitX96: 0
                })
            );

            staking.distributeRewards(stakerAmount);
        }

        emit Harvested(user, wethBalance, creatorCut, stakerAmount);
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    receive() external payable {}
}

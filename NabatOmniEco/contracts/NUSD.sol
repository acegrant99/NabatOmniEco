// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

contract NUSD is Initializable, ERC20Upgradeable, OwnableUpgradeable {
    address public vault;

    modifier onlyVault() { require(msg.sender == vault, "Only vault"); _; }

    function initialize(address _vault) external initializer {
        __ERC20_init("Nabat USD", "NUSD");
        __Ownable_init(msg.sender);
        vault = _vault;
    }

    function mint(address to, uint256 amount) external onlyVault { _mint(to, amount); }
    function burn(address from, uint256 amount) external onlyVault { _burn(from, amount); }
}
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

contract CitizenNFT is ERC721, Ownable {
    uint256 public nextId = 1;
    mapping(uint256 => uint256) public boostBps; // 10000 = 100% boost

    constructor() ERC721("Nabat Citizen", "CITIZEN") Ownable(msg.sender) {}

    function mint(address to, uint256 boost) external onlyOwner {
        require(boost <= 20000, "Max 200% boost");
        uint256 id = nextId++;
        boostBps[id] = boost;
        _safeMint(to, id);
    }

    // Soulbound — block all transfers except mint
    function _beforeTokenTransfer(
        address from,
        address,
        uint256,
        uint256
    ) internal pure {
        require(from == address(0), "Nabat Citizen NFTs are soulbound");
    }
}
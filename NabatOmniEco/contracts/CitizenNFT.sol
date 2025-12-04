// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

contract CitizenNFT is ERC721, Ownable {
    uint256 public nextId = 1;
    mapping(uint256 => uint256) public boostBps; // 20000 = 200%

    constructor() ERC721("Nabat Citizen", "CITIZEN") Ownable(msg.sender) {}

    function mint(address to, uint256 _boostBps) external onlyOwner {
        uint256 id = nextId++;
        boostBps[id] = _boostBps;
        _safeMint(to, id);
    }

    function _beforeTokenTransfer(address from, address, uint256, uint256) pure internal override {
        require(from == address(0), "Soulbound");
    }
}
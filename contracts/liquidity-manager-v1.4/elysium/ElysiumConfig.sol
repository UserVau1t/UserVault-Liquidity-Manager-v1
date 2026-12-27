pragma solidity 0.8.30;

library ElysiumConfig {
    uint256 internal constant CHAIN = 99901;
    address internal constant MANAGER = 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1;
    address internal constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address internal constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address internal constant PRICING = 0x227Cd8c5A45AF67ef106746704a8c00730b448bE;
    uint256 internal constant USD_RATE = 1e30;
    uint256 internal constant OPEN_EXIT = 200_000;
    uint256 internal constant REBUILD = 300_000;
}

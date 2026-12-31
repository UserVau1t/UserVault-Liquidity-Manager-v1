pragma solidity 0.8.30;

library ArcConfig {
    uint256 internal constant CHAIN = 5042;
    address internal constant MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant USDC = 0x3600000000000000000000000000000000000000;
    uint256 internal constant SCALE = 1e12;
    uint256 internal constant USD_RATE = 1e30;
    uint256 internal constant OPEN_EXIT = 200_000;
    uint256 internal constant REBUILD = 300_000;

    function units(uint256 nativeValue) internal pure returns(uint256) {
        return nativeValue / SCALE + (nativeValue % SCALE == 0 ? 0 : 1);
    }
}

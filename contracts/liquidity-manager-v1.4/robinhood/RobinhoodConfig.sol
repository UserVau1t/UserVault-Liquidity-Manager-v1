pragma solidity 0.8.30;

library RobinhoodConfig {
    uint256 internal constant CHAIN = 4663;
    address internal constant MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant PRICING = 0xFDc0f76f423E848609188C5A22Ea9cE4698BAe78;
    uint256 internal constant USD_RATE = 1e30;
    uint256 internal constant OPEN_EXIT = 200_000;
    uint256 internal constant REBUILD = 300_000;
}

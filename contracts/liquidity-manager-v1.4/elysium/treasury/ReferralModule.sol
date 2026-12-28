pragma solidity >=0.8.30 <0.9.0;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface IReferralLedger {
    function treasury() external view returns(address);
}

interface IReferralBook {
    function referralBps() external view returns(uint16);
    function referrer(address payer) external view returns(address);
    function rootOf(address account) external view returns(address);
}

interface IReferralModule {
    function referralVault() external view returns(address);
    function schema() external pure returns(bytes32);
    function assess(address payer,address parent,uint256 gross) external view returns(uint256 reward);
}

contract ReferralModule is IReferralModule {
    error InvalidReferral();
    address public immutable referralVault;

    constructor(address ledger) {
        if(ledger==address(0))revert InvalidReferral();
        referralVault=ledger;
    }

    function schema() external pure returns(bytes32) {
        return keccak256("UserVault.ReferralLedger.v1");
    }

    function assess(address payer,address parent,uint256 gross) external view virtual returns(uint256) {
        if(payer==address(0)||gross==0)revert InvalidReferral();

        if(parent==address(0))return 0;
        IReferralLedger ledger=IReferralLedger(referralVault);
        if(parent==payer||parent==referralVault||parent==ledger.treasury()||parent==address(this))
            revert InvalidReferral();
        IReferralBook book=IReferralBook(ledger.treasury());
        address existing=book.referrer(payer);
        if(existing==address(0)){
            if(book.rootOf(payer)==book.rootOf(parent))revert InvalidReferral();
        }else if(existing!=parent)revert InvalidReferral();
        return Math.mulDiv(gross,book.referralBps(),10000);
    }
}

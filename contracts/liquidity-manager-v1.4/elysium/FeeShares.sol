pragma solidity 0.8.30;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

library FeeShares {
    bytes32 private constant SLOT=keccak256("uservault.protocol.feeShares");
    struct Book {
        uint256 queued;
        uint256 supply;
        mapping(address=>uint256) shares;
    }
    function _book(address token) private pure returns(Book storage b){
        bytes32 slot=keccak256(abi.encode(token,SLOT));
        assembly ("memory-safe"){b.slot:=slot}
    }
    function record(address token,address position,uint256 amount) internal {
        Book storage b=_book(token);
        uint256 previous=Currency.wrap(token).balanceOfSelf()-amount;
        uint256 minted=b.supply==0?amount*1e18:FullMath.mulDivRoundingUp(amount,b.supply,previous);
        b.shares[position]+=minted;
        b.supply+=minted;
        b.queued+=amount;
    }
    function redeem(address token,address position,uint256 quantity,uint256 due,uint256 balance) internal returns(uint256 sold){
        Book storage b=_book(token);
        uint256 shares=b.shares[position];
        uint256 used=quantity==due?shares:FullMath.mulDiv(shares,quantity,due);
        sold=FullMath.mulDiv(balance,used,b.supply);
        if(balance>=b.queued){
            uint256 maximum=balance-(b.queued-quantity);
            if(sold<quantity)sold=quantity;
            if(sold>maximum)sold=maximum;
        }
        b.shares[position]=shares-used;
        b.supply-=used;
        b.queued-=quantity;
    }
}

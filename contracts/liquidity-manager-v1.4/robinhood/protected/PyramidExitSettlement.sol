pragma solidity 0.8.30;

import {PyramidExitState} from "../delegate/PyramidExitState.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IProtectionLedgerProvider} from "./PyramidProtectionLedger.sol";
import {PyramidFeeSettlement,PyramidSurplus} from "../PyramidFeeSettlement.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PyramidReviewer} from "../PyramidAuthority.sol";
import {NetTransfer} from "../NetTransfer.sol";

interface IWrappedExit {function withdraw(uint256 amount) external;}

abstract contract PyramidExitSettlement is PyramidExitState {
    event ProtectiveGasSurplus(uint256 amount);

    function _exchange(IPoolManager m,PoolKey[] memory path,Currency input,Currency output,uint256 amount,bool exactIn)
        private returns(uint256 result)
    {
        address module=address(IProtectionLedgerProvider(address(this)).protectionLedger().feeSettlement());
        (bool ok,bytes memory data)=module.delegatecall(abi.encodeCall(PyramidFeeSettlement.routeUnlocked,
            (m,path,input,output,amount,exactIn,false,address(this))));
        if(!ok){assembly("memory-safe"){revert(add(data,32),mload(data))}}
        return abi.decode(data,(uint256));
    }
    function _fundGas(IPoolManager m,Currency c,PoolKey[] memory path,uint256 rate,uint256 budget,uint256 remaining)
        private returns(uint256 spent,uint256 obtained)
    {
        if(budget==0||remaining==0)return(0,0);
        if(c.isAddressZero()||c==_wrapped()){
            spent=budget<remaining?budget:remaining;
            if(!c.isAddressZero())IWrappedExit(Currency.unwrap(c)).withdraw(spent);
            return(spent,spent);
        }
        if(rate==0||path.length==0||FullMath.mulDiv(budget,1 ether,rate)==0)return(0,0);
        Currency native=Currency.wrap(address(0));
        uint256 cap=FullMath.mulDivRoundingUp(remaining,rate,1 ether);
        if(budget>=cap){
            spent=_exchange(m,path,c,native,remaining,false);
            if(spent>cap)revert Slippage();
            return(spent,remaining);
        }
        obtained=_exchange(m,path,c,native,budget,true);
        if(obtained<FullMath.mulDivRoundingUp(budget,1 ether,rate))revert Slippage();
        return(budget,obtained);
    }
    function _payExit(IPoolManager m,ExitOrder memory w,Pair memory principal,Pair memory earned,uint256 value,uint8 mode) internal {
        uint256 gasCost=uint256(w.units)*tx.gasprice;
        if(gasCost==0||tx.gasprice>w.maxGasPrice)revert InvalidInput();
        uint256[4] memory budgets=[earned.x,earned.y,principal.x,principal.y];
        uint256[4] memory spent;
        uint256 gasFunds;
        for(uint256 i;i<4&&gasFunds<gasCost;++i){
            uint256 side=i%2;
            (uint256 debit,uint256 out)=_fundGas(m,side==0?key.currency0:key.currency1,w.gasPath[side],
                w.maxAssetPerNative[side],budgets[i],gasCost-gasFunds);
            if(debit!=0)PyramidReviewer(reviewer).gasConversion(address(this),Currency.unwrap(side==0?key.currency0:key.currency1),debit,out);
            if(debit>budgets[i])revert BadSettlement();
            spent[i]=debit;
            gasFunds+=out;
        }
        if(gasFunds<gasCost)revert InsufficientFee();
        Currency native=Currency.wrap(address(0));

        if(gasFunds>gasCost){
            PyramidSurplus.pay(owner,gasFunds-gasCost,_wrapped());
            emit ProtectiveGasSurplus(gasFunds-gasCost);
        }
        uint256[2] memory net=[principal.x+earned.x-spent[0]-spent[2],principal.y+earned.y-spent[1]-spent[3]];
        uint256 out0; uint256 out1;
        if(mode==1){
            out0=NetTransfer.send(key.currency0,owner,net[0]);
            out1=NetTransfer.send(key.currency1,owner,net[1]);
        }else{
            Currency target=mode==2?native:_stable();
            for(uint256 i;i<2;i++){
                if(net[i]==0)continue;
                Currency c=i==0?key.currency0:key.currency1;
                if(c==_wrapped()&&target.isAddressZero()){
                    IWrappedExit(Currency.unwrap(c)).withdraw(net[i]);out0+=net[i];continue;
                }
                out0+=c==target?net[i]:_exchange(m,w.payoutPath[i],c,target,net[i],true);
            }
            PyramidReviewer(reviewer).checkExit(address(this),net,Currency.unwrap(target),out0);
            if(out0==0||w.minOut==0||out0<w.minOut)revert Slippage();
            target.transfer(owner,out0);
        }
        exitPaid=out0;
        emit ProtectiveExit(w.stop,mode,value,gasCost,spent[0],spent[1],spent[2],spent[3],out0,out1);
    }
}

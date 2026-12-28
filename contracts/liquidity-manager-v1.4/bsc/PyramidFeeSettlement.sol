pragma solidity 0.8.30;

import {ProtocolFee,IProtocolFee} from "./ProtocolFee.sol";

import {BscConfig} from "./BscConfig.sol";
import {BscPancakeRoutes} from "./bsc/BscPancakeRoutes.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PyramidReviewer} from "./PyramidAuthority.sol";
import {NetTransfer} from "./NetTransfer.sol";

interface IWrappedNative {function withdraw(uint256) external;function deposit() external payable;}
library PyramidSurplus {
    event WrappedGasSurplus(address indexed currency,uint256 amount);

    function pay(address recipient,uint256 amount,Currency wrapped) internal {
        (bool paid,)=payable(recipient).call{value:amount,gas:50000}("");
        if(paid)return;
        IWrappedNative(Currency.unwrap(wrapped)).deposit{value:amount}();
        wrapped.transfer(recipient,amount);
        emit WrappedGasSurplus(Currency.unwrap(wrapped),amount);
    }
}

interface IFeeRecorder {function recordFee(address position,address token,uint256 amount) external;}
interface IFeePosition {
    function recovery() external view returns(address);
    function marketKey() external view returns(PoolKey memory);
    function authority() external view returns(IFeeRecorder);
    function treasury() external view returns(address);
    function reviewer() external view returns(address);
    function owner() external view returns (address);
    function fees() external view returns (uint256,uint256);
    function takeFee(bool first,uint256 amount) external;
    function accountClaim(uint256 amount0,uint256 amount1) external;
    function reinvest(uint256 amount0,uint256 amount1,uint160 low,uint160 high,uint64 deadline,uint256 revision,bytes calldata route) external returns(uint256,uint256);
}

contract PyramidFeeSettlement {
    bytes4 internal constant GAS_PATH=bytes4(keccak256("PyramidFeeGasPath"));
    address private immutable self = address(this);
    BscPancakeRoutes public immutable pancakeRoutes = new BscPancakeRoutes();
    struct Terms {
        uint8 mode;
        uint16 reinvestBps;
        uint160 low;
        uint160 high;
        uint64 deadline;
        uint256 revision;
        uint256 payoutRate;
        uint256 minUsd;
        uint256 minClaimOut;
    }
    error Limit();
    error Shortfall();
    event ClaimServiceFee(address indexed position,address indexed token,uint256 gross,uint256 fee);
    event ReinvestServiceFee(address indexed position,address indexed token,uint256 gross,uint256 fee);
    event Reinvested(address indexed position,uint256 amount0,uint256 amount1);
    event RebuildGasSurplus(uint256 nativeAmount,uint256 sourceAmount);
    event ReinvestRemainder(address indexed position,address indexed token,uint256 net,uint256 fee);

    function _service(IFeePosition pos,address treasury,Currency token,uint256 service) private {
        if(service==0)return;
        address stable=BscConfig.USDT;
        if(Currency.unwrap(token)==stable){token.transfer(treasury,service);return;}
        IFeeRecorder reserve=pos.authority();
        service=NetTransfer.send(token,address(reserve),service);
        reserve.recordFee(address(pos),Currency.unwrap(token),service);
    }
    event EarnedFeeCharged(uint256 fee0,uint256 fee1);
    function sendService(uint256 x,uint256 y) external {
        if(address(this)==self)revert Limit();
        IFeePosition pos=IFeePosition(address(this));
        PoolKey memory key=pos.marketKey();
        address treasury=pos.treasury();
        _service(pos,treasury,key.currency0,x);
        _service(pos,treasury,key.currency1,y);
        emit EarnedFeeCharged(x,y);
    }

    function process(IPoolManager manager,address treasury,IFeePosition pos,PoolKey calldata key,Terms memory t,bytes calldata plan)
        external returns (Currency target,uint256 amount)
    {
        if(address(this)==self || (t.mode<=2 && t.minClaimOut==0)) revert Limit();
        (,PoolKey[][2] memory paths)=abi.decode(plan,(uint256[2],PoolKey[][2]));
        uint256[2] memory rates=PyramidReviewer(pos.reviewer()).rates(address(pos),Currency.unwrap(key.currency0),Currency.unwrap(key.currency1));
        Currency stable=Currency.wrap(BscConfig.USDT);
        target=t.mode==1?Currency.wrap(address(0)):stable;
        t.payoutRate=t.mode<=2?PyramidReviewer(pos.reviewer()).rootRate(Currency.unwrap(target)):1e18;
        Currency[2] memory tokens=[key.currency0,key.currency1];
        uint256[2] memory total;
        (total[0],total[1])=pos.fees();
        uint256[2] memory invest;
        uint256[2] memory claim;
        for(uint256 i;i<2;++i){
            if(total[i]!=0&&rates[i]==0)revert Limit();
            invest[i]=FullMath.mulDiv(total[i],t.reinvestBps,10000);
            claim[i]=total[i]-invest[i];
        }
        uint256 investedUsd;
        uint256 claimedUsd;
        uint256[2] memory netInvest;
        uint256[2] memory remainder;
        uint16 bps=IProtocolFee(pos.recovery()).protocolFeeBps();
        for(uint256 i;i<2;++i){
            netInvest[i]=ProtocolFee.net(invest[i],bps);
        }
        if(netInvest[0]!=0||netInvest[1]!=0){
            (uint256 left0,uint256 left1)=pos.reinvest(netInvest[0],netInvest[1],t.low,t.high,t.deadline,t.revision+1,"");
            netInvest[0]-=left0;netInvest[1]-=left1;
        }
        if(netInvest[0]!=0||netInvest[1]!=0)emit Reinvested(address(pos),netInvest[0],netInvest[1]);
        for(uint256 i;i<2;++i){
            uint256 service=ProtocolFee.reinvestFee(netInvest[i],invest[i],bps);
            if(service!=0){
                if(_take(pos,tokens[i],i==0,service)!=service)revert Limit();
                _service(pos,treasury,tokens[i],service);
            }
            if(netInvest[i]!=0)emit ReinvestServiceFee(address(pos),Currency.unwrap(tokens[i]),netInvest[i]+service,service);
            remainder[i]=invest[i]-netInvest[i]-service;
            investedUsd+=FullMath.mulDiv(netInvest[i],rates[i],1 ether);
        }
        if((claim[0]|claim[1]|remainder[0]|remainder[1])!=0)pos.accountClaim(claim[0]+remainder[0],claim[1]+remainder[1]);
        uint256 refundUsd;
        for(uint256 i;i<2;++i){
            uint256 gross=remainder[i];
            if(gross==0)continue;
            gross=_take(pos,tokens[i],i==0,gross);
            uint256 service=ProtocolFee.fee(gross,bps);
            if(service!=0)_service(pos,treasury,tokens[i],service);
            uint256 net=NetTransfer.send(tokens[i],pos.owner(),gross-service);
            refundUsd+=FullMath.mulDiv(net,rates[i],1 ether);
            emit ReinvestRemainder(address(pos),Currency.unwrap(tokens[i]),net,service);
        }
        for(uint256 i;i<2;++i){
            uint256 qty=claim[i];
            if(qty==0)continue;
            uint256 gotFee=_take(pos,tokens[i],i==0,qty);
            if(t.mode!=3&&gotFee!=qty)revert Limit();
            qty=gotFee;
            if(t.mode==3){
                uint256 net=_pay(pos,treasury,tokens[i],qty,bps);
                claimedUsd+=FullMath.mulDiv(net,rates[i],1 ether);
            }else{
                uint256 got=_convert(manager,tokens[i],target,qty,paths[i]);
                if(got+1<FullMath.mulDiv(qty,rates[i]*(10000-PyramidReviewer(pos.reviewer()).CONVERSION_BPS()),t.payoutRate*10000))revert Limit();
                amount+=got;
            }
        }
        if(t.mode==4||t.mode==3){

            amount=FullMath.mulDiv(t.mode==4?investedUsd+refundUsd:claimedUsd,1 ether,t.payoutRate);
        }else{
            amount=_pay(pos,treasury,target,amount,bps);
            claimedUsd=FullMath.mulDiv(amount,t.payoutRate,1 ether);
        }
        if(amount<t.minClaimOut||investedUsd+claimedUsd+refundUsd<t.minUsd)revert Shortfall();
    }

    function _take(IFeePosition pos,Currency c,bool first,uint256 gross) private returns(uint256) {
        uint256 beforeAmount=c.balanceOfSelf();
        pos.takeFee(first,gross);
        return NetTransfer.credit(c,address(this),beforeAmount,gross);
    }

    function _pay(IFeePosition pos,address treasury,Currency token,uint256 gross,uint16 bps) private returns(uint256){
        if(gross==0)return 0;
        uint256 service=ProtocolFee.fee(gross,bps);
        _service(pos,treasury,token,service);
        uint256 received=NetTransfer.send(token,pos.owner(),gross-service);
        emit ClaimServiceFee(address(pos),Currency.unwrap(token),gross,service);
        return received;
    }

    function wrappedNative() public view returns(Currency){
        return Currency.wrap(BscConfig.WBNB);
    }
    function _marketInput(Currency input,PoolKey memory first,Currency wrapped) private pure returns(Currency){
        if(input==first.currency0||input==first.currency1)return input;
        if(input.isAddressZero()&&(first.currency0==wrapped||first.currency1==wrapped))return wrapped;
        if(input==wrapped&&first.currency0.isAddressZero())return Currency.wrap(address(0));
        revert Limit();
    }
    function _bridgeInput(Currency input,Currency from,Currency wrapped,uint256 qty) private {
        if(input==from)return;
        if(input.isAddressZero())IWrappedNative(Currency.unwrap(wrapped)).deposit{value:qty}();
        else IWrappedNative(Currency.unwrap(wrapped)).withdraw(qty);
    }
    function _counter(PoolKey memory key,Currency source) private pure returns(Currency){
        return key.currency0==source?key.currency1:key.currency0;
    }
    function _settleInput(IPoolManager manager,Currency token,uint256 qty) private {
        manager.sync(token);
        if(!token.isAddressZero())token.transfer(address(manager),qty);
        if(manager.settle{value:token.isAddressZero()?qty:0}()!=qty)revert Shortfall();
    }

    function routeUnlocked(IPoolManager manager,PoolKey[] calldata path,Currency input,Currency output,
        uint256 quantity,bool exactIn,bool deferDebt,address recipient) external returns(uint256 result){
        return _routeUnlocked(manager,path,input,output,quantity,exactIn,deferDebt,recipient);
    }
    function _pancake(PoolKey[] memory path,Currency input,Currency output,uint256 quantity,bool exactIn,
        bool deferDebt,address recipient) private returns(uint256){
        (bool ok,bytes memory data)=address(pancakeRoutes).delegatecall(abi.encodeCall(
            BscPancakeRoutes.exchange,(path,input,output,quantity,exactIn,deferDebt,recipient)));
        if(!ok)assembly("memory-safe"){revert(add(data,32),mload(data))}
        return abi.decode(data,(uint256));
    }
    function _routeUnlocked(IPoolManager manager,PoolKey[] memory path,Currency input,Currency output,
        uint256 quantity,bool exactIn,bool deferDebt,address recipient) private returns(uint256 result){
        if(address(this)==self||input==output||path.length>2||quantity==0)revert Limit();
        if(path.length!=0&&address(path[0].hooks)!=address(0))
            return _pancake(path,input,output,quantity,exactIn,deferDebt,recipient);
        Currency wrapped=wrappedNative();
        if(path.length==0){
            if(!(input==wrapped)||!output.isAddressZero())revert Limit();
            if(deferDebt)manager.take(wrapped,address(this),quantity);
            IWrappedNative(Currency.unwrap(wrapped)).withdraw(quantity);
            if(recipient!=address(this))output.transfer(recipient,quantity);
            return quantity;
        }
        Currency from=_marketInput(input,path[0],wrapped);
        bool bridgeInput=!(input==from);
        Currency intermediate=_counter(path[0],from);
        Currency next=path.length==2?_marketInput(intermediate,path[1],wrapped):intermediate;
        Currency to=path.length==2?_counter(path[1],next):intermediate;
        uint256 middleQuantity;
        if(!(to==output)&&(!output.isAddressZero()||!(to==wrapped)))revert Limit();
        Currency cursor=exactIn?from:to;result=quantity;
        for(uint256 i;i<path.length;++i){
            if(i==1&&!(intermediate==next)){
                middleQuantity=result;
                cursor=exactIn?next:intermediate;
            }
            PoolKey memory hop=path[exactIn?i:path.length-1-i];
            if(address(hop.hooks)!=address(0)||hop.currency0>=hop.currency1||hop.tickSpacing<=0||hop.fee>=1000000||
                (!(hop.currency0==cursor)&&!(hop.currency1==cursor))||result>uint128(type(int128).max))revert Limit();
            bool forward=exactIn?cursor==hop.currency0:cursor==hop.currency1;
            BalanceDelta d=manager.swap(hop,SwapParams(forward,exactIn?-int256(result):int256(result),
                forward?TickMath.MIN_SQRT_PRICE+1:TickMath.MAX_SQRT_PRICE-1),"");
            int256 paid=forward?d.amount0():d.amount1();int256 got=forward?d.amount1():d.amount0();
            if(paid>=0||got<=0||(exactIn?uint256(-paid)!=result:uint256(got)!=result))revert Shortfall();
            result=exactIn?uint256(got):uint256(-paid);
            cursor=cursor==hop.currency0?hop.currency1:hop.currency0;
        }
        if(!(cursor==(exactIn?to:from)))revert Limit();
        uint256 debit=exactIn?quantity:result;
        uint256 credit=exactIn?result:quantity;
        if(bridgeInput){
            if(deferDebt)manager.take(input,address(this),debit);
            _bridgeInput(input,from,wrapped,debit);
        }
        if(!deferDebt||bridgeInput)_settleInput(manager,from,debit);
        if(middleQuantity!=0){
            manager.take(intermediate,address(this),middleQuantity);
            _bridgeInput(intermediate,next,wrapped,middleQuantity);
            _settleInput(manager,next,middleQuantity);
        }
        if(to==output){
            manager.take(to,recipient,credit);
        }else{
            manager.take(to,address(this),credit);
            IWrappedNative(Currency.unwrap(to)).withdraw(credit);
            if(recipient!=address(this))output.transfer(recipient,credit);
        }
    }
    struct RebuildSources {
        bytes tariff;
        PoolKey[] primary;
        PoolKey[] secondary;
        uint256 inputCap;
        uint256 minNative;
    }
    function _nativeOut(IPoolManager manager,Currency input,PoolKey[] memory path,uint256 qty,bool exactIn,address executor)
        private returns(uint256){
        if(qty==0)return 0;
        if(input.isAddressZero()){manager.take(input,executor,qty);return qty;}
        return _routeUnlocked(manager,path,input,Currency.wrap(address(0)),qty,exactIn,true,executor);
    }

    function buyRebuildGas(IPoolManager manager,PoolKey calldata key,bool first,uint256 cost,uint256 secondaryFees,
        uint256 policyCap,address executor,bytes calldata encoded)
        external returns(uint256 primarySpent,uint256 secondarySpent,uint256 credit,uint256 ownerInput,bytes memory tariff){
        if(address(this)==self)revert Limit();
        (,RebuildSources memory r)=abi.decode(encoded,(bytes4,RebuildSources));
        if(r.inputCap==0||r.inputCap>policyCap||r.minNative==0)revert Limit();
        Currency other=first?key.currency1:key.currency0;
        uint256 available=secondaryFees<r.inputCap?secondaryFees:r.inputCap;
        uint256 floor=FullMath.mulDiv(r.minNative,available,r.inputCap);
        if(floor>=cost){
            secondarySpent=_nativeOut(manager,other,r.secondary,cost,false,executor);
            if(secondarySpent>FullMath.mulDivRoundingUp(cost,r.inputCap,r.minNative)||secondarySpent>available)revert Shortfall();
            credit=cost;
        }else if(floor!=0){
            secondarySpent=available;
            uint256 received=_nativeOut(manager,other,r.secondary,available,true,address(this));
            if(received<floor)revert Shortfall();
            credit=received<cost?received:cost;
            Currency native=Currency.wrap(address(0));
            native.transfer(executor,credit);
            if(received>credit){
                uint256 surplus=received-credit;
                PyramidSurplus.pay(IFeePosition(address(this)).owner(),surplus,wrappedNative());
                ownerInput=FullMath.mulDiv(secondarySpent,surplus,received);
                emit RebuildGasSurplus(surplus,ownerInput);
            }
        }
        primarySpent=_nativeOut(manager,first?key.currency0:key.currency1,r.primary,cost-credit,false,executor);
        tariff=r.tariff;
    }
    function buyGas(IPoolManager manager,IFeePosition pos,Currency src,bool first,uint256 cost,uint256 cap,bytes calldata plan) external returns(uint256){
        if(address(this)==self)revert Limit();
        (,,PoolKey[] memory path)=abi.decode(plan,(uint256[2],PoolKey[][2],PoolKey[]));
        if(src==wrappedNative()&&path.length==0){
            if(cost>cap)revert Shortfall();
            pos.takeFee(first,cost);IWrappedNative(Currency.unwrap(src)).withdraw(cost);return cost;
        }
        if(path.length==0||path.length>2||cost>uint128(type(int128).max))revert Limit();
        bytes memory result=manager.unlock(abi.encodePacked(GAS_PATH,abi.encode(pos,src,first,cost,cap,path)));
        return abi.decode(result,(uint256));
    }

    function settleGas(IPoolManager manager,bytes calldata data) external returns(uint256 used){
        if(address(this)==self)revert Limit();
        (IFeePosition pos,Currency src,bool first,uint256 cost,uint256 cap,PoolKey[] memory path)=
            abi.decode(data,(IFeePosition,Currency,bool,uint256,uint256,PoolKey[]));
        if(src.isAddressZero())revert Limit();
        used=_routeUnlocked(manager,path,src,Currency.wrap(address(0)),cost,false,true,address(this));
        if(used>cap)revert Shortfall();
        pos.takeFee(first,used);
        _settleInput(manager,src,used);
    }
    function _convert(IPoolManager manager,Currency src,Currency dst,uint256 qty,PoolKey[] memory path) private returns(uint256){
        if(dst.isAddressZero()&&src==wrappedNative()&&path.length==0){IWrappedNative(Currency.unwrap(src)).withdraw(qty);return qty;}
        if(path.length>2 || ((src==dst)!=(path.length==0)))revert Limit();
        if(path.length!=0&&address(path[0].hooks)!=address(0))
            return _pancake(path,src,dst,qty,true,false,address(this));
        Currency current=src;
        if(path.length>0){
            current=_marketInput(src,path[0],wrappedNative());
            _bridgeInput(src,current,wrappedNative(),qty);
        }
        for(uint256 i;i<path.length;++i){
            PoolKey memory hop=path[i];
            Currency from=_marketInput(current,hop,wrappedNative());
            _bridgeInput(current,from,wrappedNative(),qty);current=from;
            if(address(hop.hooks)!=address(0)||!(Currency.unwrap(hop.currency0)<Currency.unwrap(hop.currency1))||hop.tickSpacing<=0||hop.fee>=1_000_000||
               (!(current==hop.currency0)&&!(current==hop.currency1))||qty>uint128(type(int128).max))revert Limit();
            bool first=current==hop.currency0;
            current=first?hop.currency1:hop.currency0;
            if(current==src)revert Limit();

            (,qty)=abi.decode(manager.unlock(abi.encode(hop,first,-int256(qty),qty,address(0),false)),(uint256,uint256));
        }
        if(dst.isAddressZero()&&current==wrappedNative())IWrappedNative(Currency.unwrap(current)).withdraw(qty);
        else if(!(current==dst))revert Limit();
        return qty;
    }
}

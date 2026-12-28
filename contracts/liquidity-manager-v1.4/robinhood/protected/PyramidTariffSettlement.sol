pragma solidity 0.8.30;

import {ProtocolFee,IProtocolFee} from "../ProtocolFee.sol";

import {RobinhoodConfig} from "../RobinhoodConfig.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams,SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PyramidMath} from "../elysium-v9/PyramidMath.sol";
import {PyramidFeeSettlement} from "../PyramidFeeSettlement.sol";
import {PyramidFlatTariff} from "../PyramidFlatTariff.sol";
import {PyramidExitState} from "../delegate/PyramidExitState.sol";
import {PyramidPayout,IExitPosition} from "./PyramidPayout.sol";
import {IProtectionLedgerProvider} from "./PyramidProtectionLedger.sol";
import {PyramidReviewer} from "../PyramidAuthority.sol";

interface IAlignment {function align(PoolKey calldata,uint160,uint160,uint32,uint32,bool,int24,int24,uint160,bool) external returns(uint160);}

interface IRebuildGas {
    function fundRebuildGas(bytes calldata authorization) external returns(uint256 short0,uint256 short1);
    function linearRebalanceDue(uint160 price) external view returns(bool);
}

contract PyramidTariffSettlement is PyramidExitState {
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    IPoolManager transient private manager;
    IAlignment transient private executor;
    address transient private treasury;
    address immutable private implementation=address(this);
    PyramidMath immutable private planner=PyramidMath(msg.sender);
    bytes4 private constant RANGE=bytes4(keccak256("PyramidRebalanceRange"));
    function _checkRange() private view {
        if(triggerDown==0&&triggerUp==0)return;
        uint32 minimum=config.nearPct==100?1:100;
        if(triggerDown<minimum||triggerUp<minimum||triggerDown>=config.down||triggerUp>=config.up)revert InvalidInput();
    }
    function _setTrigger(uint32 down,uint32 up) private {
        triggerDown=down;
        triggerUp=up;
        emit RebalanceRangeChanged(down,up);
    }
    function setRebalanceRange(uint32 down,uint32 up) external {
        if(address(this)==implementation||msg.sender!=owner||closed)revert Unauthorized();
        _setTrigger(down,up);
        _checkRange();
        ++revision;
        emit Automation(keeper,reviewer);
    }
    function _trigger(uint160 price) private view returns(bool reset,bool due){
        if(config.nearPct!=100){
            PyramidMath.Range memory r=config;
            if(triggerDown!=0){r.lowerBps=triggerDown;r.upperBps=triggerUp;}
            return planner.trigger(r,anchor,lastRebuild,price);
        }
        due=IRebuildGas(address(this)).linearRebalanceDue(price);
        reset=due;
    }
    function _price() private view returns(uint160 p){(p,,,)=manager.getSlot0(key.toId());}
    event EarnedFeeCharged(uint256 fee0,uint256 fee1);
    function _sendPair(address to,uint256 x,uint256 y) private {
        if(x!=0)key.currency0.transfer(to,x);
        if(y!=0)key.currency1.transfer(to,y);
    }
    function _recordPayout(uint160 price,uint256 x,uint256 y) private {
        Pair memory v=principalAt(price);
        uint256 retained0=v.x+idle.x+fees.x;
        uint256 retained1=v.y+idle.y+fees.y;
        IProtectionLedgerProvider(address(this)).protectionLedger().record(retained0+x,retained1+y,retained0,retained1);
    }
    function _modify(PoolKey memory market,PyramidMath.Leg memory leg,int256 delta) private returns(BalanceDelta principal){
        (BalanceDelta total,BalanceDelta earned)=manager.modifyLiquidity(market,
            ModifyLiquidityParams(leg.lower,leg.upper,delta,bytes32(0)),"");
        if(earned.amount0()<0||earned.amount1()<0)revert BadSettlement();
        if(earned.amount0()!=0)fees.x+=uint128(earned.amount0());
        if(earned.amount1()!=0)fees.y+=uint128(earned.amount1());
        principal=total-earned;
    }
    function _mintBand(PoolKey memory market,PyramidMath.Leg memory leg,uint128 liquidity) private returns(Pair memory paid){
        BalanceDelta d=_modify(market,leg,int256(uint256(liquidity)));
        if(d.amount0()>0||d.amount1()>0)revert BadSettlement();
        paid=Pair(uint256(-int256(d.amount0())),uint256(-int256(d.amount1())));
    }
    function _burn(PoolKey memory market,PyramidMath.Leg memory leg) private returns(Pair memory v){
        BalanceDelta d=_modify(market,leg,-int256(uint256(leg.liquidity)));
        if(d.amount0()<0||d.amount1()<0)revert BadSettlement();
        v=Pair(uint128(d.amount0()),uint128(d.amount1()));
    }
    function _deposit(Pair memory a,uint160 p) private returns(Pair memory refund){
        PyramidMath.Plan memory plan=planner.build(config,anchor,p,a.x,a.y);
        if(plan.legs.length==0||(a.x!=0&&plan.used0==0)||(a.y!=0&&plan.used1==0))revert NoRoom();
        targetBands=uint32(plan.legs.length);
        Pair memory spent;
        PoolKey memory market=key;
        for(uint256 i;i<plan.legs.length;++i){
            PyramidMath.Leg memory leg=plan.legs[i];
            Pair memory paid=_mintBand(market,leg,leg.liquidity);
            spent.x+=paid.x;spent.y+=paid.y;
            legs.push(leg);
        }
        if(spent.x!=plan.used0||spent.y!=plan.used1)revert BadSettlement();
        refund=Pair(a.x-plan.used0,a.y-plan.used1);
        emit Deposited(plan.used0,plan.used1);
    }

    function principalAt(uint160 p) private view returns(Pair memory total){
        (total.x,total.y)=planner.principal(legs,p);
    }
    function _rebuild(uint160 p,bool reset,Pair memory debit) private {
        if(lastBlock==block.number)revert NotDue();
        if(reset)anchor=p;
        lastRebuild=p;lastBlock=block.number;
        _redistribute(p,reset,debit);
        emit Rebuilt(p,reset);
    }
    function _redistribute(uint160 p,bool reset,Pair memory debit) private {
        uint256 covered0=idle.x<debit.x?idle.x:debit.x;
        uint256 covered1=idle.y<debit.y?idle.y:debit.y;
        idle.x-=covered0;idle.y-=covered1;debit.x-=covered0;debit.y-=covered1;

        Pair memory available=principalAt(p);
        available.x-=debit.x;available.y-=debit.y;
        bool both=config.nearPct==100||!reset||legs.length==0;
        if(both||available.x!=0)available.x+=idle.x;
        if(both||available.y!=0)available.y+=idle.y;
        PyramidMath.Plan memory plan=planner.build(config,anchor,p,available.x,available.y);
        _apply(plan,debit);
    }

    function _apply(PyramidMath.Plan memory plan,Pair memory debit) private {
        if(plan.legs.length==0)revert NoRoom();
        targetBands=uint32(plan.legs.length);
        (uint128[] memory retained,uint128[] memory burns)=planner.matchBands(legs,plan.legs);
        if(tariffPayer==address(0)&&legs.length==plan.legs.length){
            bool changed;
            for(uint256 i;i<retained.length;++i)if(retained[i]==0){changed=true;break;}
            if(!changed)revert NotDue();
        }
        Pair memory freed;
        PoolKey memory market=key;
        for(uint256 i;i<legs.length;++i){
            if(burns[i]==0)continue;
            PyramidMath.Leg memory leg=legs[i];
            leg.liquidity=burns[i];
            Pair memory v=_burn(market,leg);
            freed.x+=v.x;freed.y+=v.y;
        }
        freed.x=freed.x+idle.x-debit.x;freed.y=freed.y+idle.y-debit.y;
        for(uint256 i;i<plan.legs.length;++i){
            PyramidMath.Leg memory leg=plan.legs[i];
            uint128 kept=retained[i];
            if(kept<leg.liquidity){
                Pair memory paid=_mintBand(market,leg,leg.liquidity-kept);
                freed.x-=paid.x;freed.y-=paid.y;
            }
            if(i<legs.length)legs[i]=plan.legs[i];else legs.push(plan.legs[i]);
        }
        while(legs.length>plan.legs.length)legs.pop();
        idle=freed;
    }
    function _topUp(Pair memory funds,uint160 price) private {
        Pair memory total=principalAt(price);

        idle.x+=funds.x;idle.y+=funds.y;
        PyramidMath.Plan memory plan=planner.fundingPlan(config,anchor,lastRebuild,price,total.x+idle.x,total.y+idle.y);

        uint160 low=TickMath.getSqrtPriceAtTick(plan.bottom);
        uint160 high=TickMath.getSqrtPriceAtTick(plan.top);
        if((funds.x!=0&&plan.used0==0)||(funds.y!=0&&plan.used1==0)||
           total.x+funds.x>plan.used0+SqrtPriceMath.getAmount0Delta(low,high,1,true)+plan.legs.length||
           total.y+funds.y>plan.used1+SqrtPriceMath.getAmount1Delta(low,high,1,true)+plan.legs.length)revert NoRoom();
        _apply(plan,Pair(0,0));
        emit Deposited(funds.x,funds.y);
    }
    function _reinvest(Pair memory funds,uint160 price) private returns(Pair memory leftover){
        uint256 x=funds.x;
        uint256 y=funds.y;
        uint128[] memory extra=IProtectionLedgerProvider(address(this)).protectionLedger().fixedTopUp(
            legs,price,config.nearPct==100?0:lastRebuild,x,y);
        PoolKey memory market=key;
        for(uint256 i;i<extra.length;++i){
            if(extra[i]==0)continue;
            Pair memory paid=_mintBand(market,legs[i],extra[i]);
            x-=paid.x;y-=paid.y;
            legs[i].liquidity+=extra[i];
        }
        leftover=Pair(x,y);
        fees.x+=x;fees.y+=y;
        emit Deposited(funds.x-x,funds.y-y);
    }
    function _withdraw(uint256 bps) private returns(Pair memory pay){
        PoolKey memory market=key;
        pay=Pair(idle.x*bps/10000,idle.y*bps/10000);
        idle.x-=pay.x;idle.y-=pay.y;
        for(uint256 i=legs.length;i>0;){
            PyramidMath.Leg memory leg=legs[--i];
            leg.liquidity=uint128(uint256(leg.liquidity)*bps/10000);
            if(leg.liquidity==0){_modify(market,leg,0);continue;}
            Pair memory v=_burn(market,leg);
            pay.x+=v.x;pay.y+=v.y;
            if(bps==10000)legs.pop();else legs[i].liquidity-=leg.liquidity;
        }
        if(bps!=10000&&pay.x==0&&pay.y==0)revert InvalidInput();
    }
    function _convert(Pair memory reward,uint256 minOut,uint160 p) private returns(Pair memory){
        bool sell=!config.inverse;
        uint256 amount=sell?reward.x:reward.y;
        if(amount==0){if(minOut!=0)revert Slippage();return reward;}
        if(minOut==0||amount>uint128(type(int128).max))revert Slippage();
        uint160 limit=sell?TickMath.MIN_SQRT_PRICE+1:TickMath.MAX_SQRT_PRICE-1;
        if(sell?p<=limit:p>=limit)revert Slippage();
        BalanceDelta d=manager.swap(key,SwapParams(sell,-int256(amount),limit),"");
        int256 input=sell?d.amount0():d.amount1();
        int256 out=sell?d.amount1():d.amount0();
        if(input!=-int256(amount)||out<int256(minOut)||out<=0||minOut>uint128(type(int128).max))revert Slippage();
        return sell?Pair(0,reward.y+uint256(out)):Pair(reward.x+uint256(out),0);
    }
    function _collect() private {
        PoolKey memory market=key;
        for(uint256 i;i<legs.length;++i)_modify(market,legs[i],0);
    }
    function _settle(Currency c) private {
        int256 delta=manager.currencyDelta(address(this),c);
        if(delta>0)manager.take(c,address(this),uint256(delta));
        if(delta<0){
            uint256 debt=uint256(-delta);
            manager.sync(c);
            if(!c.isAddressZero())c.transfer(address(manager),debt);
            if(manager.settle{value:c.isAddressZero()?debt:0}()!=debt)revert BadSettlement();
        }
    }
    function _flat(Pair memory assets,uint256 amount,bytes memory route) private returns(Pair memory debit){
        (bool ok,bytes memory result)=address(planner).delegatecall(abi.encodeCall(PyramidFlatTariff.settleTariff,
            (PyramidFlatTariff.Payment(manager,key.currency0,key.currency1,treasury,tariffPayer,[assets.x,assets.y],amount),route)));
        if(!ok){assembly("memory-safe"){revert(add(result,32),mload(result))}}
        (debit.x,debit.y)=abi.decode(result,(uint256,uint256));
        if(tariffPayer==address(0))PyramidReviewer(reviewer).checkFlat(address(this),amount,debit.x,debit.y);
    }

    bytes32 private constant GAS_INPUT_SLOT=keccak256("uservault.pyramid.rebuildGasInput");
    event RebuildGasFunded(bool indexed first,uint256 feeInput,uint256 principalInput,uint256 nativeCost);
    function fundRebuildGas(bytes calldata envelope) external returns(uint256 short0,uint256 short1){
        if(msg.sender!=address(this)||address(this)==implementation||address(manager)==address(0))revert Unauthorized();
        (bool first,uint24 fee,int24 spacing,uint256 cost,uint256 cap,bytes memory flatRoute,uint256 otherCap)=
            abi.decode(envelope[4:],(bool,uint24,int24,uint256,uint256,bytes,uint256));
        Currency token=first?key.currency0:key.currency1;
        uint256 spent=cost;
        uint256 secondaryCredit;
        if(bytes4(flatRoute)==bytes4(keccak256("PyramidRebuildBoth"))){
            address module=address(IProtectionLedgerProvider(address(this)).protectionLedger().feeSettlement());
            (bool ok,bytes memory result)=module.delegatecall(abi.encodeCall(PyramidFeeSettlement.buyRebuildGas,
                (manager,key,first,cost,first?fees.y:fees.x,otherCap,address(executor),flatRoute)));
            if(!ok){assembly("memory-safe"){revert(add(result,32),mload(result))}}
            uint256 secondarySpent;
            uint256 ownerInput;
            (spent,secondarySpent,secondaryCredit,ownerInput,flatRoute)=abi.decode(result,(uint256,uint256,uint256,uint256,bytes));
            if(first)fees.y-=secondarySpent;else fees.x-=secondarySpent;
            if(ownerInput!=0&&(protection.stopBase!=0||protection.takeBase!=0))_recordPayout(_price(),first?0:ownerInput,first?ownerInput:0);
            if(secondarySpent>ownerInput)PyramidReviewer(reviewer).gasConversion(address(this),Currency.unwrap(first?key.currency1:key.currency0),secondarySpent-ownerInput,secondaryCredit);
            if(secondarySpent!=0)emit RebuildGasFunded(!first,secondarySpent-ownerInput,0,secondaryCredit);
        }else if(token.isAddressZero()){
            manager.take(token,address(executor),cost);
        }else{
            PoolKey[] memory path;
            if(spacing==0&&fee==0){
                (flatRoute,path)=abi.decode(flatRoute,(bytes,PoolKey[]));
            }else{
                path=new PoolKey[](1);
                path[0].currency1=token;path[0].fee=fee;path[0].tickSpacing=spacing;
            }
            (bool routed,bytes memory data)=address(IProtectionLedgerProvider(address(this)).protectionLedger().feeSettlement()).delegatecall(abi.encodeCall(
                PyramidFeeSettlement.routeUnlocked,(manager,path,token,Currency.wrap(address(0)),cost,false,true,address(executor))));
            if(!routed){assembly("memory-safe"){revert(add(data,32),mload(data))}}
            spent=abi.decode(data,(uint256));
        }
        if(spent>cap)revert InsufficientFee();
        uint256 earned=first?fees.x:fees.y;
        uint256 covered=earned<spent?earned:spent;
        if(first)fees.x-=covered;else fees.y-=covered;
        bytes32 slot=GAS_INPUT_SLOT;
        assembly ("memory-safe"){tstore(slot,spent)}
        PyramidReviewer(reviewer).gasConversion(address(this),Currency.unwrap(token),spent,cost-secondaryCredit);
        emit RebuildGasFunded(first,covered,spent-covered,cost-secondaryCredit);
        short0=first?spent-covered:0;short1=first?0:spent-covered;
        Pair memory principal=principalAt(_price());
        principal.x+=idle.x;principal.y+=idle.y;
        if(short0>principal.x||short1>principal.y)revert InsufficientFee();
        Pair memory tariff=_flat(Pair(principal.x-short0,principal.y-short1),RobinhoodConfig.REBUILD,flatRoute);
        return(short0+tariff.x,short1+tariff.y);
    }

    function process(bytes calldata data,IPoolManager poolManager,IAlignment alignment,address recipient) external returns(Pair memory leftover){
        if(address(this)==implementation||msg.sender!=address(poolManager))revert Unauthorized();
        manager=poolManager;executor=alignment;treasury=recipient;
        (Action op,Pair memory a,uint256 arg,uint160 p,Limits memory lim)=abi.decode(data,(Action,Pair,uint256,uint160,Limits));
        bytes memory exitData;
        if(exitOperator!=address(0)){
            (,,,,,exitData)=abi.decode(data,(Action,Pair,uint256,uint160,Limits,bytes));
            if(op!=Action.Withdraw||arg!=10000)revert InvalidInput();
        }
        Pair memory debit;
        bool due;
        bool feesOnly=op==Action.Add&&arg==ADD_EARNED_FEES;
        if((op==Action.Open||op==Action.SetRange)&&bytes4(lim.tariffRoute)==RANGE){
            (,uint32 down,uint32 up,bytes memory route)=abi.decode(lim.tariffRoute,(bytes4,uint32,uint32,bytes));
            lim.tariffRoute=route;
            _setTrigger(down,up);
            if(op==Action.Open)_checkRange();
        }
        if(op==Action.Rebuild)(,due)=_trigger(p);
        if(op==Action.Open){
            debit=_flat(a,RobinhoodConfig.OPEN_EXIT,lim.tariffRoute);
            a.x-=debit.x;a.y-=debit.y;
        }else if(op==Action.Rebuild&&tariffPayer==address(0)&&bytes4(lim.tariffRoute)==bytes4(keccak256("PyramidRebuildGas"))){
            if(arg==0&&!due)revert NotDue();
            _collect();
            (debit.x,debit.y)=IRebuildGas(address(this)).fundRebuildGas(lim.tariffRoute);
        }else if(op==Action.SetRange||op==Action.Rebuild){
            Pair memory assets=principalAt(p);
            assets.x+=idle.x;assets.y+=idle.y;
            debit=_flat(assets,RobinhoodConfig.REBUILD,lim.tariffRoute);
        }
        if(op==Action.Open||op==Action.SetRange||op==Action.Rebuild){
            p=_price();
            if(p<lim.low||p>lim.high)revert Slippage();
        }
        Pair memory pay;Pair memory reward;
        Pair memory previouslyHeld=fees;
        Pair memory previousIdle=idle;
        Pair memory gross;
        bool protectedPosition=protection.stopBase!=0||protection.takeBase!=0;

        if(op==Action.Open){
            anchor=p;lastRebuild=p;lastBlock=block.number;
            pay=_deposit(a,p);
        }else if(op==Action.SetRange){
            bool changed=config.down!=a.x||config.up!=a.y;
            (bool outside,)=planner.trigger(config,anchor,lastRebuild,p);
            uint32 lowerBps=uint32(arg>>8);uint32 upperBps=uint32(arg>>40);
            config.lowerBps=lowerBps;config.upperBps=upperBps;
            config.down=uint32(a.x);
            config.up=uint32(a.y);
            config.nearPct=uint8(arg);
            _checkRange();
            _rebuild(p,config.nearPct==100||changed||outside,debit);
            emit RangeChanged(config.down,config.up,anchor);
            emit ConcentrationChanged(config.nearPct);
        }else if(op==Action.Rebuild&&arg!=0){

            int24 lowTick=TickMath.MAX_TICK;
            int24 highTick=TickMath.MIN_TICK;
            for(uint256 i;i<legs.length;++i){
                PyramidMath.Leg storage leg=legs[i];
                if(leg.liquidity==0)continue;
                if(leg.lower<lowTick)lowTick=leg.lower;
                if(leg.upper>highTick)highTick=leg.upper;
            }
            if(lowTick>=highTick)revert NoRoom();
            Pair memory previous=idle;
            idle=_withdraw(10000);
            idle.x-=debit.x;idle.y-=debit.y;
            previous.x=previous.x>debit.x?previous.x-debit.x:0;
            previous.y=previous.y>debit.y?previous.y-debit.y:0;
            uint160 center=executor.align(key,anchor,lastRebuild,config.down,config.up,config.inverse,lowTick,highTick,uint160(arg),config.nearPct==100);

            if(idle.x==previous.x)idle.x=0;else previous.x=0;
            if(idle.y==previous.y)idle.y=0;else previous.y=0;
            bool lower=center<lastRebuild;
            _rebuild(center,true,Pair(0,0));
            bool shifted;
            for(uint256 i;i<legs.length;++i){
                if(legs[i].liquidity!=0&&(lower?legs[i].lower<lowTick:legs[i].upper>highTick)){shifted=true;break;}
            }
            if(!shifted)revert NotDue();
            idle.x+=previous.x;idle.y+=previous.y;
        }else if(op==Action.Add){
            if(feesOnly)leftover=_reinvest(a,p);
            else{
                if(protectedPosition){
                    _collect();
                    Pair memory prior=principalAt(p);
                    uint256 x=prior.x+idle.x+fees.x;
                    uint256 y=prior.y+idle.y+fees.y;
                    IProtectionLedgerProvider(address(this)).protectionLedger().record(x,y,x+a.x,y+a.y);
                }
                _topUp(a,p);
            }
        }else if(op==Action.Rebuild){
            (bool reset,bool stillDue)=_trigger(p);
            if(!due||!stillDue)revert NotDue();
            _rebuild(p,reset,debit);
        }else if(op==Action.Harvest){
            _collect();
        }else{
            if(op==Action.Withdraw){
                pay=_withdraw(arg);
                if(arg==10000)closed=true;
            }else{
                _collect();
            }
            reward=fees;delete fees;
            gross=Pair(pay.x+reward.x,pay.y+reward.y);
            if(protectedPosition&&!closed&&(gross.x|gross.y)!=0){
                _recordPayout(p,gross.x,gross.y);
            }
        }

        if(op==Action.Claim||op==Action.Withdraw||op==Action.Convert||op==Action.Harvest){
            PyramidPayout.Distribution memory d;
            d.op=op;
            d.storedFees=previouslyHeld;
            d.earned=reward;
            d.principal=pay;
            address module=IExitPosition(address(this)).recovery();
            if(op!=Action.Harvest&&(reward.x|reward.y)!=0)
                d.feeBps=IProtocolFee(module).protocolFeeBps();
            if(op==Action.Withdraw){
                d.minimum=a;
                d.protective=exitData;
                d.storedPrincipal=Pair(previousIdle.x-idle.x,previousIdle.y-idle.y);
                d.tariff=_flat(Pair(gross.x-ProtocolFee.fee(reward.x,d.feeBps),gross.y-ProtocolFee.fee(reward.y,d.feeBps)),RobinhoodConfig.OPEN_EXIT,lim.tariffRoute);
            }else if(op==Action.Convert){
                d.converted=_convert(Pair(ProtocolFee.net(reward.x,d.feeBps),ProtocolFee.net(reward.y,d.feeBps)),arg,p);
            }
            (bool ok,bytes memory reason)=module.delegatecall(abi.encodeCall(PyramidPayout.distribute,(d)));
            if(!ok)assembly ("memory-safe"){revert(add(reason,32),mload(reason))}
        }else{
            _settle(key.currency0);_settle(key.currency1);
            _sendPair(owner,pay.x,pay.y);
        }
        if(closed&&protectedPosition)delete protection;
        delete manager;delete executor;delete treasury;
    }
}

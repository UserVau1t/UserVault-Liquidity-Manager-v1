pragma solidity 0.8.30;

import {ProtocolFee,IProtocolFee} from "../ProtocolFee.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PyramidPayout,IExitPosition} from "./PyramidPayout.sol";
import {ArcConfig} from "../ArcConfig.sol";
import {NetTransfer} from "../NetTransfer.sol";

interface IExitAuthority {
    function check(address) external view returns(uint64);
    function reimburse(address,address,uint64,uint256) external payable;
}

interface IRecoveryCall {
    function attemptDelivery(uint8 side, uint256 amount, uint256 service, bool fromManager)
        external returns(uint256);
}

interface IExitRevenue {
    function mark(address position) external;
}

contract PyramidRecovery is PyramidPayout {
    using StateLibrary for IPoolManager;

    uint256[2] private pendingServiceClaims;
    uint256[2] private pendingLocalService;
    uint16 private emergencyFeeBps;
    address private immutable sourceFactory=msg.sender;
    uint16 public protocolFeeBps=300;
    bool private transient emergencyActive;
    event EmergencyDelivery(address indexed token, uint256 received, uint256 claim,
                            uint256 pendingPrincipal, uint256 pendingFees, uint256 serviceClaim);
    event EmergencyClosed(address indexed beneficiary, uint256 revision, uint256 flatUSDC);
    event ServiceDeferred(address indexed token,uint256 held,uint256 claims);
    event Redeemed(address indexed beneficiary, address indexed token, uint256 claims, uint256 received);

    function updateProtocolFee(uint16 bps) external {
        if(address(this)!=implementation||msg.sender!=IExitPosition(sourceFactory).authority())revert Unauthorized();
        if(bps>ProtocolFee.MAX_BPS||bps%ProtocolFee.STEP_BPS!=0)revert InvalidInput();
        protocolFeeBps=bps;
    }

    function protectiveClose(ExitOrder calldata order, bytes calldata) external returns(uint256 payout) {
        uint256 startGas=gasleft();
        IExitPosition pos=IExitPosition(address(this));
        IExitAuthority authority=IExitAuthority(pos.authority());
        uint64 generation=authority.check(msg.sender);
        if(keeper!=pos.executor()||closed)revert Unauthorized();
        (bool ok,bytes memory checked)=pos.protectionLedger().staticcall(msg.data);
        if(!ok)assembly ("memory-safe"){revert(add(checked,32),mload(checked))}
        bytes memory settlementData;
        (protection.stopBase,protection.takeBase,settlementData)=abi.decode(checked,(uint256,uint256,bytes));
        ++revision;
        exitOperator=msg.sender;
        pos.manager().unlock(settlementData);
        payout=exitPaid;
        delete exitOperator;delete exitPaid;
        authority.reimburse{value:uint256(order.units)*tx.gasprice}(address(this),msg.sender,generation,startGas-gasleft());
        if(!closed||legs.length!=0||idle.x+idle.y+fees.x+fees.y!=0)revert BadSettlement();
        emit Updated(revision,Action.Withdraw,anchor,lastRebuild,0);
    }

    function emergencyWithdraw(Pair calldata minimum, Limits calldata lim) external {
        if(msg.sender!=owner || address(this)==implementation) revert Unauthorized();
        if(lim.revision!=revision || block.timestamp>lim.deadline) revert Stale();
        if(lim.tariffRoute.length!=0) revert InvalidInput();
        IPoolManager m=IExitPosition(address(this)).manager();
        if(!closed) {
            (uint160 p,,,)=m.getSlot0(key.toId());
            if(lim.low==0 || p<lim.low || p>lim.high) revert Slippage();
        } else if((idle.x|idle.y|fees.x|fees.y|pendingServiceClaims[0]|pendingServiceClaims[1]
                |pendingLocalService[0]|pendingLocalService[1])==0) {
            revert Stale();
        }
        ++revision;
        emergencyActive=true;
        Pair memory net=abi.decode(m.unlock(""),(Pair));
        delete emergencyActive;

        if(net.x<minimum.x || net.y<minimum.y) revert Slippage();
        emit Updated(revision,Action.Withdraw,anchor,lastRebuild,0);
    }

    function emergencyCallback() external returns(Pair memory net) {
        IPoolManager m=IExitPosition(address(this)).manager();
        if(!emergencyActive || msg.sender!=address(m)) revert Unauthorized();
        Pair memory fresh;
        Pair memory earned;
        bool first=!closed;
        if(first) {
            emergencyFeeBps=IProtocolFee(implementation).protocolFeeBps();
            closed=true;
            delete protection;
            delete keeper;
            delete targetBands;
            while(legs.length>0) {
                uint256 i=legs.length-1;
                (BalanceDelta total, BalanceDelta lp)=m.modifyLiquidity(key,
                    ModifyLiquidityParams(legs[i].lower,legs[i].upper,-int256(uint256(legs[i].liquidity)),bytes32(0)), "");
                if(lp.amount0()<0 || lp.amount1()<0 || total.amount0()<lp.amount0() || total.amount1()<lp.amount1())
                    revert BadSettlement();
                fresh.x+=uint128(total.amount0());
                fresh.y+=uint128(total.amount1());
                earned.x+=uint128(lp.amount0());
                earned.y+=uint128(lp.amount1());
                legs.pop();
            }
        }
        Pair memory paid;
        Pair memory rewards;
        uint256 flat0;
        uint256 flat1;
        (paid.x,rewards.x,flat0)=_side(0,key.currency0,fresh.x,earned.x,first);
        (paid.y,rewards.y,flat1)=_side(1,key.currency1,fresh.y,earned.y,first);
        emit Paid(paid.x,paid.y,rewards.x,rewards.y);
        if(first) emit EmergencyClosed(owner,revision,(key.currency0.isAddressZero()?flat0/ArcConfig.SCALE:flat0)+flat1);
        net=Pair(paid.x+rewards.x,paid.y+rewards.y);
    }

    function _side(uint8 side,Currency c,uint256 fresh,uint256 earned,bool first)
        private returns(uint256 principal,uint256 reward,uint256 flat)
    {
        uint256 held=side==0?idle.x:idle.y;
        uint256 saved=side==0?fees.x:fees.y;
        uint256 service=ProtocolFee.fee(earned,emergencyFeeBps);
        uint256 direct=fresh-service;
        uint256 feePart=earned-service;
        uint256 delayed=pendingServiceClaims[side];
        if(delayed!=0) {
            IPoolManager(ArcConfig.MANAGER).burn(address(this),c.toId(),delayed);
            delete pendingServiceClaims[side];
        }
        uint256 tariff=c.isAddressZero()?ArcConfig.OPEN_EXIT*ArcConfig.SCALE:
            Currency.unwrap(c)==ArcConfig.USDC?ArcConfig.OPEN_EXIT:0;
        if(first && tariff!=0) {
            flat=direct<tariff?direct:tariff;
            direct-=flat;
            feePart=feePart>flat?feePart-flat:0;
        }
        uint256 claim;
        if(direct!=0) {
            try IRecoveryCall(address(this)).attemptDelivery{gas:400000}(side,direct,0,true)
                returns(uint256 got) {
                reward=FullMath.mulDiv(got,feePart,direct);
                principal=got-reward;
            } catch {
                claim=direct;
                IPoolManager(ArcConfig.MANAGER).mint(owner,c.toId(),claim);
            }
        }
        uint256 charge=service+flat+delayed;
        if(charge!=0) {
            try IRecoveryCall(address(this)).attemptDelivery{gas:550000}(side,0,charge,true) {}
            catch {
                IPoolManager(ArcConfig.MANAGER).mint(address(this),c.toId(),charge);
                pendingServiceClaims[side]=charge;
            }
        }
        if(held!=0 || saved!=0) {
            uint256 deduction=ProtocolFee.fee(saved,emergencyFeeBps);
            uint256 toOwner=held+saved-deduction;
            uint256 remaining;
            if(first && flat<tariff) {
                remaining=tariff-flat;
                if(remaining>toOwner) remaining=toOwner;
                toOwner-=remaining;
            }
            try IRecoveryCall(address(this)).attemptDelivery{gas:400000}(side,toOwner,0,false)
                returns(uint256 got) {
                uint256 p=toOwner==0?0:FullMath.mulDiv(got,held>toOwner?toOwner:held,toOwner);
                principal+=p;
                reward+=got-p;
                pendingLocalService[side]+=deduction+remaining;
                flat+=remaining;
                if(side==0){delete idle.x;delete fees.x;}else{delete idle.y;delete fees.y;}
                held=0;
                saved=0;
            } catch {}
        }
        if(pendingLocalService[side]!=0) {
            try IRecoveryCall(address(this)).attemptDelivery{gas:550000}(side,0,pendingLocalService[side],false) {
                delete pendingLocalService[side];
            } catch {}
        }
        if((pendingServiceClaims[side]|pendingLocalService[side])!=0)
            emit ServiceDeferred(Currency.unwrap(c),pendingLocalService[side],pendingServiceClaims[side]);
        emit EmergencyDelivery(Currency.unwrap(c),principal+reward,claim,held,saved,pendingServiceClaims[side]);
    }

    function attemptDelivery(uint8 side,uint256 amount,uint256 service,bool fromManager)
        external returns(uint256 received)
    {
        if(msg.sender!=address(this) || !emergencyActive || side>1) revert Unauthorized();
        Currency c=side==0?key.currency0:key.currency1;
        if(amount!=0) received=fromManager?_direct(c,owner,amount):NetTransfer.send(c,owner,amount);
        if(service!=0) {
            if(fromManager) service=_direct(c,address(this),service);
            IExitPosition pos=IExitPosition(address(this));
            bool stable=c.isAddressZero()||Currency.unwrap(c)==ArcConfig.USDC;
            if(stable) IExitRevenue(pos.treasury()).mark(address(this));
            pos.sendService(side==0?service:0,side==0?0:service);
            if(stable) IExitRevenue(pos.treasury()).mark(address(this));
        }
    }

    function _direct(Currency c,address who,uint256 amount) private returns(uint256) {
        IPoolManager m=IPoolManager(ArcConfig.MANAGER);
        if(c.isAddressZero()){m.take(c,who,amount);return amount;}
        uint256 beforeAmount=c.balanceOf(who);
        uint256 held=c.balanceOf(address(m));
        m.take(c,who,amount);
        if(held<amount || c.balanceOf(address(m))<held-amount) revert BadSettlement();
        return NetTransfer.credit(c,who,beforeAmount,amount);
    }

    function redeem(Currency c,uint256 claims,uint256 minimum,uint64 deadline) external returns(uint256) {
        if(address(this)!=implementation || claims==0 || deadline<block.timestamp) revert InvalidInput();
        return abi.decode(IPoolManager(ArcConfig.MANAGER).unlock(abi.encode(msg.sender,c,claims,minimum)),(uint256));
    }
    function unlockCallback(bytes calldata data) external returns(bytes memory) {
        if(msg.sender!=ArcConfig.MANAGER || address(this)!=implementation) revert Unauthorized();
        (address holder,Currency c,uint256 claims,uint256 minimum)=abi.decode(data,(address,Currency,uint256,uint256));
        IPoolManager(msg.sender).burn(holder,c.toId(),claims);
        uint256 got=_direct(c,holder,claims);
        if(got<minimum) revert Slippage();
        emit Redeemed(holder,Currency.unwrap(c),claims,got);
        return abi.encode(got);
    }
}

pragma solidity 0.8.30;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IERC20,SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IOpeningFeeFactory {
    function factory() external view returns(address);
    function collectOpeningFee(uint256 missing) external;
}
interface ITariffWrappedNative {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

abstract contract PyramidFlatTariff {
    using SafeERC20 for IERC20;

    address private immutable tariffImplementation=address(this);
    error InvalidTariffRoute();
    error TariffInputTooHigh();
    event FlatServiceFee(address indexed stable,uint256 stableAmount,address indexed input,uint256 inputUsed,uint256 fromPositionStable);

    struct Payment {
        IPoolManager manager;
        Currency asset0;
        Currency asset1;
        address treasury;
        address owner;
        uint256[2] available;
        uint256 charge;
    }
    function tariffCurrency() public view returns(Currency) {
        if(block.chainid==4663)return Currency.wrap(0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168);
        if(block.chainid==99901)return Currency.wrap(address(bytes20(hex"b47c4c8f73f009cc0c0d3f92b388d13e293f0b65")));
        revert InvalidTariffRoute();
    }

    function settleTariff(Payment memory payment,bytes calldata instruction)
        external returns(uint256[2] memory spent)
    {
        if(address(this)==tariffImplementation)revert InvalidTariffRoute();
        Currency stable=tariffCurrency();
        bool firstStable=payment.asset0==stable;
        uint256 stableSide=firstStable?0:1;
        uint256 direct=firstStable||payment.asset1==stable?payment.available[stableSide]:0;
        if(direct>payment.charge)direct=payment.charge;
        if(direct!=0)spent[stableSide]=direct;
        uint256 missing=payment.charge-direct;
        Currency input=stable;
        uint256 used;
        if(missing!=0){
            if(instruction.length==4&&bytes4(instruction)==bytes4(keccak256("PyramidFactoryOpeningFee"))){
                IOpeningFeeFactory(IOpeningFeeFactory(address(this)).factory()).collectOpeningFee(missing);
            }else{
                if(instruction.length==0)revert InvalidTariffRoute();
                (bool first,uint256 cap,PoolKey[] memory path)=abi.decode(instruction,(bool,uint256,PoolKey[]));
                if(path.length==0){
                    if(cap!=0||payment.owner==address(0))revert InvalidTariffRoute();
                    IERC20(Currency.unwrap(stable)).safeTransferFrom(payment.owner,payment.treasury,missing);
                }else{
                    input=first?payment.asset0:payment.asset1;
                    if(input==stable||path.length>2||cap==0)revert InvalidTariffRoute();
                    used=_buyStable(payment.manager,path,input,stable,missing);
                    if(used>cap||used>payment.available[first?0:1])revert TariffInputTooHigh();
                    spent[first?0:1]+=used;
                    payment.manager.take(stable,payment.treasury,missing);
                }
            }
        }
        if(direct!=0)payment.manager.take(stable,payment.treasury,direct);
        emit FlatServiceFee(Currency.unwrap(stable),payment.charge,Currency.unwrap(input),used,direct);
    }

    function _nativeTwin(Currency c) private view returns(Currency){
        Currency wrapped=Currency.wrap(block.chainid==4663?address(bytes20(hex"0bd7d308f8e1639fab988df18a8011f41eacad73")):
            address(bytes20(hex"ba876237b0f021a6c6d852d6c26e107997cc5e81")));
        if(c.isAddressZero())return wrapped;
        if(c==wrapped)return Currency.wrap(address(0));
        revert InvalidTariffRoute();
    }

    function _bridge(IPoolManager manager,Currency from,Currency to,uint256 amount,bool positionInput) private {

        uint256 held=positionInput?from.balanceOfSelf():0;
        if(held<amount)manager.take(from,address(this),amount-held);
        if(to.isAddressZero()){
            ITariffWrappedNative(Currency.unwrap(from)).withdraw(amount);
        }else{
            ITariffWrappedNative(Currency.unwrap(to)).deposit{value:amount}();
        }
        manager.sync(to);
        if(!to.isAddressZero())to.transfer(address(manager),amount);
        if(manager.settle{value:to.isAddressZero()?amount:0}()!=amount)revert InvalidTariffRoute();
    }

    function _buyStable(IPoolManager manager,PoolKey[] memory path,Currency input,Currency output,uint256 amount)
        private returns(uint256)
    {
        Currency bridgeIn;
        Currency bridgeOut;
        uint256 bridgeAmount;
        for(uint256 i=path.length;i>0;){
            PoolKey memory hop=path[--i];
            if(hop.currency0>=hop.currency1||address(hop.hooks)!=address(0)||hop.tickSpacing<=0||
                hop.fee>=1_000_000)revert InvalidTariffRoute();
            if(!(hop.currency0==output)&&!(hop.currency1==output)){
                if(i+1==path.length||bridgeAmount!=0)revert InvalidTariffRoute();
                bridgeOut=output;bridgeIn=_nativeTwin(output);bridgeAmount=amount;
                if(!(hop.currency0==bridgeIn)&&!(hop.currency1==bridgeIn))revert InvalidTariffRoute();
                output=bridgeIn;
            }
            bool forward=hop.currency1==output;
            BalanceDelta delta=manager.swap(hop,SwapParams(forward,int256(amount),
                forward?TickMath.MIN_SQRT_PRICE+1:TickMath.MAX_SQRT_PRICE-1),"");
            int256 out=forward?delta.amount1():delta.amount0();
            int256 pay=forward?delta.amount0():delta.amount1();
            if(pay>=0||out!=int256(amount))revert InvalidTariffRoute();
            amount=uint256(-pay);
            output=forward?hop.currency0:hop.currency1;
        }
        if(!(output==input)){
            if(bridgeAmount!=0||!(_nativeTwin(input)==output))revert InvalidTariffRoute();
            _bridge(manager,input,output,amount,true);
        }else if(bridgeAmount!=0){
            _bridge(manager,bridgeIn,bridgeOut,bridgeAmount,false);
        }
        return amount;
    }
}

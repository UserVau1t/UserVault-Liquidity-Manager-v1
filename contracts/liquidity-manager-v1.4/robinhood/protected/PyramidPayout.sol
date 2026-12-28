pragma solidity 0.8.30;

import {PyramidExitSettlement} from "./PyramidExitSettlement.sol";
import {PyramidReviewer} from "../PyramidAuthority.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {ProtocolFee} from "../ProtocolFee.sol";
import {NetTransfer} from "../NetTransfer.sol";
import {RobinhoodConfig} from "../RobinhoodConfig.sol";

interface IExitPosition {
    function manager() external view returns (IPoolManager);
    function recovery() external view returns (address);
    function sendService(uint256 x, uint256 y) external;
    function authority() external view returns (address);
    function executor() external view returns (address);
    function protectionLedger() external view returns (address);
    function treasury() external view returns (address);
}

abstract contract PyramidPayout is PyramidExitSettlement {
    using TransientStateLibrary for IPoolManager;
    address internal immutable implementation = address(this);

    struct Distribution {
        Action op;
        Pair minimum;
        Pair storedFees;
        Pair storedPrincipal;
        Pair principal;
        Pair earned;
        Pair tariff;
        Pair converted;
        uint16 feeBps;
        bytes protective;
    }

    function _loss(IPoolManager m, Currency c) private returns (uint256) {
        int256 delta = m.currencyDelta(address(this), c);
        if (delta == 0) return 0;
        if (delta < 0) {
            uint256 debt = uint256(-delta);
            m.sync(c);
            if (!c.isAddressZero()) c.transfer(address(m), debt);
            if (m.settle{value:c.isAddressZero() ? debt : 0}() != debt) revert BadSettlement();
            return 0;
        }
        uint256 due = uint256(delta);
        uint256 beforeAmount = c.balanceOfSelf();
        m.take(c, address(this), due);
        return due - NetTransfer.credit(c, address(this), beforeAmount, due);
    }

    function _split(uint256 principal, uint256 earned, uint256 idlePart, uint256 held,
                    uint256 loss, uint256 tariff, uint16 bps)
        private pure returns (uint256, uint256, uint256)
    {
        if (loss != 0) {
            uint256 fresh = principal - idlePart + (earned - held);
            if (loss > fresh) revert BadSettlement();
            uint256 onFees = FullMath.mulDiv(loss, earned - held, fresh);
            earned -= onFees;
            principal -= loss - onFees;
        }
        uint256 service = ProtocolFee.fee(earned,bps);
        earned -= service;
        uint256 fromFees = tariff < earned ? tariff : earned;
        return (principal - (tariff - fromFees), earned - fromFees, service);
    }

    function _deliver(Currency c, uint256 principal, uint256 earned, uint256 minimum)
        private returns (uint256, uint256)
    {
        uint256 total = principal + earned;
        uint256 net = NetTransfer.send(c, owner, total);
        uint256 netPrincipal = total == 0 ? 0 : FullMath.mulDiv(net, principal, total);
        if (netPrincipal < minimum) revert Slippage();
        return (netPrincipal, net - netPrincipal);
    }

    function distribute(Distribution memory d) external {
        IExitPosition pos = IExitPosition(address(this));
        IPoolManager m = pos.manager();
        if (address(this) == implementation || msg.sender != address(m)) revert Unauthorized();
        uint256 dx = _loss(m, key.currency0);
        uint256 dy = _loss(m, key.currency1);
        if (d.op == Action.Harvest) {
            if (fees.x - d.storedFees.x < dx || fees.y - d.storedFees.y < dy) revert BadSettlement();
            fees.x -= dx;
            fees.y -= dy;
            return;
        }
        Pair memory pay;
        Pair memory reward;
        Pair memory service;
        if (d.op == Action.Convert) {
            if ((dx | dy) != 0) revert Slippage();
            service = Pair(ProtocolFee.fee(d.earned.x,d.feeBps), ProtocolFee.fee(d.earned.y,d.feeBps));
            reward = d.converted;
        } else {
            (pay.x, reward.x, service.x) = _split(d.principal.x, d.earned.x, d.storedPrincipal.x,
                d.storedFees.x, dx, d.tariff.x, d.feeBps);
            (pay.y, reward.y, service.y) = _split(d.principal.y, d.earned.y, d.storedPrincipal.y,
                d.storedFees.y, dy, d.tariff.y, d.feeBps);
        }
        if ((service.x | service.y) != 0) pos.sendService(service.x, service.y);
        if (d.protective.length != 0) {
            if (pay.x < d.minimum.x || pay.y < d.minimum.y) revert Slippage();
            emit Paid(pay.x, pay.y, reward.x, reward.y);
            Pair memory gross=Pair(d.principal.x+d.earned.x,d.principal.y+d.earned.y);
            (bool ok,bytes memory reason)=implementation.delegatecall(
                abi.encodeCall(this.protectedDistribution,(d.protective,pay,reward,gross)));
            if(!ok) assembly ("memory-safe"){revert(add(reason,32),mload(reason))}
        } else {
            (pay.x, reward.x) = _deliver(key.currency0, pay.x, reward.x, d.minimum.x);
            (pay.y, reward.y) = _deliver(key.currency1, pay.y, reward.y, d.minimum.y);
            if (d.op == Action.Convert && (reward.x != d.converted.x || reward.y != d.converted.y)) revert Slippage();
            emit Paid(pay.x, pay.y, reward.x, reward.y);
        }
    }

    function protectedDistribution(bytes calldata data, Pair memory pay, Pair memory reward, Pair memory gross) external {
        if(address(this)==implementation || msg.sender!=RobinhoodConfig.MANAGER || exitOperator==address(0)) revert Unauthorized();
        ExitOrder memory order=abi.decode(data,(ExitOrder));
        (uint256 value,uint8 mode)=PyramidReviewer(reviewer).checkTrigger(order.stop,gross.x,gross.y,order.rootUsdRate);
        _payExit(IPoolManager(RobinhoodConfig.MANAGER),order,pay,reward,value,mode);
    }
}

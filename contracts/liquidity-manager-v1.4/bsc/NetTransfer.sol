pragma solidity 0.8.30;

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

library NetTransfer {
    error InvalidReceipt();

    function credit(Currency c, address recipient, uint256 beforeAmount, uint256 cap)
        internal view returns (uint256 received)
    {
        uint256 afterAmount = c.balanceOf(recipient);
        if (afterAmount <= beforeAmount) revert InvalidReceipt();
        received = afterAmount - beforeAmount;
        if (received > cap) received = cap;
    }

    function send(Currency c, address recipient, uint256 amount) internal returns (uint256) {
        if (amount == 0) return 0;
        if (c.isAddressZero()) {
            c.transfer(recipient, amount);
            return amount;
        }
        uint256 held = c.balanceOfSelf();
        uint256 beforeAmount = c.balanceOf(recipient);
        c.transfer(recipient, amount);
        if (held < amount || c.balanceOfSelf() < held - amount) revert InvalidReceipt();
        return credit(c, recipient, beforeAmount, amount);
    }
}

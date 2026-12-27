# UserVault Liquidity Manager v1.4

[Browse Pools](https://uservault.fun/app#pools) · [Open Portfolio](https://uservault.fun/app#liquidity) · [User guide](https://uservault.fun/docs) · [How rebalancing works](#how-rebalancing-works) · [Referrals](#referrals)

UserVault lets you provide concentrated liquidity on **Uniswap v4** across five networks. Fund a position with one token or both, choose how to distribute liquidity and decide when the Keeper can rebalance, collect fees or exit.

## What changed in v1.4

- [Independent ranges](#set-ranges-and-delays) let you change the inner trigger without moving the concentration boundaries.
- [Separate delays](#set-ranges-and-delays) let the Keeper wait through short price moves. You can edit both timers on an open position.
- [Portfolio](#portfolio) uses the same Reviewer pricing method at opening and for the current valuation.
- [Claims and exits](#claims-and-recovery) account for actual receipts. A contract-level emergency exit can deliver each side separately or issue a claim for later redemption.

## Supported networks

| Network | Chain ID | Gas token | Protocol fees | Solidity sources |
| --- | ---: | --- | --- | --- |
| Elysium | 99901 | HYPE | USDC | [v1.4](./contracts/liquidity-manager-v1.4/elysium) |
| Robinhood Chain | 4663 | ETH | USDG | [v1.4](./contracts/liquidity-manager-v1.4/robinhood) |
| BNB Chain (BSC) | 56 | BNB | USDT | [v1.4](./contracts/liquidity-manager-v1.4/bsc) |
| Base | 8453 | ETH | USDC | [v1.4](./contracts/liquidity-manager-v1/base) |
| Ethereum | 1 | ETH | USDC | [v1.4](./contracts/liquidity-manager-v1/ethereum) |

[Check deployed contracts by network](https://uservault.fun/docs#on-chain-verification). This repository contains the Solidity sources. The web app and Keeper service run separately.

## Choose a distribution

**Dynamic Curve** concentrates a share of each token near the center and spreads the rest across progressively smaller steps. **Dynamic Spot** provides a continuous band on each funded side. [Switch between the two previews](https://uservault.fun/docs#liquidity-manager).

### Same deposit, two strategies

Suppose ETH trades at **$2,000**. You have **1,000 USDC** and **0.5 ETH** after fees. The outer range spans $500 to $8,000. For this illustration the central steps and the inner triggers both use −20% and +25%. You can set them independently.

![ETH/USDC at $2,000. Dynamic Curve has a stepped pyramid with 40% concentration. Dynamic Spot has one continuous band on each side.](./docs/images/distributions.svg)

| Setting | Dynamic Curve | Dynamic Spot |
| --- | --- | --- |
| USDC below $2,000 | 400 USDC targeted from $1,600 to $2,000. The other 600 USDC fund the lower steps. | 1,000 USDC from $500 to $2,000. |
| ETH above $2,000 | 0.2 ETH targeted from $2,000 to $2,500. The other 0.3 ETH fund the upper steps. | 0.5 ETH from $2,000 to $8,000. |
| Concentration | Choose 1–99% per token. This example uses 40%. | Each band has uniform depth. |
| Inner triggers | Yellow markers set the rebalance thresholds independently of the central steps. Minimum distance is 1% on each side. | Yellow markers set the thresholds, starting at 0.01% on each side. |

The dashed line marks the center. Bar heights illustrate the distribution. Actual liquidity depends on the token balances, range widths and tick spacing. [See how the center is calculated](https://uservault.fun/docs#eth-usdc-depth).

## One-sided liquidity

Both strategies support a deposit of just one token. Select both tokens to identify the pool, then enter one amount and leave the other blank or at zero. The preview shows only the funded side.

- **Dynamic Curve** at 40% concentration targets 400 USDC of a 1,000 USDC deposit in the nearest step and spreads the remaining 600 USDC across outer steps.
- **Dynamic Spot** puts the same 1,000 USDC into one band. Move the outer boundary on the funded side to change its width.

For ETH/USDC at $2,000 per ETH, the token you deposit determines which side is funded.

![USDC only funds the lower side of the ETH price in both modes. ETH only funds the upper side. The other side stays empty at opening.](./docs/images/one-sided.svg)

| Deposit after fees | Funded range in this example | As the price moves through the range |
| --- | --- | --- |
| 1,000 USDC only | $500 to $2,000 | As ETH falls, USDC gradually converts to ETH. |
| 0.5 ETH only | $2,000 to $8,000 | As ETH rises, ETH gradually converts to USDC. |

These charts illustrate the ranges before tick rounding. A one-sided deposit can become a mix of both tokens. While the pool price stays outside the funded range, the position earns no trading fees.

[Try the one-sided examples](https://uservault.fun/docs#one-sided) · [How single-sided liquidity works on Uniswap](https://support.uniswap.org/hc/en-us/articles/20902968738317-What-is-single-sided-liquidity)

## How rebalancing works

A rebalance moves liquidity within the same pool. In **Edit automation**, you can enable **Inner auto-rebalance**, **Outer auto-rebalance**, both or neither. Turning both off leaves manual rebalancing and your fee collection settings available.

### Set ranges and delays

Set the width of your liquidity and the price that triggers a rebalance independently. For example, you can keep liquidity concentrated between −20% and +20% while asking the Keeper to act at −10% or +15%.

1. **Outer range.** Drag the round handles or enter **Min MC** and **Max MC**. These set the outer limits of the position.
2. **Concentration.** In **Dynamic Curve**, move the blue and green handles to set the width of the central steps. Enter the share of each token to allocate there in **Concentration**. With **Dynamic Spot**, each funded side has one band.
3. **Inner trigger.** Drag the yellow diamonds or their dashed lines. You can set either trigger closer to the center or farther away than the concentration boundary. Keep both triggers strictly inside the outer limits.
4. **Delays.** Enable **Inner auto-rebalance**, **Outer auto-rebalance** or both. Set **Inner delay** and **Outer delay** separately. Choose **Now**, **5m**, **15m**, **30m** or **1h**, drag the slider up to 24 hours, or type 0–65,535 whole minutes. **Now** adds no waiting time.

The Keeper starts the relevant timer when it observes a price outside the range. Returning inside resets that timer. Once the delay has elapsed, the Keeper checks the condition and execution limits again. The delay controls eligibility. It cannot guarantee an execution time or price.

At a center of **$2,000**, a concentration range of **−20% / +20%** puts the central steps between **$1,600 and $2,400**. With triggers of **−10% / +15%**, the inner limits are **$1,800 and $2,300**. If the Keeper sees $2,310 at **12:00** and the price returns to $2,280 at **12:03**, a five-minute timer resets. If the next crossing is at **12:08** and the price stays above $2,300, the earliest eligible check is **12:13**.

For an open position, switch to its network and open **Portfolio → Edit automation → Auto-rebalance**. Change the minutes, select **Save delays** and confirm the transaction in your wallet. Saving restarts the timers without moving liquidity. To rebuild the position immediately with edited ranges, use **Rebalance now** and review the fees before confirming.

[Walk through the controls](https://uservault.fun/docs#rebalance-delays)

### Inner rebalance

The inner percentages use the opening price until the first rebuild. After each successful rebuild, they use the new center. A price at or beyond either threshold can trigger a check. The chart can display market cap, but the contracts compare prices.

**Dynamic Curve** brings the peak of the pyramid back toward the current price. While the price stays inside the outer range, an inner rebuild keeps the outer limits anchored and redistributes the available tokens between them. The concentration percentage applies separately to each token’s remaining balance.

**Dynamic Spot** recenters the range and keeps one continuous band per funded side. The inner markers tell the Keeper when to act. Moving them in the preview does not split either band.

### Example · ETH moves from $2,000 to $2,500

1. **At opening**, the outer limits are $500 and $8,000. In this example the central range and inner triggers coincide at $1,600 and $2,500 (−20% and +25%). The inner delay is **Now**.
2. **At $2,500**, ETH reaches the upper inner threshold. With inner automation enabled, the Keeper can submit a rebalance if the checks pass.
3. **After a Dynamic Curve rebuild at $2,500**, the new levels are $2,500 × 0.80 = **$2,000** and $2,500 × 1.25 = **$3,125**. The outer limits remain $500 and $8,000. With 40% concentration, the two nearest steps now target 40% of each available token around the new center.

![The Dynamic Curve peak shifts from $2,000 to $2,500. The inner levels move from $1,600 and $2,500 to $2,000 and $3,125. Both outer limits stay in place.](./docs/images/rebalance.svg)

The example assumes execution at the trigger price. Trading changes the token mix, and the price can move before the transaction confirms. The actual bands also depend on the pool’s tick spacing.

### Outer rebalance

When the price leaves the funded range, the position stops earning trading fees. With outer automation enabled, the Keeper checks whether it can move liquidity toward the market. An outer rebuild can move the outer limits too. If only one token remains, the new distribution can still be one-sided. If no valid move is available, the Keeper waits and checks again.

### What happens on-chain

1. **Check the trigger.** The Keeper evaluates the enabled rule. The contracts check permission, the position’s current settings, price bounds, transaction deadline and gas limits. A threshold crossing alone does not guarantee execution.
2. **Rebuild the position.** The contracts remove the old liquidity, account for fees and costs, then allocate the available tokens to the new bands. There is no forced swap to restore a 50/50 split. Paying fees or gas can require a conversion.
3. **Set the next levels.** A successful rebuild records the new center for the next inner check. If the transaction reverts, the existing bands and center remain in place.

For a manual adjustment, edit the range or concentration and choose **Rebalance now**. A successful rebalance in the same pool costs **$0.30 plus gas**. If earned fees fall short, Keeper gas reimbursement can come from position funds. Changing the pool fee tier closes the position and opens a new one at a different address.

## Open a position

1. Select a network in [Pools](https://uservault.fun/app#pools) or [Portfolio](https://uservault.fun/app#liquidity). Connect your wallet to the same network and keep some native tokens for gas.
2. Choose **Create position** to start with a 0.3% fee, or select **Add liquidity** on a pool row to prefill the pair and its fixed fee when available. Dynamic fees default to 0.3% in the form. Verify both token addresses and the target v4 pool before signing.
3. Enter one or both amounts and choose a strategy. Set the outer limits using the round handles or **Min MC** and **Max MC**. MC means market capitalization. For Dynamic Curve, set the central width and **Concentration**. Use the yellow markers for the [inner trigger](#set-ranges-and-delays).
4. Open **Chart** to compare the range with recent prices and drag the limits directly on the chart. Review the pool price, slippage and automation settings.
5. Select **Create position** and review the wallet requests. Token approvals alone do not open a position. After confirmation, find it in **Portfolio**.

## Pools

Search by pair, token address or pool ID. Compare Uniswap v2, v3 and v4 pools on the selected network. Choose **1h**, **6h**, **24h** or **7d** to see the price chart, price change, volume and fees for that period. TVL and market cap show current values.

- **Swap** opens the swap form. When you start from a row, both tokens are preselected. Check the direction, networks and quote before confirming. The route can use a different pool.
- **Add liquidity** opens the position form. A matching v4 pool can accept a new position. If the chosen pool does not exist yet, check the initialization price in the preview.

### Review pools

Choose the **Second token** and open **Review pools** to see pools containing it on your network. The list can include other pairs. Click a row to inspect that pool’s TVL, volume and estimated fees without changing the position settings. A lightning bolt marks a dynamic fee.

Check both token addresses and **Pool fee (%)**. For example, if ETH/USDG has a fixed 0.30% pool, selecting 0.31% may initialize a separate pool. [Check the starting price](https://uservault.fun/docs#pool-price-check) before signing.

## Portfolio

[Portfolio](https://uservault.fun/app#liquidity) shows open positions across all five networks. Review combined P&L, fees earned by network and fee APR. Share the portfolio card for the overall result or use **Share** on a position for its individual card. Switch to the position’s network to manage it.

The opening and current values use the on-chain Reviewer’s USD prices. The Keeper refreshes the shared price cache every minute for open positions, including positions with automation disabled. A delayed or unavailable quote can delay the display. The pool price still determines the token amounts in each band.

For a position funded once, P&L equals the current position value plus uncollected fees and fees already paid to you, minus your deposit. Additional deposits and withdrawals adjust that calculation. Reinvested fees already form part of the position value. The portfolio total includes only positions that are still open.

## Manage and automate

Both strategies support automation. Use **Edit automation** to choose which actions the Keeper can submit. The on-chain Reviewer checks the applicable conditions.

- **Auto-claim and Auto-reinvest** let you split earned fees between your wallet and the position. Reinvestment keeps the same center and returns any unused portion to your wallet. The minimum [fee threshold](https://uservault.fun/docs#automation) is $10 after gas and service fees.
- **Auto-rebalance** rebuilds the range using the available token balances. It does not force a swap to equalize the two sides. Paying fees or gas can still require a conversion.
- **Stop Loss and Take Profit** use the position’s USD value, including accrued fees. The Keeper [checks again](https://uservault.fun/docs#protection) at least 30 seconds after detecting a trigger. If the condition still holds, it can submit a full withdrawal. Execution and the final payout are not guaranteed.

You can add liquidity, claim fees or withdraw from **Positions**. A partial withdrawal also pays out **all unclaimed trading fees**. Choose **100%** to close the position. The owner can withdraw directly through the position contract even when automation is paused.

### Claims and recovery

For claims and withdrawals, v1.4 accounts for amounts actually received. If a token deducts a transfer fee, the credited amount can be smaller than the estimate. Review **Paid** in the transaction log and check both wallet balances. Transfer taxes, blocked transfers or unmet minimums can still prevent an operation. Taxed tokens may also fail during deposits or automatic actions.

1. Use **Withdraw** for a normal partial or full exit. If it fails, keep the network, position address and transaction hash. Contact UserVault through the support links on the official site for help with the recovery steps.
2. Only the position owner can call `emergencyWithdraw` on their own **position address**. This full exit is available through the contract. It has no regular Portfolio button and requires no administrator approval. Check the position’s `owner()`, `factory()` and `revision()` before signing.
3. The call requires current price bounds, the current revision, a deadline, an empty tariff route and minimum receipts for both tokens. Simulate the call first. A minimum above the immediate token payment can cause a revert even if the remainder could be issued as a claim.
4. A successful emergency exit closes the position and disables its automation. Each side is handled separately. If direct delivery from the PoolManager fails, the owner can receive an **ERC-6909 claim** for that currency. A claim is a right to redeem later. It is not a token payment to the wallet.
5. Check `EmergencyDelivery` for each token and `EmergencyClosed` for the close. For an ERC-6909 balance, verify the recovery address with `recovery()` on the position. When transfers work again, the holder can authorize the recovery contract for the claim amount and call `redeem`. Any local amounts still held by the position can be retried there. Recovery depends on the pool and token contracts allowing settlement.

The 1% protocol fee still applies to earned fees. An emergency exit collects up to the $0.20 fixed fee only from the available fee stablecoin in the pair. It does not swap another token to cover a shortfall.

[Manage and withdraw](https://uservault.fun/docs#positions) · [Verify recovery contracts](https://uservault.fun/docs#on-chain-verification)

## Protocol fees

| Action | Fee |
| --- | ---: |
| Open a position | $0.20 |
| Add liquidity to an existing position | None |
| Claim manually | 1% of trading fees claimed |
| Auto-claim or Auto-reinvest | 1% of each share, charged once |
| Rebalance within the same pool | $0.30 |
| Withdraw partially or fully, including automated exits | $0.20 + 1% of unclaimed trading fees |
| Change the pool fee tier by closing and reopening | $0.40 + 1% of unclaimed trading fees at closing |

The 1% fee applies only to trading fees earned. It excludes deposits and gains from token price changes. Fixed fees are collected in the selected network’s designated stablecoin.

The contract caps each of three settings at **20%** (2,000 basis points) — the conversion limit, automated claim slippage and protective exit slippage. The configured values can be lower. These ceilings do not set your deposit slippage or guarantee a minimum USD payout.

Network gas and swap costs are separate. Keeper gas reimbursement for rebalances and protective exits can come from position funds if earned fees fall short. [Fee details and examples](https://uservault.fun/docs#fees).

## Referrals

Referrals are available to everyone on Elysium, Robinhood Chain, BNB Chain, Base and Ethereum.

### What you earn

You receive **15% of eligible UserVault protocol fees** paid by wallets you invite directly. The share comes from the existing protocol fee, so the invited user pays the same fee. Deposits, token price gains and network gas are excluded.

| Your friend’s action | Eligible protocol fee | Your reward |
| --- | ---: | ---: |
| Open a position on BNB Chain | 0.20 USDT | 0.03 USDT |
| Add liquidity to that position | 0 USDT | 0 USDT |
| Manually claim 100 USDC in trading fees on Elysium | 1 USDC | 0.15 USDC |

Rewards accrue in the stablecoin of the network where the fee was paid. If the protocol collects a fee in another token, the reward is based on the eligible stablecoin proceeds after conversion. The contract rounds each reward down to the smallest unit of that stablecoin. Fees collected before the referral was recorded do not qualify.

### One link across five networks

1. **Share your link.** Connect your receiving wallet and choose **Referrals → Copy link** in the top-left menu. You can also use **Share** on a position to create a PnL card. Its QR code and the link behind the X Card lead to UserVault with your referral. Both expose your public wallet address.
2. **Accept an invitation.** Open the link, connect the wallet you plan to use and check the referrer shown near **Create position**. The first successful referred opening records the link on that network. Visiting the site, approving a token or cancelling the opening does not bind a wallet.
3. **Keep the same wallet.** After the first link is final, UserVault recognizes the referrer across supported networks. The first eligible opening on each additional network records the same referrer there. You do not need another link. The on-chain relationship survives position closure and cannot be reassigned.

The contracts reject self-referrals and circular referrals. The app also checks funding history through its API. Direct funding between wallets can disqualify an invitation. A shared funding source or incomplete history can prevent verification. You can retry or continue without a referral.

### Track and claim rewards

Open **Referrals** without signing a message. **Total referrals** counts unique invited wallets across networks. **Active on this network** counts those with at least one open position there. Select a network to review **Total earned**, **Total claimed**, **Available to claim** and **Activity**. The dashboard updates after the network finalizes each credit or claim.

| Network | Minimum balance to claim | Gas token |
| --- | ---: | --- |
| Elysium | 10 USDC | HYPE |
| Robinhood | 10 USDG | ETH |
| BNB Chain | 10 USDT | BNB |
| Base | 10 USDC | ETH |
| Ethereum | 10 USDC | ETH |

Balances are separate. For example, 6 USDC on Elysium and 4 USDT on BNB Chain are both below the minimum. Once a balance qualifies, use the network selector in **Referrals**, choose **Claim rewards** and confirm the transaction in your wallet. The contract pays the entire available balance on that network to the connected wallet. You pay network gas. Position auto-claim settings do not affect referral rewards.

[Read the referral guide](https://uservault.fun/docs#referrals) · [Review protocol fees](#protocol-fees)

## Contracts

All five networks use the v1.4 manager. Source folders retain their existing paths, including `liquidity-manager-v1` for Base and Ethereum. The [treasury and referral sources](./contracts/referrals-v1.4) are shared. Each network has its own treasury, referral balances and burn reserve.

| Component | What it does |
| --- | --- |
| `PyramidPosition` | Opens positions and handles deposits, withdrawals and changes to automation settings. |
| `PyramidRecovery` | Handles owner-initiated emergency exits and redemption of ERC-6909 claims. |
| `NetTransfer`, `PyramidPayout` and `FeeShares` | Measure actual receipts and allocate principal and earned fees. |
| `PyramidMath` | Plans liquidity across the selected range. The `nearPct` field selects Dynamic Curve at 1–99 and Dynamic Spot at 100. |
| `PyramidExecutor` | Executes automated actions and handles referred openings through the factory. |
| `PyramidAuthority` and `PyramidReviewer` | Enforce Keeper permissions, execution limits and on-chain checks for prices and exit conditions. |
| `PyramidFeeReserve` | Tracks protocol fees awaiting conversion and reports the stablecoin proceeds to the treasury. |
| `ProtocolTreasury` and `BnbTreasury` | Record referral relationships and split incoming protocol fees. Elysium, Robinhood, Base and Ethereum use `ProtocolTreasury`. BNB Chain uses `BnbTreasury`. |
| `ReferralModule` and `ReferralVault` | The module checks the referral and calculates the reward. The vault records balances and pays claims. |
| `BurnReserve` | Holds the share reserved for burning. The reserve collects funds locally. Cross-chain delivery to Elysium is currently paused. |

### How the treasury splits fees

When the treasury receives a protocol fee in stablecoins, it allocates **15% of the eligible amount** to the direct referrer and **5% of the total fee** to the burn reserve. The treasury keeps the rest. Without an eligible referrer, the referral share stays in the treasury. The burn reserve carries fractional units forward to the next allocation.

For a fully eligible **0.20 USDT** opening fee on BNB Chain, **0.03 USDT** goes to the referrer, **0.01 USDT** to the burn reserve and **0.16 USDT** stays in the treasury. If the vault cannot accept a reward, the treasury sets it aside for later credit. Only rewards credited to the vault count toward the claim minimum.

### Build notes

The Liquidity Manager sources use Solidity 0.8.30 with one optimizer run. The shared treasury and referral sources use Solidity 0.8.34 with 200 optimizer runs. Both builds target Cancun and use the IR pipeline. The standalone Elysium pricing contracts use Solidity 0.8.30 with 200 optimizer runs and the standard pipeline. Dependencies include OpenZeppelin Contracts 5.4.0, Uniswap v4 Core 1.0.2 and Uniswap v4 Periphery 1.0.4.

The manager builds use `viaIR`, Cancun and `metadata.bytecodeHash = "none"`. Resolve relative imports within each network folder. The manager contracts and the delegated settlement code use separate state definitions. Preserve the imports under `delegate/` and `protected/` when building.

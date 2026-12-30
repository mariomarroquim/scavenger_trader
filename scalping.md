# Scalping

## Overview

1. Place a stop-limit buy order using the available BRL balance.
2. Place a limit sell order using the available ETH balance.
3. Repeat the buy/sell loop indefinitely.

## Details

Write an executable Ruby script `scalping.rb`. If it already exists, delete and regenerate it from these specs.
The script must run the initialization once, then repeat the buy and sell steps in a continuous loop:

1. **Initialization (run once, before the loop):**
   * Cancel any open ETH/BRL buy and sell orders, leaving other pairs untouched.
   * Market sell any existing ETH, unless it's below Binance's minimums.
   * This is intended on every start, even if it cancels a pending sell order, sells at a loss, or sells ETH the script didn't buy.

2. **Buy Order Execution:**
   * Place a stop-limit buy order for ETH, triggered at the lowest ask price + 0.50%, with a limit price at the lowest ask price + 0.60%.
   * Wait up to an hour for the buy order to be completely filled, then continue to the sell order.
   * If it isn't completely filled within an hour, cancel it and restart the loop.

3. **Sell Order Execution:**
   * Limit sell ETH at the last buy order's average fill price + 1.20%.
   * If the filled buy quantity, minus any fees paid in ETH, is below Binance's minimums, do nothing and restart the loop.
   * If that quantity meets the minimums but the available ETH balance doesn't, the balance is outdated: check it again every 5 seconds until it's updated.
   * Wait indefinitely for the sell order to be completely filled, then restart the loop.
   * There is no stop loss by design: restarting the script already exits the market, and it enters again when there's a new opportunity.

4. **Loop & Error Handling:**
   * Run the buy/sell loop indefinitely.
   * Limit all REST API requests to around 1 per second.
   * Whenever checking Binance's minimums, check both the order quantity and the order value, after rounding down.
   * Check open orders for status changes every 5 seconds.
   * Keep skipping the buy/sell loop if the available BRL balance is below Binance's minimums, waiting 5 minutes between checks.
   * If a request fails for network reasons (including timeouts and Binance 5xx errors), retry it every 5 minutes indefinitely.
   * If Binance rejects a request due to rate limits (HTTP 429 or 418), wait for the time in the `Retry-After` header (5 minutes if missing), then retry it indefinitely.
   * If Binance rejects a request due to clock errors (code `-1021`), sync with Binance's server time, then retry it with a new timestamp and signature.
   * If it's rejected again due to clock errors, retry every 5 minutes indefinitely, syncing before each retry.
   * Before retrying a failed order placement, check whether Binance already accepted the order, so it's never placed twice.
   * When retrying a buy order that wasn't accepted, get the lowest ask price again and recalculate the order's price and quantity.
   * Don't treat these Binance errors as failures: `-2011` when cancelling orders (nothing to cancel) and `-2013` when checking an order (it wasn't accepted).
   * If the script fails for any other reason, log the error and exit the script gracefully.
   * When the script exits or is stopped (e.g., Ctrl+C or `kill`), leave any open orders as they are and log the script ending.

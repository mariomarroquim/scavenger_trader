# Trending

## Overview

1. Wait for a short-term uptrend.
2. Place a market buy order using the available BRL balance.
3. Place a limit sell order using the available ETH balance.
4. Repeat the loop until the BRL profit reaches 1% since the script started, then exit.

## Details

Write an executable Ruby script `trending.rb`. If it already exists, delete and regenerate it from these specs.
The script must run the initialization once, then repeat the trend, buy, and sell steps in a continuous loop:

1. **Initialization (run once, before the loop):**
   * Cancel any open ETH/BRL buy and sell orders, leaving other pairs untouched.
   * Market sell any existing ETH, unless it's below Binance's minimums.
   * This is intended on every start, even if it cancels a pending sell order, sells at a loss, or sells ETH the script didn't buy.
   * After any sale is completely filled, save the available BRL balance as the initial balance.

2. **Trend Detection:**
   * Once an hour, right after the hourly candle closes, get the closing prices of the last 24 hourly candles.
   * It's an uptrend if the last closing price is more than 2.00% above the average of those 24 prices.
   * If it's an uptrend, continue to the buy order. Otherwise, don't buy and check again after the next candle closes.

3. **Buy Order Execution:**
   * Market buy ETH using the available BRL balance.
   * Wait for the buy order to be completely filled, then continue to the sell order.

4. **Sell Order Execution:**
   * Limit sell ETH at the last buy order's average fill price + 0.80%.
   * If the filled buy quantity, minus any fees paid in ETH, is below Binance's minimums, do nothing and restart the loop.
   * If that quantity meets the minimums but the available ETH balance doesn't, the balance is outdated: check it again every 5 seconds until it's updated.
   * Wait for the sell order to be completely filled, with no time limit, then restart the loop.
   * If the market falls, keep the ETH and its sell order open indefinitely, until the order is filled, the profit target is reached, or the script is restarted.
   * There is no stop loss by design: restarting the script already exits the market, and it enters again when there's a new opportunity.

5. **Profit Target:**
   * Every 5 seconds while holding ETH, and after every completely filled sell order, calculate the current balance.
   * The current balance is all BRL plus the BRL that a market sell of all ETH would return now, using the highest bid price, the quantity rounded down, and a 0.10% fee.
   * If the current balance is at least 1.00% above the initial balance, the target is reached, even if the sell order is still open:
     * Cancel any open ETH/BRL orders and market sell all ETH, unless it's below Binance's minimums.
     * Wait for the market sell order to be completely filled.
     * Log the initial balance, the final balance, and the profit in BRL and percentage.
     * Exit the script gracefully, without starting another loop.

6. **Loop & Error Handling:**
   * Run the loop until the profit target is reached.
   * Limit all REST API requests to around 1 per second.
   * Whenever checking Binance's minimums, check both the order quantity and the order value, after rounding down.
   * Check open orders for status changes every 5 seconds.
   * Keep skipping the loop if the available BRL balance is below Binance's minimums, waiting 5 minutes between checks.
   * If a request fails for network reasons (including timeouts and Binance 5xx errors), retry it every 5 minutes indefinitely.
   * If Binance rejects a request due to rate limits (HTTP 429 or 418), wait for the time in the `Retry-After` header (5 minutes if missing), then retry it indefinitely.
   * If Binance rejects a request due to clock errors (code `-1021`), sync with Binance's server time, then retry it with a new timestamp and signature.
   * If it's rejected again due to clock errors, retry every 5 minutes indefinitely, syncing before each retry.
   * Before retrying a failed order placement, check whether Binance already accepted the order, so it's never placed twice.
   * When retrying a buy order that wasn't accepted, get the available BRL balance again and recalculate the order's value.
   * Don't treat these Binance errors as failures: `-2011` when cancelling orders (nothing to cancel) and `-2013` when checking an order (it wasn't accepted).
   * If the script fails for any other reason, log the error and exit the script gracefully.
   * When the script exits or is stopped (e.g., Ctrl+C or `kill`), leave any open orders as they are and log the script ending.

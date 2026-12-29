# Scavenger Trader

Act as an expert Ruby developer who values straightforward and performant code.
Automate a Crypto scalping trading strategy that targets consistent, small gains over time.

## Strategy Overview

1. Place a limit buy order using the available Fiat balance.
2. Place a limit sell order using the available Crypto balance.
3. Repeat the buy/sell cycle indefinitely.

## Strategy Details

Write the executable Ruby script `scavenger_trader.rb` to trade ETH/BRL on Binance via REST API.
If `scavenger_trader.rb` already exists, delete and regenerate it from these specs.
The script must run the following logic in a continuous loop:

1. **Initialization (run once, before the loop):**
   * Cancel any open ETH/BRL buy and sell orders.
   * Market sell any existing Crypto.

2. **Buy Order Execution:**
   * Limit buy Crypto at current price +0.15%.
   * Wait up to an hour for the buy order to fill.
   * If still unfilled, cancel it and restart the cycle.

3. **Sell Order Execution:**
   * Limit sell Crypto at the last buy order avg. price + 0.30%.
   * Wait for the sell order to fill and restart the cycle.

4. **Loop & Error Handling:**
   * Run the buy/sell cycle indefinitely.
   * Limit all REST API requests to around 1 per second.
   * Keep skipping the buy/sell cycle if there are no available funds.
   * If the script fails for network reasons, retry every 5 minutes for an hour. If it still fails, log the error and exit the script gracefully.
   * If the script fails for any other reason, log the error and exit the script gracefuly.

5. **Logging:**
   * Log both script execution starting and ending.
   * Don't print messages to STDOUT (e.g., avoid using `puts`).
   * Append all log items to `scavenger_trader.log`, prefixed with date & time.

6. **API Authentication:**
   * Get API key and secret from environment variables `BINANCE_API_KEY` and `BINANCE_API_SECRET`.

7. **Implementation/Testing details:**
   * Settings must be defined as global constants.
   * Add the AI LLM model name and version to the script.
   * Use the `httparty` Ruby gem to perform all HTTP REST requests.
   * Round down prices and quantities to the maximum allowed precision for each asset.
   * Don't run or start the implementation for testing.
   * Run `ruby -c` to check for implementation errors.
   * Run `rufo` to format the implementation.

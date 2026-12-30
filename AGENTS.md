# Scavenger Trader

Scavenger Trader is a set of Ruby scripts to trade [ETH/BRL](https://www.binance.com/pt-BR/trade/ETH_BRL) using different strategies.
Each script is generated from a Markdown spec (e.g., `script.md` → `script.rb`), and that spec is the source of truth for its behavior.

## General Instructions
  - Use the `httparty` Ruby gem to perform all HTTP REST requests.
  - Round down prices and quantities to the trading pair's configs.
  - Run `ruby -c` on all Ruby files to validate them before every commit.
  - Run `rufo` on all Ruby files to format them before every commit.
  - This project only uses the `main` branch; commit and push to it when required.
  - Don't add any new dependencies without asking first.
  - Don't run the implementation for testing.
  - Don't commit or push changes unless explicitly required.

## Authentication
  - Get API key and secret from environment variables `BINANCE_API_KEY` and `BINANCE_API_SECRET`.

## Logging
  - Log both script execution starting and ending.
  - Log orders (ID, status, type, side, symbol, avg. price, and quantity) once per status change.
  - Append all log items to `scavenger_trader.log`, prefixed with date, time, and script name.
  - Don't print messages to STDOUT (e.g., avoid using `puts`).

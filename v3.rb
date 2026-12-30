#!/usr/bin/env ruby
# frozen_string_literal: true

# Trades ETH/BRL as described in v3.md. Change the spec first, then this file.

require "bigdecimal/util"
require "httparty"
require "logger"
require "openssl"
require "securerandom"

LOG = Logger.new(File.join(__dir__, "scavenger_trader.log"))
LOG.formatter = ->(_, time, _, text) { "#{time.strftime("%F %T")} #{File.basename(__FILE__)} #{text}\n" }

# Signs, paces, and sends requests to Binance.
class Binance
  include HTTParty

  Error = Class.new(StandardError)

  base_uri "https://api.binance.com"
  default_timeout 30
  format :json

  RETRY_SECONDS = 300

  def initialize(key, secret)
    @key = key
    @secret = secret
  end

  # Makes a single attempt and raises Binance::Error if it fails for any reason.
  def call(verb, path, **params)
    sleep 1 # Keeps the pace at around 1 request per second.
    params = yield(params) if block_given?
    response = self.class.public_send(verb, "/api/v3/#{path}", query: URI.encode_www_form(params))
    data = response.parsed_response
    raise Error, "#{verb} #{path}: HTTP #{response.code} #{data}" unless response.code == 200 && data

    data
  rescue Error
    raise
  rescue StandardError => e
    raise Error, "#{verb} #{path}: #{e.class} #{e.message}"
  end

  # Same as call, but for the endpoints that need authentication.
  def signed_call(verb, path, **params)
    self.class.headers("X-MBX-APIKEY" => @key)
    call(verb, path, **params) { |unsigned| sign(unsigned) }
  end

  # Runs the block again, from its start, until none of its requests fail.
  def persist
    yield
  rescue Error => e
    pause_after(e)
    retry
  end

  def pause_after(error)
    LOG.warn("Request failed, retrying in #{RETRY_SECONDS / 60} minutes: #{error.message}")
    sleep RETRY_SECONDS
  end

  private

  # Runs right before sending the request, so that its timestamp is current.
  def sign(params)
    params = { **params, timestamp: (Time.now.to_f * 1000).to_i }
    { **params, signature: OpenSSL::HMAC.hexdigest("SHA256", @secret, URI.encode_www_form(params)) }
  end
end

class V3
  PAIR = "ETHBRL"
  CANDLE_INTERVAL = "30m"
  CANDLE_SECONDS = 1800

  TREND_CANDLES = 24
  TREND_FACTOR = "1.01".to_d
  SELL_FACTOR = "1.008".to_d
  TARGET_FACTOR = "1.01".to_d
  AFTER_FEE_FACTOR = "0.999".to_d

  CHECK_SECONDS = 5
  LOW_FUNDS_SECONDS = 300

  def initialize(binance)
    @binance = binance
    @seen_statuses = {}
  end

  def run
    load_pair_limits
    leave_market
    @initial_brl = available("BRL")
    LOG.info("Initial balance: #{money(@initial_brl)}")

    loop do
      next low_funds unless spendable_brl

      wait_for_uptrend
      bought = buy or next
      break if sell(bought) == :target_reached
    end

    leave_market
    report_profit
  end

  private

  # ---- Initialization and exit ----

  def load_pair_limits
    pair = @binance.persist { @binance.call(:get, "exchangeInfo", symbol: PAIR) }["symbols"].first
    limits = pair["filters"].to_h { |filter| [filter["filterType"], filter] }

    @price_step = limits["PRICE_FILTER"]["tickSize"].to_d
    @quantity_step = limits["LOT_SIZE"]["stepSize"].to_d
    @min_quantity = limits["LOT_SIZE"]["minQty"].to_d
    @min_value = limits["NOTIONAL"]["minNotional"].to_d
  end

  # Cancels the pair's open orders and market sells the available ETH.
  def leave_market
    cancel_open_orders

    order = place_order do
      quantity = round_down(available("ETH"), @quantity_step)
      { side: "SELL", type: "MARKET", quantity: plain(quantity) } if tradable?(quantity, best_price("bidPrice"))
    end
    return unless order

    wait_until_filled(order)
    sleep CHECK_SECONDS # Lets the balances catch up with the sale.
  end

  # Lists the orders again on every retry, as some may have been filled meanwhile.
  def cancel_open_orders
    canceled = @binance.persist do
      open_orders = @binance.signed_call(:get, "openOrders", symbol: PAIR)
      open_orders.any? ? @binance.signed_call(:delete, "openOrders", symbol: PAIR) : []
    end
    return if canceled.empty?

    canceled.flat_map { |entry| entry["orderReports"] || entry }.each { |order| track(order) }
    sleep CHECK_SECONDS # Lets the balances catch up with the cancellations.
  end

  def report_profit
    final_brl = available("BRL")
    profit = final_brl - @initial_brl
    percentage = @initial_brl.positive? ? (profit / @initial_brl * 100).round(2).to_s("F") : "-"
    LOG.info("Initial balance: #{money(@initial_brl)}, final balance: #{money(final_brl)}, " \
             "profit: #{money(profit)} (#{percentage}%)")
  end

  # ---- Trend ----

  # Checks right away, unless the trend was already checked during this candle.
  def wait_for_uptrend
    loop do
      # The extra second makes sure that Binance has closed the candle too.
      sleep 1 while @trend_candle && Time.now.to_i <= (@trend_candle + 1) * CANDLE_SECONDS
      return if uptrend?
    end
  end

  # Compares the last close with the average of the last closes.
  def uptrend?
    @trend_candle = current_candle
    last_close = @trend_candle * CANDLE_SECONDS * 1000 - 1
    query = { symbol: PAIR, interval: CANDLE_INTERVAL, limit: TREND_CANDLES, endTime: last_close }
    closes = @binance.persist { @binance.call(:get, "klines", **query) }.map { |candle| candle[4].to_d }
    average = closes.sum / closes.size
    rising = closes.last > average * TREND_FACTOR

    LOG.info("#{rising ? "Uptrend" : "No uptrend"}: last close #{money(closes.last)}, average #{money(average)}")
    rising
  end

  # The last trend check holds until another 30-minute candle closes.
  def still_uptrend? = @trend_candle == current_candle || uptrend?

  def current_candle = Time.now.to_i / CANDLE_SECONDS

  # ---- Buy ----

  # Returns the filled order, or nil if there was no longer a reason to buy.
  def buy
    order = place_order do
      brl = spendable_brl
      { side: "BUY", type: "MARKET", quoteOrderQty: plain(brl) } if brl && still_uptrend?
    end

    order && wait_until_filled(order)
  end

  # The available BRL, or nil if it can't buy Binance's minimums.
  def spendable_brl
    brl = available("BRL")
    ask = best_price("askPrice")
    brl if tradable?(round_down(brl / ask, @quantity_step), ask)
  end

  def low_funds
    LOG.info("Not enough BRL to trade, checking again in #{LOW_FUNDS_SECONDS / 60} minutes")
    sleep LOW_FUNDS_SECONDS
  end

  # ---- Sell ----

  # Holds the bought ETH until it's sold or the profit target is reached.
  def sell(bought)
    price = round_down(average_price(bought) * SELL_FACTOR, @price_step)
    received = round_down(bought["executedQty"].to_d - eth_fees(bought), @quantity_step)

    unless tradable?(received, price)
      LOG.info("Bought too little ETH to sell")
      return
    end

    order = place_order do
      return :target_reached if target_reached?

      { side: "SELL", type: "LIMIT", timeInForce: "GTC", quantity: plain(sellable_eth(price)), price: plain(price) }
    end

    sleep CHECK_SECONDS # Lets the balance show the ETH as locked, so it isn't counted twice.

    every_check do
      # The balances come first: if the order fills in between, its ETH is missed
      # rather than counted twice, and the check after the fill makes up for it.
      balances = fetch_balances
      order = refresh(order)
      break if filled?(order)
      return :target_reached if target_reached?(balances, order)
    end

    sleep CHECK_SECONDS # Lets the balances catch up with the sale.
    :target_reached if target_reached?
  end

  # The available ETH, once the balance shows enough of it to be sold.
  def sellable_eth(price)
    every_check do
      quantity = round_down(available("ETH"), @quantity_step)
      break quantity if tradable?(quantity, price)
    end
  end

  # The trades may take a while to be listed after the order is filled.
  def eth_fees(order)
    every_check do
      trades = @binance.persist do
        @binance.signed_call(:get, "myTrades", symbol: PAIR, orderId: order["orderId"], limit: 1000)
      end
      next if trades.sum { |trade| trade["qty"].to_d } < order["executedQty"].to_d

      break trades.sum { |trade| trade["commissionAsset"] == "ETH" ? trade["commission"].to_d : 0 }
    end
  end

  # ---- Profit target ----

  # Compares what leaving the market now would return with the initial balance.
  def target_reached?(balances = fetch_balances, sell_order = nil)
    eth = balances["ETH"]
    eth += sell_order["origQty"].to_d - sell_order["executedQty"].to_d if sell_order
    eth = round_down(eth, @quantity_step)
    bid = best_price("bidPrice")
    sale = tradable?(eth, bid) ? eth * bid * AFTER_FEE_FACTOR : 0

    reached = balances["BRL"] + sale >= @initial_brl * TARGET_FACTOR
    LOG.info("Profit target reached") if reached
    reached
  end

  # ---- Orders ----

  # The block returns the order's fields, or nil to not place it. It runs again on
  # every retry, unless Binance turns out to have accepted the failed attempt.
  def place_order
    client_id = SecureRandom.uuid

    begin
      fields = yield or return
      track(@binance.signed_call(:post, "order", symbol: PAIR, newClientOrderId: client_id,
                                                 newOrderRespType: "RESULT", **fields))
    rescue Binance::Error => e
      @binance.pause_after(e)
      accepted = find_by_client_id(client_id)
      accepted ? track(accepted) : retry
    end
  end

  # Searches the latest orders, whatever their status.
  def find_by_client_id(client_id)
    orders = @binance.persist { @binance.signed_call(:get, "allOrders", symbol: PAIR, limit: 100) }
    orders.find { |order| order["clientOrderId"] == client_id }
  end

  def wait_until_filled(order)
    until filled?(order)
      sleep CHECK_SECONDS
      order = refresh(order)
    end

    order
  end

  def refresh(order)
    track(@binance.persist { @binance.signed_call(:get, "order", symbol: PAIR, orderId: order["orderId"]) })
  end

  # Fails if the order ended early, since waiting for it would never finish.
  def filled?(order)
    return true if order["status"] == "FILLED"
    return false if %w[NEW PARTIALLY_FILLED].include?(order["status"])

    raise "Order #{order["orderId"]} ended as #{order["status"]} before being completely filled"
  end

  # Logs the order if its status has changed, then returns it.
  def track(order)
    id, status = order.values_at("orderId", "status")

    if @seen_statuses[id] != status
      @seen_statuses[id] = status
      LOG.info("Order #{id}: #{status} #{order["type"]} #{order["side"]} #{order["symbol"]}, " \
               "avg. price #{money(average_price(order))}, quantity #{order["origQty"]}")
    end

    order
  end

  def average_price(order)
    quantity = order["executedQty"].to_d
    quantity.zero? ? quantity : order["cummulativeQuoteQty"].to_d / quantity
  end

  # ---- Balances and prices ----

  # Maps each asset to its available balance.
  def fetch_balances
    account = @binance.persist { @binance.signed_call(:get, "account") }
    account["balances"].to_h { |balance| [balance["asset"], balance["free"].to_d] }.tap { |all| all.default = 0.to_d }
  end

  def available(asset) = fetch_balances[asset]

  def best_price(side) = @binance.persist { @binance.call(:get, "ticker/bookTicker", symbol: PAIR) }[side].to_d

  # Expects the quantity to be already rounded down.
  def tradable?(quantity, price) = quantity >= @min_quantity && quantity * price >= @min_value

  # ---- Helpers ----

  # Repeats the block every 5 seconds, counting the time that it takes to run.
  def every_check
    loop do
      next_check = Time.now + CHECK_SECONDS
      yield
      sleep [next_check - Time.now, 0].max
    end
  end

  def round_down(value, step) = value - value % step

  def plain(number) = number.to_s("F")

  def money(value) = format("R$ %.2f", value)
end

LOG.info("Script started")

begin
  V3.new(Binance.new(ENV.fetch("BINANCE_API_KEY"), ENV.fetch("BINANCE_API_SECRET"))).run
rescue SignalException => e
  LOG.info("Script stopped by #{e.class}")
rescue StandardError => e
  LOG.error("Script failed: #{e.full_message(highlight: false)}")
  exit 1
ensure
  LOG.info("Script ended")
end

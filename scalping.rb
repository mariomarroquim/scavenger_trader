#!/usr/bin/env ruby
# frozen_string_literal: true

# Generated from scalping.md, which is the source of truth for this script.

require "bigdecimal"
require "httparty"
require "json"
require "logger"
require "openssl"
require "securerandom"
require "uri"

# ============================================================================
# Settings
# ============================================================================
API_BASE_URL = "https://api.binance.com"
API_KEY = ENV["BINANCE_API_KEY"].to_s
API_SECRET = ENV["BINANCE_API_SECRET"].to_s
API_RECV_WINDOW = 5_000

SYMBOL = "ETHBRL"
BASE_ASSET = "ETH"
QUOTE_ASSET = "BRL"

BUY_PRICE_RATE = BigDecimal("1.001")
SELL_PRICE_RATE = BigDecimal("1.003")

REQUEST_INTERVAL = 1
REQUEST_TIMEOUT = 30
POLL_INTERVAL = 5
NO_FUNDS_INTERVAL = 5 * 60
RETRY_INTERVAL = 5 * 60
MAX_TRADES = 1_000

SCRIPT_NAME = File.basename(__FILE__)
LOG_FILE = File.join(__dir__, "scavenger_trader.log")

LOGGER = Logger.new(LOG_FILE)
LOGGER.formatter = proc do |severity, time, _program, message|
  "#{time.strftime("%Y-%m-%d %H:%M:%S")} #{SCRIPT_NAME} [#{severity}] #{message}\n"
end

# ============================================================================
# Errors
# ============================================================================

# Binance refused the request, and repeating it won't help.
class BinanceError < StandardError
  attr_reader :code

  def initialize(message, code = nil)
    super(message)
    @code = code
  end
end

# The request is worth retrying.
class RetryableError < StandardError; end

class NetworkError < RetryableError; end

class ClockError < RetryableError; end

class RateLimitError < RetryableError
  attr_reader :retry_after

  def initialize(message, retry_after)
    super(message)
    @retry_after = retry_after
  end
end

# ============================================================================
# Binance REST API client
# ============================================================================
class BinanceClient
  CLOCK_ERROR_CODE = -1021

  NETWORK_ERRORS = [
    IOError,
    Net::HTTPBadResponse,
    Net::ProtocolError,
    OpenSSL::SSL::SSLError,
    SocketError,
    SystemCallError,
    Timeout::Error,
  ].freeze

  def initialize
    @last_request_at = nil
    @clock_offset = 0
  end

  # Retries indefinitely, so only use it for requests that are safe to repeat.
  def request(method, path, params = {}, signed: false)
    last_error = nil

    begin
      request_once(method, path, params, signed:)
    rescue RetryableError => error
      recover(error, last_error)
      last_error = error
      retry
    end
  end

  def request_once(method, path, params = {}, signed: false)
    throttle
    query = signed ? signed_query(params) : URI.encode_www_form(params)
    response = send_request(method, "#{API_BASE_URL}#{path}?#{query}")

    parse(response)
  end

  # Waits as long as the error requires before the request can be retried.
  def recover(error, last_error)
    LOGGER.warn("Request failed and will be retried: #{error.message}")

    case error
    when RateLimitError
      sleep error.retry_after
    when ClockError
      # The first clock error is retried right after syncing.
      sleep RETRY_INTERVAL if last_error.is_a?(ClockError)
      sync_clock
    else
      sleep RETRY_INTERVAL
    end
  end

  private

  def send_request(method, url)
    HTTParty.public_send(
      method,
      url,
      headers: { "X-MBX-APIKEY" => API_KEY },
      timeout: REQUEST_TIMEOUT,
      format: :plain,
    )
  rescue *NETWORK_ERRORS => error
    raise NetworkError, "#{error.class}: #{error.message}"
  end

  def parse(response)
    status = response.code
    raise NetworkError, "Binance is unavailable (HTTP #{status})" if status >= 500
    raise RateLimitError.new("Rate limit reached (HTTP #{status})", retry_after(response)) if [418, 429].include?(status)

    body = parse_json(response.body)
    return body if status == 200 && !body.nil?
    raise NetworkError, "Binance returned an unreadable response" if status == 200

    code, message = body.values_at("code", "msg") if body.is_a?(Hash)
    raise ClockError, "Clock error (#{code}): #{message}" if code == CLOCK_ERROR_CODE

    raise BinanceError.new("Binance refused the request (HTTP #{status}, code #{code.inspect}): #{message}", code)
  end

  def parse_json(text)
    JSON.parse(text.to_s)
  rescue JSON::ParserError
    nil
  end

  def retry_after(response)
    Integer(response.headers["retry-after"].to_s, 10, exception: false) || RETRY_INTERVAL
  end

  def signed_query(params)
    query = URI.encode_www_form(params.merge(recvWindow: API_RECV_WINDOW, timestamp: current_millis + @clock_offset))

    "#{query}&signature=#{OpenSSL::HMAC.hexdigest("SHA256", API_SECRET, query)}"
  end

  def sync_clock
    server_time = request(:get, "/api/v3/time")["serverTime"]
    @clock_offset = server_time - current_millis
  end

  def current_millis = Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)

  def throttle
    if @last_request_at
      elapsed = monotonic_time - @last_request_at
      sleep REQUEST_INTERVAL - elapsed if elapsed < REQUEST_INTERVAL
    end

    @last_request_at = monotonic_time
  end

  def monotonic_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

# ============================================================================
# Trading pair rules
# ============================================================================
class SymbolRules
  def initialize(symbol)
    filters = symbol["filters"].to_h { |filter| [filter["filterType"], filter] }
    lot_size = filters.fetch("LOT_SIZE")

    @tick_size = BigDecimal(filters.fetch("PRICE_FILTER")["tickSize"])
    @step_size = BigDecimal(lot_size["stepSize"])
    @min_quantity = BigDecimal(lot_size["minQty"])
    @min_value = BigDecimal((filters["NOTIONAL"] || filters.fetch("MIN_NOTIONAL"))["minNotional"])
  end

  def round_price(price) = round_down(price, @tick_size)

  def round_quantity(quantity) = round_down(quantity, @step_size)

  # Expects an already rounded quantity.
  def meets_minimums?(quantity, price)
    quantity >= @min_quantity && quantity * price >= @min_value
  end

  private

  def round_down(value, increment) = (value / increment).floor * increment
end

# ============================================================================
# Trading strategy
# ============================================================================
class Scalping
  NOTHING_TO_CANCEL_CODE = -2011
  ORDER_NOT_FOUND_CODE = -2013

  def initialize
    @client = BinanceClient.new
    @logged_statuses = {}
  end

  def run
    cancel_open_orders
    sell_existing_base_asset

    loop { trade }
  end

  private

  def trade
    rules = fetch_rules
    buy_order = place_buy_order(rules)

    if buy_order.nil?
      LOGGER.info("The available #{QUOTE_ASSET} balance is below Binance's minimums. Checking again in #{NO_FUNDS_INTERVAL}s.")
      sleep NO_FUNDS_INTERVAL
      return
    end

    sell_order = place_sell_order(wait_for_fill(buy_order), rules)
    wait_for_fill(sell_order) if sell_order
  end

  # Initialization

  def cancel_open_orders
    canceled = @client.request(:delete, "/api/v3/openOrders", { symbol: SYMBOL }, signed: true)
    # Order lists (e.g., OCO) nest their orders.
    canceled.flat_map { |item| item["orderReports"] || [item] }.each { |order| log_order(order) }
  rescue BinanceError => error
    raise unless error.code == NOTHING_TO_CANCEL_CODE
  end

  def sell_existing_base_asset
    rules = fetch_rules
    quantity = rules.round_quantity(free_balance(BASE_ASSET))
    # Binance uses the average price to check the value of market orders.
    price = BigDecimal(@client.request(:get, "/api/v3/avgPrice", { symbol: SYMBOL })["price"])
    return unless rules.meets_minimums?(quantity, price)

    place_order { { side: "SELL", type: "MARKET", quantity: format_decimal(quantity) } }
  end

  # Buying and selling

  # Returns nil if the available balance is below Binance's minimums. The block
  # runs again on every retry, so the price and quantity are always fresh.
  def place_buy_order(rules)
    place_order do
      price = rules.round_price(lowest_ask_price * BUY_PRICE_RATE)
      quantity = rules.round_quantity(free_balance(QUOTE_ASSET) / price)

      limit_order("BUY", quantity, price) if rules.meets_minimums?(quantity, price)
    end
  end

  # Returns nil if the filled buy quantity is below Binance's minimums.
  def place_sell_order(buy_order, rules)
    filled_quantity = BigDecimal(buy_order["executedQty"])
    average_price = BigDecimal(buy_order["cummulativeQuoteQty"]) / filled_quantity
    price = rules.round_price(average_price * SELL_PRICE_RATE)
    net_quantity = rules.round_quantity(filled_quantity - base_asset_fees(buy_order))

    unless rules.meets_minimums?(net_quantity, price)
      LOGGER.info("The filled buy quantity is below Binance's minimums. Skipping the sell order.")
      return
    end

    quantity = wait_for_sellable_balance(rules, price)
    place_order { limit_order("SELL", quantity, price) }
  end

  # The balance may take a while to reflect the filled buy order.
  def wait_for_sellable_balance(rules, price)
    loop do
      quantity = rules.round_quantity(free_balance(BASE_ASSET))
      return quantity if rules.meets_minimums?(quantity, price)

      sleep POLL_INTERVAL
    end
  end

  # Waits until the trades cover the whole order, since they may lag behind it.
  def base_asset_fees(order)
    filled_quantity = BigDecimal(order["executedQty"])

    loop do
      params = { symbol: SYMBOL, orderId: order["orderId"], limit: MAX_TRADES }
      trades = @client.request(:get, "/api/v3/myTrades", params, signed: true)
      traded_quantity = trades.sum(BigDecimal("0")) { |trade| BigDecimal(trade["qty"]) }

      if traded_quantity >= filled_quantity || trades.size >= MAX_TRADES
        return trades
                 .select { |trade| trade["commissionAsset"] == BASE_ASSET }
                 .sum(BigDecimal("0")) { |trade| BigDecimal(trade["commission"]) }
      end

      sleep POLL_INTERVAL
    end
  end

  # Orders

  def limit_order(side, quantity, price)
    { side:, type: "LIMIT", timeInForce: "GTC", quantity: format_decimal(quantity), price: format_decimal(price) }
  end

  # The block builds the order for each attempt, or returns nil to give up. All
  # attempts share a client order ID, which tells if Binance accepted a failed one.
  def place_order
    client_order_id = "scalping-#{SecureRandom.hex(8)}"
    last_error = nil

    loop do
      details = yield
      return if details.nil?

      begin
        params = { symbol: SYMBOL, newClientOrderId: client_order_id, newOrderRespType: "RESULT", **details }
        return log_order(@client.request_once(:post, "/api/v3/order", params, signed: true))
      rescue RetryableError => error
        @client.recover(error, last_error)
        last_error = error

        accepted_order = find_order(origClientOrderId: client_order_id)
        return log_order(accepted_order) if accepted_order
      end
    end
  end

  def wait_for_fill(order)
    until order["status"] == "FILLED"
      sleep POLL_INTERVAL
      # A just placed order may briefly not be found, so keep the last known one.
      order = find_order(orderId: order["orderId"]) || order
      log_order(order)
    end

    order
  end

  # Returns nil if the order doesn't exist.
  def find_order(id)
    @client.request(:get, "/api/v3/order", { symbol: SYMBOL, **id }, signed: true)
  rescue BinanceError => error
    raise unless error.code == ORDER_NOT_FOUND_CODE
  end

  # Logs once per status change and returns the order.
  def log_order(order)
    id, status = order.values_at("orderId", "status")
    return order if @logged_statuses[id] == status

    @logged_statuses[id] = status
    LOGGER.info(
      "Order #{id}: status=#{status} type=#{order["type"]} side=#{order["side"]} " \
      "symbol=#{order["symbol"]} price=#{order["price"]} quantity=#{order["origQty"]}"
    )

    order
  end

  # Market data and balances

  def fetch_rules
    SymbolRules.new(@client.request(:get, "/api/v3/exchangeInfo", { symbol: SYMBOL })["symbols"].first)
  end

  def lowest_ask_price
    BigDecimal(@client.request(:get, "/api/v3/ticker/bookTicker", { symbol: SYMBOL })["askPrice"])
  end

  def free_balance(asset)
    account = @client.request(:get, "/api/v3/account", {}, signed: true)
    balance = account["balances"].find { |item| item["asset"] == asset }

    BigDecimal(balance ? balance["free"] : "0")
  end

  def format_decimal(value) = value.to_s("F")
end

# ============================================================================
# Entry point
# ============================================================================
exit_code = 0
LOGGER.info("Script started.")

begin
  raise "BINANCE_API_KEY and BINANCE_API_SECRET must be set" if API_KEY.empty? || API_SECRET.empty?

  Scalping.new.run
rescue SignalException => signal
  LOGGER.info("Script stopped by #{signal.class} (#{signal.message}). Open orders were left as they are.")
rescue StandardError => error
  exit_code = 1
  LOGGER.fatal("#{error.class}: #{error.message}\n#{error.backtrace&.join("\n")}")
end

LOGGER.info("Script ended.")
exit exit_code

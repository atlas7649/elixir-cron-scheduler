defmodule Cronyx.CLI do
  @moduledoc false

  @version "0.1.0"

  def main(argv) do
    case parse_args(argv) do
      {:ok, opts, expression, datetime_string} ->
        run(expression, datetime_string, opts)

      {:help} ->
        usage()
        System.halt(0)

      {:version} ->
        IO.puts(@version)
        System.halt(0)

      {:error, message} ->
        IO.puts(:stderr, "error: " <> message)
        usage_short()
        System.halt(2)
    end
  end

  defp parse_args(argv) do
    parse_args(argv, %{}, nil, nil)
  end

  defp parse_args([], _opts, nil, _datetime_string) do
    {:error, "missing cron expression"}
  end

  defp parse_args([], opts, expression, datetime_string) do
    {:ok, opts, expression, datetime_string}
  end

  defp parse_args(["-h" | rest], opts, expression, datetime_string) do
    parse_args(["--help" | rest], opts, expression, datetime_string)
  end

  defp parse_args(["--help" | _rest], _opts, _expression, _datetime_string) do
    {:help}
  end

  defp parse_args(["-v" | rest], opts, expression, datetime_string) do
    parse_args(["--version" | rest], opts, expression, datetime_string)
  end

  defp parse_args(["--version" | _rest], _opts, _expression, _datetime_string) do
    {:version}
  end

  defp parse_args(["-n" <> value | rest], opts, expression, datetime_string)
       when value != "" do
    parse_args(["-n", value | rest], opts, expression, datetime_string)
  end

  defp parse_args(["-n"], _opts, _expression, _datetime_string) do
    {:error, "missing count value"}
  end

  defp parse_args(["-n", value | rest], opts, expression, datetime_string) do
    case Integer.parse(value) do
      {count, ""} when count >= 0 ->
        parse_args(rest, Map.put(opts, :count, count), expression, datetime_string)

      _ ->
        {:error, "invalid count: #{value}"}
    end
  end

  defp parse_args(["--count"], _opts, _expression, _datetime_string) do
    {:error, "missing count value"}
  end

  defp parse_args(["--count", value | rest], opts, expression, datetime_string) do
    parse_args(["-n", value | rest], opts, expression, datetime_string)
  end

  defp parse_args(["--count=" <> value | rest], opts, expression, datetime_string) do
    parse_args(["-n", value | rest], opts, expression, datetime_string)
  end

  defp parse_args([arg | rest], opts, expression, datetime_string) do
    cond do
      String.starts_with?(arg, "-") and arg != "-" ->
        {:error, "unknown option: #{arg}"}

      expression == nil ->
        parse_args(rest, opts, arg, datetime_string)

      datetime_string == nil ->
        parse_args(rest, opts, expression, arg)

      true ->
        {:error, "too many arguments"}
    end
  end

  defp run(expression, datetime_string, opts) do
    count = Map.get(opts, :count, 1)

    with {:ok, start} <- parse_start(datetime_string),
         {:ok, results} <- compute(expression, start, count) do
      results
      |> List.wrap()
      |> Enum.each(fn result -> IO.puts(format(result)) end)
    else
      {:error, :invalid_field_count} ->
        IO.puts(:stderr, "error: expected exactly five cron fields")
        System.halt(1)

      {:error, :empty_field} ->
        IO.puts(:stderr, "error: a cron field is empty")
        System.halt(1)

      {:error, :invalid_field} ->
        IO.puts(:stderr, "error: invalid cron field")
        System.halt(1)

      {:error, :no_occurrence_within_range} ->
        IO.puts(:stderr, "error: no matching time within five years")
        System.halt(1)

      {:error, :invalid_expression} ->
        IO.puts(:stderr, "error: invalid cron expression")
        System.halt(1)

      {:error, :invalid_datetime} ->
        IO.puts(:stderr, "error: invalid start datetime")
        System.halt(1)

      {:error, _reason} ->
        IO.puts(:stderr, "error: invalid cron expression or datetime")
        System.halt(1)
    end
  end

  defp compute(expression, start, 0) do
    Cronyx.next_occurrences(expression, start, 0)
  end

  defp compute(expression, start, 1) do
    Cronyx.next(expression, start)
  end

  defp compute(expression, start, count) when count > 1 do
    Cronyx.next_occurrences(expression, start, count)
  end

  defp parse_start(nil) do
    now = DateTime.utc_now()
    {:ok, %DateTime{now | microsecond: {0, 0}}}
  end

  defp parse_start(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        {:ok, canonicalize_datetime(datetime)}

      {:error, _reason} ->
        case NaiveDateTime.from_iso8601(value) do
          {:ok, naive} ->
            case DateTime.from_naive(canonicalize_naive(naive), "Etc/UTC") do
              {:ok, datetime} -> {:ok, datetime}
              {:ambiguous, datetime, _other} -> {:ok, datetime}
              {:gap, datetime, _other} -> {:ok, datetime}
              {:error, _reason} -> {:error, :invalid_datetime}
            end

          {:error, _reason} ->
            {:error, :invalid_datetime}
        end
    end
  end

  defp canonicalize_datetime(%DateTime{} = datetime) do
    %DateTime{datetime | microsecond: canonical_microsecond(datetime.microsecond)}
  end

  defp canonicalize_naive(%NaiveDateTime{} = naive) do
    %NaiveDateTime{naive | microsecond: canonical_microsecond(naive.microsecond)}
  end

  defp canonical_microsecond({0, precision})
       when is_integer(precision) and precision >= 0 and precision <= 6 do
    {0, 0}
  end

  defp canonical_microsecond({value, precision})
       when is_integer(value) and value >= 0 and value <= 999_999 and
              is_integer(precision) and precision >= 0 and precision <= 6 do
    scale = microsecond_step(precision)
    scaled = value * scale

    if scaled <= 999_999 do
      if scaled == 0 do
        {0, 0}
      else
        tz = trailing_zeros(scaled, 0)
        {div(scaled, microsecond_step(6 - tz)), 6 - tz}
      end
    else
      {value, precision}
    end
  end

  defp canonical_microsecond(microsecond), do: microsecond

  defp trailing_zeros(0, count), do: count

  defp trailing_zeros(value, count) when rem(value, 10) == 0 do
    trailing_zeros(div(value, 10), count + 1)
  end

  defp trailing_zeros(_value, count), do: count

  defp microsecond_step(0), do: 1_000_000
  defp microsecond_step(1), do: 100_000
  defp microsecond_step(2), do: 10_000
  defp microsecond_step(3), do: 1_000
  defp microsecond_step(4), do: 100
  defp microsecond_step(5), do: 10
  defp microsecond_step(6), do: 1

  defp format(%DateTime{} = datetime) do
    DateTime.to_iso8601(datetime)
  end

  defp format(%NaiveDateTime{} = datetime) do
    NaiveDateTime.to_iso8601(datetime)
  end

  defp usage_short do
    IO.puts(:stderr, "Usage: cronyx [options] CRON_EXPRESSION [START_DATETIME]")
  end

  defp usage do
    IO.puts(:stderr, "Usage: cronyx [options] CRON_EXPRESSION [START_DATETIME]")
    IO.puts(:stderr, "")
    IO.puts(:stderr, "Options:")
    IO.puts(:stderr, "  -n, --count N   print N upcoming run times (default 1)")
    IO.puts(:stderr, "  -h, --help      show this help")
    IO.puts(:stderr, "  -v, --version   show version")
    IO.puts(:stderr, "")
    IO.puts(:stderr, "Examples:")
    IO.puts(:stderr, "  cronyx \"*/15 * * * *\"")
    IO.puts(:stderr, "  cronyx \"0 9 * * Mon-Fri\" \"2024-01-01T00:00:00Z\"")
    IO.puts(:stderr, "  cronyx -n 5 \"*/15 * * * *\"")
  end
end
